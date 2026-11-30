-- zdp:phase=expand
-- zdp:no-transaction
-- CONCURRENTLY builds the index without blocking writes; it cannot run inside
-- a transaction, hence the no-transaction directive.
CREATE INDEX CONCURRENTLY IF NOT EXISTS jobs_status_created_idx ON jobs (status, created_at);
