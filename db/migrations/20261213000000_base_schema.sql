-- migrate:up
create extension if not exists citext;

create table profiles (
  user_id uuid primary key,
  username citext not null unique check (username::text ~ '^[a-z0-9._]{3,20}$'),
  name text not null,
  pronouns text,
  photo_key text,
  browse_lean text[],
  username_changed_at timestamptz,
  feed_seen_at timestamptz,
  onboarding_step text
);

create table phone_hashes (
  user_id uuid primary key,
  hash bytea not null unique
);

create table friend_requests (
  id uuid primary key default uuidv7(),
  from_id uuid not null,
  to_id uuid not null,
  status text not null default 'pending' check (status in ('pending', 'accepted', 'declined', 'cancelled')),
  created_at timestamptz not null default now(),
  resolved_at timestamptz,
  check (from_id <> to_id)
);

create unique index friend_requests_one_open_per_pair
  on friend_requests (least(from_id, to_id), greatest(from_id, to_id))
  where status = 'pending';
create index friend_requests_to_id on friend_requests (to_id) where status = 'pending';

create table friendships (
  user_a uuid not null,
  user_b uuid not null,
  created_at timestamptz not null default now(),
  primary key (user_a, user_b),
  check (user_a < user_b)
);

create index friendships_user_b on friendships (user_b);

create table blocks (
  blocker_id uuid not null,
  blocked_id uuid not null,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);

create index blocks_blocked_id on blocks (blocked_id);

create table push_tokens (
  token text primary key,
  user_id uuid not null,
  env text not null check (env in ('sandbox', 'production')),
  updated_at timestamptz not null default now()
);

create index push_tokens_user_id on push_tokens (user_id);

create table sources (
  id uuid primary key default uuidv7(),
  kind text not null check (kind in ('shopify', 'affiliate')),
  name text not null,
  domain text not null,
  feed_url text,
  status text not null default 'active' check (status in ('active', 'paused')),
  permission_note text,
  last_import_at timestamptz
);

create table labels (
  id uuid primary key default uuidv7(),
  slug text not null unique,
  name text not null,
  kind text not null check (kind in ('style', 'category')),
  definition text,
  status text not null default 'proposed' check (status in ('proposed', 'hidden', 'visible', 'merged', 'retired')),
  merged_into uuid references labels (id),
  created_at timestamptz not null default now()
);

create table products (
  id uuid primary key default uuidv7(),
  source_id uuid not null references sources (id),
  external_id text not null,
  handle text,
  title text not null,
  brand text,
  store_name text not null,
  url text not null,
  price_cents integer check (price_cents >= 0),
  currency text not null,
  department text[] not null default '{}',
  fit_note text,
  availability text not null default 'available' check (availability in ('available', 'unavailable')),
  listed boolean not null default true,
  image_key text,
  image_w integer,
  image_h integer,
  blurhash text,
  content_hash text,
  label_version integer,
  label_ids uuid[] not null default '{}',
  first_seen_at timestamptz not null default now(),
  last_seen_at timestamptz not null default now(),
  refreshed_at timestamptz,
  search tsvector,
  unique (source_id, external_id)
);

create index products_label_ids on products using gin (label_ids);
create index products_search on products using gin (search);

create table product_images (
  product_id uuid not null references products (id) on delete cascade,
  position integer not null,
  key text not null,
  w integer not null,
  h integer not null,
  primary key (product_id, position)
);

create table onboarding_labels (
  position integer primary key,
  label_id uuid not null unique references labels (id)
);

create table product_labels (
  product_id uuid not null references products (id) on delete cascade,
  label_id uuid not null references labels (id),
  weight real not null check (weight >= 0 and weight <= 1),
  label_version integer not null,
  primary key (product_id, label_id)
);

create index product_labels_label_id on product_labels (label_id);

create table label_candidates (
  id uuid primary key default uuidv7(),
  name text not null,
  definition text,
  product_count integer not null default 0,
  brand_count integer not null default 0,
  overlap_label_id uuid references labels (id),
  overlap_score real,
  status text not null default 'open' check (status in ('open', 'approved', 'rejected', 'merged')),
  sample_product_ids uuid[] not null default '{}'
);

create table label_suggestions (
  id uuid primary key default uuidv7(),
  product_id uuid not null references products (id) on delete cascade,
  text text not null,
  candidate_id uuid references label_candidates (id),
  created_at timestamptz not null default now()
);

create table tags (
  id uuid primary key default uuidv7(),
  user_id uuid not null,
  product_id uuid not null references products (id),
  source text not null check (source in ('explore', 'search', 'feed', 'friend_board', 'detail')),
  source_ref text,
  price_cents_at_save integer,
  created_at timestamptz not null default now(),
  unique (user_id, product_id)
);

create index tags_product_id on tags (product_id);

create table boards (
  id uuid primary key default uuidv7(),
  owner_id uuid not null,
  name text not null,
  visibility text not null default 'private' check (visibility in ('private', 'friends')),
  position text not null,
  shared_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index boards_owner_id on boards (owner_id);

create table board_items (
  board_id uuid not null references boards (id) on delete cascade,
  tag_id uuid not null references tags (id) on delete cascade,
  position text not null,
  added_at timestamptz not null default now(),
  primary key (board_id, tag_id)
);

create index board_items_tag_id on board_items (tag_id);

create table taste_picks (
  user_id uuid not null,
  label_id uuid not null references labels (id),
  created_at timestamptz not null default now(),
  primary key (user_id, label_id)
);

create table user_taste (
  user_id uuid not null,
  dim text not null check (dim in ('label', 'brand')),
  dim_id text not null,
  score real not null,
  updated_at timestamptz not null default now(),
  primary key (user_id, dim, dim_id)
);

create table impressions (
  user_id uuid not null,
  product_id uuid not null,
  surface text not null,
  request_id uuid,
  rank integer,
  features jsonb,
  shown_at timestamptz not null default now()
) partition by range (shown_at);

create table impressions_default partition of impressions default;
create index impressions_user_id_shown_at on impressions (user_id, shown_at);

create table clicks (
  user_id uuid not null,
  product_id uuid not null,
  surface text not null,
  at timestamptz not null default now()
);

create index clicks_user_id_at on clicks (user_id, at);

create table feed_snapshots (
  id uuid primary key default uuidv7(),
  user_id uuid not null,
  product_ids uuid[] not null,
  created_at timestamptz not null default now()
);

create index feed_snapshots_user_id on feed_snapshots (user_id, created_at);

create table jobs (
  id uuid primary key default uuidv7(),
  kind text not null,
  payload jsonb not null default '{}',
  status text not null default 'queued' check (status in ('queued', 'running', 'done', 'failed')),
  run_after timestamptz not null default now(),
  attempts integer not null default 0,
  locked_at timestamptz,
  error text,
  created_at timestamptz not null default now()
);

create index jobs_queued on jobs (run_after) where status = 'queued';

-- migrate:down
drop table jobs;
drop table feed_snapshots;
drop table clicks;
drop table impressions;
drop table user_taste;
drop table taste_picks;
drop table board_items;
drop table boards;
drop table tags;
drop table label_suggestions;
drop table label_candidates;
drop table product_labels;
drop table onboarding_labels;
drop table product_images;
drop table products;
drop table labels;
drop table sources;
drop table push_tokens;
drop table blocks;
drop table friendships;
drop table friend_requests;
drop table phone_hashes;
drop table profiles;
drop extension if exists citext;
