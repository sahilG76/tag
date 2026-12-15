-- migrate:up
create table "user" (
  "id" uuid primary key default uuidv7(),
  "name" text not null,
  "email" text not null unique,
  "emailVerified" boolean not null,
  "image" text,
  "createdAt" timestamptz not null default now(),
  "updatedAt" timestamptz not null default now()
);

create table "session" (
  "id" uuid primary key default uuidv7(),
  "expiresAt" timestamptz not null,
  "token" text not null unique,
  "createdAt" timestamptz not null default now(),
  "updatedAt" timestamptz not null,
  "ipAddress" text,
  "userAgent" text,
  "userId" uuid not null references "user" ("id") on delete cascade
);

create index "session_userId_idx" on "session" ("userId");

create table "account" (
  "id" uuid primary key default uuidv7(),
  "accountId" text not null,
  "providerId" text not null,
  "userId" uuid not null references "user" ("id") on delete cascade,
  "accessToken" text,
  "refreshToken" text,
  "idToken" text,
  "accessTokenExpiresAt" timestamptz,
  "refreshTokenExpiresAt" timestamptz,
  "scope" text,
  "password" text,
  "createdAt" timestamptz not null default now(),
  "updatedAt" timestamptz not null,
  unique ("providerId", "accountId")
);

create index "account_userId_idx" on "account" ("userId");

create table "verification" (
  "id" uuid primary key default uuidv7(),
  "identifier" text not null,
  "value" text not null,
  "expiresAt" timestamptz not null,
  "createdAt" timestamptz not null default now(),
  "updatedAt" timestamptz not null default now()
);

create index "verification_identifier_idx" on "verification" ("identifier");

insert into "user" ("id", "name", "email", "emailVerified")
select referenced.id, coalesce(profiles.name, ''), referenced.id || '@users.invalid', false
from (
  select user_id as id from profiles
  union select user_id from phone_hashes
  union select from_id from friend_requests
  union select to_id from friend_requests
  union select user_a from friendships
  union select user_b from friendships
  union select user_id from push_tokens
  union select user_id from tags
  union select owner_id from boards
  union select user_id from taste_picks
  union select user_id from user_taste
  union select user_id from impressions
  union select user_id from clicks
  union select user_id from feed_snapshots
) as referenced
left join profiles on profiles.user_id = referenced.id;

alter table profiles add foreign key (user_id) references "user" ("id") on delete cascade;
alter table phone_hashes add foreign key (user_id) references "user" ("id") on delete cascade;
alter table friend_requests add foreign key (from_id) references "user" ("id") on delete cascade;
alter table friend_requests add foreign key (to_id) references "user" ("id") on delete cascade;
alter table friendships add foreign key (user_a) references "user" ("id") on delete cascade;
alter table friendships add foreign key (user_b) references "user" ("id") on delete cascade;
alter table push_tokens add foreign key (user_id) references "user" ("id") on delete cascade;
alter table tags add foreign key (user_id) references "user" ("id") on delete cascade;
alter table boards add foreign key (owner_id) references "user" ("id") on delete cascade;
alter table taste_picks add foreign key (user_id) references "user" ("id") on delete cascade;
alter table user_taste add foreign key (user_id) references "user" ("id") on delete cascade;
alter table impressions add foreign key (user_id) references "user" ("id") on delete cascade;
alter table clicks add foreign key (user_id) references "user" ("id") on delete cascade;
alter table feed_snapshots add foreign key (user_id) references "user" ("id") on delete cascade;

-- migrate:down
alter table feed_snapshots drop constraint feed_snapshots_user_id_fkey;
alter table clicks drop constraint clicks_user_id_fkey;
alter table impressions drop constraint impressions_user_id_fkey;
alter table user_taste drop constraint user_taste_user_id_fkey;
alter table taste_picks drop constraint taste_picks_user_id_fkey;
alter table boards drop constraint boards_owner_id_fkey;
alter table tags drop constraint tags_user_id_fkey;
alter table push_tokens drop constraint push_tokens_user_id_fkey;
alter table friendships drop constraint friendships_user_b_fkey;
alter table friendships drop constraint friendships_user_a_fkey;
alter table friend_requests drop constraint friend_requests_to_id_fkey;
alter table friend_requests drop constraint friend_requests_from_id_fkey;
alter table phone_hashes drop constraint phone_hashes_user_id_fkey;
alter table profiles drop constraint profiles_user_id_fkey;
drop table "verification";
drop table "account";
drop table "session";
drop table "user";
