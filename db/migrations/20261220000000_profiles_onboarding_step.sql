-- migrate:up
alter table profiles
  add constraint profiles_onboarding_step_check
  check (onboarding_step in ('profile', 'phone', 'taste', 'friends', 'done'));

-- migrate:down
alter table profiles drop constraint profiles_onboarding_step_check;
