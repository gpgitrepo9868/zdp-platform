package metrics

import (
	"net/http/httptest"
	"strings"
	"testing"
)

func TestExposition(t *testing.T) {
	r := NewRegistry()
	c := r.NewCounterVec("http_requests_total", "Requests.", "route", "code")
	h := r.NewHistogramVec("http_request_duration_seconds", "Latency.", []float64{0.1, 0.4}, "route")
	r.NewGaugeFunc("app_info", "Build info.", `version="abc"`, func() float64 { return 1 })

	c.Inc("/api/jobs", "200")
	c.Inc("/api/jobs", "200")
	c.Inc("/api/jobs", "500")
	h.Observe(0.05, "/api/jobs")
	h.Observe(0.3, "/api/jobs")
	h.Observe(2, "/api/jobs")

	rec := httptest.NewRecorder()
	r.Handler().ServeHTTP(rec, httptest.NewRequest("GET", "/metrics", nil))
	out := rec.Body.String()

	for _, want := range []string{
		"# TYPE http_requests_total counter",
		`http_requests_total{route="/api/jobs",code="200"} 2`,
		`http_requests_total{route="/api/jobs",code="500"} 1`,
		`http_request_duration_seconds_bucket{route="/api/jobs",le="0.1"} 1`,
		`http_request_duration_seconds_bucket{route="/api/jobs",le="0.4"} 2`,
		`http_request_duration_seconds_bucket{route="/api/jobs",le="+Inf"} 3`,
		`http_request_duration_seconds_count{route="/api/jobs"} 3`,
		`app_info{version="abc"} 1`,
	} {
		if !strings.Contains(out, want) {
			t.Errorf("missing %q in:\n%s", want, out)
		}
	}
}
