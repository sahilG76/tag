from datetime import date

from psycopg import Connection

from tag_pipeline.cron import AFTER_IMPORTS, SCHEDULES, Schedule, due, enqueue_due

MONDAY = date(2026, 12, 14)
SUNDAY = date(2026, 12, 20)


def test_due_honours_weekdays() -> None:
    nightly = Schedule("nightly")
    weekly = Schedule("weekly", frozenset({6}))

    assert due([nightly, weekly], MONDAY) == [nightly]
    assert due([nightly, weekly], SUNDAY) == [nightly, weekly]


def test_enqueue_due_enqueues_the_heartbeat_the_backup_and_image_pruning(conn: Connection) -> None:
    enqueued = enqueue_due(conn, MONDAY)

    rows = conn.execute("select id, kind, status from jobs order by run_after").fetchall()
    assert [(row[1], row[2]) for row in rows] == [
        ("heartbeat", "queued"),
        ("save_backup", "queued"),
        ("prune_images", "queued"),
    ]
    assert enqueued == [row[0] for row in rows]


def test_the_store_cap_image_copying_labeling_and_catalog_copy_are_enqueued_after_the_imports(conn: Connection) -> None:
    assert (
        Schedule("apply_store_cap"),
        Schedule("copy_images"),
        Schedule("sync_hidden_images"),
        Schedule("label_products"),
        Schedule("save_catalog_copy"),
    ) == AFTER_IMPORTS
    assert Schedule("copy_images") not in SCHEDULES
    assert Schedule("label_products") not in SCHEDULES


def test_enqueue_due_skips_a_kind_already_pending(conn: Connection) -> None:
    enqueue_due(conn, MONDAY)

    assert enqueue_due(conn, MONDAY) == []
    assert conn.execute("select count(*) from jobs").fetchone() == (len(SCHEDULES),)


def test_enqueue_due_runs_again_once_the_last_job_finished(conn: Connection) -> None:
    enqueue_due(conn, MONDAY)
    conn.execute("update jobs set status = 'done'")

    assert len(enqueue_due(conn, MONDAY)) == len(SCHEDULES)
