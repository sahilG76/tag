-- migrate:up
create table hidden_products (
  user_id uuid not null references "user" ("id") on delete cascade,
  product_id uuid not null references products (id) on delete cascade,
  taste jsonb not null,
  created_at timestamptz not null default now(),
  primary key (user_id, product_id)
);

create index hidden_products_product_id on hidden_products (product_id);

-- migrate:down
drop table hidden_products;
