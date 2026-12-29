-- migrate:up
update sources set status = 'paused' where lower(domain) = 'cupshe.com';

update products p
set availability = 'unavailable',
    listed = p.listed and exists (select from tags t where t.product_id = p.id)
from sources s
where s.id = p.source_id and lower(s.domain) = 'cupshe.com';

-- migrate:down
update sources set status = 'active' where lower(domain) = 'cupshe.com';
