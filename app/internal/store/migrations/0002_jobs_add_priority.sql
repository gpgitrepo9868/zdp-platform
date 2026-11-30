-- zdp:phase=expand
-- Expand step: add a nullable-safe column with a constant default.
-- On Postgres 11+ ADD COLUMN ... DEFAULT <constant> is metadata-only (no table
-- rewrite, no long lock). Old code that does not know the column keeps working,
-- so rolling the application back after this migration is safe.
ALTER TABLE jobs ADD COLUMN IF NOT EXISTS priority smallint NOT NULL DEFAULT 0;
