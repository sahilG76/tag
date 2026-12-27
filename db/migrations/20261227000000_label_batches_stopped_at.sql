-- migrate:up
alter table label_batches add column stopped_at timestamptz;

-- migrate:down
alter table label_batches drop column stopped_at;
