-- migrate:up
alter table clicks alter column user_id drop not null;
alter table clicks add constraint clicks_surface_check
  check (surface in ('detail', 'explore', 'search', 'feed', 'friend_board', 'unknown'));

-- migrate:down
alter table clicks drop constraint clicks_surface_check;
delete from clicks where user_id is null;
alter table clicks alter column user_id set not null;
