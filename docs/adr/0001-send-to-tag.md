# 0001: Send to Tag

**Status:** accepted, 2026-12-31 · [SAH-169](https://linear.app/sahbuilds/issue/SAH-169)

## Problem

Welcome says "Collect products from any store into boards", but people can only save from stores we imported. We want them to send a product link to Tag, so the catalog grows from what they send.

Sahil has decided: one catalog for everyone; two ways in (paste a link, iPhone share menu); a new brand is imported without approval; Shopify only at first; nothing a US buyer would owe import duties on; at most 3 new brands a day.

A send crosses a line we keep today: only the pipeline contacts stores and writes the catalog, and only the API writes people's data.

## Options: who reads the link

| Option | For | Against |
|---|---|---|
| **A. The pipeline worker, through a job (chosen)** | Already the only service that contacts stores, with their speed limits and product parsing. Keeps table ownership | The app waits for a job, a few seconds |
| B. The API | One request | The service holding sign-in and people's data would open links strangers supply. Repeats the Shopify code in TypeScript |
| C. The phone | Stores rarely refuse a phone | Anyone could post a made-up product or price into the catalog everyone sees |

## Decision

The API records the send and queues a `read_link` job. The worker reads the store and writes the product and the outcome to catalog tables. The app asks the API until there is an outcome, then opens the usual save sheet. `POST /v1/tags` stays the only way a Tag is made.

### Where it fits

White boxes and plain arrows exist today. Purple boxes and arrows are new. Add a Tag opens from the + in the header of your own Profile tab.

```mermaid
flowchart TB
  subgraph phone["iPhone app"]
    direction LR
    share["Share to Tag<br/>(share menu)"]
    paste["Add a Tag"]
    boards["Your own<br/>Profile tab"]
    browse["Explore, Search,<br/>Friends feed,<br/>Friend board"]
    detail["Tag detail"]
    save["Save sheet"]
  end

  subgraph api["API: writes people's data"]
    sends["POST /v1/sends<br/>GET /v1/sends/{id}"]
    posttag["POST /v1/tags"]
    reads["GET explore, search,<br/>feed, products"]
  end

  tsends[("sends")]
  ttags[("tags, boards,<br/>board_items")]
  jobs[("jobs<br/>(shared queue)")]
  cron["Nightly cron"]

  subgraph pipe["Pipeline worker: writes the catalog"]
    read["read_link"]
    turn["start_waiting_brands"]
    today["import_source<br/>copy_images<br/>label_products<br/>refresh_product"]
  end

  subgraph admin["Admin app"]
    asent["Sent stores"]
    asources["Sources"]
  end

  subgraph catalog["Catalog tables"]
    treads[("link_reads")]
    tchecks[("store_checks")]
    tsources[("sources")]
    tproducts[("products")]
  end

  stores(["Shopify stores"])

  boards -.->|"+ in its header"| paste
  boards --> detail
  browse --> detail
  detail --> save
  share -.-> sends
  paste -.-> sends
  sends -.->|"product ready"| save
  save --> posttag
  browse --> reads
  posttag --> ttags
  sends -.-> tsends
  sends -.->|"queue"| jobs
  cron --> jobs
  jobs -.-> read
  jobs -.-> turn
  jobs --> today
  turn -.->|"3 a day"| today
  read -.-> stores
  today --> stores
  read -.-> treads
  read -.-> tchecks
  read -.-> tsources
  read -.-> tproducts
  today --> tsources
  today --> tproducts
  asent -.-> tchecks
  asources --> tsources

  classDef now fill:#ffffff,stroke:#57606a,color:#1f2328
  classDef new fill:#ede7ff,stroke:#6b4fd8,stroke-width:2px,stroke-dasharray:6 4,color:#1d1433
  class boards,browse,detail,save,reads,posttag,ttags,jobs,today,tsources,tproducts,asources,cron,stores now
  class paste,share,sends,tsends,read,turn,treads,tchecks,asent new
  linkStyle 0,4,5,6,10,11,13,14,16,17,19,20,21,22,25 stroke:#8b6cf0,stroke-width:2px
```

Not drawn, to keep it readable: the API also reads `link_reads` for the outcome, and `products` for every card.

New tables and columns:

| Where | What | Written by |
|---|---|---|
| `sends` | person, cleaned link, paste or share, job, product when known. Deleted with the account | API |
| `link_reads` | one outcome per job, and the product. No person | Pipeline |
| `store_checks` | one row per store: Shopify or not, duties answer and its evidence, cleared by Sahil or not | Pipeline and admin |
| `sources` | `origin` (admin or send), `shop_id`, `import_queued_at` (empty while waiting for a turn) | Pipeline and admin |

### The flow of one link

```mermaid
flowchart TB
  start(["Paste a link, or share a page to Tag"]) --> limit{"Over the person's<br/>daily limit?"}
  limit -->|yes| s0["Stop: come back tomorrow"]
  limit -->|no| off{"Store paused<br/>or hidden by us?"}
  off -->|yes| s2["Stop: not available on Tag"]
  off -->|no| known{"Product in the catalog<br/>and in stock?"}
  known -->|yes| have["Already in the catalog:<br/>nothing to read"]
  known -->|no| job["Queue read_link.<br/>The app shows Reading…"]
  job --> safe{"Public https<br/>address?"}
  safe -->|no| s1["Stop: that link can't be opened"]
  safe -->|yes| answer{"Does the store<br/>answer?"}
  answer -->|"timeout, 429, 5xx"| s3["Stop: store is down or busy.<br/>Try again"]
  answer -->|"401, 403"| s4["Stop: the store doesn't<br/>let Tag read it"]
  answer -->|yes| shopify{"Shopify?"}
  shopify -->|no| s5["Stop: only Shopify<br/>stores for now"]
  shopify -->|yes| page{"A product page?"}
  page -->|no| s6["Stop: open the product,<br/>then send that link"]
  page -->|yes| duties{"New store: duty-free for<br/>US orders confirmed?"}
  duties -->|no| s7["Stop: can't confirm duties.<br/>Listed in Sent stores for Sahil"]
  duties -->|"yes, or already a source"| valid{"Photo, title, price,<br/>in stock?"}
  valid -->|no| s8["Stop: sold out, or<br/>couldn't read it properly"]
  valid -->|yes| write["Write the product, copy its<br/>photos. New brand: also start<br/>the brand import below"]
  write --> sheet
  have --> sheet["Save sheet: pick boards"]
  sheet --> done(["Saved Tag"])

  classDef stop fill:#ffe3e0,stroke:#b3261e,color:#410e0b
  classDef good fill:#dff3e0,stroke:#2e7d32,color:#0f2e12
  class s0,s1,s2,s3,s4,s5,s6,s7,s8 stop
  class sheet,done,have good
```

Every stop saves nothing. Each is recorded with its store, so we can see which stores people want. The worker checks for a paused or hidden store again after any redirect. If the person already saved the product, the save sheet opens on their boards, as it does today.

### The brand import

```mermaid
flowchart TB
  sent["A sent product from a new store is written"] --> row["Add the store to sources:<br/>origin = send, waiting"]
  row --> step{"Fewer than 3 sent brands<br/>started today (UTC)?"}
  night["Nightly cron, 07:00 UTC"] --> step
  step -->|no| wait["Keep waiting.<br/>The sent product is already<br/>in the catalog"]
  wait -.->|next night| night
  step -->|yes| next["Start the brand that has<br/>waited longest"]
  next --> imp["import_source: newest products,<br/>300 shown at most"]
  imp --> ph["copy_images, right after"]
  ph --> show["In Explore and search"]
  ph --> lab["label_products, that night"]
  lab --> credit{"Labeling credit left?"}
  credit -->|yes| labeled["Labeled: ranks by taste"]
  credit -->|no| later["Stays unlabeled until<br/>there is credit"]
```

The step that starts a brand counts and starts it in one locked transaction, so two sends at once can't both take the last place. Brands added in admin don't use a place.

## Technical questions, settled

**Safety.** The importer's client follows redirects without checking where they lead ([shopify.py](../../services/pipeline/src/tag_pipeline/shopify.py#L203-L222)). Photo downloads already check every hop ([images.py](../../services/pipeline/src/tag_pipeline/images.py#L179-L235)). We move that check into one shared client and use it for every store request, because a sent store is contacted again by imports and refreshes. It allows https on port 443 only, refuses private and internal addresses at each of at most 5 redirects, connects to the exact address it checked (today a second lookup could return a different one), and caps time and response size.

**Who writes what.** As in the table above. The API adds the job id to its `sends` row, the pipeline writes `link_reads` under that same id, and the API reads it. Neither writes the other's tables. The API strips the link to its host and path before storing it, so tracking codes are never kept.

**Duplicates.** A product is already unique per store and store product id, and a store by its domain ([base schema](../../db/migrations/20261213000000_base_schema.sql#L103), [unique domain](../../db/migrations/20261219000001_sources_domain_unique.sql)).
- The link is reduced to store and product name: `www.`, country folders, collections, color choices and tracking codes don't matter.
- A store with several domains is recognized by its Shopify shop id, saved on `sources`. The nightly import fills it in for existing stores before sending is switched on.
- The same item at two different stores stays two products, as today.

**Reading a product.** The importer's format comes from `/products/<handle>.json`, and stock from `/products/<handle>.js`, because the first has no availability ([pipeline README](../../services/pipeline/README.md)). Both go through the importer's own `normalize` ([shopify.py](../../services/pipeline/src/tag_pipeline/shopify.py#L408)), so the next import should see the same product and not pay to label it twice. A price or photo that fails the importer's checks is never shown.

**Speed.** `read_link` gets its own worker loop, so a slow store can't hold up refreshes or profile photos, and gives up after 20 seconds. It doesn't retry by itself: the person is waiting and has Try again. It copies the product's photos itself, since photos are otherwise only copied at night ([cron.py](../../services/pipeline/src/tag_pipeline/cron.py#L38-L44)).

**Blocked by stores.** The phone does not read pages in this version, for the reason under option C. We record every refusal. If refusals turn out to be common, a phone-read product could be shown only to the person who sent it.

**Testing.** Outside production the worker refuses to contact stores ([production.py](../../services/pipeline/src/tag_pipeline/production.py#L62)) and would skip the job, leaving the app waiting. So there `read_link` answers from saved pages for made-up stores, one per outcome above. Tests, PR environments and the simulator all use them. Real stores are only tried in production, by Sahil, from a short list.

**Share menu on a free Apple ID.** Should work. The extension needs the app's sign-in, which means sharing the Keychain, and [Apple's table](https://developer.apple.com/help/account/reference/supported-capabilities-ios/) allows Keychain sharing and App groups on a free account. It uses one more of the 10 app ids a free account gets, and expires after 7 days like the app. We prove it on Sahil's phone with an empty extension before building the rest.

**Old app versions.** The app's API client rejects save sources it doesn't know. So `POST /v1/tags` accepts the new source `send`, while the Tags list keeps returning `detail` for those; nothing in the app reads that field. Send outcomes are plain text with their message included, so we can change wording or add an outcome without an app update.

## Duties checks

They run once per new store, before anything is added. Existing sources skip them.

| Answer | When | Result |
|---|---|---|
| **Confirmed** | Store country is US, currency is USD, **and** its shipping policy treats US orders as domestic, with no sign they ship from abroad | Add |
| **Confirmed** | Its policy says duties are included for US orders, wherever it ships from | Add |
| **Owed** | Its policy says US buyers may pay duties or customs | Block |
| **Can't tell** | Anything else, including no policy page | Block |

- The policy is read with word rules, not a language model, so it costs nothing and every answer can show the sentence behind it.
- Both blocks list the store in **Sent stores**, with the evidence. When Sahil clears one, the next send from it works; people have to send again.
- A blocked store isn't asked again for 30 days, unless cleared.
- One setting, `REQUIRE_DUTY_FREE_US` in [config.py](../../services/pipeline/src/tag_pipeline/config.py), lifts the rule. The checks still run and are recorded, so it can be switched back on.

## Limits

- **New brands:** 3 a day across the app. 3 × 300 products × $0.30 per 1,000 × 30 days is about **$8.10 a month** at most, for labeling.
- **Per person:** 30 sends a day, counted in the database so a restart doesn't reset it.
- **Per store:** the existing 2 requests a second, shared with imports and refreshes.

## Consequences

- Sent products and brands appear for everyone, unreviewed. Hiding a brand ([SAH-167](https://linear.app/sahbuilds/issue/SAH-167)) shipped first, so we can take one down.
- Expect many "can't tell" answers early on. Sent stores shows how many.
- A sent color opens the product's main photo, not that color.
- Custom storefronts that hide Shopify's standard pages are turned away as not Shopify.
- The three numbers we want to learn come from `sends`, `link_reads` and the Tag source `send`.
- The specs in Linear need edits: the Product Spec lists "manual URL pasting" as out of scope, and Costs & Guardrails still says $5 for labeling.

## Decided by Sahil

1. **A US address, US dollars and a policy that treats US orders as domestic are enough proof.** A US brand could still ship from abroad without saying so, but asking for more would block most stores.
2. **Add a Tag opens from the + on your own Profile.** The + opens a menu. Its first item is always Add a Tag, with the subtitle "Paste a link from a store". The second is New board on Boards, and Find in Explore on Tags. The empty profile also has "Add a Tag from a link" under Start a board.
3. **The share menu waits while the product is read, then shows the board picker.** If it's closed early, Tag offers the product next time it opens. Nothing is saved without the person.
4. **Something sold out can't be saved,** as today, and a message says so.
5. **30 sends a day per person.** It only stops abuse.
6. **3 new brands a day, checked again after two weeks.** They could use $8.10 of the $10 labeling budget, leaving about $2 for nightly imports. When credit runs out, sending still works and new products wait for labels.
7. **Wording for the other messages.** Sahil's own wording for non-Shopify stores is used as written.
   - Duties: "We couldn't confirm that US orders from this store arrive without import duties, so we can't add it yet."
   - Down or busy: "This store isn't answering right now." with Try again.
   - Refused: "This store doesn't let Tag read its products."
   - Not a product: "Open the product you want, then send that link."
   - Sold out: "This is sold out, so it can't be saved right now."

## Not verified

No store was contacted for this record. To confirm in production, in issue 2 below:

- `/meta.json` gives a store's country and shop id. Our code only reads its currency and name, and Shopify doesn't document the page.
- `/products/<handle>.json` matches the import feed closely enough that a product isn't labeled twice.
- Shipping policies are at `/policies/shipping-policy` and readable by word rules.
- How often stores refuse our server, and how long a read takes.
- `.js` prices are in the [visitor's currency](https://shopify.dev/docs/api/ajax/reference/product), so we don't use them. Whether `.json` prices are always in the store's own currency is untested.
- A share extension on a free Apple ID: Apple's table allows what it needs, but none has been built.

## Proposed issues, in build order

| # | Issue | Needs |
|---|---|---|
| 1 | Hide a brand everywhere ([SAH-167](https://linear.app/sahbuilds/issue/SAH-167), done) | — |
| 2 | [SAH-173](https://linear.app/sahbuilds/issue/SAH-173): one safe client for every store request; save each store's shop id on import; record what `/meta.json` and the policy page return for stores we already have | — |
| 3 | `read_link`: tables, reading a product, outcomes, saved pages for tests | 2 |
| 4 | Duties checks, their switch, and Sent stores in admin | 3 |
| 5 | Sends in the API: record, daily limit, outcome, save source `send` | 3 |
| 6 | Add a Tag in the app | 5 |
| 7 | Brand import after a send, 3 a day | 4 |
| 8 | Share to Tag: empty extension on Sahil's phone first ([SAH-174](https://linear.app/sahbuilds/issue/SAH-174)), then the rest | 6 |

2 and the empty extension in 8 can run together. Sending stays off in production until 4 and 7 are done.
