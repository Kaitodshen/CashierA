-- =============================================================================
-- Regression tests for migration 20261229000300_security_hardening.sql
-- Covers C-1, C-2, H-1..H-6, M-1..M-4, M-6, M-7, L-1..L-3.
-- =============================================================================
begin;
create extension if not exists pgtap with schema extensions;
select plan(69);

create or replace function pg_temp.act_as_service()
returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('role', 'service_role', true);
end;
$$;

create or replace function pg_temp.send(p_seed text, p_entity text, p_action text, p_payload jsonb)
returns jsonb language sql as $$
  select public.sync_push(tests.uuid('230:push:' || p_seed), p_entity, p_action, p_payload)
$$;

create or replace function pg_temp.code_of(p_seed text, p_entity text, p_action text, p_payload jsonb)
returns text language sql as $$
  select coalesce(r ->> 'code', r ->> 'status')
  from (select pg_temp.send(p_seed, p_entity, p_action, p_payload) as r) x
$$;

create temporary table t_v (name text primary key, value jsonb);
grant select, insert, update on t_v to authenticated, service_role;

select tests.act_as_postgres();
grant usage on schema tests to service_role;
grant execute on all functions in schema tests to service_role;

-- Fixtures: extra roles, users, employees, terminals, inactive customer, voucher with per_customer_limit=1
insert into public.roles (id, code, name, scope) values
  (tests.uuid('230:role:recv'), 'recv_only_230', 'Receiver Only', 'assigned_stores'),
  (tests.uuid('230:role:cat'),  'cat_only_230',  'Catalog Only',  'assigned_stores');
insert into public.role_permissions (role_id, permission_code) values
  (tests.uuid('230:role:recv'), 'inventory.receive'),
  (tests.uuid('230:role:recv'), 'inventory.view'),
  (tests.uuid('230:role:cat'),  'catalog.manage');

insert into auth.users (id, email, aud, role, is_anonymous, email_confirmed_at, created_at, updated_at) values
  (tests.uuid('230:user:kitchen'),  'kitch230@demo.local', 'authenticated', 'authenticated', false, now(), now(), now()),
  (tests.uuid('230:user:recv'),     'recv230@demo.local',  'authenticated', 'authenticated', false, now(), now(), now()),
  (tests.uuid('230:user:unlinked'), 'nobody230@demo.local','authenticated', 'authenticated', false, now(), now(), now()),
  (tests.uuid('230:user:spare'),    'spare230@demo.local', 'authenticated', 'authenticated', false, now(), now(), now()),
  (tests.uuid('230:user:anon_t2'),  null,                  'authenticated', 'authenticated', true,  null,  now(), now()),
  (tests.uuid('230:user:anon_t3'),  null,                  'authenticated', 'authenticated', true,  null,  now(), now()),
  (tests.uuid('230:user:anon_t4'),  null,                  'authenticated', 'authenticated', true,  null,  now(), now()),
  (tests.uuid('230:user:anon_t5'),  null,                  'authenticated', 'authenticated', true,  null,  now(), now());

insert into public.employees (id, auth_user_id, role_id, full_name, email) values
  (tests.uuid('230:emp:kitchen'), tests.uuid('230:user:kitchen'), (select id from public.roles where code = 'kitchen'), 'Kitchen 230', 'kitch230@demo.local'),
  (tests.uuid('230:emp:recv'),    tests.uuid('230:user:recv'),    tests.uuid('230:role:recv'),                         'Receiver 230','recv230@demo.local'),
  (tests.uuid('230:emp:inact'),   null,                           (select id from public.roles where code = 'cashier'), 'Inactive 230', null),
  (tests.uuid('230:emp:invite'),  null,                           (select id from public.roles where code = 'cashier'), 'Invite Target', null),
  (tests.uuid('230:emp:deact'),   null,                           (select id from public.roles where code = 'cashier'), 'Soon Deact',    null);

update public.employees set is_active = false where id = tests.uuid('230:emp:inact');

insert into public.employee_stores (employee_id, store_id) values
  (tests.uuid('230:emp:kitchen'), tests.id('store.pst')),
  (tests.uuid('230:emp:recv'),    tests.id('store.pst')),
  (tests.uuid('230:emp:inact'),   tests.id('store.pst')),
  (tests.uuid('230:emp:invite'),  tests.id('store.pst')),
  (tests.uuid('230:emp:deact'),   tests.id('store.pst'));

insert into public.devices (id, store_id, auth_user_id, code, name, platform, paired_at, last_seen_at) values
  (tests.uuid('230:dev:t2'), tests.id('store.pst'), tests.uuid('230:user:anon_t2'), 'T2', 'Second PST', 'android', now() - interval '2 hours', now() - interval '1 hour');

insert into public.vouchers (id, code, description, discount_type, discount_value, min_subtotal,
                             max_discount, per_customer_limit, is_active) values
  (tests.uuid('230:v:once'), 'ONCE230', 'One Per Customer', 'fixed', 2000, 5000, 2000, 1, true);

insert into public.customers (id, name, phone, points_balance, kasbon_limit, is_active, created_store_id) values
  (tests.uuid('230:cust:inact'), 'Inactive Cust', '081999230001', 100, 500000, false, tests.id('store.pst'));

insert into public.stores (id, code, name, is_active) values
  (tests.uuid('230:store:off'), 'OFF', 'Closed Store', false);

insert into public.modifier_groups (id, name, min_select, max_select) values
  (tests.uuid('230:mg'), 'Extra', 0, 1);
insert into public.modifiers (id, group_id, name, price_delta, is_active) values
  (tests.uuid('230:mod:valid'), tests.uuid('230:mg'), 'Es Batu', 1000, true);
insert into public.product_modifier_groups (product_id, group_id) values
  (tests.product('air-mineral'), tests.uuid('230:mg'));

insert into t_v values
  ('supplier', to_jsonb((select id from public.suppliers where name = 'PT Sumber Pangan Demo'))),
  ('qris_dyn', to_jsonb((select id from public.payment_methods where code = 'qris_dynamic')));

-- Open a shift on PST T1 for sales/promo/pricing tests
select tests.act_as(tests.id('user.device_pst'));
select tests.open_shift('230:shift:t1', tests.id('store.pst'), tests.id('emp.eko'), 200000);

-- =============================================================================
-- 1. C-1: Promo, Voucher & Stacked Manual Discount Verification
-- =============================================================================
-- [1] Promo 100% abuse: b2g1-mie allows at most 3,500 on qty=3 (10,500 gross), claiming 10,500 is refused
select is(
  pg_temp.code_of('c1:promo100', 'order', 'upsert', jsonb_build_object(
    'id', tests.uuid('230:ord:p100'), 'store_id', tests.id('store.pst'), 'shift_id', tests.uuid('230:shift:t1'),
    'cashier_id', tests.id('emp.eko'), 'order_number', 'PST-T1-230-0001', 'status', 'completed', 'version', 1,
    'ordered_at', now(), 'completed_at', now(),
    'gross_total', 10500, 'item_discount_total', 10500, 'bill_discount_total', 0,
    'points_redeemed', 0, 'points_discount', 0, 'net_total', 0, 'service_charge_total', 0,
    'tax_total', 0, 'tax_inclusive', true, 'tax_rate_bps', 1100, 'service_charge_bps', 0,
    'service_charge_taxable', true, 'rounding_amount', 0, 'grand_total', 0, 'paid_total', 0, 'change_total', 0,
    'points_earned', 0,
    'items', jsonb_build_array(jsonb_build_object(
      'id', tests.uuid('230:ord:p100:i1'), 'product_id', tests.product('mie-goreng'),
      'variant_id', tests.variant('MIE-GRG-ORI'), 'product_name', 'Mie Goreng Instan', 'variant_name', 'Original',
      'sku', 'MIE-GRG-ORI', 'quantity', '3.000', 'unit_price', 3500, 'modifiers_unit_total', 0,
      'gross_amount', 10500, 'item_discount_amount', 10500, 'bill_discount_amount', 0,
      'net_amount', 0, 'tax_amount', 0, 'is_taxable', true, 'unit_cost', 2700, 'cost_amount', 8100, 'sort_order', 0)),
    'discounts', jsonb_build_array(jsonb_build_object(
      'id', tests.uuid('230:ord:p100:d1'), 'order_item_id', tests.uuid('230:ord:p100:i1'),
      'source', 'promotion', 'promotion_id', md5('cashiera:promo:b2g1-mie')::uuid,
      'description', 'Fake 100% Promo', 'amount', 10500)),
    'payments', '[]'::jsonb)),
  'promotion_invalid', 'C-1: promo claiming 100% discount exceeding buy_x_get_y cap is rejected');

-- [2] Promo wrong-scope: b2g1-mie applied to MNM-AIR-600
select is(
  pg_temp.code_of('c1:promoscope', 'order', 'upsert', jsonb_build_object(
    'id', tests.uuid('230:ord:pscope'), 'store_id', tests.id('store.pst'), 'shift_id', tests.uuid('230:shift:t1'),
    'cashier_id', tests.id('emp.eko'), 'order_number', 'PST-T1-230-0002', 'status', 'completed', 'version', 1,
    'ordered_at', now(), 'completed_at', now(),
    'gross_total', 12000, 'item_discount_total', 3500, 'bill_discount_total', 0,
    'points_redeemed', 0, 'points_discount', 0, 'net_total', 8500, 'service_charge_total', 0,
    'tax_total', 842, 'tax_inclusive', true, 'tax_rate_bps', 1100, 'service_charge_bps', 0,
    'service_charge_taxable', true, 'rounding_amount', 0, 'grand_total', 8500, 'paid_total', 8500, 'change_total', 0,
    'points_earned', 0,
    'items', jsonb_build_array(jsonb_build_object(
      'id', tests.uuid('230:ord:pscope:i1'), 'product_id', tests.product('air-mineral'),
      'variant_id', tests.variant('MNM-AIR-600'), 'product_name', 'Air Mineral 600ml', 'variant_name', '600ml',
      'sku', 'MNM-AIR-600', 'quantity', '3.000', 'unit_price', 4000, 'modifiers_unit_total', 0,
      'gross_amount', 12000, 'item_discount_amount', 3500, 'bill_discount_amount', 0,
      'net_amount', 8500, 'tax_amount', 842, 'is_taxable', true, 'unit_cost', 2600, 'cost_amount', 7800, 'sort_order', 0)),
    'discounts', jsonb_build_array(jsonb_build_object(
      'id', tests.uuid('230:ord:pscope:d1'), 'order_item_id', tests.uuid('230:ord:pscope:i1'),
      'source', 'promotion', 'promotion_id', md5('cashiera:promo:b2g1-mie')::uuid,
      'description', 'Wrong Scope Promo', 'amount', 3500)),
    'payments', jsonb_build_array(jsonb_build_object(
      'id', tests.uuid('230:ord:pscope:p1'),
      'payment_method_id', (select id from public.payment_methods where code = 'cash'),
      'method_type', 'cash', 'amount', 8500, 'tendered_amount', 8500, 'change_amount', 0,
      'status', 'paid', 'paid_at', now())))),
  'promotion_invalid', 'C-1: promo applied to product outside scope is rejected');

-- [3] Duplicate voucher_id stacking in one order (two rows of HEMAT10)
select is(
  pg_temp.code_of('c1:dupv', 'order', 'upsert', (
    select jsonb_set(p, '{discounts}', jsonb_build_array(
      jsonb_build_object('id', tests.uuid('230:dv1'), 'source', 'voucher',
        'voucher_id', (select id from public.vouchers where code = 'HEMAT10'), 'description', 'V1', 'amount', 6300),
      jsonb_build_object('id', tests.uuid('230:dv2'), 'source', 'voucher',
        'voucher_id', (select id from public.vouchers where code = 'HEMAT10'), 'description', 'V2', 'amount', 6300)))
    from (select tests.order_payload(tests.uuid('230:ord:dupv'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.id('emp.eko'), 'PST-T1-230-0003', '[{"sku":"MNM-JUS-1L","qty":"6"}]', 'completed', 1,
      '{"voucher":{"code":"HEMAT10","amount":12600}}') as p) x)),
  'voucher_invalid', 'C-1: duplicate voucher_id rows stacked in one order are rejected');

-- [4] Item-level voucher (order_item_id IS NOT NULL) is rejected
select is(
  pg_temp.code_of('c1:itemv', 'order', 'upsert', (
    select jsonb_set(p, '{discounts}', jsonb_build_array(
      jsonb_build_object('id', tests.uuid('230:iv1'), 'order_item_id', p -> 'items' -> 0 ->> 'id',
        'source', 'voucher', 'voucher_id', tests.uuid('230:v:once'), 'description', 'Item V', 'amount', 2000)))
    from (select tests.order_payload(tests.uuid('230:ord:itemv'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.id('emp.eko'), 'PST-T1-230-0004', '[{"sku":"MNM-AIR-600","qty":"2","item_discount":2000}]',
      'completed', 1, '{}') as p) x)),
  'voucher_invalid', 'C-1: voucher attached to an order_item_id is rejected');

-- [5] Voucher per_customer_limit=1 enforced across orders
select is(
  pg_temp.code_of('c1:vonce1', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:vonce1'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.id('emp.eko'), 'PST-T1-230-0005', '[{"sku":"MNM-AIR-600","qty":"2"}]', 'completed', 1,
      jsonb_build_object('customer_id', tests.customer(1), 'voucher', jsonb_build_object('code', 'ONCE230', 'amount', 2000))))
  || ':' ||
  pg_temp.code_of('c1:vonce2', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:vonce2'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.id('emp.eko'), 'PST-T1-230-0006', '[{"sku":"MNM-AIR-600","qty":"2"}]', 'completed', 1,
      jsonb_build_object('customer_id', tests.customer(1), 'voucher', jsonb_build_object('code', 'ONCE230', 'amount', 2000)))),
  'applied:voucher_invalid', 'C-1: voucher per_customer_limit allows first redemption and rejects second');

-- [6] Stacked manual item (15%) + bill (15%) discount > 20% threshold requires approval
select is(
  pg_temp.code_of('c1:stackmanual', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:stackm'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.id('emp.eko'), 'PST-T1-230-0007', '[{"sku":"MNM-AIR-600","qty":"10","item_discount":6000}]',
      'completed', 1, '{"bill_discount":{"amount":5100}}')),
  'approval_required', 'C-1: stacked unapproved manual item + bill discounts > 20% require approval');

-- =============================================================================
-- 2. C-2: Server-Side Catalog Price, Tax, Rounding, Modifiers & Cost Enforcement
-- =============================================================================
-- [7] Price tampering (unit_price=100 vs catalog 4,000)
select is(
  pg_temp.code_of('c2:price', 'order', 'upsert', jsonb_build_object(
    'id', tests.uuid('230:ord:price'), 'store_id', tests.id('store.pst'), 'shift_id', tests.uuid('230:shift:t1'),
    'cashier_id', tests.id('emp.eko'), 'order_number', 'PST-T1-230-0008', 'status', 'completed', 'version', 1,
    'ordered_at', now(), 'completed_at', now(),
    'gross_total', 100, 'item_discount_total', 0, 'bill_discount_total', 0,
    'points_redeemed', 0, 'points_discount', 0, 'net_total', 100, 'service_charge_total', 0,
    'tax_total', 10, 'tax_inclusive', true, 'tax_rate_bps', 1100, 'service_charge_bps', 0,
    'service_charge_taxable', true, 'rounding_amount', 0, 'grand_total', 100, 'paid_total', 100, 'change_total', 0,
    'points_earned', 0,
    'items', jsonb_build_array(jsonb_build_object(
      'id', tests.uuid('230:ord:price:i1'), 'product_id', tests.product('air-mineral'),
      'variant_id', tests.variant('MNM-AIR-600'), 'product_name', 'Air Mineral 600ml', 'variant_name', '600ml',
      'sku', 'MNM-AIR-600', 'quantity', '1.000', 'unit_price', 100, 'modifiers_unit_total', 0,
      'gross_amount', 100, 'item_discount_amount', 0, 'bill_discount_amount', 0,
      'net_amount', 100, 'tax_amount', 10, 'is_taxable', true, 'unit_cost', 2600, 'cost_amount', 2600, 'sort_order', 0)),
    'discounts', '[]'::jsonb,
    'payments', jsonb_build_array(jsonb_build_object(
      'id', tests.uuid('230:ord:price:p1'),
      'payment_method_id', (select id from public.payment_methods where code = 'cash'),
      'method_type', 'cash', 'amount', 100, 'tendered_amount', 100, 'change_amount', 0,
      'status', 'paid', 'paid_at', now())))),
  'price_mismatch', 'C-2: tampered unit_price below catalog price is rejected');

-- [8] Tax rate tampering (tax_rate_bps=0 when store has 1100 bps enabled)
select is(
  pg_temp.code_of('c2:tax', 'order', 'upsert', (
    select jsonb_set(jsonb_set(jsonb_set(p, '{tax_rate_bps}', '0'), '{tax_total}', '0'),
                     '{items,0,tax_amount}', '0')
    from (select tests.order_payload(tests.uuid('230:ord:tax'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.id('emp.eko'), 'PST-T1-230-0009', '[{"sku":"MNM-AIR-600","qty":"1"}]', 'completed', 1, '{}') as p) x)),
  'order_settings_mismatch', 'C-2: tampered tax_rate_bps=0 against taxable store is rejected');

-- [9] Fake negative rounding_amount (-500 when rounding_mode='none')
select is(
  pg_temp.code_of('c2:round', 'order', 'upsert', (
    select jsonb_set(jsonb_set(jsonb_set(jsonb_set(jsonb_set(p,
      '{rounding_amount}', '-500'), '{grand_total}', '3500'), '{paid_total}', '3500'),
      '{payments,0,amount}', '3500'), '{payments,0,tendered_amount}', '3500')
    from (select tests.order_payload(tests.uuid('230:ord:round'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.id('emp.eko'), 'PST-T1-230-0010', '[{"sku":"MNM-AIR-600","qty":"1"}]', 'completed', 1, '{}') as p) x)),
  'order_settings_mismatch', 'C-2: fake rounding_amount is rejected');

-- [10] Tampered modifier price_delta (0 instead of catalog +1000)
select is(
  pg_temp.code_of('c2:mod', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:mod'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.id('emp.eko'), 'PST-T1-230-0011', jsonb_build_array(jsonb_build_object(
        'sku', 'MNM-AIR-600', 'qty', '1',
        'modifiers', jsonb_build_array(jsonb_build_object(
          'modifier_id', tests.uuid('230:mod:valid'), 'group_name', 'Extra',
          'modifier_name', 'Es Batu', 'price_delta', 0)))),
      'completed', 1, '{}')),
  'modifiers_mismatch', 'C-2: tampered modifier price_delta is rejected');

-- [11] Spoofed unit_cost is overwritten by server catalog cost
insert into t_v values ('cost_res', to_jsonb(
  pg_temp.code_of('c2:cost', 'order', 'upsert', (
    select jsonb_set(jsonb_set(p, '{items,0,unit_cost}', '999999'), '{items,0,cost_amount}', '999999')
    from (select tests.order_payload(tests.uuid('230:ord:cost'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.id('emp.eko'), 'PST-T1-230-0012', '[{"sku":"MNM-AIR-600","qty":"1"}]', 'completed', 1, '{}') as p) x))));
select is(
  (select value #>> '{}' from t_v where name = 'cost_res')
  || ':' ||
  (select unit_cost::text from public.order_items where order_id = tests.uuid('230:ord:cost')),
  'applied:' || (select cost::text from public.product_variants where id = tests.variant('MNM-AIR-600')),
  'C-2: spoofed unit_cost is silently overwritten with server product_variants.cost');

-- [12] Offline historical price grace: pre-change order accepted with price_changed review flag
insert into t_v values ('old_price_order',
  tests.order_payload(tests.uuid('230:ord:histp'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
    tests.id('emp.eko'), 'PST-T1-230-0013', '[{"sku":"MNM-AIR-600","qty":"1"}]', 'completed', 1,
    jsonb_build_object('ordered_at', now() - interval '2 minutes')));
select tests.act_as_postgres();
update public.product_variants set price = 5000 where id = tests.variant('MNM-AIR-600');
select tests.act_as(tests.id('user.device_pst'));
insert into t_v values ('histp_res', to_jsonb(
  pg_temp.code_of('c2:histp', 'order', 'upsert', (select value from t_v where name = 'old_price_order'))));
select is(
  (select value #>> '{}' from t_v where name = 'histp_res')
  || ':' ||
  (select coalesce(review_reason, '') from public.orders where id = tests.uuid('230:ord:histp')),
  'applied:price_changed', 'C-2: offline pre-change price is accepted and flagged price_changed');
select tests.act_as_postgres();
update public.product_variants set price = 4000 where id = tests.variant('MNM-AIR-600');

-- =============================================================================
-- 3. H-1: retire_previous_device & Device Replacement Isolation
-- =============================================================================
-- Pair T3 without replaces_device_id; mark T2 active AFTER T3 paired -> T3 cannot retire T2
select tests.act_as(tests.id('user.manager_pst'));
insert into t_v values ('code_t3', to_jsonb(public.create_device_pairing_code(tests.id('store.pst'), 'T3 Fresh') ->> 'code'));
select tests.act_as(tests.uuid('230:user:anon_t3'));
insert into t_v values ('dev_t3', public.pair_device((select value #>> '{}' from t_v where name = 'code_t3'), 'android', '1.0.0'));
select tests.act_as_postgres();
update public.devices set last_seen_at = now() + interval '5 seconds' where id = tests.uuid('230:dev:t2');

select tests.act_as(tests.uuid('230:user:anon_t3'));
-- [13]
select throws_like(
  $$select public.retire_previous_device(tests.uuid('230:dev:t2'))$$,
  'permission_denied%', 'H-1: cannot retire a terminal that synced after new terminal paired');

-- Pair T4 with explicit replaces_device_id = T2 -> cannot retire device.pst instead!
select tests.act_as(tests.id('user.manager_pst'));
insert into t_v values ('code_t4', to_jsonb(
  public.create_device_pairing_code(tests.id('store.pst'), 'T4 Replace T2', tests.uuid('230:dev:t2')) ->> 'code'));
select tests.act_as(tests.uuid('230:user:anon_t4'));
insert into t_v values ('dev_t4', public.pair_device((select value #>> '{}' from t_v where name = 'code_t4'), 'android', '1.0.0'));
-- [14]
select throws_like(
  $$select public.retire_previous_device(tests.id('device.pst'))$$,
  'permission_denied%', 'H-1: pairing code with replaces_device_id blocks retiring a different device');

-- [15] T4 CAN retire its designated T2, and CANNOT retire a second device afterward
select lives_ok(
  $$select public.retire_previous_device(tests.uuid('230:dev:t2'))$$,
  'H-1: T4 retires its designated previous device T2');
-- Open a shift on T2? Already retired; verify T4 cannot retire device.pst after retiring T2 (and T3 also cannot reuse T2's retired shifts)
select tests.act_as_postgres();
insert into public.shifts (id, store_id, device_id, opened_by, opened_at, opening_cash, status)
values (tests.uuid('230:shift:t2'), tests.id('store.pst'), tests.uuid('230:dev:t2'), tests.id('emp.eko'), now() - interval '1 hour', 0, 'open');
select tests.act_as(tests.uuid('230:user:anon_t3'));
-- [16] T3 did NOT replace T2 (T4 did!), so T3 cannot push into T2's retired shift
select is(
  pg_temp.code_of('h1:t3_t2shift', 'cash_movement', 'create', jsonb_build_object(
    'id', tests.uuid('230:cm:t3'), 'shift_id', tests.uuid('230:shift:t2'),
    'movement_type', 'in', 'amount', 1000, 'reason', 'Hijack retired shift', 'employee_id', tests.id('emp.eko'))),
  'shift_other_device', 'H-1: only the replacing device (T4), not unrelated T3, can use T2 retired shift');

-- =============================================================================
-- 4. H-2: employees INSERT auth_user_id Takeover & Atomic create_employee
-- =============================================================================
select tests.act_as(tests.id('user.manager_pst'));
-- [17]
select throws_like(
  $$insert into public.employees (full_name, role_id, auth_user_id)
    values ('Hijack', (select id from public.roles where code = 'cashier'), tests.uuid('230:user:spare'))$$,
  'owner_only%', 'H-2: non-owner cannot INSERT employee with non-null auth_user_id');

select tests.act_as(tests.id('user.owner'));
-- [18]
select throws_like(
  $$insert into public.employees (full_name, role_id, auth_user_id)
    values ('Anon Emp', (select id from public.roles where code = 'cashier'), tests.uuid('230:user:anon_t5'))$$,
  'auth_user_is_anonymous%', 'H-2: even owner cannot link an anonymous auth user to an employee');

select tests.act_as(tests.id('user.manager_pst'));
-- [19] Atomic create_employee works for valid role and assigns store atomically
insert into t_v values ('atomic_emp', public.create_employee(jsonb_build_object(
  'full_name', 'Atomic Cashier',
  'role_id', (select id from public.roles where code = 'cashier'),
  'store_ids', jsonb_build_array(tests.id('store.pst')))));
select is(
  (select count(*)::int from public.employee_stores
   where employee_id = (select (value ->> 'employee_id')::uuid from t_v where name = 'atomic_emp')),
  1, 'H-2: create_employee atomically creates employee and store assignment');

-- =============================================================================
-- 5. H-3: Gateway Pending Cap, Exponential Backoff & Cancel Cooldown
-- =============================================================================
select tests.act_as(tests.id('user.device_pst'));
-- Create 10 held orders + 10 pending gateway charges on device.pst, then try an 11th -> rate_limited
do $$
declare
  i integer;
  v_oid uuid;
  v_ord jsonb;
  v_res jsonb;
begin
  for i in 1..11 loop
    v_oid := tests.uuid('230:gw:ord:' || i);
    v_ord := tests.order_payload(v_oid, tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.id('emp.eko'), 'PST-T1-GW-' || lpad(i::text, 4, '0'), '[{"sku":"MNM-AIR-600","qty":"1"}]', 'held', 1, '{}');
    v_res := public.sync_push(tests.uuid('230:gw:push:' || i), 'order', 'upsert', v_ord);
    if v_res ->> 'status' <> 'applied' then
      raise exception 'hold % failed: %', i, v_res;
    end if;
    if i <= 10 then
      perform public.gateway_charge_open(jsonb_build_object(
        'id', tests.uuid('230:gw:chg:' || i), 'store_id', tests.id('store.pst'),
        'payment_method_id', (select value #>> '{}' from t_v where name = 'qris_dyn'),
        'order_id', v_oid, 'order_number', 'PST-T1-GW-' || lpad(i::text, 4, '0'),
        'order_version', 1, 'amount', 4000));
    end if;
  end loop;
end $$;

-- [20]
select throws_like(
  $$select public.gateway_charge_open(jsonb_build_object(
      'id', tests.uuid('230:gw:chg:11'), 'store_id', tests.id('store.pst'),
      'payment_method_id', (select value #>> '{}' from t_v where name = 'qris_dyn'),
      'order_id', tests.uuid('230:gw:ord:11'), 'order_number', 'PST-T1-GW-0011',
      'order_version', 1, 'amount', 4000))$$,
  'rate_limited%', 'H-3: 11th pending QRIS charge on one terminal is rejected with rate_limited');

-- [21] Exponential backoff & check_attempts fairness in gateway_charges_due
select pg_temp.act_as_service();
insert into t_v values ('claim1', jsonb_build_object(
  'first',  public.gateway_charge_claim_check(tests.uuid('230:gw:chg:1')),
  'second', public.gateway_charge_claim_check(tests.uuid('230:gw:chg:1'))));
select ok(
  (select (value ->> 'first')::boolean and not (value ->> 'second')::boolean from t_v where name = 'claim1')
  and (select check_attempts from public.gateway_charges where id = tests.uuid('230:gw:chg:1')) = 1,
  'H-3: gateway_charge_claim_check enforces backoff and increments check_attempts');

-- [22] Dedicated gateway_charge_claim_cancel cooldown is independent of claim_check
select ok(
  public.gateway_charge_claim_cancel(tests.uuid('230:gw:chg:1'))
  and not public.gateway_charge_claim_cancel(tests.uuid('230:gw:chg:1')),
  'M-5: gateway_charge_claim_cancel works right after claim_check and blocks rapid retries');

-- Clean up the 10 pending charges so shift close tests later aren't blocked
select tests.act_as_postgres();
update public.gateway_charges set status = 'cancelled' where id in (
  select tests.uuid('230:gw:chg:' || g) from generate_series(1, 10) g);

-- =============================================================================
-- 6. H-4: Deactivated Staff Bounds & deactivated_at Grace
-- =============================================================================
select tests.act_as(tests.id('user.device_pst'));
-- Create a completed sale by emp.eko so we can attempt void/refund by deactivated employee
select is(
  pg_temp.code_of('h4:setup_sale', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:h4'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.id('emp.eko'), 'PST-T1-230-H4', '[{"sku":"MNM-AIR-600","qty":"2"}]', 'completed', 1, '{}')),
  'applied', 'H-4 setup: baseline order applied');

select tests.act_as_postgres();
update public.employees set is_active = false where id = tests.uuid('230:emp:deact');
-- Backdate deactivated_at by 2 hours so an order at now() is strictly past deactivated_at + 1h
update public.employees set deactivated_at = now() - interval '2 hours' where id = tests.uuid('230:emp:deact');
select tests.act_as(tests.id('user.device_pst'));

-- [24] Deactivated staff rejected on order.void
select is(
  pg_temp.code_of('h4:void', 'order', 'void', jsonb_build_object(
    'order_id', tests.uuid('230:ord:h4'), 'voided_by', tests.uuid('230:emp:deact'),
    'approved_by', tests.id('emp.budi'), 'reason', 'Deact void', 'shift_id', tests.uuid('230:shift:t1'))),
  'permission_denied', 'H-4: deactivated staff is rejected on order.void');

-- [25] Deactivated staff rejected on refund.create
select is(
  pg_temp.code_of('h4:refund', 'refund', 'create', jsonb_build_object(
    'id', tests.uuid('230:ref:h4'), 'order_id', tests.uuid('230:ord:h4'),
    'shift_id', tests.uuid('230:shift:t1'), 'refund_number', 'R-PST-230-H4',
    'method_type', 'cash', 'amount', 4000, 'reason', 'Deact refund', 'restock', true,
    'employee_id', tests.uuid('230:emp:deact'), 'approved_by', tests.id('emp.budi'),
    'items', jsonb_build_array(jsonb_build_object(
      'id', tests.uuid('230:ref:h4:i1'),
      'order_item_id', (select id from public.order_items where order_id = tests.uuid('230:ord:h4') limit 1),
      'quantity', '1', 'amount', 4000)))),
  'permission_denied', 'H-4: deactivated staff is rejected on refund.create');

-- [26] Deactivated staff rejected on shift.open (on T3 which has no open shift)
select tests.act_as(tests.uuid('230:user:anon_t3'));
select is(
  pg_temp.code_of('h4:shiftopen', 'shift', 'open', jsonb_build_object(
    'id', tests.uuid('230:shift:deact'), 'store_id', tests.id('store.pst'),
    'opened_by', tests.uuid('230:emp:deact'), 'opened_at', now(), 'opening_cash', 0)),
  'permission_denied', 'H-4: deactivated staff is rejected on shift.open');

-- [27] Deactivated staff rejected on audit.log & on post-deactivation orders (> deactivated_at + 1h)
select tests.act_as(tests.id('user.device_pst'));
select is(
  pg_temp.code_of('h4:audit', 'audit', 'log', jsonb_build_object(
    'action', 'pos.receipt_reprint', 'entity_type', 'order', 'entity_id', tests.uuid('230:ord:h4'),
    'actor_employee_id', tests.uuid('230:emp:deact')))
  || ':' ||
  pg_temp.code_of('h4:postorder', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:h4post'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.uuid('230:emp:deact'), 'PST-T1-230-H4P', '[{"sku":"MNM-AIR-600","qty":"1"}]', 'completed', 1, '{}')),
  'permission_denied:permission_denied', 'H-4: deactivated staff rejected on audit.log and post-deactivation sales');

-- [28] Pre-deactivation offline cash_movement within grace is accepted AND raises SALE_REVIEW alert
insert into t_v values ('cm_grace_res', to_jsonb(
  pg_temp.code_of('h4:cmgrace', 'cash_movement', 'create', jsonb_build_object(
    'id', tests.uuid('230:cm:grace'), 'shift_id', tests.uuid('230:shift:t1'),
    'movement_type', 'out', 'amount', 5000, 'reason', 'Beli kantong plastik',
    'employee_id', tests.uuid('230:emp:deact'), 'occurred_at', now() - interval '3 hours'))));
select tests.act_as_postgres();
select is(
  (select value #>> '{}' from t_v where name = 'cm_grace_res')
  || ':' ||
  (select count(*)::text from public.alerts
   where alert_type = 'SALE_REVIEW' and reference_type = 'cash_movement'
     and reference_id = tests.uuid('230:cm:grace')),
  'applied:1', 'H-4: pre-deactivation offline cash_movement succeeds and raises SALE_REVIEW alert');

-- =============================================================================
-- 7. H-5: Goods Receipts Direct-Insert Bypass & Cost Override Guards
-- =============================================================================
select tests.act_as(tests.id('user.manager_pst'));
-- [29] Direct INSERT into goods_receipts without purchase_order_id is blocked
select throws_like(
  $$insert into public.goods_receipts (id, store_id, receipt_number, supplier_id, received_by)
    values (tests.uuid('230:gr:nopo'), tests.id('store.pst'), 'GR-NOPO-230',
            (select (value #>> '{}')::uuid from t_v where name = 'supplier'), tests.id('emp.budi'))$$,
  'po_required%', 'H-5: direct goods_receipts insert without purchase_order_id is rejected');

-- Create an ordered PO for goods receipt item tests
insert into t_v values ('po_230', public.save_purchase_order(jsonb_build_object(
  'id', tests.uuid('230:po:1'), 'store_id', tests.id('store.pst'),
  'supplier_id', (select value #>> '{}' from t_v where name = 'supplier'),
  'items', jsonb_build_array(jsonb_build_object(
    'variant_id', tests.variant('MNM-AIR-600'), 'quantity_ordered', '10', 'unit_cost', 2600)))));
select public.set_purchase_order_status(tests.uuid('230:po:1'), 'ordered');

insert into public.goods_receipts (id, store_id, purchase_order_id, receipt_number, supplier_id, received_by)
values (tests.uuid('230:gr:budi'), tests.id('store.pst'), tests.uuid('230:po:1'), 'GR-PST-230-001',
        (select (value #>> '{}')::uuid from t_v where name = 'supplier'), tests.id('emp.budi'));

-- [30] Receiver employee cannot append items to Budi's goods receipt
select tests.act_as(tests.uuid('230:user:recv'));
select throws_like(
  $$insert into public.goods_receipt_items (goods_receipt_id, store_id, purchase_order_item_id, variant_id, quantity, unit_cost)
    values (tests.uuid('230:gr:budi'), tests.id('store.pst'),
            (select id from public.purchase_order_items where purchase_order_id = tests.uuid('230:po:1') limit 1),
            tests.variant('MNM-AIR-600'), 1, 2600)$$,
  'actor_mismatch%', 'H-5: cannot append goods_receipt_items to another employee''s receipt');

-- [31] Receiver without purchase.manage/catalog.manage cannot override PO unit_cost on own receipt
insert into public.goods_receipts (id, store_id, purchase_order_id, receipt_number, supplier_id, received_by)
values (tests.uuid('230:gr:recv'), tests.id('store.pst'), tests.uuid('230:po:1'), 'GR-PST-230-002',
        (select (value #>> '{}')::uuid from t_v where name = 'supplier'), tests.uuid('230:emp:recv'));
select throws_like(
  $$insert into public.goods_receipt_items (goods_receipt_id, store_id, purchase_order_item_id, variant_id, quantity, unit_cost)
    values (tests.uuid('230:gr:recv'), tests.id('store.pst'),
            (select id from public.purchase_order_items where purchase_order_id = tests.uuid('230:po:1') limit 1),
            tests.variant('MNM-AIR-600'), 1, 999999)$$,
  'permission_denied%', 'H-5: inventory.receive-only user cannot override PO unit_cost');

-- [32] Direct goods_receipts insert is audited in audit_log
select tests.act_as_postgres();
select ok(
  exists (select 1 from public.audit_log
          where entity_type = 'goods_receipts' and entity_id = tests.uuid('230:gr:budi')
            and action = 'data.insert'),
  'H-5: direct goods_receipts insert writes an audit_log entry');

-- =============================================================================
-- 8. H-6: 6-Digit PIN Enforcement, Weak PIN Rejection & Owner Broadcast Guard
-- =============================================================================
select tests.act_as(tests.id('user.manager_pst'));
-- [33] 4-digit PINs rejected as invalid_pin; weak 6-digit PINs rejected as weak_pin
select throws_like($$select public.set_employee_pin(tests.id('emp.eko'), '4829')$$,   'invalid_pin%', 'H-6: 4-digit PIN rejected');
select throws_like($$select public.set_employee_pin(tests.id('emp.eko'), '012345')$$, 'weak_pin%',    'H-6: 012345 rejected');
select throws_like($$select public.set_employee_pin(tests.id('emp.eko'), '112233')$$, 'weak_pin%',    'H-6: 112233 rejected');
select throws_like($$select public.set_employee_pin(tests.id('emp.eko'), '121212')$$, 'weak_pin%',    'H-6: 121212 rejected');
select throws_like($$select public.set_employee_pin(tests.id('emp.eko'), '234567')$$, 'weak_pin%',    'H-6: 234567 rejected');
-- [38] Strong 6-digit PIN accepted (bcrypt cost 12)
select lives_ok($$select public.set_employee_pin(tests.id('emp.eko'), '739158')$$, 'H-6: non-trivial 6-digit PIN accepted');
select tests.act_as_postgres();
select ok(
  (select pin_hash like '$2a$12$%' or pin_hash like '$2b$12$%' from public.employee_pins where employee_id = tests.id('emp.eko')),
  'H-6: PIN is hashed with bcrypt cost 12');

-- H-6: Owner offline pin_hash is null on unassigned branch terminals
select tests.act_as(tests.id('user.device_pst'));
select is((select pin_hash from public.device_staff() where employee_id = tests.id('emp.owner')), null::text,
  'H-6: unassigned all_stores owner pin_hash is omitted from device_staff()');

-- H-9: Dual-control on post-print void & no-sale drawer when 2 authorized staff exist in store
select tests.act_as_postgres();
insert into public.employee_stores (employee_id, store_id)
values (tests.id('emp.owner'), tests.id('store.pst')) on conflict do nothing;
select tests.act_as(tests.id('user.device_pst'));
select is(
  public.sync_push(tests.uuid('230:p:h9-drawer'), 'audit', 'log', jsonb_build_object(
    'id', tests.uuid('230:aud:h9-drawer'),
    'store_id', tests.id('store.pst'),
    'action', 'pos.drawer_open_no_sale',
    'actor_employee_id', tests.id('emp.budi'),
    'approver_employee_id', tests.id('emp.budi'),
    'details', jsonb_build_object('reason', 'Self drawer open')
  )) ->> 'code',
  'independent_approval', 'H-9: self-approved no-sale drawer open rejected when another authorized colleague exists');
insert into t_v values ('h9_ord',
  tests.order_payload(tests.uuid('230:ord:h9'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
    tests.id('emp.budi'), 'PST-T1-230-H9', '[{"sku":"MNM-AIR-600","qty":"1"}]', 'completed', 1,
    jsonb_build_object('payments', jsonb_build_array(jsonb_build_object('method', 'cash', 'tendered', 5000)))));
select pg_temp.send('h9:sale', 'order', 'upsert', (select value from t_v where name = 'h9_ord'));
select pg_temp.send('h9:print', 'order', 'mark_printed',
  jsonb_build_object('order_id', tests.uuid('230:ord:h9'), 'printed_at', now()));
select is(
  public.sync_push(tests.uuid('230:p:h9-void'), 'order', 'void', jsonb_build_object(
    'order_id', tests.uuid('230:ord:h9'),
    'voided_by', tests.id('emp.budi'),
    'approved_by', tests.id('emp.budi'),
    'reason', 'Self void printed receipt',
    'shift_id', tests.uuid('230:shift:t1')
  )) ->> 'code',
  'independent_approval', 'H-9: self-approved post-print void rejected when another authorized colleague exists');
select tests.act_as_postgres();
delete from public.employee_stores
where employee_id = tests.id('emp.owner') and store_id = tests.id('store.pst');

-- =============================================================================
-- 9. M-1: Paid-QRIS Held Order Tampering & Shift Close Note Bypass
-- =============================================================================
select tests.act_as(tests.id('user.device_pst'));
insert into t_v values ('m1_held',
  tests.order_payload(tests.uuid('230:ord:m1'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
    tests.id('emp.eko'), 'PST-T1-230-M1', '[{"sku":"MNM-AIR-600","qty":"2"}]', 'held', 1, '{}'));
select pg_temp.send('m1:hold', 'order', 'upsert', (select value from t_v where name = 'm1_held'));
select public.gateway_charge_open(jsonb_build_object(
  'id', tests.uuid('230:chg:m1'), 'store_id', tests.id('store.pst'),
  'payment_method_id', (select value #>> '{}' from t_v where name = 'qris_dyn'),
  'order_id', tests.uuid('230:ord:m1'), 'order_number', 'PST-T1-230-M1',
  'order_version', 1, 'amount', 8000));
select pg_temp.act_as_service();
select public.gateway_charge_settle(tests.uuid('230:chg:m1'), 'paid', 8000, 'trx-m1-paid', '{}'::jsonb);

select tests.act_as(tests.id('user.device_pst'));
-- [38] Cannot swap items OR detach shift_id on held order after QRIS charge is paid
select is(
  pg_temp.code_of('m1:detach', 'order', 'upsert',
    jsonb_set(jsonb_set((select value from t_v where name = 'm1_held'), '{version}', '2'), '{shift_id}', 'null'::jsonb))
  || ':' ||
  pg_temp.code_of('m1:swapitems', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:m1'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.id('emp.eko'), 'PST-T1-230-M1', '[{"sku":"MNM-AIR-600","qty":"1"}]', 'held', 2, '{}')),
  'gateway_unconfirmed:gateway_unconfirmed', 'M-1: detaching shift_id or swapping items after paid QRIS is blocked');

-- Complete the paid QRIS order cleanly so shift can later close
select pg_temp.send('m1:complete', 'order', 'upsert',
  jsonb_set(
    tests.order_payload(tests.uuid('230:ord:m1'), tests.id('store.pst'), tests.uuid('230:shift:t1'),
      tests.id('emp.eko'), 'PST-T1-230-M1', '[{"sku":"MNM-AIR-600","qty":"2"}]', 'completed', 2,
      '{"payments":[{"method":"qris_dynamic"}]}'),
    '{payments,0,id}', to_jsonb(tests.uuid('230:chg:m1'))));

-- [39] shift.close with client_expected_cash == counted_cash but counted_cash <> server expected requires note
select is(
  pg_temp.code_of('m1:closenote', 'shift', 'close', jsonb_build_object(
    'id', tests.uuid('230:shift:t1'), 'closed_by', tests.id('emp.eko'),
    'counted_cash', 1, 'client_expected_cash', 1)),
  'shift_note_required', 'M-1: spoofing client_expected_cash cannot bypass shift close discrepancy note');

-- =============================================================================
-- 10. M-2: Cross-Terminal Void Bypass & Closed-Shift Void LATE_SYNC Alert
-- =============================================================================
-- [40] T3 trying to void T1's open-shift order with shift_id = null is rejected
select tests.act_as(tests.uuid('230:user:anon_t3'));
select is(
  pg_temp.code_of('m2:xvoid', 'order', 'void', jsonb_build_object(
    'order_id', tests.uuid('230:ord:h4'), 'voided_by', tests.id('emp.eko'),
    'approved_by', tests.id('emp.budi'), 'reason', 'Cross terminal void', 'shift_id', null)),
  'shift_other_device', 'M-2: another terminal cannot void T1 open-shift order by passing shift_id=null');

-- Close T1's shift with a note, then void h4 -> succeeds and writes LATE_SYNC alert
select tests.act_as(tests.id('user.device_pst'));
select pg_temp.send('m2:close_t1', 'shift', 'close', jsonb_build_object(
  'id', tests.uuid('230:shift:t1'), 'closed_by', tests.id('emp.eko'),
  'counted_cash', 1, 'note', 'Selisih uji 230'));
-- [41]
insert into t_v values ('closed_void_res', to_jsonb(
  pg_temp.code_of('m2:closedvoid', 'order', 'void', jsonb_build_object(
    'order_id', tests.uuid('230:ord:h4'), 'voided_by', tests.id('emp.eko'),
    'approved_by', tests.id('emp.budi'), 'reason', 'Late void after close',
    'shift_id', tests.uuid('230:shift:t1')))));
select tests.act_as_postgres();
select is(
  (select value #>> '{}' from t_v where name = 'closed_void_res')
  || ':' ||
  (select count(*)::text from public.alerts
   where alert_type = 'LATE_SYNC' and reference_type = 'order'
     and reference_id = tests.uuid('230:ord:h4')),
  'applied:1', 'M-2: voiding an order in a closed shift succeeds and raises LATE_SYNC alert');
select tests.act_as(tests.id('user.device_pst'));

-- Open a fresh shift on T1 for remaining tests
select tests.open_shift('230:shift:t1b', tests.id('store.pst'), tests.id('emp.eko'), 100000);

-- =============================================================================
-- 11. M-3: Timestamp Bounds & Online History Fallback Prevention
-- =============================================================================
-- [42] Future ordered_at rejected
select is(
  pg_temp.code_of('m3:future', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:fut'), tests.id('store.pst'), tests.uuid('230:shift:t1b'),
      tests.id('emp.eko'), 'PST-T1-230-FUT', '[{"sku":"MNM-AIR-600","qty":"1"}]', 'completed', 1,
      jsonb_build_object('ordered_at', now() + interval '2 hours'))),
  'invalid_timestamp', 'M-3: future ordered_at (> now + 15 min) is rejected');

-- Create a completed order for refund/void timestamp ordering tests
select pg_temp.send('m3:base_ok', 'order', 'upsert',
  tests.order_payload(tests.uuid('230:ord:m3'), tests.id('store.pst'), tests.uuid('230:shift:t1b'),
    tests.id('emp.eko'), 'PST-T1-230-M3', '[{"sku":"MNM-AIR-600","qty":"2"}]', 'completed', 1, '{}'));

-- [43] refunded_at < order.completed_at rejected
select is(
  pg_temp.code_of('m3:badref_ts', 'refund', 'create', jsonb_build_object(
    'id', tests.uuid('230:ref:badts'), 'order_id', tests.uuid('230:ord:m3'),
    'shift_id', tests.uuid('230:shift:t1b'), 'refund_number', 'R-PST-230-TS',
    'method_type', 'cash', 'amount', 4000, 'reason', 'Backdated refund', 'restock', true,
    'employee_id', tests.id('emp.eko'), 'approved_by', tests.id('emp.budi'),
    'refunded_at', now() - interval '1 hour',
    'items', jsonb_build_array(jsonb_build_object(
      'id', tests.uuid('230:ref:badts:i1'),
      'order_item_id', (select id from public.order_items where order_id = tests.uuid('230:ord:m3') limit 1),
      'quantity', '1', 'amount', 4000)))),
  'invalid_timestamp', 'M-3: refunded_at earlier than order.completed_at is rejected');

-- [44] voided_at < order.completed_at rejected
select is(
  pg_temp.code_of('m3:badvoid_ts', 'order', 'void', jsonb_build_object(
    'order_id', tests.uuid('230:ord:m3'), 'voided_by', tests.id('emp.eko'),
    'approved_by', tests.id('emp.budi'), 'reason', 'Backdated void',
    'shift_id', tests.uuid('230:shift:t1b'), 'voided_at', now() - interval '1 hour')),
  'invalid_timestamp', 'M-3: voided_at earlier than order.completed_at is rejected');

-- [45] Voucher order backdated > 30 days rejected
select is(
  pg_temp.code_of('m3:oldvoucher', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:oldv'), tests.id('store.pst'), tests.uuid('230:shift:t1b'),
      tests.id('emp.eko'), 'PST-T1-230-OLDV', '[{"sku":"MNM-JUS-1L","qty":"6"}]', 'completed', 1,
      jsonb_build_object('ordered_at', now() - interval '45 days',
                         'voucher', jsonb_build_object('code', 'HEMAT10', 'amount', 12600)))),
  'voucher_invalid', 'M-3: voucher order backdated beyond 30 days is rejected');

-- [46] Order timestamped AFTER store_settings change cannot abuse old discount_approval_bps history
select tests.act_as_postgres();
update public.store_settings set discount_approval_bps = 500 where store_id = tests.id('store.pst');
-- Backdate history changed_at by 1 hour so current order is strictly AFTER the change
update app.settings_history set changed_at = now() - interval '1 hour'
where source = 'store_settings' and row_id = tests.id('store.pst')::text;
select tests.act_as(tests.id('user.device_pst'));
select is(
  pg_temp.code_of('m3:posthist', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:posth'), tests.id('store.pst'), tests.uuid('230:shift:t1b'),
      tests.id('emp.eko'), 'PST-T1-230-POSTH', '[{"sku":"MNM-AIR-600","qty":"10"}]', 'completed', 1,
      '{"bill_discount":{"amount":4000}}')),
  'approval_required', 'M-3: post-change order cannot fall back to older higher discount threshold');
select tests.act_as_postgres();
update public.store_settings set discount_approval_bps = 2000 where store_id = tests.id('store.pst');

-- =============================================================================
-- 12. M-4: Staff Invite Inactive Block, Rate Limit & Actor Audit
-- =============================================================================
select tests.act_as(tests.id('user.manager_pst'));
-- [47] Inactive employee cannot be invited
select throws_like(
  $$select public.prepare_staff_invite(tests.uuid('230:emp:inact'), 'inact230@toko.id')$$,
  'employee_inactive%', 'M-4: prepare_staff_invite rejects inactive employee');

-- [48] Link login with actor_employee_id records actor + store_id; audit_staff_invite_resend logs resend; 4th in 15m hits rate_limited
select ok(not public.prepare_staff_invite(tests.uuid('230:emp:invite'), 'target230@toko.id'),
  'M-4: first prepare_staff_invite succeeds');
select tests.act_as_postgres();
insert into auth.users (id, email, aud, role, is_anonymous, email_confirmed_at, created_at, updated_at)
values (tests.uuid('230:user:invited'), 'target230@toko.id', 'authenticated', 'authenticated', false, null, now(), now());
select pg_temp.act_as_service();
select public.link_staff_login(tests.uuid('230:emp:invite'), tests.uuid('230:user:invited'), 'target230@toko.id', tests.id('emp.budi'));
select public.audit_staff_invite_resend(tests.uuid('230:emp:invite'), 'target230@toko.id', tests.id('emp.budi'));
select public.audit_staff_invite_resend(tests.uuid('230:emp:invite'), 'target230@toko.id', tests.id('emp.budi'));

select tests.act_as_postgres();
-- [49]
select ok(
  exists (select 1 from public.audit_log
          where action = 'employee.invited' and entity_id = tests.uuid('230:emp:invite')
            and actor_employee_id = tests.id('emp.budi') and store_id = tests.id('store.pst'))
  and (select count(*) from public.audit_log
       where action = 'employee.invite_resent' and entity_id = tests.uuid('230:emp:invite')) = 2,
  'M-4: link_staff_login & audit_staff_invite_resend record actor_employee_id and store_id');

select tests.act_as(tests.id('user.manager_pst'));
-- [50] 3 invites/resends logged in last 15 min -> 4th hits rate_limited
select throws_like(
  $$select public.prepare_staff_invite(tests.uuid('230:emp:invite'), 'target230@toko.id')$$,
  'rate_limited%', 'M-4: prepare_staff_invite rate-limits at 3 attempts per 15 minutes');

-- =============================================================================
-- 13. M-6: Customer/Loyalty Isolation, Cross-Store Alert Block, Overdraft & Inactive Customer
-- =============================================================================
select tests.act_as(tests.uuid('230:user:kitchen'));
-- [51] Kitchen user sees 0 rows in customers & loyalty_ledger
select is(
  (select count(*)::int from public.customers) + (select count(*)::int from public.loyalty_ledger),
  0, 'M-6: kitchen role cannot read customers or loyalty_ledger');

-- [52] Cross-store customer.upsert with foreign store_id is rejected
select tests.act_as(tests.id('user.device_pst'));
select is(
  pg_temp.code_of('m6:xcust', 'customer', 'upsert', jsonb_build_object(
    'id', tests.uuid('230:cust:x'), 'store_id', tests.id('store.bks'),
    'name', 'Injected', 'phone', '081234567890', 'employee_id', tests.id('emp.eko'))),
  'store_mismatch', 'M-6: customer.upsert rejects cross-store store_id');

-- [53] Back-office online sale cannot overdraft customer points (points_insufficient)
select tests.act_as(tests.id('user.manager_pst'));
select is(
  pg_temp.code_of('m6:overdraft', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:ovd'), tests.id('store.pst'), tests.uuid('230:shift:t1b'),
      tests.id('emp.budi'), 'PST-BO-230-OVD', '[{"sku":"MNM-JUS-1L","qty":"6"}]', 'completed', 1,
      jsonb_build_object('customer_id', tests.customer(3), 'points_redeemed', 999))),
  'points_insufficient', 'M-6: online order cannot overdraft customer loyalty points');

-- [54] Inactive customer rejected online (back-office) and flagged needs_review offline (terminal)
select tests.act_as(tests.id('user.manager_pst'));
insert into t_v values ('inact_online', to_jsonb(
  pg_temp.code_of('m6:inact_online', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:inact_bo'), tests.id('store.pst'), tests.uuid('230:shift:t1b'),
      tests.id('emp.budi'), 'PST-BO-230-INK', '[{"sku":"MNM-AIR-600","qty":"2"}]', 'completed', 1,
      jsonb_build_object('customer_id', tests.uuid('230:cust:inact'),
                         'payments', jsonb_build_array(jsonb_build_object('method', 'kasbon')))))));
select tests.act_as(tests.id('user.device_pst'));
insert into t_v values ('inact_offline', to_jsonb(
  pg_temp.code_of('m6:inact_kasbon', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:inactk'), tests.id('store.pst'), tests.uuid('230:shift:t1b'),
      tests.id('emp.eko'), 'PST-T1-230-INK', '[{"sku":"MNM-AIR-600","qty":"2"}]', 'completed', 1,
      jsonb_build_object('customer_id', tests.uuid('230:cust:inact'),
                         'payments', jsonb_build_array(jsonb_build_object('method', 'kasbon')))))));
select is(
  (select value #>> '{}' from t_v where name = 'inact_online')
  || ':' ||
  (select value #>> '{}' from t_v where name = 'inact_offline')
  || ':' ||
  (select coalesce(review_reason, '') from public.orders where id = tests.uuid('230:ord:inactk')),
  'customer_inactive:applied:customer_inactive',
  'M-6: inactive customer kasbon is rejected online and flagged customer_inactive offline');

-- =============================================================================
-- 14. M-7: Storage SVG Removal
-- =============================================================================
select tests.act_as_postgres();
-- [55]
select ok(
  not ('image/svg+xml' = any (select unnest(allowed_mime_types) from storage.buckets where id = 'business-assets')),
  'M-7: image/svg+xml removed from business-assets storage bucket');

-- =============================================================================
-- 15. L-1: order.mark_printed Permission & staff_overview Restriction
-- =============================================================================
select tests.act_as(tests.uuid('230:user:kitchen'));
-- [56]
select is(
  pg_temp.code_of('l1:print', 'order', 'mark_printed', jsonb_build_object('order_id', tests.uuid('230:ord:m3'))),
  'permission_denied', 'L-1: kitchen role cannot call order.mark_printed');

select tests.act_as(tests.id('user.cashier_pst'));
-- [57]
select is(
  (select count(*)::int from public.staff_overview()),
  0, 'L-1: cashier without employee.manage sees 0 rows in staff_overview()');

-- =============================================================================
-- 16. L-2: Auth-Before-Lookup & sync_push Size Cap / Error Sanitization
-- =============================================================================
select tests.act_as(tests.uuid('230:user:unlinked'));
-- [58] Unlinked user gets permission_denied (not device_not_found / shift_not_found)
select throws_like(
  $$select public.revoke_device(tests.uuid('230:nonexistent'), 'probe')$$,
  'permission_denied%', 'L-2: unlinked user gets permission_denied before device lookup');

select tests.act_as(tests.id('user.device_pst'));
-- [59] sync_push rejects >256KB payload with payload_too_large
select is(
  pg_temp.code_of('l2:big', 'audit', 'log', jsonb_build_object(
    'action', 'pos.receipt_reprint', 'actor_employee_id', tests.id('emp.eko'),
    'details', jsonb_build_object('blob', repeat('A', 270000)))),
  'payload_too_large', 'L-2: sync_push rejects payloads exceeding 256 KB');

-- =============================================================================
-- 17. L-3: Pairing Cap, Inactive Store, requires_reference & import_catalog Dedup
-- =============================================================================
-- [60] debit_card without reference -> payment_reference_required
select is(
  pg_temp.code_of('l3:noref', 'order', 'upsert',
    tests.order_payload(tests.uuid('230:ord:noref'), tests.id('store.pst'), tests.uuid('230:shift:t1b'),
      tests.id('emp.eko'), 'PST-T1-230-NOREF', '[{"sku":"MNM-AIR-600","qty":"2"}]', 'completed', 1,
      '{"payments":[{"method":"debit"}]}')),
  'payment_reference_required', 'L-3: card payment without reference is rejected when requires_reference=true');

-- [61] sync_push sanitizes unexpected SQL errors into db_* without leaking table/column details
insert into t_v values ('sqlerr_res', pg_temp.send('l2:sqlerr', 'order', 'upsert', jsonb_build_object(
  'id', 'not-a-uuid', 'store_id', tests.id('store.pst'), 'shift_id', tests.uuid('230:shift:t1b'),
  'cashier_id', tests.id('emp.eko'), 'status', 'open', 'version', 1)));
select ok(
  (select (value ->> 'code') like 'db_%'
      and (value ->> 'message') = 'request failed database validation'
   from t_v where name = 'sqlerr_res'),
  'L-2: sync_push sanitizes unexpected SQL exceptions without leaking internals');

-- [62] 11th active unused pairing code on store.pst hits rate_limited
select tests.act_as(tests.id('user.manager_pst'));
do $$
declare i integer;
begin
  for i in 1..10 loop
    perform public.create_device_pairing_code(tests.id('store.pst'), 'Cap Terminal ' || i);
  end loop;
end $$;
select throws_like(
  $$select public.create_device_pairing_code(tests.id('store.pst'), 'Cap Terminal 11')$$,
  'rate_limited%', 'L-3: 11th active unused pairing code for one store is rate_limited');

-- [63] pair_device rejects pairing against an inactive store
select tests.act_as_postgres();
insert into public.device_pairing_codes (store_id, code_hash, device_name, expires_at, created_by)
values (tests.uuid('230:store:off'), encode(extensions.digest('OFFSTORE', 'sha256'), 'hex'),
        'Off Terminal', now() + interval '15 minutes', tests.id('emp.owner'));
select tests.act_as(tests.uuid('230:user:anon_t5'));
select throws_like(
  $$select public.pair_device('OFFSTORE', 'android', '1.0.0')$$,
  'pairing_code_invalid%', 'L-3: pair_device refuses pairing to an inactive store');

-- [64] import_catalog deduplicates mixed-case store stock columns ('pst' & 'PST') into one opname
select tests.act_as(tests.id('user.owner'));
select is(
  (public.import_catalog(jsonb_build_array(
    jsonb_build_object(
      'row', 1, 'sku', 'MNM-AIR-600', 'product_name', 'Air Mineral 600ml', 'variant_name', '600ml',
      'category', 'Minuman', 'unit', 'pcs', 'price', 4000, 'cost', 2600,
      'track_stock', true, 'taxable', true, 'stock', jsonb_build_object('pst', '12', 'PST', '15'))
  )) ->> 'stock_lines')::int,
  1, 'L-3: import_catalog normalizes mixed-case store stock keys into one deduplicated opname line');

select * from finish();
rollback;
