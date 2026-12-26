# Changelog

All notable changes to pgbee: the SQL extension, the worker contract and the reference worker (`pgbee` on PyPI, images on GHCR). The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and versions follow [Semantic Versioning](https://semver.org/); before 1.0 a minor version may change the worker contract, and the release notes say so under Upgrading.

The package version (`X.Y.Z`) and the extension version (`0.N`, one per SQL file in `sql/`) are numbered separately. Each release lists the extension version it ships.

## [Unreleased]

## [0.4.0] - 2026-12-26

### Added

- `bee.complete_job` takes an optional ninth parameter, `p_column_version_id`: the version the worker computed with, as returned by `bee.claim_jobs`. With it, an answer that arrives after its claim expired is used when it is still right, and its cost is counted when it is not.
- `bee.columns.problem` and `pgbee status` say why a column cannot be served: its table or one of its columns was dropped or renamed, or the table was recreated without the triggers.
- The worker refuses to start on a schema older than itself, instead of failing every job after paying for it.

### Changed

- Rows whose sources are all NULL or blank get NULL without calling the model (`llm`, `decision`, `embedding`). `custom` workers still receive them.
- With `low_confidence_policy` `hold`, a held value sets the cell to NULL. Before, a cell already filled kept the value computed from the old sources.
- A failure on a text or a prompt that has been replaced meanwhile no longer counts against the new one, and new text does not wait for the backoff of the old.
- `bee.dead_jobs` lists only rows still without an answer: a dead job goes away when the row is corrected, deleted or completed.
- Claims take milliseconds whatever the queue holds. A million jobs of a column over budget no longer slow down the claims of the others (0.3 to 1.6 s before), and neither does a queue filled so recently that Postgres has not analyzed it (up to 2.5 s before).
- Writing a row with a derived column costs about 15% more, for the lock that keeps a change of version or `bee.enable` from missing it. For large loads `bee.disable` and `bee.enable` remain the way.
- `bee.backfill`, `bee.enable`, `bee.disable` and `bee.retry_dead` wait for the open transactions that wrote the sources of the column, as `bee.update_column` already did.

### Fixed

- A row edited and edited back while its value was being computed kept the value of the text in between, with nothing pointing at it.
- `bee.retry_dead` and `bee.retry_dead_row` could overwrite a value corrected by a person after the failure.
- An answer that arrived after a change of prompt could be recorded as computed with the new one.
- `timestamptz` sources and keys were read in the time zone of the session: rows were recomputed for nothing, and a correction made from one zone was not seen from another.
- Dropping or renaming a table with a derived column stopped the queue of every other column. A table under `ALTER TABLE` no longer blocks the others either.
- `bee.enable` missed rows whose source had changed under a correction with `override_policy` `until_source_change`, and rows written by a transaction still open when it was called.
- Deadlocks between the application, claims, `bee.reclaim_stale` and the management functions, and a unique violation in `bee.retry_dead` while the row was being queued again.
- A deadlock or a timeout met while claiming no longer stops the worker.

### Upgrading

- Extension version 0.19 (`0018_row_is_the_truth.sql`, `0019_enable_lock_order.sql`): run `pgbee install`, or `ALTER EXTENSION pgbee UPDATE`, before starting the new worker. The update rebuilds one index of the queue, rewrites `timestamptz` keys in UTC and deletes the dead jobs that have nothing left to retry.
- Worker contract: `bee.complete_job` has one more optional parameter at the end. Workers that do not send it keep working; pass `p_column_version_id => column_version_id` from the claimed job to get the first change above.
- Values left wrong by the first defect are not found by the update. `SELECT bee.backfill(id) FROM bee.columns WHERE table_name = '...' AND column_name = '...'` compares every row of a column with its lineage and queues only those that do not match. Mind the cost on columns with `timestamptz` sources written from a session not in UTC: all their rows are recomputed.

## [0.3.1] - 2026-10-02

### Added

- `bee.requeue(p_table, p_column, p_row_pk)` queues one existing row from its current sources, even when a model result already exists, without changing human overrides. `bee.retry_dead_row(p_table, p_column, p_row_pk)` retries only that row's dead job instead of every dead job in the column. Both return whether a job was queued and require an explicit `EXECUTE` grant for separate application roles.

### Upgrading

- Extension version 0.17 (`0017_row_queue_management.sql`): run `pgbee install`, or `ALTER EXTENSION pgbee UPDATE`. Grant application roles `USAGE ON SCHEMA bee` and `EXECUTE` on the new functions as needed. The worker contract does not change.

## [0.3.0] - 2026-09-30

### Added

- `bee.definition(p_table, p_column)`: the current definition of a derived column (version, backend, model, prompt, output schema, backend config, config) without the queue counters of `bee.columns`, cheap enough to read on every request.

### Changed

- Results of `vector` and `halfvec` columns no longer copy the vector into `bee.result.value`, which stays null: the column holds the value, and the copy took ten times its space as jsonb.

### Fixed

- A deleted row kept a current result forever, so its lineage was never pruned, and a row deleted and inserted again with the same key and sources was never computed. Deleting a row, or truncating the table, now retires its current result to the superseded lineage and drops its live jobs.

### Upgrading

- Extension version 0.16 (`0016_forget_deleted_rows.sql`): run `pgbee install`, or `ALTER EXTENSION pgbee UPDATE`. The update installs two triggers on every table with a derived column (`bee_forget_<column>`, `bee_forget_all_<column>`), retires the current results of rows that no longer exist with one anti-join per table, and clears the vectors stored in the lineage: on large tables and lineages it takes a while and locks the rows it updates. The worker contract does not change.

## [0.2.0] - 2026-09-30

### Added

- Output type `halfvec` for the `embedding` backend: `bee.add_column(..., 'halfvec', 'embedding', p_output_schema => '{"dimensions": N}')` writes half-precision vectors to a pgvector `halfvec(N)` column. Half the storage of `vector`, and HNSW indexes it up to 4000 dimensions instead of 2000, enough for 3072-dimension models. Needs pgvector 0.7 or later; an existing `halfvec(N)` column is used as the target.

### Upgrading

- Extension version 0.15 (`0015_halfvec.sql`): run `pgbee install`, or `ALTER EXTENSION pgbee UPDATE` where pgbee is installed as an extension. The worker contract does not change; a worker from 0.1.0 already writes `halfvec` columns.

## [0.1.0] - 2026-09-27

First public release.

### Added

- Derived columns declared in SQL: `bee.add_column` sets a prompt, a model, the source columns and an output type (`enum`, `text`, `boolean`, `integer`, `numeric`, `jsonb`, `vector`). Inserts and updates of the sources enqueue a job in the same transaction; the value is written back by a worker.
- Backends: `llm` (structured output with self-reported confidence), `decision` (typed questions to TypeSafe Jev with class probabilities; the `decision` columns of a row share one call, up to 16 questions), `embedding` (batched vectors, needs pgvector) and `custom` (jobs claimed by your own worker).
- Versions and lineage: `bee.update_column` creates a new version and recomputes only the rows computed with an older one. Every value is kept in `bee.result` with its model, prompt version, confidence, tokens, cost and latency; a value computed while the row or the version changed is recorded under the version it was computed with and the row is queued again.
- Human overrides: a value written by hand is never overwritten (`override_policy` `pin`, or `until_source_change`); `bee.unpin` or setting the cell to NULL gives it back to the model. Writing the value a cell already holds is not an override.
- Review queue: values below `confidence_threshold` are listed in `bee.needs_review`; `low_confidence_policy` `hold` keeps them out of the column.
- Budgets per column (`budget_usd` per day, month or in total), enforced when jobs are claimed, with `bee.budgets`, `bee.spent` and `bee.cost_by_column`. Token prices per column (`input_usd_per_mtok`, `output_usd_per_mtok`) for providers that report no cost.
- Retries with exponential backoff, dead jobs in `bee.dead_jobs` and `bee.retry_dead`, abandoned jobs reclaimed after a timeout.
- Backfill in chunks: declaring a column on a table of a million rows takes a fraction of a second and does not block writers. `bee.disable` and `bee.enable` for bulk loads.
- Lineage retention per column (`lineage_retention_days`), pruned in batches by `bee.prune`.
- Least-privilege worker: the `bee_worker` role can only call the contract functions and read the views; it has no access to user tables.
- Worker contract: `bee.claim_jobs`, `bee.complete_job`, `bee.fail_job`, `bee.reclaim_stale`, `bee.prune`, and the `bee_jobs` NOTIFY channel. Any process that speaks it is a valid worker.
- Two ways to install, generated from the same SQL files: `pgbee install` on any PostgreSQL 15 to 18, managed services included, or `CREATE EXTENSION pgbee` from `pgbee extension-files` on self-hosted servers, with `ALTER EXTENSION pgbee UPDATE` and `pg_dump` support.
- Reference worker `pgbee` (Python 3.13): `pgbee run` with one lane per backend so fast models never wait for slow ones, `--backends` to split backends across machines, `--drain` and `--max-seconds` for cron and serverless schedulers, `pgbee status`, `pgbee install`, `pgbee extension-files`.
- Model providers: OpenRouter (all backends, reported cost) or any OpenAI-compatible endpoint such as OpenAI, Azure OpenAI, Ollama or vLLM (`llm` and `embedding`, standard parameters only), chosen with `OPENROUTER_API_KEY`, `OPENAI_API_KEY`, `OPENAI_BASE_URL` or `PGBEE_PROVIDER`.
- Docker images: `ghcr.io/essedev/pgbee-worker` and `ghcr.io/essedev/pgbee-postgres` (PostgreSQL 17 and 18 with the extension available), and a `docker compose` quickstart.
- Benchmarks anyone can rerun without cost in `bench/`: a failure test against two app-side designs, scale on a million rows, lanes against a single loop.

### Upgrading

- Nothing to upgrade from. This release ships extension version 0.14 (SQL files 0001 to 0014). Install with `pgbee install`, or with `CREATE EXTENSION pgbee` after copying the files from `pgbee extension-files` (also attached to the GitHub release).
- On managed services (tested on Neon) connect the worker directly, not through a transaction pooler: the pooler drops the notifications that wake the worker, which then only polls every `PGBEE_POLL_INTERVAL_SECONDS`.

[Unreleased]: https://github.com/essedev/pgbee/compare/v0.4.0...HEAD
[0.4.0]: https://github.com/essedev/pgbee/compare/v0.3.1...v0.4.0
[0.3.1]: https://github.com/essedev/pgbee/compare/v0.3.0...v0.3.1
[0.3.0]: https://github.com/essedev/pgbee/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/essedev/pgbee/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/essedev/pgbee/releases/tag/v0.1.0
