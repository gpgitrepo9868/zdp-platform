// Package metrics implements the small subset of the Prometheus text
// exposition format the app needs: labelled counters, gauges and histograms.
// (Stdlib-only on purpose; a real service would use client_golang.)
package metrics

import (
	"fmt"
	"io"
	"math"
	"net/http"
	"sort"
	"strings"
	"sync"
)

// DefaultBuckets includes 0.4 s exactly, so the p95 < 400 ms SLO can be
// evaluated precisely from bucket counts rather than interpolated.
var DefaultBuckets = []float64{0.005, 0.01, 0.025, 0.05, 0.1, 0.2, 0.3, 0.4, 0.5, 1, 2.5, 5, 10, 30, 60}

type Registry struct {
	mu      sync.Mutex
	metrics []metric
}

type metric interface {
	write(w io.Writer)
}

func NewRegistry() *Registry { return &Registry{} }

func (r *Registry) register(m metric) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.metrics = append(r.metrics, m)
}

// Handler serves /metrics.
func (r *Registry) Handler() http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "text/plain; version=0.0.4")
		r.mu.Lock()
		ms := append([]metric(nil), r.metrics...)
		r.mu.Unlock()
		for _, m := range ms {
			m.write(w)
		}
	})
}

func labelKey(names, values []string) string {
	if len(names) != len(values) {
		panic(fmt.Sprintf("metrics: want %d label values, got %d", len(names), len(values)))
	}
	parts := make([]string, len(names))
	for i := range names {
		v := strings.NewReplacer(`\`, `\\`, `"`, `\"`, "\n", `\n`).Replace(values[i])
		parts[i] = fmt.Sprintf(`%s="%s"`, names[i], v)
	}
	return strings.Join(parts, ",")
}

func fmtFloat(f float64) string {
	switch {
	case math.IsInf(f, 1):
		return "+Inf"
	case f == math.Trunc(f) && math.Abs(f) < 1e15:
		return fmt.Sprintf("%d", int64(f))
	default:
		return fmt.Sprintf("%g", f)
	}
}

func series(name, labels string) string {
	if labels == "" {
		return name
	}
	return name + "{" + labels + "}"
}

func sortedKeys[V any](m map[string]V) []string {
	keys := make([]string, 0, len(m))
	for k := range m {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	return keys
}

// ---- Counter --------------------------------------------------------------

type CounterVec struct {
	name, help string
	labels     []string
	mu         sync.Mutex
	vals       map[string]float64
}

func (r *Registry) NewCounterVec(name, help string, labels ...string) *CounterVec {
	c := &CounterVec{name: name, help: help, labels: labels, vals: map[string]float64{}}
	r.register(c)
	return c
}

func (c *CounterVec) Add(v float64, labelValues ...string) {
	k := labelKey(c.labels, labelValues)
	c.mu.Lock()
	c.vals[k] += v
	c.mu.Unlock()
}

func (c *CounterVec) Inc(labelValues ...string) { c.Add(1, labelValues...) }

func (c *CounterVec) write(w io.Writer) {
	c.mu.Lock()
	defer c.mu.Unlock()
	fmt.Fprintf(w, "# HELP %s %s\n# TYPE %s counter\n", c.name, c.help, c.name)
	for _, k := range sortedKeys(c.vals) {
		fmt.Fprintf(w, "%s %s\n", series(c.name, k), fmtFloat(c.vals[k]))
	}
}

// ---- Gauge (callback based) -----------------------------------------------

type GaugeFunc struct {
	name, help string
	labels     string
	fn         func() float64
}

// NewGaugeFunc registers a gauge whose value is read at scrape time.
// constLabels is a pre-rendered label string such as `version="abc"` or "".
func (r *Registry) NewGaugeFunc(name, help, constLabels string, fn func() float64) {
	r.register(&GaugeFunc{name: name, help: help, labels: constLabels, fn: fn})
}

func (g *GaugeFunc) write(w io.Writer) {
	fmt.Fprintf(w, "# HELP %s %s\n# TYPE %s gauge\n%s %s\n", g.name, g.help, g.name, series(g.name, g.labels), fmtFloat(g.fn()))
}

// ---- Histogram ------------------------------------------------------------

type HistogramVec struct {
	name, help string
	labels     []string
	buckets    []float64
	mu         sync.Mutex
	data       map[string]*histData
}

type histData struct {
	counts []uint64 // cumulative is computed at write time
	sum    float64
	count  uint64
}

func (r *Registry) NewHistogramVec(name, help string, buckets []float64, labels ...string) *HistogramVec {
	h := &HistogramVec{name: name, help: help, labels: labels, buckets: buckets, data: map[string]*histData{}}
	r.register(h)
	return h
}

func (h *HistogramVec) Observe(v float64, labelValues ...string) {
	k := labelKey(h.labels, labelValues)
	h.mu.Lock()
	defer h.mu.Unlock()
	d, ok := h.data[k]
	if !ok {
		d = &histData{counts: make([]uint64, len(h.buckets))}
		h.data[k] = d
	}
	for i, b := range h.buckets {
		if v <= b {
			d.counts[i]++
			break
		}
	}
	d.sum += v
	d.count++
}

func (h *HistogramVec) write(w io.Writer) {
	h.mu.Lock()
	defer h.mu.Unlock()
	fmt.Fprintf(w, "# HELP %s %s\n# TYPE %s histogram\n", h.name, h.help, h.name)
	for _, k := range sortedKeys(h.data) {
		d := h.data[k]
		var cum uint64
		sep := ""
		if k != "" {
			sep = ","
		}
		for i, b := range h.buckets {
			cum += d.counts[i]
			fmt.Fprintf(w, "%s_bucket{%s%sle=\"%s\"} %d\n", h.name, k, sep, fmtFloat(b), cum)
		}
		fmt.Fprintf(w, "%s_bucket{%s%sle=\"+Inf\"} %d\n", h.name, k, sep, d.count)
		fmt.Fprintf(w, "%s %s\n", series(h.name+"_sum", k), fmtFloat(d.sum))
		fmt.Fprintf(w, "%s %d\n", series(h.name+"_count", k), d.count)
	}
}
