-- migrate:up
create table invites (
  user_id uuid primary key references "user" ("id") on delete cascade,
  code text not null unique,
  created_at timestamptz not null default now()
);

-- migrate:down
drop table invites;
