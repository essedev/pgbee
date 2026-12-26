"""The defects fixed in 0018 and 0019, one by one: whatever the queue remembers, the row decides."""

from __future__ import annotations

import json
import threading
import time
from typing import Any

import psycopg
import pytest
from psycopg.rows import DictRow

Conn = psycopg.Connection[DictRow]


def scalar(conn: Conn, sql: str, params: Any = None) -> Any:
    row = conn.execute(sql, params).fetchone()
    assert row is not None
    return next(iter(row.values()))


def declare(conn: Conn, table: str = "doc", source: str = "body", **config: Any) -> None:
    conn.execute(
        "SELECT bee.add_column(%s, 'label', array[%s], 'text', p_prompt => 'p1', p_model => 'm',"
        " p_config => %s::jsonb)",
        (table, source, json.dumps(config)),
    )


@pytest.fixture
def doc(conn: Conn) -> str:
    conn.execute("CREATE TABLE doc (id int PRIMARY KEY, body text)")
    conn.execute("INSERT INTO doc VALUES (1, 'A')")
    return "doc"


def claim(conn: Conn, n: int = 10) -> list[dict[str, Any]]:
    return conn.execute("SELECT * FROM bee.claim_jobs('w', %s)", (n,)).fetchall()


def complete(
    conn: Conn, job: dict[str, Any], value: Any, *, confidence: float = 0.9, version: bool = True
) -> str:
    """As a worker does; version=False is a worker older than 0018."""
    return str(
        scalar(
            conn,
            "SELECT bee.complete_job(%s::bigint, %s, %s::jsonb, %s::real,"
            " p_usage => '{\"cost\": 0.5}', p_column_version_id => %s::bigint)::text",
            (
                job["job_id"],
                job["source_hash"],
                json.dumps(value),
                confidence,
                job["column_version_id"] if version else None,
            ),
        )
    )


def label(conn: Conn, table: str = "doc") -> Any:
    return scalar(conn, f"SELECT label FROM {table}")


def expire(conn: Conn) -> None:
    conn.execute("UPDATE bee.job SET claimed_at = now() - interval '1 hour'")
    assert scalar(conn, "SELECT bee.reclaim_stale()") == 1


@pytest.mark.parametrize("version", [True, False])
def test_a_row_edited_back_while_computing_keeps_its_right_value(
    conn: Conn, doc: str, version: bool
) -> None:
    declare(conn)
    assert complete(conn, claim(conn)[0], "of A") == "written"
    conn.execute("UPDATE doc SET body = 'B'")
    job = claim(conn)[0]
    conn.execute("UPDATE doc SET body = 'A'")
    assert complete(conn, job, "of B", version=version) == "cancelled"
    assert label(conn) == "of A"
    assert scalar(conn, "SELECT count(*) FROM bee.job WHERE status <> 'done'") == 0


@pytest.mark.parametrize(
    "retry",
    [
        "bee.retry_dead('doc', 'label') = 0",
        "NOT bee.retry_dead_row('doc', 'label', '{\"id\": 1}')",
    ],
)
def test_retrying_dead_jobs_never_touches_a_correction(conn: Conn, doc: str, retry: str) -> None:
    declare(conn)
    conn.execute("SELECT bee.fail_job(%s, 'x', false)", (claim(conn)[0]["job_id"],))
    conn.execute("UPDATE doc SET label = 'by a person'")
    assert scalar(conn, "SELECT count(*) FROM bee.dead_jobs") == 0
    assert scalar(conn, f"SELECT {retry}")
    assert claim(conn) == [] and label(conn) == "by a person"


def test_a_deleted_row_leaves_no_dead_job(conn: Conn, doc: str) -> None:
    declare(conn)
    conn.execute("SELECT bee.fail_job(%s, 'x', false)", (claim(conn)[0]["job_id"],))
    conn.execute("DELETE FROM doc")
    assert scalar(conn, "SELECT count(*) FROM bee.dead_jobs") == 0


def test_a_success_clears_the_earlier_failure_of_the_row(conn: Conn, doc: str) -> None:
    declare(conn)
    conn.execute("SELECT bee.fail_job(%s, 'x', false)", (claim(conn)[0]["job_id"],))
    conn.execute("UPDATE doc SET body = 'B'")
    assert complete(conn, claim(conn)[0], "of B") == "written"
    assert scalar(conn, "SELECT count(*) FROM bee.dead_jobs") == 0


def test_a_held_value_empties_the_cell(conn: Conn, doc: str) -> None:
    declare(conn, low_confidence_policy="hold", confidence_threshold=0.8)
    complete(conn, claim(conn)[0], "of A")
    conn.execute("UPDATE doc SET body = 'B'")
    assert complete(conn, claim(conn)[0], "of B", confidence=0.2) == "held"
    assert label(conn) is None, "the value of A must not stand next to B"
    assert scalar(conn, "SELECT value FROM bee.needs_review") == "of B"
    assert scalar(conn, "SELECT count(*) FROM bee.result WHERE source = 'human'") == 0


def test_a_late_answer_is_used_when_it_is_still_right(conn: Conn, doc: str) -> None:
    declare(conn)
    job = claim(conn)[0]
    expire(conn)
    assert complete(conn, job, "of A") == "written"
    assert label(conn) == "of A" and claim(conn) == []


def test_a_late_answer_of_the_old_prompt_is_not_taken_for_the_new(conn: Conn, doc: str) -> None:
    declare(conn)
    late = claim(conn)[0]
    expire(conn)
    conn.execute("SELECT bee.update_column('doc', 'label', p_prompt => 'p2')")
    current = claim(conn)[0]
    assert complete(conn, late, "of p1") == "cancelled"
    assert label(conn) is None
    assert complete(conn, current, "of p2") == "written"
    assert label(conn) == "of p2"
    prompts = conn.execute(
        "SELECT r.value, v.prompt, r.is_current FROM bee.result r"
        " JOIN bee.column_version v ON v.id = r.column_version_id ORDER BY r.id"
    ).fetchall()
    assert prompts == [
        {"value": "of p1", "prompt": "p1", "is_current": False},
        {"value": "of p2", "prompt": "p2", "is_current": True},
    ]


def test_an_answer_with_nowhere_to_go_is_still_paid(conn: Conn, doc: str) -> None:
    declare(conn)
    job = claim(conn)[0]
    conn.execute("DELETE FROM doc")
    assert complete(conn, job, "of A") == "cancelled"
    assert float(scalar(conn, "SELECT sum(cost) FROM bee.spend")) == 0.5


def test_a_version_of_another_column_is_refused(conn: Conn, doc: str) -> None:
    declare(conn)
    conn.execute("CREATE TABLE other (id int PRIMARY KEY, body text)")
    declare(conn, "other")
    other = scalar(conn, "SELECT max(id) FROM bee.column_version")
    job = claim(conn)[0]
    with pytest.raises(psycopg.errors.RaiseException, match="is not of the column"):
        complete(conn, {**job, "column_version_id": other}, "x")


@pytest.mark.parametrize("how", ["fail", "reclaim"])
def test_a_failure_does_not_count_against_the_text_that_replaced_it(
    conn: Conn, doc: str, how: str
) -> None:
    declare(conn, max_attempts=1)
    job = claim(conn)[0]
    conn.execute("UPDATE doc SET body = 'B'")
    if how == "fail":
        conn.execute("SELECT bee.fail_job(%s, 'x', false)", (job["job_id"],))
    else:
        expire(conn)
    again = claim(conn)
    assert [(j["source"], j["attempts"]) for j in again] == [({"body": "B"}, 1)]


def test_new_text_does_not_wait_for_the_backoff_of_the_old(conn: Conn, doc: str) -> None:
    declare(conn, backoff_base_seconds=3600)
    conn.execute("SELECT bee.fail_job(%s, 'x', true)", (claim(conn)[0]["job_id"],))
    assert claim(conn) == []
    conn.execute("UPDATE doc SET body = 'B'")
    assert [j["source"] for j in claim(conn)] == [{"body": "B"}]


def test_the_time_zone_of_the_session_changes_nothing(conn: Conn) -> None:
    conn.execute("CREATE TABLE doc (at timestamptz PRIMARY KEY, due timestamptz)")
    declare(conn, source="due")
    conn.execute("SET TimeZone = 'Europe/Rome'")
    conn.execute("INSERT INTO doc VALUES ('2026-01-01 00:00Z', '2026-02-01 00:00Z')")
    complete(conn, claim(conn)[0], "v")
    conn.execute("SET TimeZone = 'America/New_York'")
    assert scalar(conn, "SELECT bee.enable('doc', 'label')") == 0, "nothing to recompute"
    conn.execute("UPDATE doc SET label = 'by a person'")
    conn.execute("SET TimeZone = 'UTC'")
    conn.execute("UPDATE doc SET due = '2026-03-01 00:00Z'")
    assert scalar(conn, "SELECT count(*) FROM bee.job WHERE status = 'pending'") == 0


@pytest.mark.parametrize(
    ("breakage", "problem"),
    [
        ("DROP TABLE gone", "table not found"),
        ("ALTER TABLE gone RENAME TO moved", "table not found"),
        ("ALTER TABLE gone RENAME body TO text", "column not found: body"),
    ],
)
def test_a_broken_column_does_not_stop_the_others(
    conn: Conn, doc: str, breakage: str, problem: str
) -> None:
    conn.execute("CREATE TABLE gone (id int PRIMARY KEY, body text)")
    conn.execute("INSERT INTO gone VALUES (1, 'x')")
    declare(conn, "gone")
    declare(conn)
    conn.execute(breakage)
    assert [j["source"] for j in claim(conn)] == [{"body": "A"}]
    shown = conn.execute("SELECT table_name, problem FROM bee.columns ORDER BY 1").fetchall()
    assert shown == [
        {"table_name": "doc", "problem": None},
        {"table_name": "gone", "problem": problem},
    ]


def test_a_recreated_table_is_reported(conn: Conn, doc: str) -> None:
    declare(conn)
    conn.execute("DROP TABLE doc")
    conn.execute("CREATE TABLE doc (id int PRIMARY KEY, body text, label text)")
    assert "triggers not found" in scalar(conn, "SELECT problem FROM bee.columns")


def test_a_table_under_maintenance_does_not_block_the_queue(
    conn: Conn, conn2: Conn, doc: str
) -> None:
    conn.execute("CREATE TABLE busy (id int PRIMARY KEY, body text)")
    conn.execute("INSERT INTO busy VALUES (1, 'x')")
    declare(conn, "busy")
    declare(conn)
    conn2.execute("SET lock_timeout = '2s'")
    with conn.transaction():
        conn.execute("ALTER TABLE busy ADD COLUMN extra int")
        assert [j["source"] for j in claim(conn2)] == [{"body": "A"}]
    assert [j["source"] for j in claim(conn2)] == [{"body": "x"}]


def test_enabling_catches_up_with_sources_changed_under_a_correction(conn: Conn, doc: str) -> None:
    declare(conn, override_policy="until_source_change")
    complete(conn, claim(conn)[0], "of A")
    conn.execute("UPDATE doc SET label = 'by a person'")
    conn.execute("SELECT bee.disable('doc', 'label')")
    conn.execute("UPDATE doc SET body = 'B'")
    assert scalar(conn, "SELECT bee.enable('doc', 'label')") == 1


def test_enable_sees_a_row_written_while_the_column_was_off(
    conn: Conn, conn2: Conn, doc: str
) -> None:
    """The trigger found the column disabled; its transaction commits after enable has started."""
    declare(conn)
    complete(conn, claim(conn)[0], "of A")
    conn.execute("SELECT bee.disable('doc', 'label')")
    thread = threading.Thread(
        target=lambda: conn2.execute("SELECT bee.enable('doc', 'label')").fetchone()
    )
    with conn.transaction():
        conn.execute("UPDATE doc SET body = 'B'")
        thread.start()
        time.sleep(0.3)
    thread.join(timeout=10)
    assert [j["source"] for j in claim(conn)] == [{"body": "B"}]


@pytest.mark.parametrize(
    "call",
    [
        "bee.enable('doc', 'label')",
        "bee.disable('doc', 'label')",
        "bee.retry_dead('doc', 'label')",
        "bee.update_column('doc', 'label', p_prompt => 'p2')",
        "bee.backfill((SELECT id FROM bee.column_def))",
    ],
)
def test_management_waits_for_open_writes_before_changing_the_definition(
    conn: Conn, conn2: Conn, database_url: str, doc: str, call: str
) -> None:
    """Waiting with the definition already changed deadlocks with the triggers that follow it (0019)."""
    declare(conn)
    thread = threading.Thread(target=lambda: conn2.execute(f"SELECT {call}"))
    with psycopg.connect(database_url, autocommit=True) as observer:
        with conn.transaction():
            conn.execute("UPDATE doc SET body = 'B'")
            thread.start()
            deadline = time.monotonic() + 10
            waiting = "SELECT cardinality(pg_blocking_pids(%s)) > 0"
            while observer.execute(waiting, (conn2.info.backend_pid,)).fetchone() != (True,):
                assert time.monotonic() < deadline, "it never waited for the open write"
                time.sleep(0.01)
            # Fails with lock_not_available when the waiting call has already updated the row.
            observer.execute("SELECT 1 FROM bee.column_def FOR NO KEY UPDATE NOWAIT")
        thread.join(timeout=10)
        assert not thread.is_alive()


def test_a_backfill_yields_to_an_open_transaction(conn: Conn, conn2: Conn, doc: str) -> None:
    """A claim drives the backfill; a row held by the application must not make it wait."""
    declare(conn)
    conn.execute("DELETE FROM bee.job")
    conn.execute("UPDATE bee.column_def SET backfill_pending = true")
    with conn.transaction():
        conn.execute("UPDATE doc SET body = 'B'")
        started = time.monotonic()
        assert claim(conn2) == []
        assert time.monotonic() - started < 2
    assert [j["source"] for j in claim(conn2)] == [{"body": "B"}]


def test_the_key_of_a_row_can_be_given_as_text(conn: Conn, doc: str) -> None:
    declare(conn)
    complete(conn, claim(conn)[0], "of A")
    assert scalar(conn, "SELECT bee.requeue('doc', 'label', '{\"id\": \"1\"}')")
    assert scalar(conn, "SELECT row_pk FROM bee.job WHERE status = 'pending'") == {"id": 1}
    conn.execute("UPDATE doc SET label = 'by a person'")
    assert scalar(conn, "SELECT bee.unpin('doc', 'label', '{\"id\": \"1\"}')")
    assert len(claim(conn)) == 1


def test_an_unchanged_value_does_not_rewrite_the_row(conn: Conn, doc: str) -> None:
    declare(conn)
    complete(conn, claim(conn)[0], "same")
    before = scalar(conn, "SELECT xmin::text || ctid::text FROM doc")
    conn.execute("SELECT bee.requeue('doc', 'label', '{\"id\": 1}')")
    assert complete(conn, claim(conn)[0], "same") == "written"
    after = scalar(conn, "SELECT ctid::text FROM doc")
    assert before.endswith(after)
