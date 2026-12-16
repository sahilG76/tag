-- migrate:up
alter table label_batches alter column provider_batch_id drop not null;
alter table label_batches drop constraint label_batches_status_check;
alter table label_batches add constraint label_batches_status_check check (status in ('pending', 'submitted', 'ended'));

alter table products
  add column label_failures integer not null default 0,
  add column label_failed_at timestamptz,
  add column text_imported_at timestamptz;

-- migrate:down
alter table products
  drop column text_imported_at,
  drop column label_failed_at,
  drop column label_failures;

delete from label_batches where status = 'pending';
alter table label_batches drop constraint label_batches_status_check;
alter table label_batches add constraint label_batches_status_check check (status in ('submitted', 'ended'));
alter table label_batches alter column provider_batch_id set not null;
