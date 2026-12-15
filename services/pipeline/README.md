# Pipeline

Python (uv): catalog import, images, LLM labeling, label growth, admin app (Streamlit). Writes catalog and label tables, and `jobs` status, only. See [MVP Tech Spec §4](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

## Services

| Railway service | Command | What it does |
|---|---|---|
| `pipeline-worker` | `tag-pipeline-worker` | Always on. Claims `jobs` rows with `FOR UPDATE SKIP LOCKED` and runs their handler. Serves `GET /health` on `PORT` (private network): 200 while the run loop is making progress, 503 once it has not for 2 minutes. A watchdog exits the process at that point, so Railway restarts it |
| `pipeline-cron` | `tag-pipeline-cron` | Railway cron (07:00 UTC). Enqueues each job kind due today and an `import_source` job per active Shopify source, unless one is already queued or running, then exits |
| `admin` | `tag-pipeline-admin` | The admin app (Streamlit) on the public Railway domain, behind Google sign-in and an email allowlist. Health check `GET /_stcore/health` |

All three build from [`Dockerfile`](Dockerfile) with the repo root as the build context.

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
- **Schedules** live in `cron.SCHEDULES`. Today the only one is `heartbeat`, daily. Imports are scheduled per source by `cron.enqueue_imports`.
- **On every deploy** the worker enqueues `worker.STARTUP_JOBS` (today `sync_labels`) as it starts, unless one is already pending, before it starts the watchdog. A database that is unreachable or not migrated yet is logged and skipped.
- **Enqueue once:** `jobs.enqueue_unless_pending` (used by the cron and the startup jobs) only tries its per-kind advisory lock. A caller that finds it held skips, since the holder is enqueuing the same kind.

## Shopify import

The `import_source` job (`{"source_id": …}`), queued nightly by the cron for every active Shopify source and by **Import now** in the admin app. Per [Tech Spec §4.1](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de):

- **Paused sources** are skipped: the status is checked when the job starts and again, under a row lock, when the feed is written. Affiliate sources fail without retrying until their importer exists.
- **Fetch** (`shopify.py`): the store's `/meta.json` for its currency, then `/products.json?limit=250&page=N` until a short page, at most 2 requests per second, with the User-Agent `shopify.USER_AGENT` (names Tag and the repo, no personal contact). Failures retrying won't fix (a 4xx other than 429, a response that isn't the JSON expected, no currency, more than 400 pages, an empty feed) fail the job at once; 429, 5xx and network errors retry.
- **Normalize:** price is the lowest variant price in cents; available when any variant is; department (men, women, unisex) only from whole tags such as `Women` or `gender:men`; photos in the store's order go to `products.source_images` (`[{url, width, height}]`).
- **Validate:** a main image on `https://`, a title, a price above 0 and within `products.price_cents` (integer), and a store. A product with an id whose other fields don't parse is kept with only its id, title and handle, so it fails validation. A product that fails is stored with `listed = false` and counted in the log line.
- **Write** (`catalog.write_feed`, one transaction): upsert on `(source_id, external_id)` with `content_hash`, a SHA-256 over title, description, `source_images` and product type. Price, availability and listing update every run. A department the feed doesn't give keeps its stored value. Image copying and labeling find their work from `content_hash` themselves; the import queues nothing.
- **Missing products:** each run stamps `last_seen_at` on every product it sees and then sets `sources.last_import_at` to the run's time. An available product with `last_seen_at` before the previous run's `last_import_at` has missed two runs in a row and becomes `unavailable`. It turns available again when it's back in the feed. An empty feed fails the job instead of counting as a run.

Run one by hand with `insert into jobs (kind, payload) values ('import_source', '{"source_id": "<id>"}')`.

## Labels

[`src/tag_pipeline/labels.yaml`](src/tag_pipeline/labels.yaml) is the fixed label list: the 43 styles and 8 categories from the onboarding design, in onboarding order, then 4 categories marked `onboarding: false` (Dresses, Swim, Underwear, Accessories) so every product gets exactly one category. Each has a definition written for the labeling model. Edit labels there, by PR.

Every label has a fixed `id`, a UUIDv7 generated once and committed, so a label has the same id in every database and catalog copies line up. Give a new label a fresh id (`uv run python -c "import uuid; print(uuid.uuid7())"`). Never change or reuse an id: a test checks every committed version of the file, and `sync_labels` refuses (without retrying) when the database pairs an id or slug differently.

The `sync_labels` job writes it to the database in one transaction:

- inserts new labels as `visible`, matched by `id`;
- updates an existing label's name, kind and definition, keeping its status;
- replaces `onboarding_labels` with the file's order (styles, then categories), keeping only `visible` labels not marked `onboarding: false`.

Run it by hand with `insert into jobs (kind) values ('sync_labels')`. The seed (`db/seed`) reads the same file.

## Admin app

[`src/tag_pipeline/admin/`](src/tag_pipeline/admin/), pages named as in [`docs/feature-map.md`](../../docs/feature-map.md). Today it has **Sources**: add a Shopify or affiliate source, pause or resume it, keep its permission note, and **Import now**, which enqueues an `import_source` job with `{"source_id": …}` unless one is already queued or running for that source. A paused source can't be imported. The app writes only `sources` and enqueues `jobs`.

**Sign-in:** Streamlit's OIDC login with Google. `tag-pipeline-admin` writes Streamlit's `[auth]` secrets from the environment to `~/.config/tag-admin/secrets.toml` (mode 0600, overwritten on each start), then runs Streamlit. Only a verified Google email on `ADMIN_ALLOWED_EMAILS` gets in; everyone else is refused, and so is everyone while the Google client isn't set. The cookie secret is generated on each start, so a restart signs everyone out.

**Google redirect URIs:** the OAuth client must list `https://<RAILWAY_PUBLIC_DOMAIN>/oauth2callback` for every environment that should allow sign-in (Google takes no wildcards), and `http://localhost:8501/oauth2callback` for local runs.

**Local development without Google:** set `ADMIN_DEV_EMAIL` to an allowlisted email to be signed in as it. It is refused at start whenever `RAILWAY_ENVIRONMENT_ID` is set, which Railway sets in every environment, so it can't run there.

```sh
DATABASE_URL=postgres://localhost:5432/tag?sslmode=disable \
ADMIN_ALLOWED_EMAILS=you@example.com ADMIN_DEV_EMAIL=you@example.com \
uv run tag-pipeline-admin   # http://localhost:8501
```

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
| `uv run tag-pipeline-admin` | Run the admin app |

`src/tag_pipeline/schema.py` is generated from the migrated schema; regenerate it with `pnpm --filter @tag/db types`.

## Environment

| Variable | Default | Meaning |
|---|---|---|
| `DATABASE_URL` | required | Postgres connection URL |
| `PORT` | `8080` (worker), `8501` (admin) | Worker's internal HTTP port; the admin app's port |
| `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET` | none | Admin: the Google OAuth client. Without both, nobody can sign in |
| `ADMIN_ALLOWED_EMAILS` | none | Admin: comma-separated emails allowed in |
| `RAILWAY_PUBLIC_DOMAIN` | set by Railway | Admin: builds the redirect URI; localhost when unset |
| `ADMIN_DEV_EMAIL` | none | Admin, local only: sign in as this email without Google. Refused on Railway |
