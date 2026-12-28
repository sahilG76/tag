"""Loads the catalog copy into a test environment's database, once a day.

`load_catalog_copy.sql` does the work, and the seed (`db/seed`) runs the same file when an environment is
created. It updates products in place by id, so Tags and boards keep pointing at them, and never writes a user
table. A product gone from the copy is deleted, or only unlisted when someone tagged it. This environment's
`labels.yaml` is then written over the copied labels, so a pull request that edits it keeps its edits.
"""

import gzip
import logging
from importlib.resources import files

import psycopg
from psycopg import Connection

from tag_pipeline import labels

log = logging.getLogger(__name__)

JOB_KIND = "load_catalog_copy"
LOAD_SQL = (files("tag_pipeline") / "load_catalog_copy.sql").read_bytes()


REFUSED_SQLSTATE = "TAG01"


class CopyRefusedError(RuntimeError):
    """The copy must not be loaded into this database, and what is there was kept."""


def load(conn: Connection, body: bytes, label_list: labels.LabelList) -> int:
    """Load a copy, then the label list, in one transaction; on any error the catalog stays as it was.

    Args:
        conn: Database connection in autocommit mode.
        body: The file `catalog_copy.build` made.
        label_list: This environment's `labels.yaml`. Its names, kinds and definitions win over the copy's.

    Returns:
        How many products are listed afterwards.

    Raises:
        CopyRefusedError: The database has import history, as production does, or the copy has an unknown
            format, no listed products, or fewer than half the products the database lists.
        labels.LabelIdConflict: `label_list` pairs a label's id and slug differently from production.
    """
    try:
        return _load(conn, body, label_list)
    except psycopg.Error as error:
        if error.sqlstate == REFUSED_SQLSTATE:
            raise CopyRefusedError(error.diag.message_primary) from error
        raise


def _load(conn: Connection, body: bytes, label_list: labels.LabelList) -> int:
    with conn.transaction():
        conn.execute("create temporary table catalog_copy_lines (line json not null) on commit drop")
        with conn.cursor() as cur, cur.copy("copy catalog_copy_lines (line) from stdin") as copy:
            for line in gzip.decompress(body).splitlines():
                copy.write_row((line.decode(),))
        conn.execute(LOAD_SQL)
        labels.sync(conn, label_list)
        row = conn.execute("select count(*) from products where listed").fetchone()
    assert row is not None
    listed: int = row[0]
    return listed
