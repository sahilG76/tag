-- migrate:up
alter table products add column source_images jsonb not null default '[]';

-- migrate:down
alter table products drop column source_images;
