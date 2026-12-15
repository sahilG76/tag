-- migrate:up
alter table products
  add column description text not null default '',
  add column product_type text not null default '',
  add column retailer_tags text[] not null default '{}',
  add column labeled_content_hash text;

create index products_needs_labels on products (first_seen_at)
  where listed and (label_version is null or labeled_content_hash is distinct from content_hash);

create table label_batches (
  id uuid primary key default uuidv7(),
  provider_batch_id text not null unique,
  label_version integer not null,
  items jsonb not null,
  product_count integer not null check (product_count > 0),
  estimated_cost_usd numeric(10, 4) not null,
  status text not null default 'submitted' check (status in ('submitted', 'ended')),
  labeled integer,
  failed integer,
  input_tokens bigint,
  output_tokens bigint,
  cost_usd numeric(10, 4),
  created_at timestamptz not null default now(),
  ended_at timestamptz
);

create index label_batches_created_at on label_batches (created_at);

-- migrate:down
drop table label_batches;
drop index products_needs_labels;
alter table products
  drop column labeled_content_hash,
  drop column retailer_tags,
  drop column product_type,
  drop column description;
