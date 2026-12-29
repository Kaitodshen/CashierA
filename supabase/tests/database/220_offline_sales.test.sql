-- Sales rung up offline must still be booked after the shop changed something:
-- a promo, voucher or kasbon was switched off, the points or discount rules
-- changed, the cashier was deactivated, or the terminal was paired again.
-- They are booked and flagged for review; real errors are still refused.
begin;
create extension if not exists pgtap with schema extensions;
select plan(44);
select tests.act_as_postgres();
grant usage on schema tests to service_role;
grant execute on all functions in schema tests to service_role;

-- The same bill as 130_pos: promo 3.500 on the mie line, manual 5.000.
create or replace function pg_temp.sale(p_status text, p_version integer, p_paid boolean)
returns jsonb language sql as $$
  select jsonb_build_object(
    'id', tests.uuid('220:order'), 'store_id', tests.id('store.pst'), 'shift_id', tests.uuid('220:shift'),
    'cashier_id', tests.id('emp.eko'), 'order_number', 'PST-T1-261222-0001', 'order_type', 'takeaway',
    'status', p_status, 'version', p_version, 'ordered_at', now(),
    'completed_at', case when p_status = 'completed' then now() end,
    'gross_total', 88500, 'item_discount_total', 3500, 'bill_discount_total', 5000,
    'points_redeemed', 0, 'points_discount', 0, 'net_total', 80000, 'service_charge_total', 0,
    'tax_total', 653, 'tax_inclusive', true, 'tax_rate_bps', 1100, 'service_charge_bps', 0,
    'service_charge_taxable', true, 'rounding_amount', 0, 'grand_total', 80000,
    'paid_total', case when p_paid then 80000 else 0 end,
    'change_total', case when p_paid then 20000 else 0 end, 'points_earned', 0,
    'items', jsonb_build_array(
      jsonb_build_object('id', tests.uuid('220:line:mie'), 'product_id', tests.product('mie-goreng'),
        'variant_id', tests.variant('MIE-GRG-ORI'), 'product_name', 'Mie Goreng Instan', 'variant_name', 'Original',
        'sku', 'MIE-GRG-ORI', 'quantity', '3.000', 'unit_price', 3500, 'modifiers_unit_total', 0,
        'gross_amount', 10500, 'item_discount_amount', 3500, 'bill_discount_amount', 412, 'net_amount', 6588,
        'tax_amount', 653, 'is_taxable', true, 'unit_cost', 2700, 'cost_amount', 8100, 'sort_order', 0),
      jsonb_build_object('id', tests.uuid('220:line:beras'), 'product_id', tests.product('beras-premium'),
        'variant_id', tests.variant('SMB-BRS-5KG'), 'product_name', 'Beras Premium 5 kg', 'variant_name', 'Default',
        'sku', 'SMB-BRS-5KG', 'quantity', '1.000', 'unit_price', 78000, 'modifiers_unit_total', 0,
        'gross_amount', 78000, 'item_discount_amount', 0, 'bill_discount_amount', 4588, 'net_amount', 73412,
        'tax_amount', 0, 'is_taxable', false, 'unit_cost', 70000, 'cost_amount', 70000, 'sort_order', 1)),
    'discounts', jsonb_build_array(
      jsonb_build_object('id', tests.uuid('220:disc:promo'), 'order_item_id', tests.uuid('220:line:mie'),
        'source', 'promotion', 'promotion_id', md5('cashiera:promo:b2g1-mie')::uuid,
        'description', 'Beli 2 Gratis 1 Mie Goreng', 'amount', 3500, 'discount_bps', 10000),
      jsonb_build_object('id', tests.uuid('220:disc:manual'), 'order_item_id', null, 'source', 'manual',
        'description', 'Diskon tagihan', 'amount', 5000, 'discount_bps', null)),
    'payments', case when p_paid then jsonb_build_array(
      jsonb_build_object('id', tests.uuid('220:pay:debit'),
        'payment_method_id', (select id from public.payment_methods where code = 'debit_card'),
        'method_type', 'card', 'amount', 50000, 'tendered_amount', null, 'change_amount', 0,
        'reference', 'APR-1188', 'status', 'paid', 'paid_at', now()),
      jsonb_build_object('id', tests.uuid('220:pay:cash'),
        'payment_method_id', (select id from public.payment_methods where code = 'cash'),
        'method_type', 'cash', 'amount', 30000, 'tendered_amount', 50000, 'change_amount', 20000,
        'reference', null, 'status', 'paid', 'paid_at', now()))
      else '[]'::jsonb end)
$$;
create or replace function pg_temp.act_as_service() returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('role', 'service_role', true);
end;
$$;
create temporary table t_p (name text primary key, payload jsonb not null);
grant select, insert, update on t_p to authenticated, service_role;
create or replace function pg_temp.ord(p_seed text, p_no text, p_lines jsonb, p_opt jsonb default '{}',
                                       p_cashier text default 'emp.eko')
returns jsonb language sql as $$
  select tests.order_payload(tests.uuid('220:' || p_seed), tests.id('store.pst'), tests.uuid('220:shift'),
    tests.id(p_cashier), 'PST-T1-261222-' || p_no, p_lines, 'completed', 1, p_opt)
$$;
create or replace function pg_temp.send(p_name text, p_entity text, p_action text, p_payload jsonb)
returns text language sql as $$
  select coalesce(r ->> 'code', r ->> 'status')
  from (select public.sync_push(tests.uuid('220:push:' || p_name), p_entity, p_action, p_payload) as r) x
$$;
create or replace function pg_temp.push(p_name text) returns text language sql as $$
  select pg_temp.send(p_name, 'order', 'upsert', (select payload from t_p where name = p_name))
$$;
create or replace function pg_temp.review(p_seed text) returns text language sql security definer as $$
  select review_reason from public.orders where id = tests.uuid('220:' || p_seed) and needs_review
$$;

-- What the till saved while it was offline, under the settings of that day.
insert into t_p values
  ('promo',    pg_temp.sale('completed', 1, true)),
  ('voucher',  pg_temp.ord('voucher', '0101', '[{"sku":"MNM-JUS-1L","qty":"6"}]', '{"voucher":{"code":"HEMAT10","amount":12600}}')),
  ('voucher2', pg_temp.ord('voucher2', '0102', '[{"sku":"MNM-JUS-1L","qty":"6"}]', '{"voucher":{"code":"HEMAT10","amount":12600}}')),
  ('inflated', pg_temp.ord('inflated', '0103', '[{"sku":"MNM-JUS-1L","qty":"6"}]', '{"voucher":{"code":"HEMAT10","amount":90000}}')),
  ('kasbon',   pg_temp.ord('kasbon', '0104', '[{"sku":"MNM-AIR-600","qty":"2"}]',
     jsonb_build_object('customer_id', tests.customer(1), 'payments', jsonb_build_array(jsonb_build_object('method', 'kasbon'))))),
  ('points',   pg_temp.ord('points', '0105', '[{"sku":"MNM-JUS-1L","qty":"6"}]', jsonb_build_object('customer_id', tests.customer(3)))),
  ('discount', pg_temp.ord('discount', '0106', '[{"sku":"MNM-JUS-1L","qty":"6"}]', '{"bill_discount":{"amount":12600}}')),
  ('control',  pg_temp.ord('control', '0107', '[{"sku":"MNM-JUS-1L","qty":"6"}]', jsonb_build_object('customer_id', tests.customer(3)))),
  ('staff',    pg_temp.ord('staff', '0108', '[{"sku":"MNM-AIR-600","qty":"1"}]')),
  ('approver', pg_temp.ord('approver', '0109', '[{"sku":"MNM-JUS-1L","qty":"6"}]',
     jsonb_build_object('bill_discount', jsonb_build_object('amount', 60000, 'approved_by', tests.id('emp.budi'))), 'emp.fitri')),
  ('qris',     pg_temp.ord('qris', '0110', '[{"sku":"MNM-AIR-600","qty":"2"}]', '{"payments":[{"method":"qris_dynamic"}]}')),
  ('qris2',    pg_temp.ord('qris2', '0111', '[{"sku":"MNM-AIR-600","qty":"2"}]', '{"payments":[{"method":"qris_dynamic"}]}')),
  ('old1',     pg_temp.ord('old1', '0112', '[{"sku":"MNM-AIR-600","qty":"1"}]', '{}', 'emp.fitri')),
  ('old2',     pg_temp.ord('old2', '0113', '[{"sku":"MNM-AIR-600","qty":"1"}]', '{}', 'emp.fitri'));
insert into t_p values
  ('bad-points', jsonb_set(pg_temp.ord('bad-points', '0114', '[{"sku":"MNM-JUS-1L","qty":"6"}]',
     jsonb_build_object('customer_id', tests.customer(3))), '{points_earned}', '999'));

select tests.act_as(tests.id('user.device_pst'));
select tests.open_shift('220:shift', tests.id('store.pst'), tests.id('emp.eko'), 200000);
select is(pg_temp.push('control'), 'applied', 'an ordinary sale is booked');
select is(pg_temp.review('control'), null, 'and is not flagged');

-- Settings changed while the till was offline ----------------------------------------------------
select tests.act_as_postgres();
update public.promotions set is_active = false where id = md5('cashiera:promo:b2g1-mie')::uuid;
update public.vouchers set is_active = false where code = 'HEMAT10';
update public.store_settings set kasbon_enabled = false, discount_approval_bps = 100 where store_id = tests.id('store.pst');
update public.business_profile set loyalty_earn_amount = loyalty_earn_amount * 2 where id = 1;
select tests.act_as(tests.id('user.device_pst'));
select is(pg_temp.push('promo'), 'applied', 'a sale with a promo that was switched off later is booked');
select ok(coalesce(pg_temp.review('order') like '%promotion_inactive%', false), 'and flagged: promotion_inactive');
select is(pg_temp.push('voucher'), 'applied', 'a sale with a voucher that was switched off later is booked');
select ok(coalesce(pg_temp.review('voucher') like '%voucher_inactive%', false), 'and flagged: voucher_inactive');
select is(pg_temp.push('kasbon'), 'applied', 'a kasbon sale made before kasbon was switched off is booked');
select ok(coalesce(pg_temp.review('kasbon') like '%kasbon_disabled%', false), 'and flagged: kasbon_disabled');
select is(pg_temp.push('points'), 'applied', 'a member sale under the earlier points rule is booked');
select ok(coalesce(pg_temp.review('points') like '%loyalty_rule_changed%', false), 'and flagged: loyalty_rule_changed');
select is(pg_temp.push('discount'), 'applied', 'a discount allowed under the earlier limit is booked');
select ok(coalesce(pg_temp.review('discount') like '%discount_limit_changed%', false), 'and flagged: discount_limit_changed');

select tests.act_as_postgres();
update public.vouchers set discount_value = 100, ends_at = now() - interval '1 day' where code = 'HEMAT10';
select tests.act_as(tests.id('user.device_pst'));
select is(pg_temp.push('voucher2'), 'applied', 'a voucher whose terms changed later is booked');
select ok(coalesce(pg_temp.review('voucher2') like '%voucher_changed%', false), 'and flagged: voucher_changed');
select is((select count(*)::int from public.alerts where alert_type = 'SALE_REVIEW' and reference_id = tests.uuid('220:voucher2')), 1,
  'the shop sees an alert for it');

-- Still refused: numbers no rule ever allowed
select is(pg_temp.push('inflated'), 'voucher_invalid', 'a voucher discount no version allowed is refused');
select is(pg_temp.push('bad-points'), 'points_earned_mismatch', 'points no rule ever gave are refused');

-- Dynamic QRIS money that has to go back by hand ------------------------------------------------------
create or replace function pg_temp.pay(p_name text) returns jsonb language sql security definer as $$
  select payload -> 'payments' -> 0 from t_p where name = p_name
$$;
create or replace function pg_temp.pay_qris(p_name text) returns void language plpgsql as $$
declare
  v_pay jsonb := pg_temp.pay(p_name);
begin
  perform tests.act_as(tests.id('user.device_pst'));
  perform pg_temp.send('hold:' || p_name, 'order', 'upsert',
    (select payload from t_p where name = p_name) || '{"status":"held","payments":[],"paid_total":0}'::jsonb);
  perform public.gateway_charge_open(jsonb_build_object('id', v_pay ->> 'id', 'store_id', tests.id('store.pst'),
    'payment_method_id', v_pay ->> 'payment_method_id', 'order_id', tests.uuid('220:' || p_name),
    'order_number', (select payload ->> 'order_number' from t_p where name = p_name),
    'order_version', 1, 'amount', (v_pay ->> 'amount')::bigint));
  perform pg_temp.act_as_service();
  perform public.gateway_charge_attach((v_pay ->> 'id')::uuid, 'mt-' || p_name, '0002', now() + interval '15 minutes', '{}');
  perform public.gateway_charge_settle((v_pay ->> 'id')::uuid, 'paid', (v_pay ->> 'amount')::bigint, 'mt-' || p_name);
  perform tests.act_as(tests.id('user.device_pst'));
end;
$$;
create or replace function pg_temp.due(p_name text) returns bigint language sql as $$
  select (to_jsonb(g) ->> 'return_due')::bigint
  from public.gateway_charge_list(tests.id('store.pst'), current_date - 1, current_date + 1) g
  where g.charge_id = (pg_temp.pay(p_name) ->> 'id')::uuid
$$;
select pg_temp.pay_qris('qris');
select pg_temp.pay_qris('qris2');
select tests.act_as_postgres();
update t_p set payload = payload || '{"version":2}'::jsonb where name in ('qris','qris2');
select tests.act_as(tests.id('user.device_pst'));
select is(pg_temp.push('qris') || pg_temp.push('qris2'), 'appliedapplied', 'two paid QRIS sales are booked');
select tests.act_as(tests.id('user.manager_pst'));
select is(pg_temp.due('qris'), 0::bigint, 'nothing to give back on a normal QRIS sale');
select tests.act_as(tests.id('user.device_pst'));
select is(pg_temp.send('void', 'order', 'void', jsonb_build_object('order_id', tests.uuid('220:qris'),
  'voided_by', tests.id('emp.budi'), 'approved_by', tests.id('emp.budi'), 'reason', 'Salah input', 'shift_id', tests.uuid('220:shift'))),
  'applied', 'one is voided');
select is(pg_temp.send('refund', 'refund', 'create', jsonb_build_object('id', tests.uuid('220:rf'), 'order_id', tests.uuid('220:qris2'),
  'refund_number', 'RF-220', 'reason', 'Dikembalikan satu', 'amount', (pg_temp.pay('qris2') ->> 'amount')::bigint / 2, 'method_type', 'qris',
  'restock', true, 'employee_id', tests.id('emp.eko'), 'approved_by', tests.id('emp.budi'), 'shift_id', tests.uuid('220:shift'),
  'items', jsonb_build_array(jsonb_build_object('id', tests.uuid('220:rfi'),
    'order_item_id', md5(tests.uuid('220:qris2')::text || ':item:1')::uuid, 'quantity', '1',
    'amount', (pg_temp.pay('qris2') ->> 'amount')::bigint / 2)))), 'applied', 'the other is half refunded by QRIS');
select tests.act_as(tests.id('user.manager_pst'));
select is(pg_temp.due('qris'), (pg_temp.pay('qris') ->> 'amount')::bigint, 'the voided sale shows its full amount to give back');
select is(pg_temp.due('qris2'), (pg_temp.pay('qris2') ->> 'amount')::bigint / 2, 'the refunded sale shows the refunded part');

-- Staff deactivated before their work arrived -----------------------------------------------------------
select tests.act_as_postgres();
update public.employees set is_active = false where id in (tests.id('emp.eko'), tests.id('emp.budi'));
select tests.act_as(tests.id('user.device_pst'));
select is(pg_temp.push('staff'), 'applied', 'a sale by a cashier who was deactivated later is booked');
select ok(coalesce(pg_temp.review('staff') like '%staff_inactive%', false), 'and flagged: staff_inactive');
select is(pg_temp.push('approver'), 'applied', 'a discount approved by a manager who was deactivated later is booked');
select ok(coalesce(pg_temp.review('approver') like '%staff_inactive%', false), 'and flagged: staff_inactive');
select is(pg_temp.send('cash', 'cash_movement', 'create', jsonb_build_object('id', tests.uuid('220:cm'), 'shift_id', tests.uuid('220:shift'),
  'movement_type', 'in', 'amount', 1000, 'reason', 'Uang kecil', 'employee_id', tests.id('emp.eko'))),
  'applied', 'their petty cash is booked too');
create or replace function pg_temp.online() returns void language sql security definer as $$
  select app.assert_actor(tests.id('emp.eko'), tests.id('store.pst'), 'pos.sell', 'cashier')
$$;
select throws_like('select pg_temp.online()', '%permission_denied%', 'outside the outbox a deactivated employee can do nothing');

-- A revoked terminal that is paired again ------------------------------------------------------------------
select tests.act_as_postgres();
insert into auth.users (id, aud, role, is_anonymous, created_at, updated_at) values
  (tests.uuid('220:new'), 'authenticated', 'authenticated', true, now(), now()),
  (tests.uuid('220:other'), 'authenticated', 'authenticated', true, now(), now());
insert into public.devices (id, store_id, auth_user_id, code, name, platform)
values (tests.uuid('220:t8'), tests.id('store.pst'), tests.uuid('220:other'), 'T8', 'Kasir 8', 'android');
create temporary table t_code (code text);
grant select, insert on t_code to authenticated;

select tests.act_as(tests.uuid('220:other'));
select is(pg_temp.push('old1'), 'shift_other_device', 'another terminal cannot sell into the shift of a working terminal');
select tests.act_as(tests.id('user.device_pst'));
select is(pg_temp.push('old1'), 'applied', 'the till itself can');

select tests.act_as(tests.id('user.owner'));
insert into t_code select public.create_device_pairing_code(tests.id('store.pst'), 'Kasir 1 lagi') ->> 'code';
select public.revoke_device(tests.id('device.pst'));
select tests.act_as(tests.id('user.device_pst'));
select is(pg_temp.push('old2'), 'not_a_member', 'a revoked terminal is refused');
select tests.act_as(tests.uuid('220:new'));
select isnt(public.pair_device((select code from t_code), 'windows', '1') ->> 'device_id', tests.id('device.pst')::text,
  'pairing again gives a new device');
select is(pg_temp.push('old1'), 'duplicate', 'a sale that had arrived before is confirmed, not refused');
select is(pg_temp.push('old2'), 'applied', 'a sale on the old shift is booked');
select is(pg_temp.send('close', 'shift', 'close', jsonb_build_object('id', tests.uuid('220:shift'), 'closed_by', tests.id('emp.fitri'),
  'counted_cash', 200000, 'note', 'Count recorded before terminal replacement')), 'applied', 'and the old shift can be closed');
select tests.act_as(tests.id('user.device_bks'));
select is(pg_temp.push('old1'), 'permission_denied', 'a terminal of another store cannot see the result');
select is(pg_temp.send('xstore', 'shift', 'close', jsonb_build_object('id', tests.uuid('220:shift'), 'closed_by', tests.id('emp.fitri'),
  'counted_cash', 0)), 'store_mismatch', 'nor touch the shift');

-- A till that lost its login is not revoked: it says so itself when it is paired again.
select tests.act_as_postgres();
insert into auth.users (id, aud, role, is_anonymous, created_at, updated_at)
values (tests.uuid('220:new2'), 'authenticated', 'authenticated', true, now(), now());
truncate t_code;
select tests.act_as(tests.id('user.owner'));
insert into t_code select public.create_device_pairing_code(tests.id('store.pst'), 'Kasir 8 lagi') ->> 'code';
select tests.act_as(tests.uuid('220:other'));
select throws_like(format('select public.retire_previous_device(%L)', tests.id('device.bks')), '%device_not_found%',
  'a terminal cannot retire one of another store');
select tests.act_as(tests.uuid('220:new2'));
select public.pair_device((select code from t_code), 'windows', '1');
select lives_ok(format('select public.retire_previous_device(%L)', tests.uuid('220:t8')), 'a till just paired retires its earlier self');
select tests.act_as(tests.uuid('220:other'));
select is(pg_temp.push('old1'), 'not_a_member', 'the earlier login stops working');
select tests.act_as_postgres();
update public.devices set paired_at = now() - interval '1 hour' where auth_user_id = tests.uuid('220:new2');
select tests.act_as(tests.uuid('220:new2'));
select throws_like(format('select public.retire_previous_device(%L)',
    (select id from public.devices where auth_user_id = tests.uuid('220:new'))), '%permission_denied%',
  'but only right after pairing');
select tests.act_as_postgres();
select is((select is_active from public.devices where auth_user_id = tests.uuid('220:new')), true, 'so the other till keeps working');

select tests.act_as_postgres();
select is((select count(*)::int from public.sync_rejections sr where sr.error_code like 'db\_%'), 0, 'no database errors along the way');
select * from finish();
rollback;
