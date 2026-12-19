-- migrate:up
create unique index sources_domain_unique on sources (lower(domain));

-- migrate:down
drop index sources_domain_unique;
