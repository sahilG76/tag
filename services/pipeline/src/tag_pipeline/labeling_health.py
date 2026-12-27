"""What the admin app's Labeling page reads: each month's labels and cost, what is waiting, and why it stopped."""

from dataclasses import dataclass
from datetime import date, datetime
from decimal import Decimal

from psycopg import Connection
from psycopg.rows import class_row

from tag_pipeline import labeling


@dataclass(frozen=True)
class Month:
    """One UTC calendar month of labeling.

    Attributes:
        month: The month's first day.
        labeled: Products labeled.
        cost_usd: What Anthropic charged, from the tokens its answers reported.
    """

    month: date
    labeled: int
    cost_usd: Decimal


@dataclass(frozen=True)
class Backlog:
    """Products not labeled yet, and those a relabel would send.

    Attributes:
        waiting: Shown products that need labels and aren't in a batch, those waiting to retry and an allowed
            relabel's included.
        in_progress: Products in the batch being sent or processed.
        older_version: Products kept on labels from an older version until a relabel is allowed.
    """

    waiting: int
    in_progress: int
    older_version: int


@dataclass(frozen=True)
class Stop:
    """Why labeling last stopped.

    Attributes:
        reason: Anthropic's message, or how few of the batch's products got labels.
        at: When it stopped.
    """

    reason: str
    at: datetime


def months(conn: Connection, limit: int) -> list[Month]:
    """Labeling per UTC calendar month, newest first.

    A batch belongs to the month it was made in. Only collected batches have a cost, so one that never reached
    Anthropic, or that it refused, counts as $0.

    Args:
        conn: Database connection.
        limit: The most months to return.

    Returns:
        The current month, even with nothing sent, then earlier months that had batches.
    """
    with conn.cursor(row_factory=class_row(Month)) as cur:
        return cur.execute(
            """
            select m.month, coalesce(sum(b.labeled), 0)::int as labeled, coalesce(sum(b.cost_usd), 0) as cost_usd
            from (
              select date_trunc('month', now() at time zone 'utc')::date as month
              union
              select date_trunc('month', created_at at time zone 'utc')::date from label_batches
            ) m
            left join label_batches b on date_trunc('month', b.created_at at time zone 'utc')::date = m.month
            group by m.month
            order by m.month desc
            limit %s
            """,
            (limit,),
        ).fetchall()


def backlog(conn: Connection) -> Backlog:
    """Count the products still waiting for labels.

    Args:
        conn: Database connection.

    Returns:
        The counts.
    """
    relabel = labeling.relabel_allowed()
    row = conn.execute(
        f"""
        select
          (
            select count(*)::int from products p
            left join {labeling.TRIES} tries
              on tries.product_id = p.id and tries.content_hash is not distinct from p.content_hash
            where {labeling.CAN_BE_LABELED} and {labeling.NEEDS_LABELS}
              and coalesce(tries.sent, 0) < %(max_tries)s and not {labeling.IN_FLIGHT}
          ),
          (
            select coalesce(sum(jsonb_array_length(items)), 0)::int from label_batches
            where status in ('pending', 'submitted')
          )
        """,
        {"version": labeling.LABEL_VERSION, "max_tries": labeling.MAX_TRIES, "relabel": relabel},
    ).fetchone()
    assert row is not None
    older = 0 if relabel else labeling.older_version_count(conn)
    return Backlog(waiting=row[0], in_progress=row[1], older_version=older)


def current_stop(conn: Connection) -> Stop | None:
    """Why labeling is stopped now: the newest batch's stop, so a batch sent since clears it.

    It also clears once nothing is waiting or in progress.

    Args:
        conn: Database connection.

    Returns:
        The stop, or None while labeling isn't stopped.
    """
    row = conn.execute(
        "select stop_reason, stopped_at from label_batches order by created_at desc, id desc limit 1"
    ).fetchone()
    if row is None or row[0] is None:
        return None
    left = backlog(conn)
    return Stop(row[0], row[1]) if left.waiting or left.in_progress else None
