-- migrate:up
create extension if not exists pg_trgm;

alter table products add column search_text text;

create function product_search_label_names(label_ids uuid[]) returns text
language sql stable as $$
  select coalesce(string_agg(name, ' ' order by name), '')
  from labels
  where id = any(label_ids) and status in ('visible', 'hidden')
$$;

create function product_search_vector(
  title text, brand text, store_name text, product_type text, label_ids uuid[]
) returns tsvector
language sql stable as $$
  select setweight(to_tsvector('english', title || ' ' || coalesce(brand, '')), 'A')
      || setweight(to_tsvector('english', store_name || ' ' || product_type), 'B')
      || setweight(to_tsvector('english', product_search_label_names(label_ids)), 'C')
$$;

create function product_search_text(
  title text, brand text, store_name text, product_type text, label_ids uuid[]
) returns text
language sql stable as $$
  select concat_ws(' ', title, brand, store_name, nullif(product_type, ''),
                   nullif(product_search_label_names(label_ids), ''))
$$;

create function products_set_search() returns trigger
language plpgsql as $$
begin
  new.search := product_search_vector(new.title, new.brand, new.store_name, new.product_type, new.label_ids);
  new.search_text := product_search_text(new.title, new.brand, new.store_name, new.product_type, new.label_ids);
  return new;
end
$$;

create trigger products_search_insert
before insert on products
for each row execute function products_set_search();

create trigger products_search_update
before update of title, brand, store_name, product_type, label_ids on products
for each row
when (
  old.title is distinct from new.title
  or old.brand is distinct from new.brand
  or old.store_name is distinct from new.store_name
  or old.product_type is distinct from new.product_type
  or old.label_ids is distinct from new.label_ids
)
execute function products_set_search();

create function labels_refresh_product_search() returns trigger
language plpgsql as $$
begin
  update products
  set search = product_search_vector(title, brand, store_name, product_type, label_ids),
      search_text = product_search_text(title, brand, store_name, product_type, label_ids)
  where label_ids @> array[new.id];
  return null;
end
$$;

create trigger labels_search_update
after update of name, status on labels
for each row
when (old.name is distinct from new.name or old.status is distinct from new.status)
execute function labels_refresh_product_search();

update products
set search = product_search_vector(title, brand, store_name, product_type, label_ids),
    search_text = product_search_text(title, brand, store_name, product_type, label_ids);

create index products_search_text_trgm on products using gin (search_text gin_trgm_ops);

create table search_queries (
  query text not null check (char_length(query) between 1 and 60),
  day timestamptz not null check (day = date_trunc('day', day, 'UTC')),
  searches integer not null default 1 check (searches > 0),
  primary key (query, day)
);

create index search_queries_day on search_queries (day);

-- migrate:down
drop table search_queries;
drop index products_search_text_trgm;
drop trigger labels_search_update on labels;
drop function labels_refresh_product_search();
drop trigger products_search_update on products;
drop trigger products_search_insert on products;
drop function products_set_search();
drop function product_search_text(text, text, text, text, uuid[]);
drop function product_search_vector(text, text, text, text, uuid[]);
drop function product_search_label_names(uuid[]);
alter table products drop column search_text;
update products set search = null;
drop extension if exists pg_trgm;
