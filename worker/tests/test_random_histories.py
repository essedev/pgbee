"""Random histories against the invariants of a derived column, with a deterministic model.

The model answers "prompt|text", so the right content of every cell is known at every moment. The
first test runs one operation at a time and checks after each one that a cell with a wrong value
always has a job that will fix it (or reports it dead). The second runs the application, two
workers and an administrator at the same time, then lets the queue empty and checks every row.
"""

from __future__ import annotations

import json
import random
import threading
import time
from dataclasses import dataclass, field
from typing import Any

import psycopg
import pytest
from psycopg.rows import DictRow, dict_row

TEXTS = ["alfa", "beta", "gamma"]
ZONES = ["UTC", "Europe/Rome", "America/New_York"]
Conn = psycopg.Connection[DictRow]


def declare(conn: Conn, policy: str) -> None:
    # A timestamptz in the key and in the sources: neither may depend on the session's zone.
    conn.execute(
        "CREATE TABLE doc (id int, at timestamptz, body text, note text, PRIMARY KEY (id, at))"
    )
    conn.execute(
        "SELECT bee.add_column('doc', 'label', array['body', 'at'], 'text', p_prompt => 'p0',"
        " p_model => 'm', p_config => %s::jsonb)",
        (json.dumps({"override_policy": policy, "max_attempts": 2, "backoff_base_seconds": 1}),),
    )


def answer(job: dict[str, Any]) -> str:
    return f"{job['prompt']}|{job['source']['body']}"


def claim(conn: Conn, worker: str, n: int) -> list[dict[str, Any]]:
    return conn.execute("SELECT * FROM bee.claim_jobs(%s, %s)", (worker, n)).fetchall()


def complete(conn: Conn, job: dict[str, Any]) -> str:
    row = conn.execute(
        "SELECT bee.complete_job(%s::bigint, %s, %s::jsonb, p_usage => '{\"cost\": 0.01}',"
        " p_column_version_id => %s::bigint)::text AS outcome",
        (job["job_id"], job["source_hash"], json.dumps(answer(job)), job["column_version_id"]),
    ).fetchone()
    assert row is not None
    return str(row["outcome"])


def skip_backoff(conn: Conn) -> None:
    conn.execute("UPDATE bee.job SET next_attempt_at = now() WHERE status = 'pending'")


def drain(conn: Conn) -> int:
    """Give back the abandoned jobs, retry the dead ones, compute everything."""
    conn.execute("SELECT bee.enable('doc', 'label')")
    conn.execute(
        "UPDATE bee.job SET claimed_at = now() - interval '1 hour' WHERE status = 'claimed'"
    )
    conn.execute("SELECT bee.reclaim_stale()")
    conn.execute("SELECT bee.retry_dead('doc', 'label')")
    completed = 0
    for _ in range(200):
        skip_backoff(conn)
        jobs = claim(conn, "drain", 50)
        for job in jobs:
            complete(conn, job)
        completed += len(jobs)
        if not jobs:
            return completed
    raise AssertionError("the queue never empties")


@dataclass
class Row:
    body: str | None
    fix: str | None = None
    fix_body: str | None = None


@dataclass
class History:
    conn: Conn
    rng: random.Random
    policy: str
    rows: dict[int, Row] = field(default_factory=dict)
    in_flight: list[dict[str, Any]] = field(default_factory=list)
    log: list[str] = field(default_factory=list)
    version: int = 0
    enabled: bool = True
    completions: int = 0
    fixes: int = 0

    def held_by_human(self, row: Row) -> bool:
        return row.fix is not None and (self.policy == "pin" or row.body == row.fix_body)

    def expected(self, row: Row) -> str:
        if self.held_by_human(row):
            assert row.fix is not None
            return row.fix
        return f"p{self.version}|{row.body}"

    def step(self) -> None:
        op = self.rng.choice(
            ["insert", "edit", "edit", "edit", "touch", "fix", "clear", "delete"]
            + ["claim", "claim", "claim", "complete", "complete", "complete", "fail", "die"]
            + ["expire", "prompt", "retry_dead", "toggle", "zone"]
        )
        getattr(self, f"op_{op}")()

    def some_row(self) -> int | None:
        return self.rng.choice(sorted(self.rows)) if self.rows else None

    def write(self, what: str, sql: str, *params: Any) -> None:
        self.log.append(what)
        self.conn.execute(sql, params)

    def op_insert(self) -> None:
        free = [i for i in range(1, 5) if i not in self.rows]
        if free:
            i, body = self.rng.choice(free), self.rng.choice(TEXTS)
            self.rows[i] = Row(body)
            self.write(
                f"insert {i} {body}",
                "INSERT INTO doc (id, at, body) VALUES (%s, '2026-01-01 00:00Z', %s)",
                i,
                body,
            )

    def op_edit(self) -> None:
        if (i := self.some_row()) is not None:
            self.rows[i].body = self.rng.choice(TEXTS)
            body = self.rows[i].body
            self.write(f"edit {i} {body}", "UPDATE doc SET body = %s WHERE id = %s", body, i)

    def op_touch(self) -> None:
        if (i := self.some_row()) is not None:
            self.write(
                f"touch {i}",
                "UPDATE doc SET note = 'x', body = body, label = label WHERE id = %s",
                i,
            )

    def op_fix(self) -> None:
        if (i := self.some_row()) is not None:
            self.fixes += 1
            row = self.rows[i]
            row.fix, row.fix_body = f"H{self.fixes}", row.body
            self.write(f"fix {i}", "UPDATE doc SET label = %s WHERE id = %s", row.fix, i)

    def op_clear(self) -> None:
        if (i := self.some_row()) is not None:
            self.rows[i].fix = None
            self.write(f"clear {i}", "UPDATE doc SET label = NULL WHERE id = %s", i)

    def op_delete(self) -> None:
        if (i := self.some_row()) is not None and self.rng.random() < 0.5:
            del self.rows[i]
            self.write(f"delete {i}", "DELETE FROM doc WHERE id = %s", i)

    def op_claim(self) -> None:
        skip_backoff(self.conn)
        jobs = claim(self.conn, "w", self.rng.randint(1, 3))
        self.log.append(f"claim {[(j['job_id'], j['row_pk']['id'], answer(j)) for j in jobs]}")
        self.in_flight += jobs

    def take(self) -> dict[str, Any] | None:
        if not self.in_flight:
            return None
        return self.in_flight.pop(self.rng.randrange(len(self.in_flight)))

    def op_complete(self) -> None:
        if (job := self.take()) is not None:
            outcome = complete(self.conn, job)
            self.completions += 1
            self.log.append(f"complete {job['job_id']} {answer(job)}: {outcome}")
            row = self.rows.get(job["row_pk"]["id"])
            if outcome == "written":
                assert row is not None and not self.held_by_human(row), "overwrote a correction"
                row.fix = None

    def op_fail(self, retryable: bool = True) -> None:
        if (job := self.take()) is not None:
            self.write(
                f"fail {job['job_id']} retryable={retryable}",
                "SELECT bee.fail_job(%s::bigint, 'boom', %s)",
                job["job_id"],
                retryable,
            )

    def op_die(self) -> None:
        self.op_fail(retryable=False)

    def op_expire(self) -> None:
        # The workers are slow, not dead: their answers still arrive, late.
        self.write("expire", "UPDATE bee.job SET claimed_at = now() - interval '1 hour'")
        self.conn.execute("SELECT bee.reclaim_stale()")

    def op_prompt(self) -> None:
        if self.rng.random() < 0.4:
            self.version += 1
            self.write(
                f"prompt p{self.version}",
                "SELECT bee.update_column('doc', 'label', p_prompt => %s)",
                f"p{self.version}",
            )

    def op_retry_dead(self) -> None:
        self.write("retry_dead", "SELECT bee.retry_dead('doc', 'label')")

    def op_toggle(self) -> None:
        self.enabled = not self.enabled
        verb = "enable" if self.enabled else "disable"
        self.write(verb, f"SELECT bee.{verb}('doc', 'label')")

    def op_zone(self) -> None:
        zone = self.rng.choice(ZONES)
        self.write(f"zone {zone}", f"SET TimeZone = '{zone}'")

    def check(self, settled: bool = False) -> None:
        jobs = self.conn.execute(
            "SELECT (row_pk ->> 'id')::int AS id, status::text FROM bee.job WHERE status <> 'done'"
        ).fetchall()
        unfinished = {j["id"] for j in jobs}
        assert not {j["id"] for j in jobs if j["status"] == "dead"} - set(self.rows), "dead orphan"
        for r in self.conn.execute("SELECT id, label FROM doc").fetchall():
            row = self.rows[r["id"]]
            if self.held_by_human(row):
                assert r["label"] == row.fix, f"row {r['id']}: correction lost"
            elif r["label"] != self.expected(row):
                covered = not settled and (r["id"] in unfinished or not self.enabled)
                assert covered, f"row {r['id']}: {r['label']!r}, expected {self.expected(row)!r}"


@pytest.mark.parametrize("policy", ["pin", "until_source_change"])
@pytest.mark.parametrize("seed", range(15))
def test_random_history_never_leaves_a_wrong_value_unnoticed(
    conn: Conn, seed: int, policy: str
) -> None:
    declare(conn, policy)
    history = History(conn, random.Random(seed), policy)
    try:
        for _ in range(150):
            history.step()
            history.check()
        history.completions += drain(conn)
        history.check(settled=True)
        summary = conn.execute(
            "SELECT (SELECT count(*) FROM bee.job WHERE status <> 'done') AS unfinished,"
            " (SELECT count(*) FROM bee.stale_rows) AS stale,"
            " (SELECT count(*) FROM bee.result WHERE is_current) AS current,"
            " (SELECT coalesce(sum(results), 0) FROM bee.spend) AS paid"
        ).fetchone()
        assert summary == {
            "unfinished": 0,
            "stale": 0,
            "current": len(history.rows),
            "paid": history.completions,
        }
    except (AssertionError, psycopg.Error) as exc:
        exc.add_note("history:\n  " + "\n  ".join(history.log[-40:]))
        raise


@pytest.mark.parametrize("seed", range(3))
def test_concurrent_history_settles_on_the_right_values(
    conn: Conn, database_url: str, seed: int
) -> None:
    declare(conn, "pin")
    ids = range(1, 9)
    conn.execute(
        "INSERT INTO doc (id, at, body) SELECT g, '2026-01-01 00:00Z', 'alfa'"
        " FROM generate_series(1, 8) g"
    )
    stop = time.monotonic() + 3
    errors: list[str] = []
    fixed: dict[int, str] = {}
    prompts = ["p0"]

    def running(name: str, body: Any) -> threading.Thread:
        def loop() -> None:
            rng = random.Random(f"{seed}-{name}")
            with psycopg.connect(database_url, autocommit=True, row_factory=dict_row) as c:
                while time.monotonic() < stop:
                    try:
                        body(c, rng)
                    except psycopg.Error as exc:
                        errors.append(f"{name}: {type(exc).__name__}: {exc}")

        return threading.Thread(target=loop)

    def app(c: Conn, rng: random.Random) -> None:
        # Two rows per transaction: the jobs of both stay locked until the commit.
        with c.transaction():
            for i in rng.sample(list(ids), k=2):
                c.execute("UPDATE doc SET body = %s WHERE id = %s", (rng.choice(TEXTS), i))
                time.sleep(rng.uniform(0, 0.004))

    def person(c: Conn, rng: random.Random) -> None:
        i = rng.choice([1, 2])
        value = f"H{rng.random()}"
        c.execute("UPDATE doc SET label = %s WHERE id = %s", (value, i))
        fixed[i] = value
        time.sleep(0.05)

    def worker(c: Conn, rng: random.Random) -> None:
        jobs = claim(c, threading.current_thread().name, 4)
        time.sleep(rng.uniform(0, 0.01))
        for job in jobs:
            if rng.random() < 0.1:
                c.execute("SELECT bee.fail_job(%s::bigint, 'x', false)", (job["job_id"],))
            else:
                complete(c, job)

    def admin(c: Conn, rng: random.Random) -> None:
        time.sleep(0.03)
        action = rng.choice(["prompt", "backfill", "retry", "reclaim", "toggle"])
        if action == "prompt":
            prompt = f"p{len(prompts)}"
            c.execute("SELECT bee.update_column('doc', 'label', p_prompt => %s)", (prompt,))
            prompts.append(prompt)
        elif action == "backfill":
            c.execute("SELECT bee.backfill(id) FROM bee.columns")
        elif action == "retry":
            c.execute("SELECT bee.retry_dead('doc', 'label')")
        elif action == "reclaim":
            c.execute("SELECT bee.reclaim_stale('0 seconds')")
        else:
            c.execute("SELECT bee.disable('doc', 'label')")
            c.execute("SELECT bee.enable('doc', 'label')")

    threads = [
        running("app", app),
        running("person", person),
        running("worker-1", worker),
        running("worker-2", worker),
        running("admin", admin),
    ]
    for t in threads:
        t.start()
    for t in threads:
        t.join()

    assert not errors, errors[:5]
    drain(conn)
    for r in conn.execute("SELECT id, body, label FROM doc ORDER BY id").fetchall():
        assert r["label"] == fixed.get(r["id"], f"{prompts[-1]}|{r['body']}"), r
    left = conn.execute("SELECT count(*) AS n FROM bee.job WHERE status <> 'done'").fetchone()
    assert left == {"n": 0}
