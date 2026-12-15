from datetime import date

from psycopg import Connection

from tag_pipeline.cron import SCHEDULES, Schedule, due, enqueue_due

MONDAY = date(2026, 12, 14)
SUNDAY = date(2026, 12, 20)


def test_due_honours_weekdays() -> None:
    nightly = Schedule("nightly")
    weekly = Schedule("weekly", frozenset({6}))

    assert due([nightly, weekly], MONDAY) == [nightly]
    assert due([nightly, weekly], SUNDAY) == [nightly, weekly]


def test_enqueue_due_enqueues_the_heartbeat_and_labeling(conn: Connection) -> None:
    enqueued = enqueue_due(conn, MONDAY)

    rows = conn.execute("select id, kind, status from jobs order by id").fetchall()
    assert [(row[1], row[2]) for row in rows] == [("heartbeat", "queued"), ("label_products", "queued")]
    assert enqueued == [row[0] for row in rows]
    assert Schedule("heartbeat") in SCHEDULES
    assert Schedule("label_products") in SCHEDULES


def test_enqueue_due_skips_a_kind_already_pending(conn: Connection) -> None:
    enqueue_due(conn, MONDAY)

    assert enqueue_due(conn, MONDAY) == []
    assert conn.execute("select count(*) from jobs").fetchone() == (2,)


def test_enqueue_due_runs_again_once_the_last_job_finished(conn: Connection) -> None:
    enqueue_due(conn, MONDAY)
    conn.execute("update jobs set status = 'done'")

    assert len(enqueue_due(conn, MONDAY)) == 2
