"""The worker loop: claim a batch, run each backend, report back, wait for work.

A Worker serves some backends through one connection. The WorkerPool runs one Worker per
backend, each on its own connection, so a fast backend (decision, embedding) never waits for a
slow one (llm) to finish its batch.
"""

from __future__ import annotations

import asyncio
import contextlib
import json
import time
from collections import defaultdict
from collections.abc import Awaitable, Callable, Sequence
from dataclasses import dataclass, field
from typing import Any, TypeVar

import psycopg
import structlog

from pgbee.db import TRANSIENT, WORKER_BACKENDS, Contract
from pgbee.jobs import Job
from pgbee.providers import LlmResult, Provider, ProviderError, classify

log = structlog.get_logger("pgbee.worker")
T = TypeVar("T")


@dataclass
class BatchStats:
    claimed: int = 0
    outcomes: dict[str, int] = field(default_factory=lambda: defaultdict(int))
    failed: int = 0
    rate_limited: bool = False
    # The claim met a transient database error: the queue may not be empty.
    claim_failed: bool = False

    def add(self, other: BatchStats) -> None:
        self.claimed += other.claimed
        self.failed += other.failed
        for outcome, n in other.outcomes.items():
            self.outcomes[outcome] += n


class Worker:
    def __init__(
        self,
        contract: Contract,
        provider: Provider,
        *,
        worker_id: str,
        batch_size: int = 20,
        poll_interval: float = 5.0,
        claim_timeout_seconds: int = 300,
        rate_limit_pause: float = 10.0,
        maintenance_interval: float = 3600.0,
        backends: Sequence[str] = WORKER_BACKENDS,
        housekeeping: bool = True,
        stop_event: asyncio.Event | None = None,
    ) -> None:
        unknown = set(backends) - set(WORKER_BACKENDS)
        if unknown or not backends:
            raise ValueError(f"backends must be a non empty subset of {WORKER_BACKENDS}")
        self._db = contract
        self._provider = provider
        self._worker_id = worker_id
        self._batch_size = batch_size
        self._poll_interval = poll_interval
        self._claim_timeout = claim_timeout_seconds
        self._rate_limit_pause = rate_limit_pause
        self._maintenance_interval = maintenance_interval
        self._next_maintenance = 0.0
        self._backends = list(backends)
        self._housekeeping = housekeeping
        self._stop = stop_event or asyncio.Event()
        self._transient_errors = 0

    def stop(self) -> None:
        self._stop.set()

    async def run_forever(self) -> None:
        await self._db.listen()
        log.info(
            "worker.start",
            worker_id=self._worker_id,
            backends=self._backends,
            batch_size=self._batch_size,
        )
        while not self._stop.is_set():
            if self._housekeeping:
                if time.monotonic() >= self._next_maintenance:
                    await self._maintain()
                    self._next_maintenance = time.monotonic() + self._maintenance_interval
                await self._reclaim()
            stats = await self.run_once()
            if stats.rate_limited:
                await self._pause(self._rate_limit_pause)
                continue
            if stats.claim_failed:
                await self._pause(CLAIM_RETRY_PAUSE)
                continue
            if stats.claimed >= self._batch_size:
                continue
            await self._idle()
        log.info("worker.stop", worker_id=self._worker_id)

    async def drain(self, deadline: float | None = None) -> BatchStats:
        """Process batches until nothing is ready for this worker, stop() or the deadline (a
        time.monotonic() value), then return. The batch in flight at the deadline is finished.
        For runs from a scheduler (cron, serverless) instead of a long running process."""
        total = BatchStats()
        if self._housekeeping:
            await self._maintain()
            await self._reclaim()
        while not self._stop.is_set() and (deadline is None or time.monotonic() < deadline):
            stats = await self.run_once()
            total.add(stats)
            if stats.rate_limited:
                await self._pause(self._rate_limit_pause)
                continue
            if stats.claim_failed:
                await self._pause(CLAIM_RETRY_PAUSE)
                continue
            if stats.claimed == 0:
                break
        return total

    async def _reclaim(self) -> None:
        try:
            reclaimed = await self._db.reclaim_stale(self._claim_timeout)
        except TRANSIENT as exc:
            self._transient("reclaim.failed", exc)
            return
        if reclaimed:
            log.warning("jobs.reclaimed", count=reclaimed)

    async def _maintain(self) -> None:
        """Prune old lineage and done jobs in bounded batches. A failure is logged and retried
        at the next interval: maintenance must not stop the queue."""
        results = jobs = 0
        try:
            for _ in range(MAX_PRUNE_BATCHES):
                r, j = await self._db.prune(PRUNE_BATCH)
                results += r
                jobs += j
                if (r < PRUNE_BATCH and j < PRUNE_BATCH) or self._stop.is_set():
                    break
        except psycopg.Error as exc:
            log.error("maintenance.failed", error=str(exc))
            return
        if results or jobs:
            log.info("maintenance.pruned", results=results, jobs=jobs)

    async def _pause(self, seconds: float) -> None:
        """Sleep, but return as soon as stop() is called."""
        with contextlib.suppress(TimeoutError):
            await asyncio.wait_for(self._stop.wait(), timeout=seconds)

    async def _idle(self) -> None:
        """Wait for a NOTIFY, the poll interval or stop(), whichever comes first."""
        notified = asyncio.create_task(self._db.wait_for_notify(self._poll_interval))
        stopped = asyncio.create_task(self._stop.wait())
        _, pending = await asyncio.wait({notified, stopped}, return_when=asyncio.FIRST_COMPLETED)
        for task in pending:
            task.cancel()
        await asyncio.gather(*pending, return_exceptions=True)

    async def run_once(self) -> BatchStats:
        """Claim one batch and process it fully. Returns what happened."""
        stats = BatchStats()
        try:
            jobs = await self._db.claim(self._worker_id, self._batch_size, self._backends)
        except TRANSIENT as exc:
            self._transient("claim.failed", exc)
            stats.claim_failed = True
            return stats
        self._transient_errors = 0
        stats.claimed = len(jobs)
        if not jobs:
            return stats
        empty = [job for job in jobs if job.is_empty]
        jobs = [job for job in jobs if not job.is_empty]
        groups: dict[tuple[int, str], list[Job]] = defaultdict(list)
        for job in jobs:
            if job.backend != "decision":
                groups[(job.column_def_id, job.backend)].append(job)
        decisions = [job for job in jobs if job.backend == "decision"]
        await asyncio.gather(
            *(self._run_group(backend, group, stats) for (_, backend), group in groups.items()),
            self._run_decisions(decisions, stats),
            self._run_empty(empty, stats),
        )
        log.info(
            "batch.done",
            claimed=stats.claimed,
            failed=stats.failed,
            **{f"outcome_{k}": v for k, v in stats.outcomes.items()},
        )
        return stats

    def _transient(self, event: str, exc: psycopg.Error) -> None:
        """Log a deadlock or a timeout met while claiming or reclaiming, which must not stop the
        queue. Raise when the connection is lost or the error keeps coming back."""
        self._transient_errors += 1
        if self._db.broken or self._transient_errors >= MAX_TRANSIENT_ERRORS:
            raise exc
        log.warning(event, error=f"{type(exc).__name__}: {exc}", in_a_row=self._transient_errors)

    async def _run_group(self, backend: str, jobs: list[Job], stats: BatchStats) -> None:
        if backend == "llm":
            concurrency = int(jobs[0].config.get("concurrency", 4))
            semaphore = asyncio.Semaphore(max(1, concurrency))

            async def one(job: Job) -> None:
                async with semaphore:
                    await self._run_llm(job, stats)

            await asyncio.gather(*(one(job) for job in jobs))
        elif backend == "embedding":
            call_size = int(jobs[0].backend_config.get("batch_size", 100))
            for start in range(0, len(jobs), max(1, call_size)):
                await self._run_embedding(jobs[start : start + call_size], stats)
        else:
            for job in jobs:
                await self._fail(
                    job,
                    ProviderError(f"backend {backend} not handled by this worker", retryable=False),
                    stats,
                )

    async def _run_empty(self, jobs: list[Job], stats: BatchStats) -> None:
        """Rows with nothing in their sources get NULL without a call: a model would be paid to
        invent a value, and one empty text makes some embedding APIs refuse the whole batch."""
        for job in jobs:
            nothing = LlmResult(
                value=None, confidence=None, model=None, details={"skipped": "empty source"}
            )
            await self._complete(job, nothing, stats)

    async def _run_llm(self, job: Job, stats: BatchStats) -> None:
        """One row, one call: structured generation."""
        try:
            result = await self._provider.derive(job)
        except Exception as exc:
            await self._fail(job, classify(exc), stats)
            return
        await self._complete(job, result, stats)

    async def _run_decisions(self, jobs: list[Job], stats: BatchStats) -> None:
        """Decision jobs on the same row and model, from any column, share one call."""
        if not jobs:
            return
        calls = fan_out(jobs)
        concurrency = int(jobs[0].config.get("concurrency", 4))
        semaphore = asyncio.Semaphore(max(1, concurrency))

        async def one(call: list[Job]) -> None:
            async with semaphore:
                await self._run_decision_call(call, stats)

        await asyncio.gather(*(one(call) for call in calls))

    async def _run_decision_call(self, jobs: list[Job], stats: BatchStats) -> None:
        try:
            results = await self._provider.decide(jobs)
            if len(results) != len(jobs):
                raise ProviderError(
                    f"decision count mismatch: {len(results)} for {len(jobs)} questions",
                    retryable=True,
                )
        except Exception as exc:
            error = classify(exc)
            for job in jobs:
                await self._fail(job, error, stats)
            return
        for job, result in zip(jobs, results, strict=True):
            if isinstance(result, ProviderError):
                await self._fail(job, result, stats)
            else:
                await self._complete(job, result, stats)

    async def _complete(self, job: Job, result: LlmResult, stats: BatchStats) -> None:
        usage = priced(result.usage, job.config)
        try:
            outcome = await self._db.complete(
                job,
                result.value,
                confidence=result.confidence,
                model=result.model,
                usage=usage,
                latency_ms=result.latency_ms,
                details=result.details,
            )
        except psycopg.Error as exc:
            await self._rejected(job, exc, stats)
            return
        stats.outcomes[outcome] += 1
        log.info(
            "job.done",
            job_id=job.job_id,
            column_def_id=job.column_def_id,
            outcome=outcome,
            confidence=result.confidence,
            latency_ms=result.latency_ms,
            **{f"usage_{k}": v for k, v in usage.items()},
        )

    async def _run_embedding(self, jobs: list[Job], stats: BatchStats) -> None:
        texts = [job.source_text() for job in jobs]
        try:
            result = await self._provider.embed(jobs[0].model, texts, jobs[0].backend_config)
            if len(result.vectors) != len(jobs):
                raise ProviderError(
                    f"embedding count mismatch: {len(result.vectors)} for {len(jobs)} inputs",
                    retryable=True,
                )
        except Exception as exc:
            error = classify(exc)
            for job in jobs:
                await self._fail(job, error, stats)
            return
        per_job_latency = result.latency_ms // max(1, len(jobs))
        usage = _split_usage(result.usage, len(jobs))
        for job, vector in zip(jobs, result.vectors, strict=True):
            try:
                outcome = await self._db.complete(
                    job,
                    vector,
                    confidence=None,
                    model=result.model,
                    usage=priced(usage, job.config),
                    latency_ms=per_job_latency,
                )
            except psycopg.Error as exc:
                await self._rejected(job, exc, stats)
                continue
            stats.outcomes[outcome] += 1
        log.info(
            "embedding.done", count=len(jobs), model=result.model, latency_ms=result.latency_ms
        )

    async def _rejected(self, job: Job, exc: psycopg.Error, stats: BatchStats) -> None:
        """complete_job raised. A lost connection stops the worker (its jobs are reclaimed);
        otherwise the job fails, so one row cannot stop the queue: a lock conflict or a timeout
        is retried, a value the database refuses (a constraint or trigger on the user's table)
        is not."""
        if self._db.broken:
            raise exc
        error = ProviderError(
            f"database refused the result: {type(exc).__name__}: {exc}",
            retryable=isinstance(exc, TRANSIENT),
        )
        await self._fail(job, error, stats)

    async def _fail(self, job: Job, error: ProviderError, stats: BatchStats) -> None:
        stats.failed += 1
        if error.rate_limited:
            stats.rate_limited = True
        try:
            status = await self._db.fail(job, str(error), retryable=error.retryable)
        except TRANSIENT as exc:
            if self._db.broken:
                raise
            # The job stays claimed and reclaim_stale gives it back.
            log.warning("fail.failed", job_id=job.job_id, error=f"{type(exc).__name__}: {exc}")
            return
        log.warning(
            "job.failed",
            job_id=job.job_id,
            column_def_id=job.column_def_id,
            attempts=job.attempts,
            retryable=error.retryable,
            status=status,
            error=str(error),
        )


class WorkerPool:
    """One Worker per backend, each with its own connection (a connection waiting for NOTIFY
    cannot run queries). They share the stop signal; only the first does maintenance and
    reclaims abandoned jobs."""

    def __init__(
        self,
        connect: Callable[[], Awaitable[Contract]],
        provider: Provider,
        *,
        worker_id: str,
        backends: Sequence[str] = WORKER_BACKENDS,
        **worker_options: Any,
    ) -> None:
        unknown = set(backends) - set(WORKER_BACKENDS)
        if unknown or not backends:
            raise ValueError(f"backends must be a non empty subset of {WORKER_BACKENDS}")
        self._connect = connect
        self._provider = provider
        self._worker_id = worker_id
        self._backends = list(dict.fromkeys(backends))
        self._options = worker_options
        self._stop = asyncio.Event()

    def stop(self) -> None:
        self._stop.set()

    async def run_forever(self) -> None:
        await self._each_lane(lambda worker: worker.run_forever())

    async def drain(self, deadline: float | None = None) -> dict[str, BatchStats]:
        """Every lane drains its backend (see Worker.drain); returns the totals per backend."""
        totals = await self._each_lane(lambda worker: worker.drain(deadline))
        return dict(zip(self._backends, totals, strict=True))

    async def _each_lane(self, run: Callable[[Worker], Awaitable[T]]) -> list[T]:
        contracts: list[Contract] = []
        try:
            workers = []
            for i, backend in enumerate(self._backends):
                contract = await self._connect()
                contracts.append(contract)
                workers.append(
                    Worker(
                        contract,
                        self._provider,
                        worker_id=f"{self._worker_id}/{backend}",
                        backends=[backend],
                        housekeeping=i == 0,
                        stop_event=self._stop,
                        **self._options,
                    )
                )
            return list(await asyncio.gather(*(run(w) for w in workers)))
        finally:
            for contract in contracts:
                await contract.close()


MAX_QUESTIONS_PER_CALL = 16
PRUNE_BATCH = 10_000
MAX_PRUNE_BATCHES = 100
CLAIM_RETRY_PAUSE = 1.0
MAX_TRANSIENT_ERRORS = 20


def fan_out(jobs: list[Job]) -> list[list[Job]]:
    """Group decision jobs by (model, row, source) and cap the questions per call."""
    groups: dict[tuple[str, str, str], list[Job]] = defaultdict(list)
    for job in jobs:
        key = (
            job.model,
            json.dumps(job.row_pk, sort_keys=True),
            json.dumps(job.source, sort_keys=True, default=str),
        )
        groups[key].append(job)
    return [
        group[i : i + MAX_QUESTIONS_PER_CALL]
        for group in groups.values()
        for i in range(0, len(group), MAX_QUESTIONS_PER_CALL)
    ]


def _split_usage(usage: dict[str, Any], n: int) -> dict[str, Any]:
    """Spread a batch usage over its jobs so per-column cost sums stay right."""
    if not usage or n <= 0:
        return {}
    out: dict[str, Any] = {}
    for key, value in usage.items():
        if isinstance(value, int | float):
            out[key] = value / n
        else:
            out[key] = value
    return out


def priced(usage: dict[str, Any], config: dict[str, Any]) -> dict[str, Any]:
    """Add the cost from the column's token prices when the provider did not report one.

    OpenRouter reports the cost of each call and that figure wins; OpenAI-compatible endpoints
    report only tokens, priced with input_usd_per_mtok and output_usd_per_mtok.
    """
    if "cost" in usage:
        return usage
    input_price = config.get("input_usd_per_mtok")
    output_price = config.get("output_usd_per_mtok")
    if input_price is None and output_price is None:
        return usage
    prompt_tokens = float(usage.get("prompt_tokens") or 0)
    completion_tokens = float(usage.get("completion_tokens") or 0)
    cost = (
        prompt_tokens * float(input_price or 0) + completion_tokens * float(output_price or 0)
    ) / 1e6
    return {**usage, "cost": cost}
