# Benchmarks

Scripts that anyone can rerun on a laptop, with the demo Postgres (`make db-up`) and nothing paid: no script here calls a real model. Results of the runs quoted in the documentation are in [`results/`](results/).

| Script | Question | Make target |
|---|---|---|
| [`failure/chaos.py`](failure/chaos.py) | Does keeping the state in the database matter when processes crash, the prompt changes and people edit rows? | `make bench-failure seed=7` |
| [`scale.py`](scale.py) | What do declaring a column, bulk loads and claims cost on a million rows? | `make bench-scale` |
| [`lanes.py`](lanes.py) | How much does one lane per backend save over one loop for all? | `make bench-lanes` |

## Failure injection

The same workload runs against four systems, each with its own database, application process and two worker processes:

- **pgbee**: the application only writes rows; the triggers enqueue, the real `pgbee run` worker computes.
- **naive**: the usual app-side design. The application saves the row, commits, then puts the row id on an external queue; a worker reads the row, calls the model, writes the value.
- **outbox**: the application writes the row and the queue entry in one transaction (transactional outbox); same worker.
- **guarded**: the outbox with everything it takes to be right. The row remembers the text and the prompt its value came from and whether a person set it, the worker writes only if none of them changed since it read them, and a sweep every second queues the rows whose value does not match.

The queue of the app-side designs is a good one: durable, at-least-once, with leases, so a worker that dies loses nothing; failed calls are retried; the enqueue after commit is retried three times; after the prompt change a reprocess script puts every row back on the queue and is rerun until it completes.

The workload (`failure/scenario.py`, 2000 rows by default) has two phases. Under load: inserts, edits through the application soon after the insert (the window in which a row changes while its value is computed), edits by a script that bypasses the application (a migration, a psql session, another service), one prompt change halfway, and human corrections of about 3% of the rows. Then a pause that lets the queues empty, and 10% of the rows edited and edited back within a fraction of a second. The model is a local fake server that answers a hash of prompt and text after 20-300 ms, so the right value of every row is known, and fails 3% of calls with a 5xx. Faults, identical for all: a random process (application or worker) killed with SIGKILL about every 60 operations and restarted a second later, and two 4-second outages of the naive design's external queue. When the queues are empty, every row is compared with its right value.

Seeds 7 / 11 / 23, 2000 rows and 52-53 kills each ([`results/failure-seed*.json`](results/)):

| | pgbee | naive | outbox | guarded |
|---|---|---|---|---|
| Rows left without a value | 0 / 0 / 0 | 3 / 5 / 5 | 0 / 0 / 0 | 0 / 0 / 0 |
| Stale values that look fresh | 0 / 0 / 0 | 9 / 7 / 19 | 11 / 6 / 19 | 0 / 0 / 0 |
| Human corrections overwritten (of 55 / 58 / 56) | 0 / 0 / 0 | 36 / 39 / 26 | 36 / 37 / 26 | 0 / 0 / 0 |
| Model calls | 3408 / 3473 / 3488 | 4196 / 4198 / 4178 | 4210 / 4193 / 4181 | 4222 / 4244 / 4193 |

pgbee also knows its own state at the end: `bee.stale_rows` and `bee.dead_jobs` are empty and every correction is listed as a human override. The naive and outbox designs have no way to tell which of their values are wrong.

Where the errors come from:

- **Human corrections overwritten**: the reprocess after the prompt change, or a job still in the queue, writes over a value a person set. Nothing in those designs knows that a value came from a person. pgbee records it as an override and never recomputes it (`override_policy` can release it when the source changes).
- **Stale values that look fresh**: a row edited while its value was being computed gets the value of the old text, when the older job finishes last; a row edited by a script is never enqueued at all; a job that read the old prompt writes after the reprocess. pgbee compares the sources and the version at completion time and queues the row again.
- **Rows without a value** (naive only): the row was saved but the enqueue failed, during the queue outage or when the application died between commit and enqueue. The outbox closes this hole, and that is all it closes.

**What it says about pgbee: the guarantees are not magic, they are work already done.** The guarded outbox ends with the same zeros. It takes three more columns on the table, a conditional write under the right locks, a flag that every path writing a correction must remember to set, and a sweep over the whole table, for each derived column; versions, lineage, costs and review would come on top. Without that care, an outbox looks finished and loses corrections. The app-side designs also made about 20% more model calls: every edit adds a job even when the row's previous job has not run yet (pgbee keeps one live job per row and column and updates it), and the plain ones recompute the corrected rows too.

What it does not show: the fake model has no quality to measure, and the load is synthetic and runs on one machine, shared here with unrelated work. The stale values of the app-side designs depend on how long rows wait in the queue, so their numbers move from run to run; the zeros of pgbee and of the guarded outbox do not depend on timing.

The test has found one bug in pgbee, and missed another:

- An application UPDATE locks the row and then, through the trigger, the job; `complete_job` locked the job first, so a row edited while its value was being completed deadlocked, and Postgres killed one of the two transactions, sometimes the application's. Fixed in `sql/0014`, with a test that reproduces it.
- Up to extension 0.17, a row edited and edited back while its value was being computed kept the value of the text in between, and no view showed it. A review found it, not this benchmark, which had no such edits: its zeros were true for the workload it had. With the second phase in place, version 0.17 leaves 42 wrong values on seed 7. Fixed in `sql/0018`; since then the invariants are also checked on random histories (`worker/tests/test_random_histories.py`).

Setting a cell to the value it already holds is not an override in pgbee: ORMs often rewrite every column on save. The scenario's corrections always change the value.

## Scale

`scale.py` runs five cases, each on a fresh database: `backfill` (declare a column on a table of a million rows while another session inserts), `bulk-trigger` (load a million rows with the column active), `bulk-disabled` (the recommended recipe: `bee.disable`, load, `bee.enable`), `blocked` (claims of a column while another one, over budget, holds a million pending jobs) and `wide` (3000 rows that also hold a 1024-dimension vector). Results in [`results/scale-*.json`](results/), on an Apple Silicon laptop with Postgres in Docker:

| Case | Extension 0.18 | Extension 0.17 |
|---|---|---|
| `add_column` on 1M rows | 0.13 s | 0.16 s |
| An insert from another session during the declaration | waits 0.01 s | 0.04 s |
| First claim, which also enqueues the next chunk | 37 ms | 89 ms |
| Load of 1M rows with the column active (one job per row, written by the trigger) | 100 s | 88 s |
| Same load with the column disabled | 20 s | 17 s |
| `bee.enable` after it | 40 ms | 53 ms |
| Claim of 20 on a queue of 1M jobs just written, not analyzed yet | 3-31 ms | 2.2-2.5 s |
| Claim of 20 beside 1M jobs of a column over budget | 4-39 ms | 0.3-1.6 s |

The machine was shared with unrelated containers that kept its load around 30, so absolute times are pessimistic (on a quiet machine the two loads took 38 s and 6.7 s in September): read the ratios between the columns, measured minutes apart. The 14% on the load with the trigger is the lock on the definition, which keeps a change of version or an `enable` from missing a row being written. `PGBEE_SQL_DIR` points the script to another copy of the SQL files to repeat the comparison.

## Lanes

`lanes.py` gives 200 rows three derived columns, one per backend, and processes them twice with a provider that only waits for the median latencies of the field test (llm 1.87 s, decision 0.31 s, embedding 0.03 s per call): first with one worker loop claiming every backend, then with one lane per backend as `pgbee run` does. Seconds until each column is full ([`results/lanes.json`](results/lanes.json)):

| Column | One loop | One lane per backend |
|---|---|---|
| `embedding` | 116.3 | 4.3 |
| `decision` | 116.7 | 18.4 |
| `llm` | 120.1 | 98.1 |

With one loop a batch mixes backends and ends when its slowest call ends, so every column advances at the pace of the LLM. With lanes the LLM takes what its concurrency allows (200 calls, 4 at a time, 1.87 s each: 93.5 s at best) and the fast columns are not held back. The field test saw the same on real models (decision #20).
