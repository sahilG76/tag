"""Loads the catalog copy into a test environment's database, once a day.

`load_catalog_copy.sql` does the work, and the seed (`db/seed`) runs the same file when an environment is
created. It updates products in place by id, so Tags and boards keep pointing at them, and never writes a user
table. A product gone from the copy is deleted, or only unlisted when someone tagged it.
"""

import gzip
import logging
from importlib.resources import files

from psycopg import Connection

log = logging.getLogger(__name__)

JOB_KIND = "load_catalog_copy"
LOAD_SQL = (files("tag_pipeline") / "load_catalog_copy.sql").read_bytes()


def load(conn: Connection, body: bytes) -> int:
    """Load a copy in one transaction; on any error the catalog stays as it was.

    Args:
        conn: Database connection in autocommit mode.
        body: The file `catalog_copy.build` made.

    Returns:
        How many products are listed afterwards.

    Raises:
        psycopg.errors.RaiseException: The database has import history, as production does, or the copy has no
            listed products or an unknown format.
    """
    with conn.transaction():
        conn.execute("create temporary table catalog_copy_lines (line json not null) on commit drop")
        with conn.cursor() as cur, cur.copy("copy catalog_copy_lines (line) from stdin") as copy:
            for line in gzip.decompress(body).splitlines():
                copy.write_row((line.decode(),))
        conn.execute(LOAD_SQL)
        row = conn.execute("select count(*) from products where listed").fetchone()
    assert row is not None
    listed: int = row[0]
    return listed
