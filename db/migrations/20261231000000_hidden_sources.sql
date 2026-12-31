-- migrate:up
alter table sources add column hidden_at timestamptz;

create view catalog_products as
select
  p.id,
  p.title,
  p.brand,
  p.store_name,
  p.handle,
  p.price_cents,
  p.currency,
  p.department,
  p.fit_note,
  p.colors,
  p.label_ids,
  p.first_seen_at,
  p.refreshed_at,
  p.search,
  p.search_text,
  s.kind as source_kind,
  s.hidden_at is not null as brand_hidden,
  p.listed and s.hidden_at is null as listed,
  p.listed and s.hidden_at is null and p.availability = 'available'
    and p.image_key is not null and p.image_w is not null and p.image_h is not null as showable,
  case when s.hidden_at is null then p.availability else 'unavailable' end as availability,
  case when s.hidden_at is null then p.url end as url,
  case when s.hidden_at is null then p.image_key end as image_key,
  case when s.hidden_at is null then p.image_w end as image_w,
  case when s.hidden_at is null then p.image_h end as image_h,
  case when s.hidden_at is null then p.blurhash end as blurhash
from products p
join sources s on s.id = p.source_id;

create view catalog_product_images as
select i.product_id, i.position, i.key, i.w, i.h
from product_images i
join products p on p.id = i.product_id
join sources s on s.id = p.source_id
where s.hidden_at is null;

-- migrate:down
drop view catalog_product_images;
drop view catalog_products;
alter table sources drop column hidden_at;
