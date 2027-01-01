# API

TypeScript, Hono + @hono/zod-openapi, Kysely, Vitest against a real Postgres. Writes user data only. See [MVP Tech Spec §5](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de).

## Local setup (macOS)

```sh
brew install node@22 postgresql@18
export PATH="/opt/homebrew/opt/node@22/bin:/opt/homebrew/opt/postgresql@18/bin:$PATH"
corepack enable
brew services start postgresql@18
createdb tag_test
pnpm install
```

Or run Postgres 18 with Docker: `docker compose up -d` from the repo root (user and password `postgres`, database `tag`). Then create the schema: see [`db/`](../../db/migrations/README.md).

If `brew services` leaves Postgres stopped (`pg_isready` reports no response), start it directly:
`pg_ctl -D /opt/homebrew/var/postgresql@18 -l /opt/homebrew/var/log/postgresql@18.log start`.

## Commands

Run from `services/api`:

| Command | What it does |
|---|---|
| `pnpm dev` | Serve with reload on `PORT` |
| `pnpm build` / `pnpm start` | Compile to `dist/` / serve the compiled build |
| `pnpm typecheck` | `tsc` over source, scripts and tests |
| `pnpm test` | Vitest against `DATABASE_URL` (default `postgres://localhost:5432/tag_test`) |
| `pnpm openapi:generate` | Write `packages/contract/openapi.yaml` from the routes |
| `pnpm openapi:check` | Exit 1 if `packages/contract/openapi.yaml` is stale |

The two `openapi:*` scripts also run from the repo root. Regenerate and commit the spec whenever a route or schema changes.

## Environment

| Variable | Default | Meaning |
|---|---|---|
| `DATABASE_URL` | required | Postgres connection URL |
| `MIN_APP_VERSION` | `0.0.0` | `MAJOR.MINOR[.PATCH]`; requests with a lower `X-App-Version` get `426`. Empty counts as unset |
| `PORT` | `3000` | HTTP port |
| `RAILWAY_ENVIRONMENT_ID` | set by Railway | With `PRODUCTION_ENVIRONMENT_ID`, decides whether developer-only routes are mounted |
| `PRODUCTION_ENVIRONMENT_ID` | from `.railway/railway.ts` | The production environment's id |
| `DEV_ROUTES` | unset | Off Railway only: `1` mounts developer-only routes. Any other value, or unset, leaves them off |
| `PIPELINE_URL` | from `.railway/railway.ts` | The pipeline worker's private origin, `http://<private domain>:<PORT>`. Tag detail calls its `POST /internal/refresh/{productId}` for a Shopify product not refreshed in the last hour, waiting at most 1.5 s, and queues a `refresh_product` job when that fails. Unset, it only queues the job |
| `BETTER_AUTH_SECRET` | required | At least 32 random characters. On Railway, `.railway/railway.ts` has Railway generate it (`${{secret(48)}}`) once and keep it. Signs session cookies and bearer tokens and encrypts stored provider tokens. Changing it signs everyone out |
| `BETTER_AUTH_URL` | `https://$RAILWAY_PUBLIC_DOMAIN` | The API's public origin. Required off Railway |
| `WEB_ORIGINS` | none | Comma-separated web origins allowed to call the API with cookies (CORS) and to be redirected to after web sign-in |
| `APPLE_BUNDLE_ID` | unset | The iOS app's bundle id. Turns on Sign in with Apple from the app |
| `APPLE_SERVICE_ID` | unset | The Services ID. Turns on Sign in with Apple on web, with the key below |
| `APPLE_TEAM_ID`, `APPLE_KEY_ID`, `APPLE_PRIVATE_KEY` | unset | The Sign in with Apple key (`.p8` PEM text). Signs client secrets for web sign-in and for storing Apple's refresh token |
| `GOOGLE_IOS_CLIENT_ID` | unset | The iOS OAuth client id. Turns on Google sign-in from the app |
| `GOOGLE_WEB_CLIENT_ID`, `GOOGLE_WEB_CLIENT_SECRET` | unset | The web OAuth client. Turns on Google sign-in on web |
| `IMAGES_BUCKET`, `IMAGES_ENDPOINT`, `IMAGES_REGION`, `IMAGES_ACCESS_KEY_ID`, `IMAGES_SECRET_ACCESS_KEY` | from `.railway/railway.ts` | The `images` bucket and a read-write key. All five turn on profile photo uploads; without them `POST /v1/me/photo` answers `503` |

## Sign-in

[Better Auth](https://better-auth.com) serves its own endpoints under `/api/auth` (`src/auth/auth.ts`), per [Tech Spec §5.2](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de). Its tables (`user`, `session`, `account`, `verification`) come from `db/migrations`; user ids are `uuidv7()`.

- **iOS:** `POST /api/auth/sign-in/social` with `{ "provider": "apple" | "google", "idToken": { "token": "<ID token>", "nonce": "<raw nonce>" } }`. Keep the `set-auth-token` response header in the Keychain and send it as `Authorization: Bearer <token>`. After Sign in with Apple, send the authorization code to `POST /v1/me/apple-authorization` so the API can store Apple's refresh token, encrypted, for the revoke on account deletion.
- **Web:** `POST /api/auth/sign-in/social` with `{ "provider", "callbackURL" }` returns the provider's URL; the callback at `/api/auth/callback/<provider>` sets the session cookie and redirects to `callbackURL`, which must be on a `WEB_ORIGINS` origin.
- **Routes:** `requireSession(auth)` (`src/middleware/session.ts`) answers `401` without a session and gives handlers `c.get("user")`. Declare `security: sessionSecurity` and spread `sessionResponses` into the route's responses so `openapi.yaml` shows it.

Tests verify real ID tokens against mocked provider keys (`test/auth.ts`); nothing in the app skips verification.

## Authorization

Every read of Tags, boards and other people's profiles goes through `src/authz.ts`, per [Tech Spec §5.4](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de). Each helper returns a Kysely query to narrow and select from, so the rule runs inside the same query as the read and an unfriend takes effect on the next request.

- `ownTags(db, viewerId)`: the viewer's own Tags list. Owner only.
- `visibleBoards(db, viewerId)`: every board the viewer may see: their own, and friends-visible boards of their friends. Add `.where("boards.owner_id", "=", userId)` for one person's boards.
- `visibleBoardItems(db, viewerId, boardId)`: a board's `board_items` rows (no join, so `selectAll()` and `orderBy("position")` work), only Tags of the board's owner, and none when the viewer may not see the board.
- `friendsBoards(db, viewerId)` and `friendIds(db, viewerId)`: every friends-visible board of every friend, and the friends' ids, for reads that start from all friends at once, such as the feed.
- `findProfileCard(db, viewerId, username)`: the fields anyone signed in may see (`userId`, `username`, `name`, `photoKey`) and the `relation` (`self`, `friend`, `none`).
- `relationTo(db, viewerId, userId)` and `isFriendOf(viewerId, userIdExpression)`: the friendship check, as a value or as a condition for other queries.

Tests for each rule are in `test/authz.test.ts`.

## Routes

Every route is defined with `defineRoute` and registered on a `createRouter()` router (`src/routes/define-route.ts`) under `/v1`. `defineRoute` adds the shared `400` (`BadRequest`: `invalid_app_version` or `invalid_request`) and `426` responses to the spec and throws if a route declares its own; `createRouter` answers request validation failures with the `invalid_request` body. Requests without the header pass through; a header that is not `MAJOR.MINOR[.PATCH]` gets `400`.

### Profile routes

Per [Tech Spec §3 and §5.3](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de). All need a session.

- `GET /v1/me` returns `Me`: `id`, `username` (null until the profile exists), `name` (the Apple or Google name until then), `pronouns`, `photoKey` and `onboardingStep` (`profile`, `phone`, `taste`, `friends`, `done`; `profile` until set).
- `PUT /v1/me/username` sets the username, and on the first call makes the profile. Usernames are 3–20 characters of `a–z 0–9 . _`, case-insensitive; input is trimmed, lowercased and stripped of a leading `@` before checking. They change any time (Q13). `422 username_invalid` or `409 username_taken`, both with up to 3 free `suggestions`. Reserved usernames (`search`, whose profile path is another route) answer as taken here and in the live check.
- `GET /v1/usernames/{username}/available` is the live check: `available`, `reason` (`invalid`, `taken` or null) and `suggestions`. Your own username counts as available. 60 checks a minute per user, counted in memory per replica, then `429` with `Retry-After`.
- `PATCH /v1/me` changes `name` (1–50 characters), `pronouns` (1–30, or null), `photoKey` (or null) and `onboardingStep`. Needs the profile (`409 profile_required`).
- `DELETE /v1/me` deletes the account. For Sign in with Apple users with a stored refresh token, it first revokes the token at Apple once per configured client id: the bundle id and the Services ID, since the token may come from either sign-in. Then it deletes the user row, which cascades to everything else, and then every object under `u/<userId>/` in the images bucket. Deletion goes ahead only when every revoke answers revoked or `invalid_grant`, which means the token was already revoked or has expired. A token that won't decrypt is treated as no token. Missing Apple settings, or any other Apple `4xx` such as `invalid_client`, answer `500 apple_misconfigured`. Apple failing or timing out answers `503 apple_unavailable`. A profile photo with no bucket configured answers `503 photo_unavailable`. All three keep the account. A bucket failure after the row is gone is logged with the user id, and the call still answers `204`.
- `POST /v1/me/photo` with `contentType` (`image/jpeg`, `image/png`, `image/heic`) and the exact `contentLength` (at most 5 MB) returns a `key` (`u/<userId>/<32 hex>`) and a pre-signed `PUT` to `<key>/original` in the images bucket, valid for 10 minutes. The type, size and cache lifetime are signed, so send `headers` as given. After the upload, `PATCH /v1/me` with `photoKey`: the API checks the key is the user's own and `<key>/original` exists (`422 photo_not_found`), then queues a `profile_photo` job. The pipeline worker writes square WebP sizes, and `img` serves them at `/<photoKey>/<96|240|480>.webp`; `original` is never served. Everything a user uploaded is under `u/<userId>/`.

### Friend routes

Per [Product Spec §3](https://linear.app/sahbuilds/document/mvp-product-spec-0932d2131439) and [Tech Spec §5.3](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de). All but the invite lookup need a session. Other people appear as `UserCard` (`id`, `username`, `name`, `photoKey`); friends as `Friend`, which adds `pronouns`. Only profiles past the `profile` onboarding step can be found, send or receive requests, or appear in request lists (`src/friends.ts`, `findableProfile`). Friendship checks and user cards come from `src/authz.ts` (`isFriendOf`, `ProfileCard`).

- `POST /v1/friend-requests` with exactly one of `username`, `userId` or `inviteCode` returns `201` with the new `FriendRequest`, or `200` with yours when it still shows as Requested (pending, or silently declined). `409 profile_required`, `409 already_friends`, `409 request_received` (with their `requestId`), `422 cannot_add_self`, `404 user_not_found`. 30 an hour per user, then `429`.
- `GET /v1/friend-requests` returns `incoming` (pending, to you) and `outgoing` (yours that show as Requested, declined ones included).
- `POST /v1/friend-requests/{id}/accept` (returns the new `friend`) and `…/decline` (silent) work for the recipient while pending; `DELETE /v1/friend-requests/{id}` cancels yours while it shows as Requested. Otherwise `404 request_not_found`.
- `GET /v1/friends` lists friends by name. `DELETE /v1/friends/{userId}` unfriends silently and always answers `204`.
- `GET /v1/users/search?q=` matches username prefixes (case and a leading `@` ignored), up to 20, exact match first, never you. Each result has `connection` (`none`, `requested`, `incoming`, `friend`) and the open `requestId`. 60 a minute per user, then `429`.
- `GET /v1/users/{username}` opens a profile (case and a leading `@` ignored): `connection`, `requestId`, `pronouns` and `boards`. A friend gets pronouns and friends-visible boards, most recently changed first; anyone else gets null and none. Your own username (`self`) returns what a friend would see. `404` for unknown usernames and other people still on Make your profile. 60 a minute per user, then `429`. `search` belongs to the route above, so nobody can take it as a username.
- `POST /v1/invites` returns your invite `code`, made on the first call and the same from then on. The link to share is `<web origin>/i/<code>`. `409 profile_required` until Make your profile is done. 30 a minute per user, then `429`. Codes are 22 random letters and digits (`src/invites.ts`), one row per person in `invites`, deleted with the account.
- `GET /v1/invites/{code}` is public and returns the inviter's `name` and `photoKey`, nothing else. Every code that doesn't work, a deleted account's included, answers the same `404`. 60 a minute per client address, then `429`. The address is the `X-Real-IP` Railway's edge sets; callers without one share a single limit, so a server calling over the private network must pass its visitor's on.

Only the latest request of a pair decides `requested` or `incoming`, so an accepted request that was later unfriended, or a cancelled one, leaves both at `none`. Blocking isn't in MVP (Q7).

### Friends feed routes

Per [Tech Spec §5.5](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de) (Q4, Q5). Both need a session. `src/feed.ts` finds the cards from `friendsBoards` on every read; nothing is stored per viewer but `feed_seen_at`.

- `GET /v1/feed?cursor=&limit=` returns `cards`, `hasFriends` (tells the two empty states apart), `asOf` and `nextCursor`. A card has `kind`, `friend`, `items` (1 to 5 of `tagId`, `product`, `board`), `activityAt` and `unread`; cards are ordered by `activityAt`. `friend` cards are one per friend with their most recently added Tags. `shared_board` cards add the `board` and its `caption`, and show its first Tags.
- **What counts as added:** a Tag counts from when it was added to the friends-visible board where friends could first see it. Filing it on a second one, or moving it to another, changes nothing: the new `board_items` row keeps that `added_at` (`appendToBoards`). A Tag from private boards or from Tags only is new. Tags that became visible because their whole board was shared keep the time they were added and never make the friend card unread: the shared-board card does.
- **Sharing a board again:** `shared_at` stays the first share. A board made private and friends-visible again returns at its old place in the feed, read if the viewer had seen it.
- `POST /v1/feed/seen` with the page's `asOf` sets `feed_seen_at`, never backwards or into the future. `asOf` is 10 seconds before the first page was read, so a Tag still being saved during the read isn't marked seen without being shown; cards from those seconds come back unread once more.
- **Pages:** the cursor carries when the first page was read and the earlier visit. Later pages count only what was visible by then, so new activity doesn't move a card out of the scroll, and they keep their unread dots after the first page is marked seen. Who may see what is still checked on every page. A friend's card can repeat on a later page, such as when its newest Tag is removed mid-scroll: clients drop cards whose `id` they already show.

### Product routes

Both return the `ProductCard` shape (`src/routes/product-card.ts`): `id`, `title`, `brand`, `store`, `priceCents`, `currency`, `image` (key, size, blurhash), `tagged` and `available`.

- `GET /v1/dev/products` lists up to 100 listed seed products for the iOS app's developer-only Explore screen.
- `GET /v1/products/{id}` returns `ProductDetail` for Tag detail: the card plus `extraImages`, `department`, `fitNote`, `outPath` (the View at [store] link, `/v1/out/{id}?s=detail`) and `styleLabel` (null until the viewer has tagged it). Unlisted products stay readable; an unknown id answers `404`.

### Search routes

Per [Tech Spec §5.6](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de) and [Product Spec §4.5](https://linear.app/sahbuilds/document/mvp-product-spec-0932d2131439). All need a session. Queries are in `src/search.ts`.

- **Matching:** listed, available products with their main photo ready only (`isShowable`, the condition Explore uses). Every word of `q` (up to 8) must match `products.search` (full text, `english`: title and brand weight A, store and product type B, visible and hidden label names C) or, for a word fewer than 5 of those products have (`MIN_EXACT_MATCHES`, whatever the filters), `products.search_text` by `pg_trgm` word similarity, so lookalikes show only for typos and rare words. At least one word must be searchable: a query of only stop words (`the`) or punctuation matches nothing. Triggers from `db/migrations` keep both columns current when the pipeline writes products or renames a label or changes its status; nothing in the API or pipeline writes them.
- **Misspellings:** only when a search finds nothing, each word that by itself matches no product search can show is swapped for the closest catalog word and the search runs again (`src/spelling.ts`): 1 edit for 4 or 5 letters, 2 for longer, fewest edits first, then trigram similarity, then the more common word. Words of any brand or store name are never swapped, and a brand written as one word (`jcrew`) becomes its name. Search, count and every page correct the same way. The words come from listed products' `search_text`, kept in memory per replica and reloaded in the background every 10 minutes; nothing is written to the catalog. Popular searches store the corrected query, also for typos that search tolerates without a swap.
- `GET /v1/search?q=&dept=&color=&price=&price_min=&price_max=&sort=&cursor=&limit=` returns `products` (cards with `tagged` for the viewer), `total` and `nextCursor`. `dept` is comma-separated (`men`, `women`, `unisex`; any of). `color` is too, from the pipeline's 13 colors (`searchColors`); a product with no known color never matches it. Price is a preset (`under_50`, `50_100`, `100_200`, `200_plus`) or an inclusive cents range, not both; either leaves out products not priced in US dollars. Sorts: `relevance` (`ts_rank` plus trigram similarity, rounded to 2 decimals, then the viewer's decayed label taste, then id; then at most 3 of one brand in any 10 results, with extra ones moved later while other brands match; products of a brand or store the query names in full, ignoring punctuation and accents, are exempt), `price_asc`, `price_desc`, `newest`. Cursors stop before offset 9999 (`nextCursor` is null from there). A plain search (first page, no filters, default sort) with results counts the normalized query in `search_queries`, at most once per person per query per UTC day, remembered in memory per replica (no user id is stored; queries over 60 characters aren't stored).
- `GET /v1/search/count` takes the same filters and returns `count`, equal to `total`.
- `GET /v1/search/suggestions` returns visible `styles` by name and up to 8 `popular` queries: searched at least 3 times in the last 30 days, not a visible style's name, and still matching a product search can show, checked 4 at a time.
- Search and count share a limit of 120 a minute per user, and suggestions have 60 a minute per user, counted in memory per replica, then `429` with `Retry-After`.

### Taste vector

Per [Tech Spec §6.1](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de). `src/taste.ts` holds the reads and writes, and `src/ranking-config.ts` every coefficient. Taste is personal data: never log it or send it to analytics.

- **Rows:** `user_taste` has one per person per `dim` and `dim_id`. For `label`, `dim_id` is the label's id. For `brand`, it is `products.brand` trimmed and lowercased (`brandDimId`), so ` Acne Studios` and `ACNE STUDIOS` are both `acne studios`. A product with no brand moves labels only.
- **Events:** a new Tag adds `w_event × product_labels.weight` per label and `0.5 × w_event` for the brand, in the Tag's own transaction. `w_event` is 0.8 when `source` is `friend_board`, whether or not a board was picked; otherwise 1.0 with a board and 0.6 for Skip. Deleting a Tag is −0.5. A repeated `POST /v1/tags` (`409 already_tagged`) and moving an existing Tag between boards change nothing.
- **Decay:** `score` is as of `updated_at`. Read it through `decayedScore()`; each event decays the stored score to now before adding.
- **Picks:** `PUT /v1/me/taste` (`replaceTastePicks`) adds `seedScore` as of now for a new pick, on top of the decayed score. A dropped pick takes off only what is left of its own seed, decayed from `taste_picks.created_at`, so what Tags added stays. A kept pick changes nothing. `GET /v1/me/taste` returns the picks still on the onboarding list, and the browse choice. Changing that choice deletes the person's `feed_snapshots`, so an open Explore ranks again.
- **Suggest less like this:** hiding a product (`hideProduct`) adds the negative `taste.suggestLess` weights for each of its styles, categories and its brand, and keeps what it added in `hidden_products.taste`. Undo, or tagging the product, takes off what is left of that, decayed from `hidden_products.created_at`.
- **Locks:** `recordTasteEvent`, `hideProduct`, `unhideProduct` and `PUT /v1/me/taste` take `lockTaste`, one advisory lock per person, always after board and Tag locks.
- **Reads:** `topTaste` returns the strongest labels or brands. The search tie-break uses labels only.

### Explore routes

Per [Tech Spec §6.2–6.3](https://linear.app/sahbuilds/document/mvp-tech-spec-fce968f0f4de). Both need a session. `src/explore.ts` finds, scores and serves, `src/rerank.ts` orders, `src/impressions.ts` logs, and every coefficient is in `src/ranking-config.ts`.

- `GET /v1/explore?cursor=&limit=` returns `products`, `requestId` (the snapshot) and `nextCursor`. Without a cursor it ranks again and stores up to 300 ids in `feed_snapshots`; a cursor continues that snapshot for 30 minutes, then answers `410 feed_expired`. Every page leaves out products that are tagged, hidden, unlisted, unavailable or without a photo at that moment, and later ones fill the page. 60 pages a minute per user, then `429`.
- **Candidates:** up to 800 best matches of the top 12 labels, the 100 newest of the top 5 brands, and at least 100 random others, more when taste matches fewer, 1,000 in all. One brand can be at most 10% of the label matches. Random products are taken a brand at a time, so a large brand gets no more room than a small one until the others run out; with only a few brands the feed still fills.
- **Browse choice:** `profiles.browse_lean` limits all three kinds of candidate, and every served page, to products in a picked department, unisex ones and ones with no department. Null shows everything. It never fades.
- **Score:** `category` is 1 when the product has a category among the top 12 labels, `brand` is the decayed brand taste, `freshness` falls linearly to 0 over 14 days, and `seen` counts the viewer's snapshots that showed it in the last 14 days.
- **Order:** the same data gives the same order. When taste matches run out, the random products past the first 100 fill the feed by score; those 100 are for the exploration cards. Random products are ordered by a hash of the product, the viewer and the last ranking they were served, so exploration changes on refresh. When only over-represented brands are left, the limit of 2 per 10 cards gives way so the feed stays full.
- `PUT /v1/explore/hidden/{productId}` is Suggest less like this: the product leaves the viewer's Explore for good, an open snapshot included. `404` for an unknown product, `409 already_tagged` for one they have tagged. `DELETE` undoes it. Both can be repeated. Tagging the product also clears it.
- **Impressions:** each served card is a row with its `rank` and score `features` as of serving. `POST /v1/impressions` (`requestId`, up to 100 `productIds`; 60 batches a minute per user) adds a row without `features` for each viewed card. Both are logged once per card and snapshot, and only for the viewer's own snapshots.

### Out route

`GET /v1/out/{productId}?s=<surface>` is public and always mounted. It logs a row in `clicks` (the user when a bearer token or session cookie is valid, otherwise null; the product; the surface, `unknown` when `s` is missing or not one of `detail`, `explore`, `search`, `feed`, `friend_board`) and answers `302` to the product's stored store URL. Only an `https` URL is followed: an unknown product or a stored URL that is not `https` answers `404` and logs nothing. Unlisted products still redirect, so existing Tags keep working. If the session lookup or the click insert fails, the error is logged (name and code only) and the redirect still happens.

### Developer-only routes

Both product routes are served without a session, so they are mounted only where `devRoutesEnabled` allows (`src/env.ts`), which fails closed. `GET /v1/products/{id}` moves out of this gate, behind a session, once sign-in exists.

- On Railway: only when `RAILWAY_ENVIRONMENT_ID` and `PRODUCTION_ENVIRONMENT_ID` are both set, non-empty and different, as in PR environments. Production answers `404`.
- Off Railway (no `RAILWAY_ENVIRONMENT_ID`): only with `DEV_ROUTES=1`, e.g. `DEV_ROUTES=1 pnpm dev`.

Anything else, including an empty `RAILWAY_ENVIRONMENT_ID`, leaves them off. They are in `openapi.yaml` so the generated clients have them.

Tests that read catalog tables need a migrated database: run `pnpm --filter @tag/db migrate` against `DATABASE_URL` first.
