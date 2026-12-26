-- migrate:up
alter table products add column colors text[] not null default '{}';

create index products_colors on products using gin (colors);

-- migrate:down
drop index products_colors;
alter table products drop column colors;
