insert into "user" ("id", "name", "email", "emailVerified") values
  ('01900000-0000-7000-8000-00000000a001', 'Ava Fixture', 'ava@fixtures.invalid', true),
  ('01900000-0000-7000-8000-00000000a002', 'Ben Fixture', 'ben@fixtures.invalid', true),
  ('01900000-0000-7000-8000-00000000a003', 'Cleo Fixture', 'cleo@fixtures.invalid', true),
  ('01900000-0000-7000-8000-00000000a004', 'Dev Fixture', 'dev@fixtures.invalid', true)
on conflict do nothing;

insert into profiles (user_id, username, name, pronouns, onboarding_step) values
  ('01900000-0000-7000-8000-00000000a001', 'ava', 'Ava Fixture', 'she/her', 'done'),
  ('01900000-0000-7000-8000-00000000a002', 'ben.k', 'Ben Fixture', 'he/him', 'done'),
  ('01900000-0000-7000-8000-00000000a003', 'cleo_m', 'Cleo Fixture', 'they/them', 'done'),
  ('01900000-0000-7000-8000-00000000a004', 'dev', 'Dev Fixture', null, 'done')
on conflict do nothing;

insert into friendships (user_a, user_b) values
  ('01900000-0000-7000-8000-00000000a001', '01900000-0000-7000-8000-00000000a002'),
  ('01900000-0000-7000-8000-00000000a001', '01900000-0000-7000-8000-00000000a003')
on conflict do nothing;

insert into friend_requests (id, from_id, to_id, status) values
  ('01900000-0000-7000-8000-00000000f001', '01900000-0000-7000-8000-00000000a004', '01900000-0000-7000-8000-00000000a001', 'pending')
on conflict do nothing;

insert into taste_picks (user_id, label_id)
select u.user_id, l.id
from (values
  ('01900000-0000-7000-8000-00000000a001'::uuid, 'minimal'),
  ('01900000-0000-7000-8000-00000000a001'::uuid, 'coastal'),
  ('01900000-0000-7000-8000-00000000a002'::uuid, 'workwear'),
  ('01900000-0000-7000-8000-00000000a003'::uuid, 'shoes')
) as u (user_id, slug)
join labels l on l.slug = u.slug
on conflict do nothing;

insert into boards (id, owner_id, name, visibility, position, shared_at) values
  ('01900000-0000-7000-8000-00000000b001', '01900000-0000-7000-8000-00000000a001', 'Summer', 'friends', 'a0', now()),
  ('01900000-0000-7000-8000-00000000b002', '01900000-0000-7000-8000-00000000a001', 'Someday', 'private', 'a1', null),
  ('01900000-0000-7000-8000-00000000b003', '01900000-0000-7000-8000-00000000a002', 'Fall layers', 'friends', 'a0', now()),
  ('01900000-0000-7000-8000-00000000b004', '01900000-0000-7000-8000-00000000a003', 'Home', 'friends', 'a0', now())
on conflict do nothing;

create temporary table fixture_picks (
  user_id uuid not null,
  pick integer not null,
  source text not null,
  board_id uuid,
  position text
) on commit drop;

insert into fixture_picks (user_id, pick, source, board_id, position) values
  ('01900000-0000-7000-8000-00000000a001', 1, 'explore', '01900000-0000-7000-8000-00000000b001', 'a0'),
  ('01900000-0000-7000-8000-00000000a001', 2, 'search', '01900000-0000-7000-8000-00000000b001', 'a1'),
  ('01900000-0000-7000-8000-00000000a001', 3, 'explore', '01900000-0000-7000-8000-00000000b001', 'a2'),
  ('01900000-0000-7000-8000-00000000a001', 4, 'feed', '01900000-0000-7000-8000-00000000b002', 'a0'),
  ('01900000-0000-7000-8000-00000000a001', 5, 'detail', null, null),
  ('01900000-0000-7000-8000-00000000a002', 2, 'explore', '01900000-0000-7000-8000-00000000b003', 'a0'),
  ('01900000-0000-7000-8000-00000000a002', 6, 'explore', '01900000-0000-7000-8000-00000000b003', 'a1'),
  ('01900000-0000-7000-8000-00000000a002', 7, 'friend_board', '01900000-0000-7000-8000-00000000b003', 'a2'),
  ('01900000-0000-7000-8000-00000000a003', 8, 'search', '01900000-0000-7000-8000-00000000b004', 'a0'),
  ('01900000-0000-7000-8000-00000000a003', 9, 'explore', '01900000-0000-7000-8000-00000000b004', 'a1');

create temporary table fixture_products on commit drop as
select id, price_cents,
  row_number() over (order by image_key is null, availability <> 'available', md5(id::text)) as n, count(*) over () as total
from products
where listed;

insert into tags (user_id, product_id, source, price_cents_at_save)
select f.user_id, p.id, f.source, p.price_cents
from fixture_picks f
join fixture_products p on p.n = (f.pick - 1) % p.total + 1
where not exists (select from tags t where t.user_id = f.user_id)
on conflict do nothing;

insert into board_items (board_id, tag_id, position)
select f.board_id, t.id, f.position
from fixture_picks f
join fixture_products p on p.n = (f.pick - 1) % p.total + 1
join tags t on t.user_id = f.user_id and t.product_id = p.id
where f.board_id is not null and not exists (select from board_items i where i.board_id = f.board_id)
on conflict do nothing;
