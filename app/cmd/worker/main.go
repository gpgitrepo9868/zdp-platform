// Command worker is the stand-in for the "black box" queue worker.
//
// Contract the platform relies on:
//   - consumes job IDs from Redis with the reliable-queue pattern (BLMOVE)
//   - jobs take up to 60 s; on SIGTERM it stops taking new jobs, finishes the
//     ones in flight, then exits (terminationGracePeriodSeconds must be > 60 s)
//   - a crashed worker's jobs are re-queued by the reaper (heartbeat expiry)
//   - exposes /healthz, /readyz and /metrics on :9090
package main

import (
	"context"
	"errors"
	"log/slog"
	"math/rand/v2"
	"net/http"
	"os"
	"os/signal"
	"strconv"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"zdp/internal/buildinfo"
	"zdp/internal/config"
	"zdp/internal/metrics"
	"zdp/internal/redisq"
	"zdp/internal/store"
)

const (
	heartbeatEvery = 5 * time.Second
	heartbeatTTL   = 20 * time.Second // > 3 missed beats before a worker is presumed dead
	reapEvery      = 15 * time.Second
	pollTimeout    = 2 * time.Second // BLMOVE timeout; bounds how quickly a drain is noticed
)

type worker struct {
	cfg      config.Config
	id       string
	db       *store.Store
	rdb      *redisq.Client
	q        redisq.Queue
	draining atomic.Bool
	inFlight atomic.Int64
	depth    atomic.Int64

	jobs     *metrics.CounterVec
	duration *metrics.HistogramVec
}

func main() {
	slog.SetDefault(slog.New(slog.NewJSONHandler(os.Stdout, nil)))
	cfg := config.Load()
	host, _ := os.Hostname()

	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGTERM, syscall.SIGINT)
	defer stop()

	db, err := store.Open(ctx, cfg.DatabaseURL, cfg.DBMaxConns)
	if err != nil {
		fatal("open db", err)
	}
	reg := metrics.NewRegistry()
	w := &worker{
		cfg: cfg, id: host, db: db,
		// one pooled connection per consumer goroutine (they block in BLMOVE) + spare
		rdb:      redisq.New(cfg.RedisAddr, cfg.RedisPassword, cfg.RedisTLS, cfg.WorkerConcurrency+4),
		q:        redisq.Queue{Name: cfg.QueueName},
		jobs:     reg.NewCounterVec("worker_jobs_total", "Jobs finished by result.", "result"),
		duration: reg.NewHistogramVec("worker_job_duration_seconds", "Job processing time.", metrics.DefaultBuckets),
	}
	reg.NewGaugeFunc("app_info", "Build information.", `version="`+buildinfo.Version+`",component="worker"`, func() float64 { return 1 })
	reg.NewGaugeFunc("worker_jobs_in_flight", "Jobs currently being processed by this pod.", "", func() float64 { return float64(w.inFlight.Load()) })
	reg.NewGaugeFunc("worker_queue_depth", "Pending jobs in the queue (sampled).", "", func() float64 { return float64(w.depth.Load()) })
	reg.NewGaugeFunc("worker_concurrency", "Configured consumer goroutines.", "", func() float64 { return float64(cfg.WorkerConcurrency) })

	mux := http.NewServeMux()
	mux.HandleFunc("GET /healthz", func(rw http.ResponseWriter, _ *http.Request) { rw.Write([]byte("ok")) })
	mux.HandleFunc("GET /readyz", func(rw http.ResponseWriter, r *http.Request) {
		if w.draining.Load() {
			http.Error(rw, "draining", http.StatusServiceUnavailable)
			return
		}
		rw.Write([]byte("ready"))
	})
	mux.Handle("GET /metrics", reg.Handler())
	go func() {
		if err := http.ListenAndServe(":9090", mux); err != nil && !errors.Is(err, http.ErrServerClosed) {
			fatal("metrics listen", err)
		}
	}()

	startCtx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	if err := db.WaitReady(startCtx); err != nil {
		fatal("db", err)
	}
	cancel()

	// bg is cancelled only after all consumers have drained, so heartbeats keep
	// our processing list "owned" until the very end.
	bg, bgCancel := context.WithCancel(context.Background())
	go w.heartbeatLoop(bg)
	go w.reaperLoop(bg)
	go w.depthLoop(bg)

	var wg sync.WaitGroup
	for i := 0; i < cfg.WorkerConcurrency; i++ {
		wg.Add(1)
		go func(n int) {
			defer wg.Done()
			w.consume(bg, n)
		}(i)
	}
	slog.Info("worker started", "id", w.id, "concurrency", cfg.WorkerConcurrency, "version", buildinfo.Version)

	<-ctx.Done()
	w.draining.Store(true)
	slog.Info("SIGTERM received: no new jobs, finishing in-flight", "in_flight", w.inFlight.Load())
	wg.Wait() // each consumer exits after its current job (<= JOB_MAX_DURATION)
	_ = w.rdb.Del(context.Background(), w.q.Heartbeat(w.id))
	bgCancel()
	w.rdb.Close()
	db.DB.Close()
	slog.Info("worker drained and stopped cleanly")
}

// consume runs until draining is set. It never abandons a job mid-flight:
// the job context is independent of the shutdown signal.
func (w *worker) consume(ctx context.Context, n int) {
	processing := w.q.Processing(w.id)
	for !w.draining.Load() {
		idStr, ok, err := w.rdb.BLMove(ctx, w.q.Pending(), processing, pollTimeout)
		if err != nil {
			slog.Warn("dequeue failed", "err", err)
			time.Sleep(time.Second)
			continue
		}
		if !ok {
			continue
		}
		w.process(idStr)
		if err := w.rdb.LRem(context.Background(), processing, idStr); err != nil {
			// Ack failed: the reaper will eventually re-queue; job is idempotent.
			slog.Error("ack failed", "job", idStr, "err", err)
		}
	}
}

func (w *worker) process(idStr string) {
	w.inFlight.Add(1)
	defer w.inFlight.Add(-1)
	start := time.Now()
	id, err := strconv.ParseInt(idStr, 10, 64)
	if err != nil {
		w.jobs.Inc("invalid")
		return
	}
	jctx, cancel := context.WithTimeout(context.Background(), w.cfg.JobMaxDuration+10*time.Second)
	defer cancel()

	durMS, err := w.db.StartJob(jctx, id)
	if err != nil {
		slog.Error("start job", "job", id, "err", err)
		w.jobs.Inc("failed")
		return
	}
	d := time.Duration(durMS) * time.Millisecond
	if d > w.cfg.JobMaxDuration {
		d = w.cfg.JobMaxDuration
	}
	time.Sleep(d) // simulated work

	result := "done"
	if w.cfg.JobFailureRate > 0 && rand.Float64() < w.cfg.JobFailureRate {
		result = "failed"
	}
	if err := w.db.FinishJob(jctx, id, result); err != nil {
		slog.Error("finish job", "job", id, "err", err)
		result = "failed"
	}
	w.jobs.Inc(result)
	w.duration.Observe(time.Since(start).Seconds())
}

func (w *worker) heartbeatLoop(ctx context.Context) {
	t := time.NewTicker(heartbeatEvery)
	defer t.Stop()
	for {
		if err := w.rdb.SetEX(ctx, w.q.Heartbeat(w.id), "1", heartbeatTTL); err != nil {
			slog.Warn("heartbeat failed", "err", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// reaperLoop returns jobs owned by dead workers to the pending queue.
// A short Redis lock ensures only one reaper runs at a time across the fleet.
func (w *worker) reaperLoop(ctx context.Context) {
	t := time.NewTicker(reapEvery)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
		got, err := w.rdb.SetNX(ctx, w.q.ReaperLock(), w.id, reapEvery)
		if err != nil || !got {
			continue
		}
		keys, err := w.rdb.Scan(ctx, w.q.ProcessingPattern())
		if err != nil {
			continue
		}
		for _, k := range keys {
			owner := w.q.WorkerFromProcessing(k)
			alive, err := w.rdb.Exists(ctx, w.q.Heartbeat(owner))
			if err != nil || alive {
				continue
			}
			moved := 0
			for {
				ok, err := w.rdb.LMoveTail(ctx, k, w.q.Pending())
				if err != nil || !ok {
					break
				}
				moved++
			}
			if moved > 0 {
				slog.Warn("re-queued jobs from dead worker", "worker", owner, "jobs", moved)
			}
		}
	}
}

func (w *worker) depthLoop(ctx context.Context) {
	t := time.NewTicker(5 * time.Second)
	defer t.Stop()
	for {
		if n, err := w.rdb.LLen(ctx, w.q.Pending()); err == nil {
			w.depth.Store(n)
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

func fatal(msg string, err error) {
	slog.Error(msg, "err", err)
	os.Exit(1)
}
