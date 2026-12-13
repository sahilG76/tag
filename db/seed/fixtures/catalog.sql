insert into sources (id, kind, name, domain, feed_url, status, permission_note) values
  ('01900000-0000-7000-8000-00000000c001', 'shopify', 'Fieldnote Supply', 'fieldnote.example', 'https://fieldnote.example/products.json', 'active', 'Fixture source'),
  ('01900000-0000-7000-8000-00000000c002', 'shopify', 'Low Tide Studio', 'lowtide.example', 'https://lowtide.example/products.json', 'active', 'Fixture source')
on conflict do nothing;

insert into labels (id, slug, name, kind, definition, status) values
  ('01900000-0000-7000-8000-00000000d001', 'minimal', 'Minimal', 'style', 'Clean lines, muted colors, few details', 'visible'),
  ('01900000-0000-7000-8000-00000000d002', 'workwear', 'Workwear', 'style', 'Sturdy fabrics and utility details', 'visible'),
  ('01900000-0000-7000-8000-00000000d003', 'coastal', 'Coastal', 'style', 'Relaxed linen, stripes and sun-faded tones', 'visible'),
  ('01900000-0000-7000-8000-00000000d004', 'outerwear', 'Outerwear', 'category', 'Jackets and coats', 'visible'),
  ('01900000-0000-7000-8000-00000000d005', 'shoes', 'Shoes', 'category', 'Footwear of any kind', 'visible'),
  ('01900000-0000-7000-8000-00000000d006', 'home', 'Home', 'category', 'Objects for the home', 'visible')
on conflict do nothing;

insert into onboarding_labels (position, label_id) values
  (1, '01900000-0000-7000-8000-00000000d001'),
  (2, '01900000-0000-7000-8000-00000000d002'),
  (3, '01900000-0000-7000-8000-00000000d003'),
  (4, '01900000-0000-7000-8000-00000000d004'),
  (5, '01900000-0000-7000-8000-00000000d005'),
  (6, '01900000-0000-7000-8000-00000000d006')
on conflict do nothing;

insert into products (id, source_id, external_id, handle, title, brand, store_name, url, price_cents, currency, department, availability, listed) values
  ('01900000-0000-7000-8000-00000000e001', '01900000-0000-7000-8000-00000000c001', 'fn-1001', 'chore-coat', 'Canvas Chore Coat', 'Fieldnote', 'Fieldnote Supply', 'https://fieldnote.example/products/chore-coat', 18800, 'USD', '{men,women}', 'available', true),
  ('01900000-0000-7000-8000-00000000e002', '01900000-0000-7000-8000-00000000c001', 'fn-1002', 'work-boot', 'Moc Toe Work Boot', 'Fieldnote', 'Fieldnote Supply', 'https://fieldnote.example/products/work-boot', 26500, 'USD', '{men}', 'available', true),
  ('01900000-0000-7000-8000-00000000e003', '01900000-0000-7000-8000-00000000c001', 'fn-1003', 'quilted-vest', 'Quilted Liner Vest', 'Fieldnote', 'Fieldnote Supply', 'https://fieldnote.example/products/quilted-vest', 9800, 'USD', '{men,women}', 'available', true),
  ('01900000-0000-7000-8000-00000000e004', '01900000-0000-7000-8000-00000000c001', 'fn-1004', 'enamel-mug', 'Enamel Camp Mug', 'Fieldnote', 'Fieldnote Supply', 'https://fieldnote.example/products/enamel-mug', 2400, 'USD', '{}', 'available', true),
  ('01900000-0000-7000-8000-00000000e005', '01900000-0000-7000-8000-00000000c001', 'fn-1005', 'leather-loafer', 'Leather Penny Loafer', 'Fieldnote', 'Fieldnote Supply', 'https://fieldnote.example/products/leather-loafer', 21000, 'USD', '{women}', 'unavailable', true),
  ('01900000-0000-7000-8000-00000000e006', '01900000-0000-7000-8000-00000000c001', 'fn-1006', 'retired-cap', 'Waxed Field Cap', 'Fieldnote', 'Fieldnote Supply', 'https://fieldnote.example/products/retired-cap', 4500, 'USD', '{men,women}', 'available', false),
  ('01900000-0000-7000-8000-00000000e007', '01900000-0000-7000-8000-00000000c002', 'lt-2001', 'linen-shirt', 'Washed Linen Shirt', 'Low Tide', 'Low Tide Studio', 'https://lowtide.example/products/linen-shirt', 12000, 'USD', '{men,women}', 'available', true),
  ('01900000-0000-7000-8000-00000000e008', '01900000-0000-7000-8000-00000000c002', 'lt-2002', 'striped-tee', 'Breton Striped Tee', 'Low Tide', 'Low Tide Studio', 'https://lowtide.example/products/striped-tee', 6500, 'USD', '{women}', 'available', true),
  ('01900000-0000-7000-8000-00000000e009', '01900000-0000-7000-8000-00000000c002', 'lt-2003', 'canvas-sneaker', 'Low Canvas Sneaker', 'Low Tide', 'Low Tide Studio', 'https://lowtide.example/products/canvas-sneaker', 8900, 'USD', '{men,women}', 'available', true),
  ('01900000-0000-7000-8000-00000000e010', '01900000-0000-7000-8000-00000000c002', 'lt-2004', 'rain-shell', 'Packable Rain Shell', 'Low Tide', 'Low Tide Studio', 'https://lowtide.example/products/rain-shell', 15500, 'USD', '{men,women}', 'available', true),
  ('01900000-0000-7000-8000-00000000e011', '01900000-0000-7000-8000-00000000c002', 'lt-2005', 'ceramic-vase', 'Speckled Ceramic Vase', 'Low Tide', 'Low Tide Studio', 'https://lowtide.example/products/ceramic-vase', 5800, 'USD', '{}', 'available', true),
  ('01900000-0000-7000-8000-00000000e012', '01900000-0000-7000-8000-00000000c002', 'lt-2006', 'woven-tote', 'Woven Market Tote', 'Low Tide', 'Low Tide Studio', 'https://lowtide.example/products/woven-tote', 7400, 'USD', '{women}', 'available', true)
on conflict do nothing;

insert into product_labels (product_id, label_id, weight, label_version) values
  ('01900000-0000-7000-8000-00000000e001', '01900000-0000-7000-8000-00000000d002', 0.9, 1),
  ('01900000-0000-7000-8000-00000000e001', '01900000-0000-7000-8000-00000000d004', 1.0, 1),
  ('01900000-0000-7000-8000-00000000e002', '01900000-0000-7000-8000-00000000d002', 0.8, 1),
  ('01900000-0000-7000-8000-00000000e002', '01900000-0000-7000-8000-00000000d005', 1.0, 1),
  ('01900000-0000-7000-8000-00000000e003', '01900000-0000-7000-8000-00000000d002', 0.6, 1),
  ('01900000-0000-7000-8000-00000000e003', '01900000-0000-7000-8000-00000000d004', 0.9, 1),
  ('01900000-0000-7000-8000-00000000e004', '01900000-0000-7000-8000-00000000d006', 1.0, 1),
  ('01900000-0000-7000-8000-00000000e005', '01900000-0000-7000-8000-00000000d001', 0.7, 1),
  ('01900000-0000-7000-8000-00000000e005', '01900000-0000-7000-8000-00000000d005', 1.0, 1),
  ('01900000-0000-7000-8000-00000000e007', '01900000-0000-7000-8000-00000000d003', 0.9, 1),
  ('01900000-0000-7000-8000-00000000e008', '01900000-0000-7000-8000-00000000d003', 0.8, 1),
  ('01900000-0000-7000-8000-00000000e009', '01900000-0000-7000-8000-00000000d001', 0.6, 1),
  ('01900000-0000-7000-8000-00000000e009', '01900000-0000-7000-8000-00000000d005', 1.0, 1),
  ('01900000-0000-7000-8000-00000000e010', '01900000-0000-7000-8000-00000000d001', 0.7, 1),
  ('01900000-0000-7000-8000-00000000e010', '01900000-0000-7000-8000-00000000d004', 1.0, 1),
  ('01900000-0000-7000-8000-00000000e011', '01900000-0000-7000-8000-00000000d001', 0.8, 1),
  ('01900000-0000-7000-8000-00000000e011', '01900000-0000-7000-8000-00000000d006', 1.0, 1),
  ('01900000-0000-7000-8000-00000000e012', '01900000-0000-7000-8000-00000000d003', 0.6, 1)
on conflict do nothing;

update products p
set label_ids = l.ids, label_version = 1
from (select product_id, array_agg(label_id order by label_id) as ids from product_labels group by product_id) l
where p.id = l.product_id and p.label_ids = '{}';

update products
set search = to_tsvector('english', concat_ws(' ', title, brand, store_name))
where search is null;
