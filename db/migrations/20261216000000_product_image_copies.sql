-- migrate:up
alter table products add column images_source jsonb;

create table stored_images (
  key text primary key,
  created_at timestamptz not null default now(),
  last_used_at timestamptz not null default now()
);

-- migrate:down
drop table stored_images;
alter table products drop column images_source;
