// Package config reads all runtime settings from environment variables
// (12-factor). Secrets (DATABASE_URL, REDIS_*) arrive from a Kubernetes Secret
// that External Secrets Operator syncs from the platform secret store.
package config

import (
	"os"
	"strconv"
	"time"
)

type Config struct {
	Port        string
	DatabaseURL string
	DBMaxConns  int

	RedisAddr     string
	RedisPassword string
	RedisTLS      bool
	QueueName     string

	RunMigrations bool
	// ShutdownDelay is how long the API keeps serving after SIGTERM while
	// reporting not-ready, so the gateway removes the pod from rotation first.
	ShutdownDelay   time.Duration
	ShutdownTimeout time.Duration

	WorkerConcurrency int
	JobMaxDuration    time.Duration

	// Fault injection, used only to demonstrate automatic rollback.
	ErrorRate      float64
	ExtraLatency   time.Duration
	JobFailureRate float64
}

func Load() Config {
	return Config{
		Port:              env("PORT", "8080"),
		DatabaseURL:       env("DATABASE_URL", "postgres://app:app@localhost:5432/app?sslmode=disable"),
		DBMaxConns:        envInt("DB_MAX_CONNS", 10),
		RedisAddr:         env("REDIS_ADDR", "localhost:6379"),
		RedisPassword:     env("REDIS_PASSWORD", ""),
		RedisTLS:          envBool("REDIS_TLS", false),
		QueueName:         env("QUEUE_NAME", "jobs"),
		RunMigrations:     envBool("RUN_MIGRATIONS", true),
		ShutdownDelay:     envDuration("SHUTDOWN_DELAY", 5*time.Second),
		ShutdownTimeout:   envDuration("SHUTDOWN_TIMEOUT", 20*time.Second),
		WorkerConcurrency: envInt("WORKER_CONCURRENCY", 10),
		JobMaxDuration:    envDuration("JOB_MAX_DURATION", 60*time.Second),
		ErrorRate:         envFloat("ERROR_RATE", 0),
		ExtraLatency:      envDuration("EXTRA_LATENCY", 0),
		JobFailureRate:    envFloat("JOB_FAILURE_RATE", 0),
	}
}

func env(k, def string) string {
	if v, ok := os.LookupEnv(k); ok && v != "" {
		return v
	}
	return def
}

func envInt(k string, def int) int {
	if v, err := strconv.Atoi(os.Getenv(k)); err == nil {
		return v
	}
	return def
}

func envFloat(k string, def float64) float64 {
	if v, err := strconv.ParseFloat(os.Getenv(k), 64); err == nil {
		return v
	}
	return def
}

func envBool(k string, def bool) bool {
	if v, err := strconv.ParseBool(os.Getenv(k)); err == nil {
		return v
	}
	return def
}

func envDuration(k string, def time.Duration) time.Duration {
	if v, err := time.ParseDuration(os.Getenv(k)); err == nil {
		return v
	}
	return def
}
