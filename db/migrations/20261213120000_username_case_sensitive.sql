-- migrate:up
alter table profiles drop constraint profiles_username_check;
alter table profiles add constraint profiles_username_check check (username::text ~ '^[a-z0-9._]{3,20}$');

-- migrate:down
alter table profiles drop constraint profiles_username_check;
alter table profiles add constraint profiles_username_check check (username ~ '^[a-z0-9._]{3,20}$');
