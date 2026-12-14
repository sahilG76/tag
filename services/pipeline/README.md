# Pipeline

Python (uv): catalog import, images, LLM labeling, label growth, admin app (Streamlit). Writes catalog and label tables, and `jobs` status, only. See [MVP Tech Spec §4](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

## Services

| Railway service | Command | What it does |
|---|---|---|
| `pipeline-worker` | `tag-pipeline-worker` | Always on. Claims `jobs` rows with `FOR UPDATE SKIP LOCKED` and runs their handler. Serves `GET /health` on `PORT` (private network): 200 while the run loop is making progress, 503 once it has not for 2 minutes. A watchdog exits the process at that point, so Railway restarts it |
| `pipeline-cron` | `tag-pipeline-cron` | Railway cron (07:00 UTC). Enqueues each job kind due today, unless one is already queued or running, then exits |

Both build from [`Dockerfile`](Dockerfile) with the repo root as the build context.

## Jobs

- **Enqueue** from Python with `jobs.enqueue`, or from SQL: `insert into jobs (kind, payload) values ('heartbeat', '{}')`.
- **Handlers** live in `handlers.HANDLERS`, keyed by `kind`. A job with an unknown kind fails at once.
- **Retries:** a handler that raises is retried up to 5 attempts, waiting 30 s, then doubling up to 1 hour. The traceback is stored in `jobs.error`. Raise `PermanentJobError` to fail without retrying.
- **Long jobs:** while a handler runs, the worker renews the job's `locked_at` every 30 s on a second connection.
- **Crashed workers:** a `running` job whose lock is over 15 minutes old is claimed again, counting as an attempt; one already out of attempts is marked failed.
- **Broken connections:** if either connection breaks or a lock renewal fails during a job, or a connection breaks while its result is written, the worker reconnects and then records the job's result (done, or its failure with backoff).
- **Other errors** in the loop (schema missing, a row that does not validate) are logged, and the worker reconnects after 5 s instead of exiting.
- **Hangs:** connections time out after 10 s, use TCP keepalives (a dead peer is noticed in about a minute), and cancel any statement after 5 minutes. If the loop still makes no progress for 2 minutes (no poll, lock renewal or error backoff), the watchdog exits the process with code 1 and Railway's ON_FAILURE policy restarts it.
- **Shutdown:** on SIGTERM the worker finishes its current job. A result that could not be recorded because a connection broke is written once on a fresh connection, or logged at error level if that fails (the job is then reclaimed once stale).
- **Schedules** live in `cron.SCHEDULES`. Today the only one is `heartbeat`, daily.
- **On every deploy** the worker enqueues `worker.STARTUP_JOBS` (today `sync_labels`) as it starts, unless one is already pending, before it starts the watchdog. A database that is unreachable or not migrated yet is logged and skipped.
- **Enqueue once:** `jobs.enqueue_unless_pending` (used by the cron and the startup jobs) only tries its per-kind advisory lock. A caller that finds it held skips, since the holder is enqueuing the same kind.

## Labels

[`src/tag_pipeline/labels.yaml`](src/tag_pipeline/labels.yaml) is the fixed label list: the 43 styles and 8 categories from the onboarding design, in onboarding order, then 4 categories marked `onboarding: false` (Dresses, Swim, Underwear, Accessories) so every product gets exactly one category. Each has a definition written for the labeling model. Edit labels there, by PR.

Every label has a fixed `id`, a UUIDv7 generated once and committed, so a label has the same id in every database and catalog copies line up. Give a new label a fresh id (`uv run python -c "import uuid; print(uuid.uuid7())"`). Never change or reuse an id: a test checks every committed version of the file, and `sync_labels` refuses (without retrying) when the database pairs an id or slug differently.

The `sync_labels` job writes it to the database in one transaction:

- inserts new labels as `visible`, matched by `id`;
- updates an existing label's name, kind and definition, keeping its status;
- replaces `onboarding_labels` with the file's order (styles, then categories), keeping only `visible` labels not marked `onboarding: false`.

Run it by hand with `insert into jobs (kind) values ('sync_labels')`. The seed (`db/seed`) reads the same file.

## Local setup (macOS)

```sh
brew install uv postgresql@18
uv sync
```

Tests create a scratch database per run and migrate it with `pnpm --filter @tag/db migrate`, so run `pnpm install` at the repo root first. Postgres must be 18 (the schema uses `uuidv7()`).

## Commands

Run from `services/pipeline`:

| Command | What it does |
|---|---|
| `uv run ruff check .` / `uv run ruff format .` | Lint / format |
| `uv run mypy` | Strict type check of `src` and `tests` |
| `uv run pytest` | Tests against `DATABASE_URL` (default `postgres://localhost:5432/tag_test?sslmode=disable`) |
| `uv run tag-pipeline-worker` | Run the worker |
| `uv run tag-pipeline-cron` | Enqueue today's jobs once |

`src/tag_pipeline/schema.py` is generated from the migrated schema; regenerate it with `pnpm --filter @tag/db types`.

## Environment

| Variable | Default | Meaning |
|---|---|---|
| `DATABASE_URL` | required | Postgres connection URL |
| `PORT` | `8080` | Worker's internal HTTP port |
