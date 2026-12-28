do $load$
declare
  copied_tables constant text[] :=
    array['sources', 'labels', 'products', 'product_images', 'product_labels', 'onboarding_labels'];
  manifest json;
  copied_table text;
  copied_columns text;
  shown_now bigint;
  shown_in_copy bigint;
begin
  perform pg_advisory_xact_lock(hashtext('load_catalog_copy'));

  if exists (select from import_runs) then
    raise exception 'refusing to load the catalog copy: this database has import history, as production does'
      using errcode = 'TAG01';
  end if;

  select line into manifest from catalog_copy_lines where line -> 'tables' is not null;
  if manifest is null or manifest ->> 'format' <> '1' then
    raise exception 'refusing to load the catalog copy: it has no manifest, or a format this version cannot load'
      using errcode = 'TAG01';
  end if;

  foreach copied_table in array copied_tables loop
    execute format(
      'create temporary table %1$I on commit drop as
       select r.* from catalog_copy_lines l, json_populate_recordset(null::public.%2$I, l.line -> ''rows'') r
       where l.line ->> ''table'' = %2$L',
      'copied_' || copied_table, copied_table);
    execute format('analyze %I', 'copied_' || copied_table);
  end loop;
  select count(*) into shown_now from products where listed;
  select count(*) into shown_in_copy from copied_products where listed;
  if shown_in_copy = 0 then
    raise exception 'refusing to load the catalog copy: it has no listed products' using errcode = 'TAG01';
  end if;
  if shown_in_copy * 2 < shown_now then
    raise exception 'refusing to load the catalog copy: it lists % products and this database lists %',
      shown_in_copy, shown_now using errcode = 'TAG01';
  end if;

  update labels l set slug = 'replaced-' || l.id, status = 'retired'
  from copied_labels c where c.slug = l.slug and c.id <> l.id;

  update sources s set domain = 'replaced-' || s.id || '.invalid', status = 'paused'
  from copied_sources c where lower(c.domain) = lower(s.domain) and c.id <> s.id;
  update products p set external_id = 'replaced-' || p.id
  from copied_products c where c.source_id = p.source_id and c.external_id = p.external_id and c.id <> p.id;

  delete from product_images i using copied_products c
  where i.product_id = c.id
    and not exists (select from copied_product_images n where (n.product_id, n.position) = (i.product_id, i.position));
  delete from product_labels l using copied_products c
  where l.product_id = c.id
    and not exists (select from copied_product_labels n where (n.product_id, n.label_id) = (l.product_id, l.label_id));

  foreach copied_table in array copied_tables loop
    continue when copied_table = 'onboarding_labels' and exists (select from onboarding_labels);
    select string_agg(quote_ident(a.attname), ', ' order by a.attnum) into copied_columns
    from pg_attribute a
    where a.attrelid = format('public.%I', copied_table)::regclass
      and a.attnum > 0 and not a.attisdropped and a.attgenerated = ''
      and a.attname in (select json_array_elements_text(manifest -> 'tables' -> copied_table));
    execute format(
      'insert into %1$I (%2$s) select %2$s from %3$I on conflict (%4$s) do %5$s',
      copied_table,
      copied_columns,
      'copied_' || copied_table,
      (select string_agg(quote_ident(a.attname), ', ')
       from pg_index i join pg_attribute a on a.attrelid = i.indrelid and a.attnum = any (i.indkey)
       where i.indrelid = format('public.%I', copied_table)::regclass and i.indisprimary),
      case when copied_table = 'onboarding_labels' then 'nothing'
      else (
        select format(
          'update set (%1$s) = row(%2$s) where (%3$s) is distinct from (%2$s)',
          string_agg(name, ', '),
          string_agg('excluded.' || name, ', '),
          string_agg(quote_ident(copied_table) || '.' || name, ', '))
        from unnest(string_to_array(copied_columns, ', ')) name)
      end);
  end loop;

  delete from products p
  where not exists (select from copied_products c where c.id = p.id)
    and not exists (select from tags t where t.product_id = p.id);
  update products p set listed = false
  where p.listed and not exists (select from copied_products c where c.id = p.id);
  delete from sources s
  where not exists (select from copied_sources c where c.id = s.id)
    and not exists (select from products p where p.source_id = s.id);
end
$load$;
