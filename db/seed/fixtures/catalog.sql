insert into sources (id, kind, name, domain, feed_url, status, permission_note) values
  ('01900000-0000-7000-8000-00000000c001', 'shopify', 'Fieldnote Supply', 'fieldnote.example', 'https://fieldnote.example/products.json', 'active', 'Fixture source'),
  ('01900000-0000-7000-8000-00000000c002', 'shopify', 'Low Tide Studio', 'lowtide.example', 'https://lowtide.example/products.json', 'active', 'Fixture source')
on conflict do nothing;

insert into products (id, source_id, external_id, handle, title, brand, store_name, url, price_cents, currency, department, colors, availability, listed) values
  ('01900000-0000-7000-8000-00000000e001', '01900000-0000-7000-8000-00000000c001', 'fn-1001', 'chore-coat', 'Canvas Chore Coat', 'Fieldnote', 'Fieldnote Supply', 'https://fieldnote.example/products/chore-coat', 18800, 'USD', '{men,women}', '{brown}', 'available', true),
  ('01900000-0000-7000-8000-00000000e002', '01900000-0000-7000-8000-00000000c001', 'fn-1002', 'work-boot', 'Moc Toe Work Boot', 'Fieldnote', 'Fieldnote Supply', 'https://fieldnote.example/products/work-boot', 26500, 'USD', '{men}', '{brown}', 'available', true),
  ('01900000-0000-7000-8000-00000000e003', '01900000-0000-7000-8000-00000000c001', 'fn-1003', 'quilted-vest', 'Quilted Liner Vest', 'Fieldnote', 'Fieldnote Supply', 'https://fieldnote.example/products/quilted-vest', 9800, 'USD', '{men,women}', '{green}', 'available', true),
  ('01900000-0000-7000-8000-00000000e004', '01900000-0000-7000-8000-00000000c001', 'fn-1004', 'enamel-mug', 'Enamel Camp Mug', 'Fieldnote', 'Fieldnote Supply', 'https://fieldnote.example/products/enamel-mug', 2400, 'USD', '{}', '{white,blue}', 'available', true),
  ('01900000-0000-7000-8000-00000000e005', '01900000-0000-7000-8000-00000000c001', 'fn-1005', 'leather-loafer', 'Leather Penny Loafer', 'Fieldnote', 'Fieldnote Supply', 'https://fieldnote.example/products/leather-loafer', 21000, 'USD', '{women}', '{black}', 'unavailable', true),
  ('01900000-0000-7000-8000-00000000e006', '01900000-0000-7000-8000-00000000c001', 'fn-1006', 'retired-cap', 'Waxed Field Cap', 'Fieldnote', 'Fieldnote Supply', 'https://fieldnote.example/products/retired-cap', 4500, 'USD', '{men,women}', '{green}', 'available', false),
  ('01900000-0000-7000-8000-00000000e007', '01900000-0000-7000-8000-00000000c002', 'lt-2001', 'linen-shirt', 'Washed Linen Shirt', 'Low Tide', 'Low Tide Studio', 'https://lowtide.example/products/linen-shirt', 12000, 'USD', '{men,women}', '{white}', 'available', true),
  ('01900000-0000-7000-8000-00000000e008', '01900000-0000-7000-8000-00000000c002', 'lt-2002', 'striped-tee', 'Breton Striped Tee', 'Low Tide', 'Low Tide Studio', 'https://lowtide.example/products/striped-tee', 6500, 'USD', '{women}', '{white,blue}', 'available', true),
  ('01900000-0000-7000-8000-00000000e009', '01900000-0000-7000-8000-00000000c002', 'lt-2003', 'canvas-sneaker', 'Low Canvas Sneaker', 'Low Tide', 'Low Tide Studio', 'https://lowtide.example/products/canvas-sneaker', 8900, 'USD', '{men,women}', '{white}', 'available', true),
  ('01900000-0000-7000-8000-00000000e010', '01900000-0000-7000-8000-00000000c002', 'lt-2004', 'rain-shell', 'Packable Rain Shell', 'Low Tide', 'Low Tide Studio', 'https://lowtide.example/products/rain-shell', 15500, 'USD', '{men,women}', '{yellow}', 'available', true),
  ('01900000-0000-7000-8000-00000000e011', '01900000-0000-7000-8000-00000000c002', 'lt-2005', 'ceramic-vase', 'Speckled Ceramic Vase', 'Low Tide', 'Low Tide Studio', 'https://lowtide.example/products/ceramic-vase', 5800, 'USD', '{}', '{}', 'available', true),
  ('01900000-0000-7000-8000-00000000e012', '01900000-0000-7000-8000-00000000c002', 'lt-2006', 'woven-tote', 'Woven Market Tote', 'Low Tide', 'Low Tide Studio', 'https://lowtide.example/products/woven-tote', 7400, 'USD', '{women}', '{beige}', 'available', true)
on conflict do nothing;

insert into product_labels (product_id, label_id, weight, label_version)
select f.product_id, l.id, f.weight, 1
from (values
  ('01900000-0000-7000-8000-00000000e001'::uuid, 'workwear', 0.9::real),
  ('01900000-0000-7000-8000-00000000e001'::uuid, 'outerwear', 1.0::real),
  ('01900000-0000-7000-8000-00000000e002'::uuid, 'workwear', 0.8::real),
  ('01900000-0000-7000-8000-00000000e002'::uuid, 'shoes', 1.0::real),
  ('01900000-0000-7000-8000-00000000e003'::uuid, 'workwear', 0.6::real),
  ('01900000-0000-7000-8000-00000000e003'::uuid, 'outerwear', 0.9::real),
  ('01900000-0000-7000-8000-00000000e004'::uuid, 'home', 1.0::real),
  ('01900000-0000-7000-8000-00000000e005'::uuid, 'minimal', 0.7::real),
  ('01900000-0000-7000-8000-00000000e005'::uuid, 'shoes', 1.0::real),
  ('01900000-0000-7000-8000-00000000e007'::uuid, 'coastal', 0.9::real),
  ('01900000-0000-7000-8000-00000000e008'::uuid, 'coastal', 0.8::real),
  ('01900000-0000-7000-8000-00000000e009'::uuid, 'minimal', 0.6::real),
  ('01900000-0000-7000-8000-00000000e009'::uuid, 'shoes', 1.0::real),
  ('01900000-0000-7000-8000-00000000e010'::uuid, 'minimal', 0.7::real),
  ('01900000-0000-7000-8000-00000000e010'::uuid, 'outerwear', 1.0::real),
  ('01900000-0000-7000-8000-00000000e011'::uuid, 'minimal', 0.8::real),
  ('01900000-0000-7000-8000-00000000e011'::uuid, 'home', 1.0::real),
  ('01900000-0000-7000-8000-00000000e012'::uuid, 'coastal', 0.6::real)
) as f (product_id, slug, weight)
join labels l on l.slug = f.slug
on conflict do nothing;

update products p
set label_ids = l.ids, label_version = 1
from (select product_id, array_agg(label_id order by label_id) as ids from product_labels group by product_id) l
where p.id = l.product_id and p.label_ids = '{}';

update products
set search = to_tsvector('english', concat_ws(' ', title, brand, store_name))
where search is null;
