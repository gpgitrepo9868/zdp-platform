-- zdp:phase=expand
-- Initial schema: the jobs table is the durable record of every job.
-- Redis holds only job IDs, so the queue can be rebuilt from this table.
CREATE TABLE IF NOT EXISTS jobs (
    id          bigserial PRIMARY KEY,
    status      text        NOT NULL,
    duration_ms integer     NOT NULL DEFAULT 1000,
    attempts    integer     NOT NULL DEFAULT 0,
    created_at  timestamptz NOT NULL DEFAULT now(),
    started_at  timestamptz,
    finished_at timestamptz
);
