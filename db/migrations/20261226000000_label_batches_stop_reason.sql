-- migrate:up
alter table label_batches add column stop_reason text;
alter table label_batches drop constraint label_batches_status_check;
alter table label_batches add constraint label_batches_status_check
  check (status in ('pending', 'submitted', 'ended', 'abandoned', 'refused'));

-- migrate:down
delete from label_batches where status = 'refused';
alter table label_batches drop constraint label_batches_status_check;
alter table label_batches add constraint label_batches_status_check
  check (status in ('pending', 'submitted', 'ended', 'abandoned'));
alter table label_batches drop column stop_reason;
