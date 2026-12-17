-- migrate:up
alter table label_batches drop constraint label_batches_status_check;
alter table label_batches add constraint label_batches_status_check
  check (status in ('pending', 'submitted', 'ended', 'abandoned'));

-- migrate:down
delete from label_batches where status = 'abandoned';
alter table label_batches drop constraint label_batches_status_check;
alter table label_batches add constraint label_batches_status_check
  check (status in ('pending', 'submitted', 'ended'));
