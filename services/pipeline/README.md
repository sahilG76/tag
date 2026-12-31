# Pipeline

Python (uv): catalog import, images, LLM labeling, label growth, admin app (Streamlit). Writes catalog and label tables, and `jobs` status, only. See [MVP Tech Spec §4](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

## Services

| Railway service | Command | What it does |
|---|---|---|
| `pipeline-worker` | `tag-pipeline-worker` | Always on. Claims `jobs` rows with `FOR UPDATE SKIP LOCKED` and runs their handler. Serves `GET /health` on `PORT` (private network): 200 while the run loop is making progress, 503 once it has not for 2 minutes. Also serves `POST /internal/refresh/{productId}` (Tech Spec §4.5): re-fetches one Shopify product's `/products/<handle>.js` (the `.json` has no availability) and updates its price, availability and `refreshed_at`, answering 200, or 404 for an unknown product, 422 when it can't be refreshed and 502 when the store fails. An answer that doesn't parse writes nothing. A store that answers 429 has its refreshes paused for its `Retry-After`, or 15 minutes without one (in memory, for the whole process): until then the endpoint and the job answer `skipped` without asking it, write nothing and don't retry. The nightly import is never paused. At most 4 run at once; past that it answers 503 and the API queues a job. No database connection is held during the store request. The `refresh_product` job (`{"product_id": …}`, claimed ahead of catalog jobs) does the same unless the product was refreshed after the job was queued. Imports and refreshes share one throttle per store across the process (`shopify.THROTTLES`), so together they stay at 2 requests a second per store. A watchdog exits the process at that point, so Railway restarts it |
| `pipeline-cron` | `tag-pipeline-cron` | Railway cron (07:00 UTC). Enqueues each job kind due today and an `import_source` job per active Shopify source, unless one is already queued or running, then exits |
| `img` | `tag-pipeline-img` | Always on. The read-only image proxy Cloudflare fronts on `img.<domain>` (see [Images](#images)). Health check `GET /health` |
| `admin` | `tag-pipeline-admin` | The admin app (Streamlit) on the public Railway domain, behind Google sign-in and an email allowlist. Health check `GET /_stcore/health` |

All four build from [`Dockerfile`](Dockerfile) with the repo root as the build context.

## Jobs

- **Enqueue** from Python with `jobs.enqueue`, or from SQL: `insert into jobs (kind, payload) values ('heartbeat', '{}')`.
- **Handlers** live in `handlers.HANDLERS`, keyed by `kind`. A job with an unknown kind is released for retry like a failure, so a worker still running an older deploy leaves new kinds for the new one; it fails once out of attempts.
- **Retries:** a handler that raises is retried up to 5 attempts, waiting 30 s, then doubling up to 1 hour. The traceback is stored in `jobs.error`. Raise `PermanentJobError` to fail without retrying.
- **Long jobs:** while a handler runs, the worker renews the job's `locked_at` every 30 s on a second connection.
- **Crashed workers:** a `running` job whose lock is over 15 minutes old is claimed again, counting as an attempt; one already out of attempts is marked failed.
- **Broken connections:** if either connection breaks or a lock renewal fails during a job, or a connection breaks while its result is written, the worker reconnects and then records the job's result (done, or its failure with backoff).
- **Other errors** in the loop (schema missing, a row that does not validate) are logged, and the worker reconnects after 5 s instead of exiting.
- **Hangs:** connections time out after 10 s, use TCP keepalives (a dead peer is noticed in about a minute), and cancel any statement after 5 minutes. If the loop still makes no progress for 2 minutes (no poll, lock renewal or error backoff), the watchdog exits the process with code 1 and Railway's ON_FAILURE policy restarts it.
- **Shutdown:** on SIGTERM the worker finishes its current job. A result that could not be recorded because a connection broke is written once on a fresh connection, or logged at error level if that fails (the job is then reclaimed once stale).
- **Schedules** live in `cron.SCHEDULES`: `heartbeat`, `save_backup` and `prune_images`, daily. Imports are scheduled per source by `cron.enqueue_imports`, then `cron.AFTER_IMPORTS` (`apply_store_cap`, `copy_images`, `sync_hidden_images`, `label_products`, then `save_catalog_copy`) is enqueued after them, so the worker runs those once the imports are done. Outside production only `cron.OUTSIDE_PRODUCTION` (the heartbeat and `load_catalog_copy`) is enqueued.
- **On every deploy** the worker enqueues `worker.STARTUP_JOBS` (today `sync_labels`) as it starts, unless one is already pending, before it starts the watchdog. A database that is unreachable or not migrated yet is logged and skipped.
- **Enqueue once:** `jobs.enqueue_unless_pending` (used by the cron and the startup jobs) only tries its per-kind advisory lock. A caller that finds it held skips, since the holder is enqueuing the same kind.

## Production only

Only the production environment asks stores, downloads photos or pays for labels ([`production.py`](src/tag_pipeline/production.py)). An environment is production when `RAILWAY_ENVIRONMENT_ID` and `PRODUCTION_ENVIRONMENT_ID` are both set and equal; a missing or different value, or running outside Railway, means it isn't.

An environment with `RAILWAY_ENVIRONMENT_ID` but no `PRODUCTION_ENVIRONMENT_ID` is broken, and may be production: the skipped work logs an error and the nightly cron exits with code 1, so the run shows as failed.

- **Clients:** `store_client.open_client` (behind `shopify.client` and `images.client`) and `labeling.client_from_env` are the only ways out, and raise `NotProductionError` anywhere else. Tests pass a fake transport.
- **Jobs:** `import_source`, `copy_images`, `label_products`, `poll_label_batch`, `refresh_product`, `save_catalog_copy` and `save_backup` finish without doing anything. Opening a product answers with the stored data. Each kind of work logs once per process that it is off.
- **Admin:** Import now and bulk add are disabled.

**If production's `PRODUCTION_ENVIRONMENT_ID` is ever missing, its imports and labeling stop** until it is set again.

## Store requests

Every request to a store (imports, refreshes, photo downloads, bulk add's checks) goes through one client, [`store_client.py`](src/tag_pipeline/store_client.py):

- **Checked at every hop:** the first URL and each of at most 5 redirects must be https on port 443. The host must not be internal, and every address it resolves to must be public.
- **Connects to what it checked:** the connection goes to the checked addresses, with no second lookup, while the certificate is still verified against the host's name. Each hop opens its own connection.
- **Capped:** 60 s in all, redirects included, and 30 s per read. Responses are at most 50 MB (25 MB for a photo), counted after decompression.
- **Refusals:** an unsafe URL or an oversized response raises `RefusedRequestError`. That, like too many redirects, fails an import or refresh job without retrying, and skips a photo until the feed changes it. Running out of time is retried like any network error.

## Catalog copy

The `save_catalog_copy` job ([`catalog_copy.py`](src/tag_pipeline/catalog_copy.py)) saves production's product tables as `latest.json.gz` in the private `catalog-copy` bucket every night, for test environments to load.

- **What is in it:** only the tables and columns in `catalog_copy.COPIED`. A new column stays out until it is added there. Nothing about people, no permission notes, label costs, import runs or searches.
- **Personal data:** the job refuses to run if a listed table has a chain of foreign keys to `"user"` or a column named after a user, owner, email or phone. Tests check the same, and that no value from any other table reaches the file.
- **When:** after the imports, the store cap and photo copying. While any of those is queued or running it checks again every 10 minutes, for up to 6 hours. Labels that arrive later are in the next night's copy.
- **Failures:** it is its own job, so it can't fail an import. A failed save, a catalog with no listed products, or one listing fewer than half the products of the last copy leaves the last copy in place, and the job fails with an error. If the catalog really shrank that much, run it by hand with the payload `{"allow_shrink": true}`.
- **Format:** gzipped JSON lines. First `{"format": 1, "created_at": …, "tables": {table: [column]}}`, then `{"table": …, "rows": […]}` with up to 1,000 rows each, in foreign-key order.

Run by hand in production with `insert into jobs (kind) values ('save_catalog_copy')`.

**Loading:** test environments load the copy when they are created or redeployed (the [seed](../../db/seed/README.md)) and once a day after that (the `load_catalog_copy` job, [`catalog_load.py`](src/tag_pipeline/catalog_load.py)). Both run [`load_catalog_copy.sql`](src/tag_pipeline/load_catalog_copy.sql). The job runs only when both environment ids are set and differ, and the SQL refuses any database with import history. A refused copy is a warning in the log, and what is there is kept.

## Backups

The `save_backup` job ([`backups.py`](src/tag_pipeline/backups.py)) dumps production's whole database every night, before the imports, to `postgres/<UTC time>.dump` in the private `backups` bucket.

- **Personal data:** a backup holds everything about people. The bucket is used for nothing else, only `pipeline-worker` has its key, and the job refuses to run if it is the `images` or `catalog-copy` bucket. Logs and errors name only the file, its size, tables and `pg_dump`'s own error lines. Set `BACKUPS_*` only as references to the bucket, never as plain values: PR environments inherit plain values, while a reference gives each one its own bucket.
- **Kept 14 days:** once the new backup is in the bucket at its full size, the job deletes its own files taken 14 or more calendar days ago, going by the time in their name. It never deletes the backup it just saved, or a file it didn't name. A deleted account is therefore gone from backups 14 days later, or later still while backups are failing.
- **Failures:** the job fails with an error, and deletes nothing, when `pg_dump` fails or takes over 30 minutes, when the file is unreadable or lacks a table, when the database has no products, or when the upload fails or is cut short. All but the empty database are retried.
- **Version:** `pg_dump` must be at least the server's major version, so the `Dockerfile` installs client 18. Raise it before upgrading Postgres.

Run by hand in production with `insert into jobs (kind) values ('save_backup')`.

### Restore a backup

Restore into a new, empty database, check it, and only then point anything at it. Never restore over the live one. From `services/pipeline`, with Postgres 18 first on the `PATH` (`export PATH="/opt/homebrew/opt/postgresql@18/bin:$PATH"`):

1. Set `BACKUPS_BUCKET`, `BACKUPS_ENDPOINT`, `BACKUPS_REGION`, `BACKUPS_ACCESS_KEY_ID` and `BACKUPS_SECRET_ACCESS_KEY` in your shell, from the `backups` bucket's Credentials tab in Railway, and `SERVER_URL` to the server to restore to, with no database name (`postgres://user:password@host:5432`).
2. Download the newest backup (or replace `max(…)` with the name of another):

   ```sh
   umask 077
   uv run python - <<'PY'
   from pathlib import Path
   from tag_pipeline.storage import BucketSettings, S3Store
   store = S3Store(BucketSettings.from_env(prefix="BACKUPS"))
   key = max(key for key in store.sizes("postgres/") if key.endswith(".dump"))
   Path("restore.dump").write_bytes(store.get(key) or b"")
   print(key)
   PY
   ```

3. Restore it into an empty database. It is all or nothing: any error leaves the database empty.

   ```sh
   createdb --maintenance-db="$SERVER_URL/postgres" tag_restored
   pg_restore --no-owner --single-transaction --dbname="$SERVER_URL/tag_restored" restore.dump
   ```

4. Check it. This prints every table's row count and a checksum of its contents. Run it on the original too, if it still exists, and compare; rows written after the backup differ.

   ```sh
   psql -XAt "$SERVER_URL/tag_restored" <<'SQL'
   select format('select %L, count(*), sum(hashtextextended(t::text, 0)::numeric) from %I t', tablename, tablename)
   from pg_tables where schemaname = 'public' order by tablename \gexec
   SQL
   ```

5. Delete the download, which is personal data: `rm restore.dump`.

## Shopify import

The `import_source` job (`{"source_id": …}`), queued nightly by the cron for every active Shopify source and by **Import now** in the admin app. Per [Tech Spec §4.1](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de):

- **Paused and hidden sources** are skipped: both are checked when the job starts and again, under a row lock, when the feed is written. Affiliate sources fail without retrying until their importer exists.
- **Fetch** (`shopify.py`): the store's `/meta.json`, then `/products.json?limit=250&page=N`, then `/policies/shipping-policy`, at most 2 requests per second, with the User-Agent `store_client.USER_AGENT` (names Tag and the repo, no personal contact). Failures retrying won't fix (a 4xx other than 429, a [refused request](#store-requests), too many redirects, a response that isn't the JSON expected, no currency, more than 400 pages, an empty feed) fail the job at once; 429, 5xx and network errors retry.
- **Stop early:** Shopify returns `/products.json` most recently published first, so pages are read only until `config.STORE_PRODUCT_CAP` valid, in-stock products were seen, or until a short page, which is a complete read. A read that stops early is partial.
- **Normalize:** price is the lowest variant price in cents; available when any variant is; department (men, women, unisex) only from whole tags such as `Women` or `gender:men`; photos in the store's order go to `products.source_images` (`[{url, width, height}]`).
- **Colors** ([`colors.py`](src/tag_pipeline/colors.py)): `products.colors`, zero or more of our 13 colors (`colors.COLORS`), mapped from the store's color names by word lists, with no model. A product gets the color of its main photo: the one color its variants have, or the variant the feed links to the main photo; else the color at the end of the title; else the tags, when they name a single color. Only when the feed doesn't say which color is shown do the in-stock variants' colors count. Unknown names and metallics stay empty. Colors are rewritten on every import and are not in `content_hash` or `source_images`, so they never cause relabeling or photo copying.
- **Validate:** a main image on `https://`, a title, a price above 0 and within `products.price_cents` (integer), and a store. A product with an id whose other fields don't parse is kept with only its id, title and handle, so it fails validation. A product that fails is stored with `listed = false` and counted as `invalid`; products hidden by the store cap are not.
- **Write** (`catalog.write_feed`, one transaction): upsert on `(source_id, external_id)`, storing the description, product type and store tags for labeling, with `content_hash`, a SHA-256 over title, description, `source_images` and product type. Price, availability and listing update every run. A department the feed doesn't give keeps its stored value; the rules below then fill in or correct the listed products' departments. Image copying and labeling find their work from `content_hash` themselves; the import queues nothing.
- **Departments** ([`departments.py`](src/tag_pipeline/departments.py), run by `catalog.set_departments`): rules with no model, on the source's listed products, after each write and after each labeling batch.
  - **Missing:** what the product names itself: its product type (`Women:Bras`), else its title (`Men's …`), else its URL (`…-mens`). Else, for clothing and shoes only, the store's department: the one at least 90% of its listed clothing with a known department shares (`STORE_SHARE`), when at least 100 are known (`STORE_MIN_KNOWN`). Home, beauty, kids' and pets' products, gift cards, clothing at mixed stores, and accessories anywhere but a women's store, stay without one. Labeling doesn't ask the model for one the rules gave.
  - **Women's, not unisex:** a product not marked men's becomes women's when its title names women and not men, when its product type ends in the store's women's code (Colorful Standard's `/F`), when it is marked both unisex and women's (unless over half of the store's clothing with one department is men's, `MOSTLY_MENS_SHARE`, with the same minimum known), or when it is marked unisex or has no department at a store whose department is women's. The last one includes accessories, but not home, beauty, kids' or pets' products or gift cards.
  - A product marked men's always keeps its departments.
- **Store facts:** each import saves on `sources` what `/meta.json` says (`shop_id`, the Shopify shop id shared by all of a store's domains, `country` and `currency`) and `has_shipping_policy`: true when the page is there, false on a 404. When an answer is missing or can't be told (a refusal, an error, a redirect to another page), the last known value stays. A policy request that fails never fails the import. Each import also logs them as `store <domain>: …`.
- **Missing products:** each run stamps `last_seen_at` on every product it sees. Only a complete read then sets `sources.last_import_at` to the run's time and looks for missing products: an available product with `last_seen_at` before the previous complete read's `last_import_at` has missed two complete reads in a row and becomes `unavailable`. A partial read never marks anything unavailable. It turns available again when it's back in the feed. An empty feed fails the job instead of counting as a run.

- **Runs:** each run that writes its feed adds a row to `import_runs` in the same transaction (`catalog.write_feed`): when it started and finished, and how many products were read (`seen`), dropped for having no id (`dropped`), new, changed, failing validation (`invalid`) and newly unavailable. A paused or failed run adds none; its error stays on the job.

Run one by hand with `insert into jobs (kind, payload) values ('import_source', '{"source_id": "<id>"}')`.

### Store cap

[`store_cap.py`](src/tag_pipeline/store_cap.py). Each store shows at most `config.STORE_PRODUCT_CAP` (300) products. The rest have `listed = false`, which keeps them out of Explore and search and stops labeling and photo copying. They keep their row, labels and photos, so raising the cap brings them back on the next import.

- **Which ones:** tagged products always stay, even over the cap, and take places first. Then in stock, newest first in the feed's order. Sold-out products only fill places left over. A product that fails validation is never listed, tagged or not.
- **On import:** `catalog.write_feed` picks from the products read; then `store_cap.enforce` hides the ones it didn't read, 500 per transaction, so no long lock is held.
- **`apply_store_cap`** (nightly, after the imports): the same for every source, including paused ones and those whose import failed, but not hidden ones, so showing a brand again brings back what showed before. It ranks by last seen, in stock, then newest, and changes nothing when a source is already within the cap.

## Images

Per [Tech Spec §4.2](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de) and [Costs & Guardrails](https://linear.app/sahbuilds/document/costs-and-guardrails-3c8543fb08e6) (C1): fixed sizes only, in the Railway `images` bucket, served through Cloudflare's free CDN.

- **Finding work:** the import only writes `products.source_images`. A listed product needs copying when `images_source` (the `source_images` last copied) differs from `source_images`, which covers new products and changed photos.
- **`copy_images` job** (`images.copy_batch`): up to 100 products in id order, then it enqueues the next batch with `{"after": <last id>}` until a batch comes back short. Each product's main photo becomes WebP at 360, 540, 1080 and 1440 px wide, and its next 3 photos at 540 and 1440 (`product_images`, positions 1–3, never the main photo). No cropping, padding or enlarging: a narrower photo is stored at its own width under each key. `image_w`, `image_h` and the `product_images` sizes are the source's, after EXIF orientation. The main photo also gets a blurhash.
- **Keys:** `p/<sha256 of the source bytes>` in `image_key` and `product_images.key`; each width is `<key>/<width>.webp`. A photo already in the bucket isn't encoded again, and a changed photo gets a new key while the old objects stay.
- **Failures:** a photo that can't be fetched or decoded in a way retrying won't fix (a 4xx other than 429, not an image, over 25 MB or 60 megapixels, not https) is skipped: the product keeps its previous main image and is not retried until the feed changes its photos. A 429, 5xx or network error leaves the product for the next run. A bucket error fails the job, which retries.
- **Retention (`prune_images`, daily):** every key in use is marked used; images unused for 90 days are deleted. `stored_images` records every key before its upload.
- **Serving (`img` service, `img_proxy.py`):** Railway buckets can't be public, so a small proxy reads them with read-only credentials. `GET`/`HEAD` of `/p/<sha256>/<width>.webp` and of profile photo sizes `/u/<user id>/<32 hex>/<96|240|480>.webp` only, query strings ignored, `Cache-Control: public, max-age=31536000, immutable`. A missing profile photo size is a 404 cached for 5 s, since its sizes appear about a second after it is set; any other path, or a missing product image, is a 404 cached for 60 s; a bucket error is an uncached 502. Nothing lists the bucket. Clients load `https://img.<domain>/<key>/<width>.webp`.
- **Hidden brands (`hidden_images.py`):** hiding or showing a brand queues `sync_hidden_images`, which writes the keys only hidden brands use to `hidden/product-images.txt` in the bucket. The nightly run writes it again. `img` reloads it every 60 s and answers those photos with the same 404 as a missing one. While the bucket fails it keeps the last list, and with no list yet it answers 502. No photo is deleted, and `prune_images` still counts them as used. Copies already in Cloudflare's cache or on a device stay until they expire (up to a year) or are purged. So does an older photo a product no longer uses, until `prune_images` deletes it.

Run by hand with `insert into jobs (kind) values ('copy_images')`.

### Profile photos

[`profile_photos.py`](src/tag_pipeline/profile_photos.py). The API presigns each upload (JPEG, PNG or HEIC, decoded with `pillow-heif`) to `u/<user id>/<32 hex>/original`, sets that key without `/original` as `profiles.photo_key`, and queues a `profile_photo` job (`{"key": …}`) in the same transaction.

- **Sizes:** the job writes `<key>/96.webp`, `240.webp` and `480.webp`: the centered square, after EXIF orientation, at exactly that size (a smaller upload is enlarged). Sizes already in the bucket are kept.
- **Skipped** when no profile has the key as its photo any more (replaced, removed, or the account deleted), so nothing is written under a deleted user's prefix.
- **Failures:** a missing upload, or one that isn't a readable image, fails the job without retrying. A bucket error retries.
- **Private until resized:** `img` never serves `original`, and keys carry 128 random bits.
- **Deleting a user's photos:** everything a user uploaded, current photo or not, is under `u/<user id>/`.

## Labels

[`src/tag_pipeline/labels.yaml`](src/tag_pipeline/labels.yaml) is the fixed label list: the 43 styles and 8 categories from the onboarding design, in onboarding order, then 4 categories marked `onboarding: false` (Dresses, Swim, Underwear, Accessories) so every product gets exactly one category. Each has a definition written for the labeling model. Edit labels there, by PR.

Every label has a fixed `id`, a UUIDv7 generated once and committed, so a label has the same id in every database and catalog copies line up. Give a new label a fresh id (`uv run python -c "import uuid; print(uuid.uuid7())"`). Never change or reuse an id: a test checks every committed version of the file, and `sync_labels` refuses (without retrying) when the database pairs an id or slug differently.

The `sync_labels` job writes it to the database in one transaction:

- inserts new labels as `visible`, matched by `id`;
- updates an existing label's name, kind and definition, keeping its status;
- replaces `onboarding_labels` with the file's order (styles, then categories), keeping only `visible` labels not marked `onboarding: false`.

Run it by hand with `insert into jobs (kind) values ('sync_labels')`. The seed (`db/seed`) reads the same file.

## Labeling

[`labeling.py`](src/tag_pipeline/labeling.py), per [Tech Spec §4.3](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de). Claude Haiku (`claude-haiku-5-5`) labels each product from its main photo, title, product type, store tags and description, through the Message Batches API with structured output.

- **What needs labels** is read from state; the import queues nothing. A listed product with a photo needs labels when `label_version` is null, or its `content_hash` differs from `labeled_content_hash` (the hash it was labeled with). Only products imported since the import began storing description, type and tags (`text_imported_at` set) count, so older rows wait for their next import instead of being labeled from empty text. Products in a pending or in-flight batch are skipped.
- **At most 3 tries:** a product is sent at most `MAX_TRIES` (3) times for the same `LABEL_VERSION` and `content_hash`, counted from the `items` of `ended` `label_batches`, so nothing is sent again and again. A failed product waits `RETRY_WAIT` (12 hours), so its tries fall on different nights. After the third it is left alone until its content or the version changes. Batches that never reached Anthropic, requests it didn't run for billing, and failures on its side (expired, canceled, `api_error`, `overloaded_error`, `timeout_error`) aren't tries, though the last kind also waits.
- **Order:** tagged products first, then the rest. Within each, stores take turns, one product per store per turn, so a batch cut to $1 is spread evenly across stores. A store's own order is fewest failures, never labeled, then newest.
- **`label_products`** (queued by the cron after the night's imports, and again after each batch is collected): waits 15 minutes while any `import_source` job is queued or running. Otherwise, unless a batch is pending or in flight, it estimates the cost, keeps as many products as fit `MAX_BATCH_COST_USD` ($1), logs the estimate and sends them. Without `ANTHROPIC_API_KEY` it logs a warning and does nothing.
- **Sending without double billing:** the batch is committed as a `pending` `label_batches` row before the API call. Every request's `custom_id` is `<row id hex>_<index>`, which ties the provider's batch to that row. The batch is sent once with retries off, then marked `submitted` (only while the row is still `pending`) and a `poll_label_batch` job is queued 10 minutes out. If the row was settled meanwhile, the new batch is canceled instead.
  - A refusal for billing or a spend limit stops labeling (see **Out of credit**).
  - Any other 408 or 429 drops the row and the job retries.
  - Any other 4xx drops the row and fails the job without retrying.
  - A timeout or 5xx leaves the row pending, because the batch may exist, and queues `label_products` just after the 15-minute grace period.
  - That run locks pending rows older than 15 minutes (`FOR UPDATE SKIP LOCKED`) and checks them against `batches.list`. A batch is adopted only once it has ended and its first result carries the row's prefix. While a possible match is still processing, the row waits. With no possible match, the row is marked `abandoned`: it cost $0 and its products are picked again. A batch that can't be tied to the row, such as another environment's on a shared key, is never adopted or canceled.
- **Spending** ([Costs & Guardrails](https://linear.app/sahbuilds/document/costs-and-guardrails-3c8543fb08e6)): Anthropic's prepaid credit and limits are the only spending limit; there is no monthly or daily cap here. What keeps a mistake small is $1 a batch by an estimate that errs high (no cache hits, every answer at the output cap), one batch at a time, and at most 3 tries per product. A single product estimated over $1 is refused, without retrying.
- **Out of credit, or over a limit:** Anthropic answers with a 402 `billing_error`, a 429 with `error_code` `enforced_spend_limit_reached` or `contract_spend_limit_reached`, or a 400 `invalid_request_error` that only its message identifies (`SPEND_MESSAGES`: no credit, or the organization's or workspace's own limit). Labeling then logs an error, keeps Anthropic's message in `label_batches.stop_reason`, queues nothing, and tries again on the next nightly run. No product counts as failed:
  - A refused batch is marked `refused`.
  - Requests refused inside an accepted batch are marked `untried` in its `items`; the answers that were paid for are written.
  - A batch that can't be read stays `submitted` and is read on a later night.
- **`poll_label_batch`** (`{"label_batch_id": …}`): while the batch is processing, polls again in 10 minutes. Once it ends, it locks the batch's row and, if the row is still `submitted`, writes every valid answer in one transaction: `product_labels` (styles with their weights, the category at 1.0) replaced with the batch's `label_version`, `products.label_ids` (sorted) kept in step, `fit_note` (at most 60 characters, else null), `department` only while the product has none, and `suggested_style` in `label_suggestions`. The department rules then run on the stores of the labeled products. Styles off the list or with weights outside 0–1 are dropped; a category off the list, an error other than billing, an expiry or an answer that doesn't parse counts as a failure. Tokens used and cost are stored on the batch, with cache writes and reads priced at their own batch rates, and logged with the cost per 1,000 labeled.
- **A batch that labels almost nothing:** when under `MIN_LABELED_SHARE` (20%) of a batch gets labels, whatever the cause, labeling stops until the next nightly run, with the count and most common problem in `stop_reason`. A systematic problem then costs one batch a night, not the whole credit.
- **Relabeling everything** costs about $8 to $25, so bumping `labeling.LABEL_VERSION` alone doesn't do it: new and changed products get the new version, labeled ones keep their labels, and the job logs how many. To relabel them, also set `RELABEL_TO_VERSION` to the new version on `pipeline-worker`. The value has to equal `LABEL_VERSION`, so one left behind never allows the next bump. Changing what `content_hash` covers would relabel everything too; a test pins its value.

## Admin app

[`src/tag_pipeline/admin/`](src/tag_pipeline/admin/), pages named as in [`docs/feature-map.md`](../../docs/feature-map.md):

- **Sources:** add a Shopify or affiliate source, pause or resume it, hide or show the brand, keep its permission note, and **Import now**, which enqueues an `import_source` job with `{"source_id": …}` unless one is already queued or running for that source. A paused source can't be imported.
- **Hide brand** (after a confirmation) sets `sources.hidden_at`, separate from Pause, and **Show brand** clears it. No product row changes, so showing it again restores what showed before. The API reads products only through the `catalog_products` and `catalog_product_images` views: a hidden brand's products are unlisted and unavailable there, with no photo and no store URL. A hidden brand isn't imported, refreshed or labeled, and its photos aren't copied. A label batch sent before it was hidden is still collected.
- **Sources → Bulk add Shopify brands:** paste up to 100 domains or URLs, one per line (scheme, path, query string and `www.` are stripped; repeats dropped). Each new domain's `/products.json?limit=250` (the page size the importer asks for) is checked with the importer's client (`store_client.USER_AGENT`, 10 s timeout, requests to one domain at least `MIN_REQUEST_INTERVAL` apart), with a progress bar. Results per line: **Added**, **Already a source** (any source with that domain, not fetched), **Not Shopify / no feed** (an error, non-JSON or an empty product list), **Locked (password or 401)** (a 401, or a redirect to `/password`), or **Not a domain**. Working stores are added as active Shopify sources named from `/meta.json`'s `name`, else the homepage `<title>`, else the domain, with the permission note `bulk_add.PERMISSION_NOTE`, and each gets an import queued as by **Import now**.
- **Without signing in:** `scripts/catalog-status` prints how each store's latest import went, and `--domains <file>` compares a pasted list. It reads this app's and the worker's production logs with this Mac's own hosting login, so it sees only as far back as those logs are kept. Bulk add logs one line per result for it.
- **Import health:** per source, its last run from `import_runs` (products read, new, changed, failed validation as a count and a %, now unavailable), how many of its products are shown, hidden and labeled (of those shown), its last 7 runs, and its last 5 `import_source` jobs with an error (failed, or waiting to retry) queued since its latest run finished; older errors are hidden once the source has recovered. At the top, the % failing validation across every source's last run: the "products render consistently" success metric. Failed validation counts products stored unlisted plus those dropped for having no id, out of every product in the feed.
- **Labeling:** products labeled and what Anthropic charged this month and in earlier ones, how many products are waiting or in the current batch, and, while labeling is stopped, when and why. The stop clears once a new batch goes out or nothing is waiting. Batches that never reached Anthropic count as $0.
- **Spot-check:** 30 random listed, labeled products, optionally from one brand (source), with **New sample** for another 30. Each card shows the main photo (`https://img.tagapp.style/<image_key>/540.webp`, a placeholder before the photo is copied), title, brand, style labels with their weights (highest first), category, department, fit note and a link to the product page. Read only.

The app writes only `sources` and enqueues `jobs`.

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
| `uv run tag-pipeline-img` | Run the image proxy |

`src/tag_pipeline/schema.py` is generated from the migrated schema; regenerate it with `pnpm --filter @tag/db types`.

## Environment

| Variable | Default | Meaning |
|---|---|---|
| `DATABASE_URL` | required | Postgres connection URL |
| `PORT` | `8080` (worker), `8501` (admin) | Worker's internal HTTP port; the admin app's port |
| `GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET` | none | Admin: the Google OAuth client. Without both, nobody can sign in |
| `ADMIN_ALLOWED_EMAILS` | none | Admin: comma-separated emails allowed in |
| `RAILWAY_PUBLIC_DOMAIN` | set by Railway | Admin: builds the redirect URI; localhost when unset |
| `IMAGES_BUCKET`, `IMAGES_ENDPOINT`, `IMAGES_REGION` | none | Worker and `img`: the `images` bucket, from Railway's `BUCKET`, `ENDPOINT`, `REGION` |
| `IMAGES_ACCESS_KEY_ID`, `IMAGES_SECRET_ACCESS_KEY` | none | Worker: the bucket's read-write credentials. `img`: its read-only credentials |
| `ADMIN_DEV_EMAIL` | none | Admin, local only: sign in as this email without Google. Refused on Railway |
| `RAILWAY_ENVIRONMENT_ID` | set by Railway | With `PRODUCTION_ENVIRONMENT_ID`, decides whether this is production (see [Production only](#production-only)) |
| `PRODUCTION_ENVIRONMENT_ID` | from `.railway/railway.ts` | Worker, cron and admin: the production environment's id |
| `CATALOG_COPY_BUCKET`, `CATALOG_COPY_ENDPOINT`, `CATALOG_COPY_REGION`, `CATALOG_COPY_ACCESS_KEY_ID`, `CATALOG_COPY_SECRET_ACCESS_KEY` | from `.railway/railway.ts` | Worker: the `catalog-copy` bucket and its read-write key |
| `BACKUPS_BUCKET`, `BACKUPS_ENDPOINT`, `BACKUPS_REGION`, `BACKUPS_ACCESS_KEY_ID`, `BACKUPS_SECRET_ACCESS_KEY` | from `.railway/railway.ts` | Worker: the `backups` bucket and its read-write key. Without them `save_backup` fails |
| `CATALOG_COPY_READ_BUCKET`, `CATALOG_COPY_READ_ENDPOINT`, `CATALOG_COPY_READ_REGION`, `CATALOG_COPY_READ_ACCESS_KEY_ID`, `CATALOG_COPY_READ_SECRET_ACCESS_KEY` | none | Worker, in test environments: production's `catalog-copy` bucket and its read-only key. Without them `load_catalog_copy` does nothing |
| `ANTHROPIC_API_KEY` | none | Worker: key from the Anthropic `tag-prod` workspace, for labeling in production. Without it, `label_products` does nothing |
| `RELABEL_TO_VERSION` | none | Worker (the admin app reads the worker's): set to the current `labeling.LABEL_VERSION` to label already labeled products again (see [Labeling](#labeling)) |
