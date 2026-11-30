// Package store owns the Postgres connection pool, schema migrations and the
// handful of queries the stand-in app runs.
package store

import (
	"context"
	"database/sql"
	"embed"
	"errors"
	"fmt"
	"io/fs"
	"log/slog"
	"sort"
	"strings"
	"time"

	_ "github.com/jackc/pgx/v5/stdlib" // registers the "pgx" database/sql driver
)

//go:embed migrations/*.sql
var migrationFS embed.FS

// migrationLockID is an arbitrary constant for pg_advisory_lock. Every replica
// that starts at the same time tries to migrate; the lock makes exactly one of
// them do it while the others wait, then find nothing left to apply.
const migrationLockID = 727274

type Store struct{ DB *sql.DB }

// Open connects with a bounded pool. maxConns is a capacity-planning input:
// (api replicas + worker replicas) * maxConns must stay below the database's
// max_connections (see docs/CAPACITY.md).
func Open(ctx context.Context, url string, maxConns int) (*Store, error) {
	db, err := sql.Open("pgx", url)
	if err != nil {
		return nil, err
	}
	db.SetMaxOpenConns(maxConns)
	db.SetMaxIdleConns(maxConns)
	db.SetConnMaxLifetime(30 * time.Minute)
	db.SetConnMaxIdleTime(5 * time.Minute)
	return &Store{DB: db}, nil
}

// WaitReady retries until the database answers or ctx expires. Startup probes
// give the pod time for this plus migrations.
func (s *Store) WaitReady(ctx context.Context) error {
	backoff := 500 * time.Millisecond
	for {
		pctx, cancel := context.WithTimeout(ctx, 2*time.Second)
		err := s.DB.PingContext(pctx)
		cancel()
		if err == nil {
			return nil
		}
		slog.Warn("database not ready", "err", err, "retry_in", backoff)
		select {
		case <-ctx.Done():
			return fmt.Errorf("database not ready: %w", err)
		case <-time.After(backoff):
		}
		if backoff < 8*time.Second {
			backoff *= 2
		}
	}
}

// Migration is one SQL file. Header directives (first lines, SQL comments):
//
//	-- zdp:phase=expand|contract   (enforced in CI by scripts/check-migrations.sh)
//	-- zdp:no-transaction          (for CREATE INDEX CONCURRENTLY etc.)
type Migration struct {
	Version       string
	SQL           string
	Phase         string
	NoTransaction bool
}

func LoadMigrations() ([]Migration, error) {
	entries, err := fs.ReadDir(migrationFS, "migrations")
	if err != nil {
		return nil, err
	}
	var out []Migration
	for _, e := range entries {
		if e.IsDir() || !strings.HasSuffix(e.Name(), ".sql") {
			continue
		}
		b, err := migrationFS.ReadFile("migrations/" + e.Name())
		if err != nil {
			return nil, err
		}
		out = append(out, ParseMigration(e.Name(), string(b)))
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Version < out[j].Version })
	return out, nil
}

func ParseMigration(name, body string) Migration {
	m := Migration{Version: strings.TrimSuffix(name, ".sql"), SQL: body, Phase: "expand"}
	for _, line := range strings.Split(body, "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "--") {
			if line != "" {
				break // directives only in the leading comment block
			}
			continue
		}
		d := strings.TrimSpace(strings.TrimPrefix(line, "--"))
		switch {
		case strings.HasPrefix(d, "zdp:phase="):
			m.Phase = strings.TrimPrefix(d, "zdp:phase=")
		case d == "zdp:no-transaction":
			m.NoTransaction = true
		}
	}
	return m
}

// Migrate applies pending migrations under a session-level advisory lock.
func (s *Store) Migrate(ctx context.Context) error {
	migs, err := LoadMigrations()
	if err != nil {
		return err
	}
	conn, err := s.DB.Conn(ctx) // advisory locks are per session: pin one connection
	if err != nil {
		return err
	}
	defer conn.Close()

	if _, err := conn.ExecContext(ctx, `SELECT pg_advisory_lock($1)`, migrationLockID); err != nil {
		return fmt.Errorf("acquire migration lock: %w", err)
	}
	defer conn.ExecContext(context.Background(), `SELECT pg_advisory_unlock($1)`, migrationLockID) //nolint:errcheck

	if _, err := conn.ExecContext(ctx, `CREATE TABLE IF NOT EXISTS schema_migrations (
		version    text PRIMARY KEY,
		applied_at timestamptz NOT NULL DEFAULT now())`); err != nil {
		return err
	}
	for _, m := range migs {
		var exists bool
		if err := conn.QueryRowContext(ctx, `SELECT EXISTS (SELECT 1 FROM schema_migrations WHERE version=$1)`, m.Version).Scan(&exists); err != nil {
			return err
		}
		if exists {
			continue
		}
		start := time.Now()
		if err := apply(ctx, conn, m); err != nil {
			return fmt.Errorf("migration %s: %w", m.Version, err)
		}
		slog.Info("migration applied", "version", m.Version, "phase", m.Phase, "took", time.Since(start))
	}
	return nil
}

func apply(ctx context.Context, conn *sql.Conn, m Migration) error {
	// Fail fast instead of queueing behind long transactions (lock_timeout),
	// so a migration can never stall live traffic for long.
	if m.NoTransaction {
		if _, err := conn.ExecContext(ctx, `SET lock_timeout = '5s'`); err != nil {
			return err
		}
		defer conn.ExecContext(context.Background(), `RESET lock_timeout`) //nolint:errcheck
		if _, err := conn.ExecContext(ctx, m.SQL); err != nil {
			return err
		}
		_, err := conn.ExecContext(ctx, `INSERT INTO schema_migrations(version) VALUES ($1)`, m.Version)
		return err
	}
	tx, err := conn.BeginTx(ctx, nil)
	if err != nil {
		return err
	}
	defer tx.Rollback() //nolint:errcheck
	if _, err := tx.ExecContext(ctx, `SET LOCAL lock_timeout = '5s'`); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, m.SQL); err != nil {
		return err
	}
	if _, err := tx.ExecContext(ctx, `INSERT INTO schema_migrations(version) VALUES ($1)`, m.Version); err != nil {
		return err
	}
	return tx.Commit()
}

// ---- queries --------------------------------------------------------------

type Job struct {
	ID         int64      `json:"id"`
	Status     string     `json:"status"`
	DurationMS int        `json:"duration_ms"`
	Attempts   int        `json:"attempts"`
	CreatedAt  time.Time  `json:"created_at"`
	FinishedAt *time.Time `json:"finished_at,omitempty"`
}

var ErrNotFound = errors.New("not found")

func (s *Store) CreateJob(ctx context.Context, durationMS int) (int64, error) {
	var id int64
	err := s.DB.QueryRowContext(ctx,
		`INSERT INTO jobs (status, duration_ms) VALUES ('queued', $1) RETURNING id`, durationMS).Scan(&id)
	return id, err
}

func (s *Store) GetJob(ctx context.Context, id int64) (Job, error) {
	var j Job
	err := s.DB.QueryRowContext(ctx,
		`SELECT id, status, duration_ms, attempts, created_at, finished_at FROM jobs WHERE id=$1`, id).
		Scan(&j.ID, &j.Status, &j.DurationMS, &j.Attempts, &j.CreatedAt, &j.FinishedAt)
	if errors.Is(err, sql.ErrNoRows) {
		return j, ErrNotFound
	}
	return j, err
}

func (s *Store) RecentJobs(ctx context.Context, limit int) ([]Job, error) {
	rows, err := s.DB.QueryContext(ctx,
		`SELECT id, status, duration_ms, attempts, created_at, finished_at FROM jobs ORDER BY id DESC LIMIT $1`, limit)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Job
	for rows.Next() {
		var j Job
		if err := rows.Scan(&j.ID, &j.Status, &j.DurationMS, &j.Attempts, &j.CreatedAt, &j.FinishedAt); err != nil {
			return nil, err
		}
		out = append(out, j)
	}
	return out, rows.Err()
}

// StartJob marks a job running and returns its configured duration.
func (s *Store) StartJob(ctx context.Context, id int64) (int, error) {
	var d int
	err := s.DB.QueryRowContext(ctx,
		`UPDATE jobs SET status='running', attempts=attempts+1, started_at=now() WHERE id=$1 RETURNING duration_ms`, id).Scan(&d)
	if errors.Is(err, sql.ErrNoRows) {
		return 0, ErrNotFound
	}
	return d, err
}

func (s *Store) FinishJob(ctx context.Context, id int64, status string) error {
	_, err := s.DB.ExecContext(ctx, `UPDATE jobs SET status=$2, finished_at=now() WHERE id=$1`, id, status)
	return err
}
