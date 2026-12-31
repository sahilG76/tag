-- migrate:up
alter table sources
  add column shop_id text,
  add column country text,
  add column currency text,
  add column has_shipping_policy boolean;

-- migrate:down
alter table sources
  drop column shop_id,
  drop column country,
  drop column currency,
  drop column has_shipping_policy;
