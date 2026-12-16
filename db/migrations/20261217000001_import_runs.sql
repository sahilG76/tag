-- migrate:up
create table import_runs (
  id uuid primary key default uuidv7(),
  source_id uuid not null references sources (id) on delete cascade,
  started_at timestamptz not null,
  finished_at timestamptz not null default now(),
  seen integer not null,
  dropped integer not null,
  inserted integer not null,
  changed integer not null,
  invalid integer not null,
  unavailable integer not null
);

create index import_runs_source_id_finished_at on import_runs (source_id, finished_at desc);

-- migrate:down
drop table import_runs;
