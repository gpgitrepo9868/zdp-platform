// Command api is the stand-in for the "black box" stateless API.
//
// Contract the platform relies on (and that this stand-in implements):
//   - listens on :8080; /healthz (liveness), /readyz (readiness), /metrics
//   - runs database migrations on startup (guarded by an advisory lock)
//   - on SIGTERM: /readyz flips to 503, keeps serving for SHUTDOWN_DELAY so the
//     gateway drains it, then finishes in-flight requests and exits.
package main

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"math/rand/v2"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"sync/atomic"
	"syscall"
	"time"

	"zdp/internal/buildinfo"
	"zdp/internal/config"
	"zdp/internal/metrics"
	"zdp/internal/redisq"
	"zdp/internal/store"
)

type server struct {
	cfg      config.Config
	db       *store.Store
	rdb      *redisq.Client
	q        redisq.Queue
	draining atomic.Bool

	reqs    *metrics.CounterVec
	latency *metrics.HistogramVec
}

func main() {
	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stdout, nil)))
	cfg := config.Load()
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	db, err := store.Open(ctx, cfg.DatabaseURL, cfg.DBMaxConns)
	if err != nil {
		fatal("open db", err)
	}
	startCtx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	if err := db.WaitReady(startCtx); err != nil {
		fatal("db", err)
	}
	if cfg.RunMigrations {
		if err := db.Migrate(startCtx); err != nil {
			fatal("migrate", err)
		}
	}
	cancel()

	reg := metrics.NewRegistry()
	s := &server{
		cfg: cfg, db: db,
		rdb:     redisq.New(cfg.RedisAddr, cfg.RedisPassword, cfg.RedisTLS, 32),
		q:       redisq.Queue{Name: cfg.QueueName},
		reqs:    reg.NewCounterVec("http_requests_total", "HTTP requests by route, method and status code.", "route", "method", "code"),
		latency: reg.NewHistogramVec("http_request_duration_seconds", "HTTP request latency.", metrics.DefaultBuckets, "route", "method"),
	}
	reg.NewGaugeFunc("app_info", "Build information.", `version="`+buildinfo.Version+`",component="api"`, func() float64 { return 1 })
	reg.NewGaugeFunc("db_open_connections", "Open DB connections in this pod's pool.", "", func() float64 {
		return float64(db.DB.Stats().OpenConnections)
	})

	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, _ *http.Request) { w.Write([]byte("ok")) })
	mux.HandleFunc("GET /readyz", s.readyz)
	mux.Handle("GET /metrics", reg.Handler())
	mux.HandleFunc("GET /version", func(w http.ResponseWriter, _ *http.Request) {
		writeJSON(w, 200, map[string]string{"version": buildinfo.Version})
	})
	mux.HandleFunc("GET /api/jobs", s.listJobs)
	mux.HandleFunc("POST /api/jobs", s.createJob)
	mux.HandleFunc("GET /api/jobs/{id}", s.getJob)

	srv := &http.Server{
		Addr:              ":" + cfg.Port,
		Handler:           s.instrument(mux),
		ReadHeaderTimeout: 5 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	go func() {
		slog.Info("api listening", "addr", srv.Addr, "version", buildinfo.Version)
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			fatal("listen", err)
		}
	}()

	<-ctx.Done()
	// Graceful shutdown sequence (see docs/ARCHITECTURE.md, "Zero downtime"):
	// 1) fail readiness so endpoints/gateway stop sending new requests,
	// 2) keep serving during SHUTDOWN_DELAY (covers endpoint propagation),
	// 3) stop accepting, finish in-flight requests within SHUTDOWN_TIMEOUT.
	s.draining.Store(true)
	slog.Info("SIGTERM received, draining", "delay", cfg.ShutdownDelay)
	time.Sleep(cfg.ShutdownDelay)
	shCtx, shCancel := context.WithTimeout(context.Background(), cfg.ShutdownTimeout)
	defer shCancel()
	if err := srv.Shutdown(shCtx); err != nil {
		slog.Error("shutdown", "err", err)
	}
	db.DB.Close()
	s.rdb.Close()
	slog.Info("api stopped cleanly")
}

func (s *server) readyz(w http.ResponseWriter, r *http.Request) {
	if s.draining.Load() {
		http.Error(w, "draining", http.StatusServiceUnavailable)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), time.Second)
	defer cancel()
	if err := s.db.DB.PingContext(ctx); err != nil {
		http.Error(w, "db: "+err.Error(), http.StatusServiceUnavailable)
		return
	}
	if err := s.rdb.Ping(ctx); err != nil {
		http.Error(w, "redis: "+err.Error(), http.StatusServiceUnavailable)
		return
	}
	w.Write([]byte("ready"))
}

func (s *server) listJobs(w http.ResponseWriter, r *http.Request) {
	jobs, err := s.db.RecentJobs(r.Context(), 10)
	if err != nil {
		httpErr(w, err)
		return
	}
	writeJSON(w, 200, map[string]any{"jobs": jobs})
}

func (s *server) createJob(w http.ResponseWriter, r *http.Request) {
	var body struct {
		DurationMS int `json:"duration_ms"`
	}
	_ = json.NewDecoder(http.MaxBytesReader(w, r.Body, 4096)).Decode(&body)
	if body.DurationMS <= 0 {
		body.DurationMS = 1000
	}
	if max := int(s.cfg.JobMaxDuration / time.Millisecond); body.DurationMS > max {
		body.DurationMS = max
	}
	// Durable first (Postgres), then enqueue the ID. If LPUSH fails the row stays
	// 'queued' and can be re-enqueued by a reconciler; we never lose the job.
	id, err := s.db.CreateJob(r.Context(), body.DurationMS)
	if err != nil {
		httpErr(w, err)
		return
	}
	if err := s.rdb.LPush(r.Context(), s.q.Pending(), strconv.FormatInt(id, 10)); err != nil {
		httpErr(w, err)
		return
	}
	writeJSON(w, http.StatusAccepted, map[string]any{"id": id, "status": "queued"})
}

func (s *server) getJob(w http.ResponseWriter, r *http.Request) {
	id, err := strconv.ParseInt(r.PathValue("id"), 10, 64)
	if err != nil {
		http.Error(w, "bad id", http.StatusBadRequest)
		return
	}
	j, err := s.db.GetJob(r.Context(), id)
	if errors.Is(err, store.ErrNotFound) {
		http.Error(w, "not found", http.StatusNotFound)
		return
	}
	if err != nil {
		httpErr(w, err)
		return
	}
	writeJSON(w, 200, j)
}

// instrument records RED metrics and applies optional fault injection.
func (s *server) instrument(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		route := routeOf(r.URL.Path)
		rec := &statusRecorder{ResponseWriter: w, code: 200}
		if strings.HasPrefix(route, "/api/") && s.cfg.ErrorRate > 0 && rand.Float64() < s.cfg.ErrorRate {
			http.Error(rec, "injected fault", http.StatusInternalServerError)
		} else {
			if strings.HasPrefix(route, "/api/") && s.cfg.ExtraLatency > 0 {
				time.Sleep(s.cfg.ExtraLatency)
			}
			next.ServeHTTP(rec, r)
		}
		s.reqs.Inc(route, r.Method, strconv.Itoa(rec.code))
		s.latency.Observe(time.Since(start).Seconds(), route, r.Method)
	})
}

// routeOf keeps label cardinality bounded (no raw IDs in labels).
func routeOf(p string) string {
	switch {
	case p == "/api/jobs":
		return "/api/jobs"
	case strings.HasPrefix(p, "/api/jobs/"):
		return "/api/jobs/:id"
	case p == "/healthz", p == "/readyz", p == "/metrics", p == "/version":
		return p
	}
	return "other"
}

type statusRecorder struct {
	http.ResponseWriter
	code int
}

func (r *statusRecorder) WriteHeader(code int) {
	r.code = code
	r.ResponseWriter.WriteHeader(code)
}

func writeJSON(w http.ResponseWriter, code int, v any) {
	w.Header().Set("Content-Type", "application/json")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(v)
}

func httpErr(w http.ResponseWriter, err error) {
	slog.Error("request failed", "err", err)
	http.Error(w, "internal error", http.StatusInternalServerError)
}

func fatal(msg string, err error) {
	slog.Error(msg, "err", err)
	os.Exit(1)
}
