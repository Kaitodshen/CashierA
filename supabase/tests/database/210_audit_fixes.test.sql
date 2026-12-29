-- Regression tests for migration 20261108002200_audit_fixes.sql
-- Covers BUG-01..04, BUG-12, BUG-15b, BUG-18..34, and Medium/Low SQL fixes.
begin;
create extension if not exists pgtap with schema extensions;
select plan(62);

create or replace function pg_temp.act_as_service()
returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims', '{"role":"service_role"}', true);
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('role', 'service_role', true);
end;
$$;

create temporary table t_v (name text primary key, value jsonb);
grant select, insert, update on t_v to authenticated, service_role;

select tests.act_as_postgres();
grant usage on schema tests to service_role;
grant execute on all functions in schema tests to service_role;

-- Fixtures for multi-store staff, elevated custom role, kitchen staff, second PST device
insert into public.roles (id, code, name, scope) values
  (tests.uuid('210:role:cat'), 'cat_mgr_test', 'Catalog Branch', 'assigned_stores');
insert into public.role_permissions (role_id, permission_code) values
  (tests.uuid('210:role:cat'), 'catalog.manage');

insert into auth.users (id, aud, role, is_anonymous, created_at, updated_at) values
  (tests.uuid('210:user:multi'),   'authenticated', 'authenticated', false, now(), now()),
  (tests.uuid('210:user:cat'),     'authenticated', 'authenticated', false, now(), now()),
  (tests.uuid('210:user:kitchen'), 'authenticated', 'authenticated', false, now(), now()),
  (tests.uuid('210:user:t2_pst'),  'authenticated', 'authenticated', true,  now(), now()),
  (tests.uuid('210:user:spare'),   'authenticated', 'authenticated', false, now(), now());

insert into public.employees (id, auth_user_id, role_id, full_name) values
  (tests.uuid('210:emp:multi'),   tests.uuid('210:user:multi'),   (select id from public.roles where code = 'cashier'), 'Multi Store Staff'),
  (tests.uuid('210:emp:cat'),     tests.uuid('210:user:cat'),     tests.uuid('210:role:cat'),                           'Branch Catalog Staff'),
  (tests.uuid('210:emp:kitchen'), tests.uuid('210:user:kitchen'), (select id from public.roles where code = 'kitchen'), 'Kitchen Only Staff');

insert into public.employee_stores (employee_id, store_id) values
  (tests.uuid('210:emp:multi'),   tests.id('store.pst')),
  (tests.uuid('210:emp:multi'),   tests.id('store.bks')),
  (tests.uuid('210:emp:cat'),     tests.id('store.pst')),
  (tests.uuid('210:emp:kitchen'), tests.id('store.pst'));

insert into public.devices (id, store_id, auth_user_id, code, name, platform) values
  (tests.uuid('210:device:t2_pst'), tests.id('store.pst'), tests.uuid('210:user:t2_pst'), 'T2', 'Kasir 2 Pusat', 'android');

insert into t_v values
  ('supplier', to_jsonb((select id from public.suppliers where name = 'PT Sumber Pangan Demo'))),
  ('qris_dyn', to_jsonb((select id from public.payment_methods where code = 'qris_dynamic')));

-- =============================================================================
-- 1. BUG-01: save_purchase_order NULL 3-valued logic bypass
-- =============================================================================
select tests.act_as(tests.id('user.manager_bks'));
-- [1]
select is(
  public.save_purchase_order(jsonb_build_object(
    'id', tests.uuid('210:po:bks'), 'store_id', tests.id('store.bks'),
    'supplier_id', (select value #>> '{}' from t_v where name = 'supplier'),
    'items', jsonb_build_array(jsonb_build_object(
      'variant_id', tests.variant('MNM-AIR-600'), 'quantity_ordered', '10', 'unit_cost', 2600)))) ->> 'status',
  'draft', 'BUG-01 fixture: BKS manager creates a BKS purchase order');

select tests.act_as(tests.id('user.manager_pst'));
-- [2]
select throws_like(
  $$select public.save_purchase_order(jsonb_build_object(
      'id', tests.uuid('210:po:bks'),
      'supplier_id', (select value #>> '{}' from t_v where name = 'supplier'),
      'items', jsonb_build_array(jsonb_build_object(
        'variant_id', tests.variant('MNM-AIR-600'), 'quantity_ordered', '1', 'unit_cost', 1))))$$,
  'permission_denied%', 'BUG-01: omitting store_id (NULL) cannot overwrite another store''s PO');
-- [3]
select throws_like(
  $$select public.save_purchase_order(jsonb_build_object(
      'id', tests.uuid('210:po:bks'), 'store_id', tests.id('store.pst'),
      'supplier_id', (select value #>> '{}' from t_v where name = 'supplier'),
      'items', jsonb_build_array(jsonb_build_object(
        'variant_id', tests.variant('MNM-AIR-600'), 'quantity_ordered', '1', 'unit_cost', 1))))$$,
  'store_mismatch%', 'BUG-01: passing PST store_id against BKS PO fails store_mismatch');

-- =============================================================================
-- 2. BUG-02: employees privilege escalation & takeover
-- =============================================================================
select tests.act_as(tests.id('user.manager_pst'));
-- [4]
select throws_like(
  $$insert into public.employees (full_name, role_id)
    values ('Escalated', tests.uuid('210:role:cat'))$$,
  'role_escalation%', 'BUG-02: manager cannot assign a role with permissions they lack');
-- [5]
select throws_like(
  $$update public.employees set auth_user_id = tests.uuid('210:user:spare')
     where id = tests.id('emp.fitri')$$,
  'owner_only%', 'BUG-02: non-owner cannot change auth_user_id on an existing employee');
-- [6]
select throws_like(
  $$select public.set_employee_pin(tests.uuid('210:emp:multi'), '748291')$$,
  'permission_denied%', 'BUG-02: PST manager cannot manage a multi-store (PST+BKS) employee');

select tests.act_as(tests.id('user.owner'));
-- [7]
select throws_like(
  $$update public.employees set auth_user_id = tests.id('user.device_pst')
     where id = tests.id('emp.fitri')$$,
  'auth_user_is_device%', 'BUG-02: terminal auth_user_id cannot be linked to any employee');
-- [8]
select throws_like(
  $$update public.employees set auth_user_id = null where id = tests.id('emp.owner')$$,
  'last_owner%', 'BUG-02: last active owner cannot clear own auth_user_id');

-- =============================================================================
-- 3. BUG-03 & BUG-19: Purchasing direct-write guards & receive_purchase_order
-- =============================================================================
select tests.act_as(tests.id('user.manager_bks'));
select public.set_purchase_order_status(tests.uuid('210:po:bks'), 'ordered');

select tests.act_as(tests.id('user.manager_pst'));
-- [9]
select throws_like(
  $$insert into public.goods_receipts (id, store_id, purchase_order_id, receipt_number, received_by)
    values (tests.uuid('210:gr:xstore'), tests.id('store.pst'), tests.uuid('210:po:bks'), 'GR-HACK-1', tests.id('emp.budi'))$$,
  'store_mismatch%', 'BUG-03: direct goods_receipt cannot reference another store''s PO');
-- [10]
select throws_like(
  $$insert into public.purchase_orders (id, store_id, supplier_id, status, created_by)
    values (tests.uuid('210:po:spoof'), tests.id('store.pst'),
            (select (value #>> '{}')::uuid from t_v where name = 'supplier'), 'draft', tests.id('emp.owner'))$$,
  'actor_mismatch%', 'BUG-19: direct PO insert cannot spoof created_by');

select public.save_purchase_order(jsonb_build_object(
  'id', tests.uuid('210:po:pst'), 'store_id', tests.id('store.pst'),
  'supplier_id', (select value #>> '{}' from t_v where name = 'supplier'),
  'items', jsonb_build_array(jsonb_build_object(
    'variant_id', tests.variant('MNM-AIR-600'), 'quantity_ordered', '10', 'unit_cost', 2600))));
select public.set_purchase_order_status(tests.uuid('210:po:pst'), 'ordered');

-- [11]
select throws_like(
  $$update public.purchase_orders set total_amount = 1 where id = tests.uuid('210:po:pst')$$,
  'po_total_immutable%', 'BUG-19: direct update cannot overwrite purchase_orders.total_amount');

insert into t_v values ('po_pst_item', to_jsonb((
  select id from public.purchase_order_items where purchase_order_id = tests.uuid('210:po:pst') limit 1)));

-- [12]
select throws_like(
  $$update public.purchase_order_items set quantity_received = 5
     where id = (select (value #>> '{}')::uuid from t_v where name = 'po_pst_item')$$,
  'po_item_immutable%', 'BUG-19: cannot directly mutate purchase_order_items.quantity_received');

select public.receive_purchase_order(jsonb_build_object(
  'purchase_order_id', tests.uuid('210:po:pst'),
  'items', jsonb_build_array(jsonb_build_object(
    'purchase_order_item_id', (select value #>> '{}' from t_v where name = 'po_pst_item'), 'quantity', 5))));

-- [13]
select throws_like(
  $$update public.purchase_orders set status = 'cancelled' where id = tests.uuid('210:po:pst')$$,
  'po_invalid_transition%', 'BUG-19: cannot directly cancel a partially_received PO');
-- [14]
select throws_like(
  $$insert into public.goods_receipts (id, store_id, purchase_order_id, receipt_number, received_by)
    values (tests.uuid('210:gr:over'), tests.id('store.pst'), tests.uuid('210:po:pst'), 'GR-OVER-1', tests.id('emp.budi'));
    insert into public.goods_receipt_items (goods_receipt_id, store_id, variant_id, purchase_order_item_id, quantity, unit_cost)
    values (tests.uuid('210:gr:over'), tests.id('store.pst'), tests.variant('MNM-AIR-600'),
            (select (value #>> '{}')::uuid from t_v where name = 'po_pst_item'), 6, 2600);$$,
  'receipt_exceeds_order%', 'BUG-03: direct goods_receipt_items cannot over-receive past quantity_ordered');
-- [15]
select throws_like(
  $$select public.receive_purchase_order(jsonb_build_object('purchase_order_id', tests.uuid('210:po:pst'), 'items', null))$$,
  'invalid_input%', 'Low #4: receive_purchase_order handles JSON null items cleanly');

-- =============================================================================
-- 4. BUG-04: stock_opname_items cross-store injection
-- =============================================================================
select tests.act_as(tests.id('user.manager_bks'));
insert into public.stock_opnames (id, store_id, opname_number, created_by)
values (tests.uuid('210:op:bks'), tests.id('store.bks'), 'OP-BKS-210-1', tests.id('emp.citra'));

select tests.act_as(tests.id('user.manager_pst'));
-- [16]
select throws_like(
  $$insert into public.stock_opname_items (opname_id, store_id, variant_id, counted_qty)
    values (tests.uuid('210:op:bks'), tests.id('store.pst'), tests.variant('MNM-AIR-600'), 0)$$,
  'store_mismatch%', 'BUG-04: PST manager blocked from injecting items into BKS draft opname');

select tests.act_as_postgres();
-- [17]
select throws_like(
  $$insert into public.stock_opname_items (opname_id, store_id, variant_id, counted_qty)
    values (tests.uuid('210:op:bks'), tests.id('store.pst'), tests.variant('MNM-AIR-600'), 0)$$,
  'store_mismatch%', 'BUG-04: guard_opname_items trigger enforces item store matches opname store');

-- =============================================================================
-- 5. BUG-18: Manual discount approval bypass & order_discounts validation
-- =============================================================================
select tests.act_as(tests.id('user.device_pst'));
select tests.open_shift('210:shift:pst', tests.id('store.pst'), tests.id('emp.eko'), 100000);

-- Split 2 x 15% unapproved manual bill discounts (total 30% > 20% threshold) on Rp 40.000
-- [18]
select is(
  public.sync_push(tests.uuid('210:push:splitdisc'), 'order', 'upsert',
    jsonb_set(
      tests.order_payload(tests.uuid('210:order:splitdisc'), tests.id('store.pst'), tests.uuid('210:shift:pst'),
        tests.id('emp.eko'), 'PST-T1-261108-0001', '[{"sku":"MNM-AIR-600","qty":"10"}]'::jsonb, 'completed', 1,
        '{"bill_discount":{"amount":12000}}'::jsonb),
      '{discounts}',
      jsonb_build_array(
        jsonb_build_object('id', tests.uuid('210:disc:s1'), 'source', 'manual', 'description', 'Split 1', 'amount', 6000),
        jsonb_build_object('id', tests.uuid('210:disc:s2'), 'source', 'manual', 'description', 'Split 2', 'amount', 6000))))
    ->> 'code',
  'approval_required', 'BUG-18: split manual bill discounts summing above threshold require approval');

-- Forged approved_by (cashier without pos.discount_override) on below-threshold 5% discount
-- [19]
select is(
  public.sync_push(tests.uuid('210:push:forgedapp'), 'order', 'upsert',
    tests.order_payload(tests.uuid('210:order:forgedapp'), tests.id('store.pst'), tests.uuid('210:shift:pst'),
      tests.id('emp.eko'), 'PST-T1-261108-0002', '[{"sku":"MNM-AIR-600","qty":"10"}]'::jsonb, 'completed', 1,
      jsonb_build_object('bill_discount', jsonb_build_object('amount', 2000, 'approved_by', tests.id('emp.eko')))))
    ->> 'code',
  'approval_denied', 'Medium #1: below-threshold manual discount still validates approved_by');

-- Completed baseline order to reference its order_item_id from another order
select public.sync_push(tests.uuid('210:push:base'), 'order', 'upsert',
  tests.order_payload(tests.uuid('210:order:base'), tests.id('store.pst'), tests.uuid('210:shift:pst'),
    tests.id('emp.eko'), 'PST-T1-261108-0003', '[{"sku":"SMB-BRS-5KG","qty":"2"}]'::jsonb));

-- Cross-order order_item_id in order_discounts
-- [20]
select is(
  public.sync_push(tests.uuid('210:push:xitem'), 'order', 'upsert',
    jsonb_set(
      tests.order_payload(tests.uuid('210:order:xitem'), tests.id('store.pst'), tests.uuid('210:shift:pst'),
        tests.id('emp.eko'), 'PST-T1-261108-0004', '[{"sku":"MNM-AIR-600","qty":"2","item_discount":1000}]'::jsonb),
      '{discounts,0,order_item_id}',
      to_jsonb(md5(tests.uuid('210:order:base')::text || ':item:1')::uuid::text)))
    ->> 'code',
  'discount_item_mismatch', 'BUG-18: order_discounts cannot reference an order_item_id from another order');

-- Inflated voucher discount exceeding voucher cap (HEMAT10 is 10% max 20.000; try 30.000 on 60.000)
-- [21]
select is(
  public.sync_push(tests.uuid('210:push:badv'), 'order', 'upsert',
    tests.order_payload(tests.uuid('210:order:badv'), tests.id('store.pst'), tests.uuid('210:shift:pst'),
      tests.id('emp.eko'), 'PST-T1-261108-0005', '[{"sku":"MNM-JUS-1L","qty":"3"}]'::jsonb, 'completed', 1,
      '{"voucher":{"code":"HEMAT10","amount":30000}}'::jsonb))
    ->> 'code',
  'voucher_invalid', 'BUG-18: inflated voucher discount exceeding voucher rules is rejected');

-- Medium #12: JSON "unit_cost": null falls back to variant cost instead of crashing
-- [22]
select is(
  public.sync_push(tests.uuid('210:push:nullcost'), 'order', 'upsert',
    jsonb_set(
      tests.order_payload(tests.uuid('210:order:nullcost'), tests.id('store.pst'), tests.uuid('210:shift:pst'),
        tests.id('emp.eko'), 'PST-T1-261108-0006', '[{"sku":"MNM-AIR-600","qty":"1"}]'::jsonb),
      '{items,0,unit_cost}', 'null'::jsonb))
    ->> 'status',
  'applied', 'Medium #12: JSON null unit_cost falls back to variant cost cleanly');

-- =============================================================================
-- 6. BUG-20: app.* schema EXECUTE privileges revoked from authenticated
-- =============================================================================
select tests.act_as(tests.id('user.cashier_pst'));
-- [23]
select throws_ok(
  $$select app.apply_stock_delta(tests.id('store.pst'), tests.variant('MNM-AIR-600'), 100, 'adjustment', null, null, tests.id('emp.eko'))$$,
  '42501', null, 'BUG-20: authenticated cannot execute app.apply_stock_delta');

select tests.act_as(tests.id('user.device_pst'));
-- [24]
select throws_ok(
  $$select app.complete_order(tests.uuid('210:order:base'))$$,
  '42501', null, 'BUG-20: authenticated cannot execute app.complete_order');

select tests.act_as(tests.id('user.device_bks'));
-- [25]
select is(app.shift_expected_cash(tests.uuid('210:shift:pst')), null::bigint,
  'BUG-20: app.shift_expected_cash is scoped and returns null for other stores');

-- =============================================================================
-- 7. BUG-22, BUG-15b & Medium #16: Shift validation, exclusive tax refund, cumulative points
-- =============================================================================
select tests.act_as(tests.id('user.device_bks'));
select tests.open_shift('210:shift:bks', tests.id('store.bks'), tests.id('emp.gilang'), 0);

select tests.act_as(tests.id('user.device_pst'));
-- Non-cash refund naming BKS shift on PST order
-- [26]
select is(
  public.sync_push(tests.uuid('210:push:nc_ref'), 'refund', 'create',
    jsonb_build_object(
      'id', tests.uuid('210:ref:nc'), 'order_id', tests.uuid('210:order:base'),
      'refund_number', 'RF-NC-210', 'reason', 'Salah barang', 'amount', 78000,
      'method_type', 'qris', 'restock', false, 'employee_id', tests.id('emp.eko'),
      'approved_by', tests.id('emp.budi'), 'shift_id', tests.uuid('210:shift:bks'),
      'items', jsonb_build_array(jsonb_build_object(
        'id', tests.uuid('210:refi:nc'),
        'order_item_id', md5(tests.uuid('210:order:base')::text || ':item:1')::uuid,
        'quantity', '1', 'amount', 78000)))) ->> 'code',
  'shift_invalid', 'BUG-22: non-cash refund rejects shift_id from another store');

-- Non-cash kasbon repayment naming BKS shift on PST receivable
select public.sync_push(tests.uuid('210:push:kasbon'), 'order', 'upsert',
  tests.order_payload(tests.uuid('210:order:kasbon'), tests.id('store.pst'), tests.uuid('210:shift:pst'),
    tests.id('emp.eko'), 'PST-T1-261108-0007', '[{"sku":"MNM-AIR-600","qty":"2"}]'::jsonb, 'completed', 1,
    jsonb_build_object('customer_id', tests.customer(4),
                       'payments', jsonb_build_array(jsonb_build_object('method', 'kasbon')))));
-- [27]
select is(
  public.sync_push(tests.uuid('210:push:nc_rep'), 'receivable_payment', 'create',
    jsonb_build_object(
      'id', tests.uuid('210:rp:nc'), 'order_id', tests.uuid('210:order:kasbon'),
      'amount', 4000, 'method_type', 'transfer', 'reference', 'TRF-210',
      'employee_id', tests.id('emp.eko'), 'shift_id', tests.uuid('210:shift:bks'))) ->> 'code',
  'shift_invalid', 'BUG-22: non-cash kasbon repayment rejects shift_id from another store');

-- Cross-device shift void: PST terminal 2 cannot void into PST terminal 1's shift
select tests.act_as(tests.uuid('210:user:t2_pst'));
-- [28]
select is(
  public.sync_push(tests.uuid('210:push:xdev_void'), 'order', 'void',
    jsonb_build_object(
      'order_id', tests.uuid('210:order:nullcost'), 'voided_by', tests.id('emp.fitri'),
      'reason', 'Salah input', 'shift_id', tests.uuid('210:shift:pst'))) ->> 'code',
  'shift_other_device', 'BUG-22: terminal cannot void an order into another terminal''s shift');

-- Exclusive tax + service charge full refund (BUG-15b)
select tests.act_as_postgres();
update public.store_settings
   set tax_inclusive = false, tax_rate_bps = 1100, service_charge_enabled = true,
       service_charge_bps = 500, service_charge_taxable = true
 where store_id = tests.id('store.tgr');

select tests.act_as(tests.id('user.device_tgr'));
select tests.open_shift('210:shift:tgr', tests.id('store.tgr'), tests.id('emp.indra'), 0);
-- 10 x 10.000? Use 5 x Jus Jeruk @ 21.000 = 105.000 net -> service 5% = 5.250 -> tax 11% on 110.250 = 12.128 -> grand = 122.378
insert into t_v values ('excl_order',
  tests.order_payload(tests.uuid('210:order:excl'), tests.id('store.tgr'), tests.uuid('210:shift:tgr'),
    tests.id('emp.indra'), 'TGR-T1-261108-0001', '[{"sku":"MNM-JUS-1L","qty":"5"}]'::jsonb));
select public.sync_push(tests.uuid('210:push:excl'), 'order', 'upsert', (select value from t_v where name = 'excl_order'));

-- [29]
select is(
  public.sync_push(tests.uuid('210:push:excl_ref'), 'refund', 'create',
    jsonb_build_object(
      'id', tests.uuid('210:ref:excl'), 'order_id', tests.uuid('210:order:excl'),
      'refund_number', 'RF-TGR-210', 'reason', 'Batal penuh',
      'amount', (select (value ->> 'grand_total')::bigint from t_v where name = 'excl_order'),
      'method_type', 'cash', 'restock', true, 'employee_id', tests.id('emp.indra'),
      'approved_by', tests.id('emp.dewi'), 'shift_id', tests.uuid('210:shift:tgr'),
      'items', jsonb_build_array(jsonb_build_object(
        'id', tests.uuid('210:refi:excl'),
        'order_item_id', md5(tests.uuid('210:order:excl')::text || ':item:1')::uuid,
        'quantity', '5',
        'amount', (select (value ->> 'grand_total')::bigint from t_v where name = 'excl_order')))))
    ->> 'status',
  'applied', 'BUG-15b: exclusive tax + service order can be refunded for its full grand_total');

-- Cumulative partial refund point reversal (Medium #16):
-- 2 x Kopi Susu @ 8.500 = 17.000 (1 point earned). Refund 1 (8.500 -> 0 pts), Refund 2 (8.500 -> 1 pt).
select tests.act_as(tests.id('user.device_pst'));
select public.sync_push(tests.uuid('210:push:pts_ord'), 'order', 'upsert',
  tests.order_payload(tests.uuid('210:order:pts'), tests.id('store.pst'), tests.uuid('210:shift:pst'),
    tests.id('emp.eko'), 'PST-T1-261108-0008', '[{"sku":"MNM-KOPI-240","qty":"2"}]'::jsonb, 'completed', 1,
    jsonb_build_object('customer_id', tests.customer(1))));
select public.sync_push(tests.uuid('210:push:pts_r1'), 'refund', 'create',
  jsonb_build_object(
    'id', tests.uuid('210:ref:pts1'), 'order_id', tests.uuid('210:order:pts'),
    'refund_number', 'RF-PTS-1', 'reason', 'Rusak 1', 'amount', 8500,
    'method_type', 'cash', 'restock', true, 'employee_id', tests.id('emp.eko'),
    'approved_by', tests.id('emp.budi'), 'shift_id', tests.uuid('210:shift:pst'),
    'items', jsonb_build_array(jsonb_build_object(
      'id', tests.uuid('210:refi:pts1'),
      'order_item_id', md5(tests.uuid('210:order:pts')::text || ':item:1')::uuid,
      'quantity', '1', 'amount', 8500))));
-- [30]
select is(
  public.sync_push(tests.uuid('210:push:pts_r2'), 'refund', 'create',
    jsonb_build_object(
      'id', tests.uuid('210:ref:pts2'), 'order_id', tests.uuid('210:order:pts'),
      'refund_number', 'RF-PTS-2', 'reason', 'Rusak 2', 'amount', 8500,
      'method_type', 'cash', 'restock', true, 'employee_id', tests.id('emp.eko'),
      'approved_by', tests.id('emp.budi'), 'shift_id', tests.uuid('210:shift:pst'),
      'items', jsonb_build_array(jsonb_build_object(
        'id', tests.uuid('210:refi:pts2'),
        'order_item_id', md5(tests.uuid('210:order:pts')::text || ':item:1')::uuid,
        'quantity', '1', 'amount', 8500)))) -> 'result' ->> 'points_reversed',
  '1', 'Medium #16: second half-refund reverses the earned point cumulatively');

-- =============================================================================
-- 8. BUG-23: customers.kasbon_limit & is_active direct RLS guard
-- =============================================================================
select tests.act_as(tests.id('user.cashier_pst'));
-- [31]
select throws_like(
  $$update public.customers set kasbon_limit = null where id = tests.customer(6)$$,
  'permission_denied%', 'BUG-23: cashier cannot remove a customer''s kasbon_limit');
-- [32]
select throws_like(
  $$update public.customers set is_active = false where id = tests.customer(6)$$,
  'permission_denied%', 'BUG-23: cashier cannot deactivate a customer');

select tests.act_as(tests.id('user.manager_pst'));
-- [33]
select lives_ok(
  $$update public.customers set kasbon_limit = 750000 where id = tests.customer(6)$$,
  'BUG-23: manager (loyalty.adjust) can update kasbon_limit');

-- =============================================================================
-- 9. BUG-24: sync_audit_log forgery & approver validation
-- =============================================================================
select tests.act_as(tests.id('user.device_pst'));
-- [34]
select is(
  public.sync_push(tests.uuid('210:push:forge_act'), 'audit', 'log',
    jsonb_build_object('action', 'order.voided', 'actor_employee_id', tests.id('emp.eko'))) ->> 'code',
  'invalid_input', 'BUG-24: terminal cannot forge server-owned order.* audit actions');

select tests.act_as(tests.id('user.manager_pst'));
-- [35]
select is(
  public.sync_push(tests.uuid('210:push:forge_app'), 'audit', 'log',
    jsonb_build_object('store_id', tests.id('store.pst'), 'action', 'receipt.reprinted',
                       'approver_employee_id', tests.id('emp.owner'))) ->> 'code',
  'approval_requires_terminal', 'BUG-24: back-office caller cannot forge another approver_employee_id');

-- =============================================================================
-- 10. BUG-25: Direct RLS hardening on alerts, expenses, printers, dining_tables
-- =============================================================================
select tests.act_as_postgres();
insert into public.alerts (id, store_id, alert_type, message)
values (tests.uuid('210:alert:1'), tests.id('store.pst'), 'STOCK_DISCREPANCY', 'Original alert');
insert into public.orders (id, store_id, order_number, cashier_id, ordered_at)
values (tests.uuid('210:order:bks_tbl'), tests.id('store.bks'), 'BKS-TBL-210', tests.id('emp.gilang'), now());

select tests.act_as(tests.id('user.manager_pst'));
-- [36]
select throws_like(
  $$update public.alerts set message = 'Tampered' where id = tests.uuid('210:alert:1')$$,
  'alert_immutable%', 'BUG-25: alerts content cannot be rewritten');
-- [37]
select throws_like(
  $$update public.alerts set status = 'resolved', resolved_by = tests.id('emp.owner')
     where id = tests.uuid('210:alert:1')$$,
  'actor_mismatch%', 'BUG-25: alerts resolution cannot spoof resolved_by');
-- [38]
select throws_like(
  $$insert into public.expenses (store_id, category_id, amount, expense_date, description, paid_from, employee_id)
    values (tests.id('store.pst'), (select id from public.expense_categories limit 1),
            10000, current_date, 'Beli ATK', 'petty_cash', tests.id('emp.owner'))$$,
  'actor_mismatch%', 'BUG-25: expenses insert cannot spoof employee_id');
-- [39]
select throws_like(
  $$insert into public.printers (store_id, device_id, name, connection, address)
    values (tests.id('store.pst'), tests.id('device.bks'), 'Hack Printer', 'network', '10.0.0.1:9100')$$,
  'store_mismatch%', 'BUG-25: printer at PST cannot reference a BKS device_id');
-- [40]
select throws_like(
  $$insert into public.dining_tables (store_id, name, current_order_id)
    values (tests.id('store.pst'), 'Meja Hack', tests.uuid('210:order:bks_tbl'))$$,
  'store_mismatch%', 'BUG-25: dining_table at PST cannot reference a BKS order');

-- =============================================================================
-- 11. BUG-26 & BUG-12: save_product & import_catalog
-- =============================================================================
select tests.act_as(tests.id('user.owner'));
select public.save_product(jsonb_build_object(
  'id', tests.uuid('210:prod:1'), 'name', 'Nasi Goreng Uji', 'description', 'Resep spesial',
  'unit_id', (select id from public.units where code = 'pcs'),
  'kitchen_station', 'kitchen', 'image_path', 'prod/nasgor.png',
  'variants', jsonb_build_array(
    jsonb_build_object('id', tests.uuid('210:var:1'), 'name', 'Biasa', 'sku', 'NSG-210-A', 'price', 20000, 'cost', 10000),
    jsonb_build_object('id', tests.uuid('210:var:2'), 'name', 'Spesial', 'sku', 'NSG-210-B', 'price', 25000, 'cost', 12000))));

-- Re-save omitting description, kitchen_station, image_path (BUG-12) AND swapping SKUs (Low #2)
select public.save_product(jsonb_build_object(
  'id', tests.uuid('210:prod:1'), 'name', 'Nasi Goreng Uji v2',
  'unit_id', (select id from public.units where code = 'pcs'),
  'variants', jsonb_build_array(
    jsonb_build_object('id', tests.uuid('210:var:1'), 'name', 'Biasa', 'sku', 'NSG-210-B', 'price', 21000, 'cost', 10000),
    jsonb_build_object('id', tests.uuid('210:var:2'), 'name', 'Spesial', 'sku', 'NSG-210-A', 'price', 26000, 'cost', 12000))));

select tests.act_as_postgres();
-- [41]
select is(
  (select jsonb_build_array(description, kitchen_station, image_path)
   from public.products where id = tests.uuid('210:prod:1')),
  '["Resep spesial", "kitchen", "prod/nasgor.png"]'::jsonb,
  'BUG-12: save_product preserves omitted description, kitchen_station and image_path');
-- [42]
select is(
  (select jsonb_build_array(
     (select sku from public.product_variants where id = tests.uuid('210:var:1')),
     (select sku from public.product_variants where id = tests.uuid('210:var:2')))),
  '["NSG-210-B", "NSG-210-A"]'::jsonb,
  'Low #2: save_product allows swapping SKUs between variants of the same product');

-- Branch-scoped catalog.manage user cannot write store_settings for another store (BUG-26)
select tests.act_as(tests.uuid('210:user:cat'));
-- [43]
select throws_like(
  $$select public.save_product(jsonb_build_object(
      'id', tests.uuid('210:prod:1'), 'name', 'Nasi Goreng Uji v2',
      'unit_id', (select id from public.units where code = 'pcs'),
      'variants', jsonb_build_array(
        jsonb_build_object('id', tests.uuid('210:var:1'), 'name', 'Biasa', 'sku', 'NSG-210-B', 'price', 21000, 'cost', 10000),
        jsonb_build_object('id', tests.uuid('210:var:2'), 'name', 'Spesial', 'sku', 'NSG-210-A', 'price', 26000, 'cost', 12000)),
      'store_settings', jsonb_build_array(jsonb_build_object(
        'store_id', tests.id('store.bks'), 'variant_id', tests.uuid('210:var:1'), 'price_override', 1))))$$,
  'permission_denied%', 'BUG-26: branch catalog user cannot overwrite another store''s store_variant_settings');

-- import_catalog deduplicates duplicate SKU stock rows (Low #2)
select tests.act_as(tests.id('user.owner'));
-- [44]
select is(
  (public.import_catalog(jsonb_build_array(
    jsonb_build_object('row', 2, 'product_name', 'Dup Stock Uji', 'variant_name', 'Default', 'sku', 'DUP-210',
      'category', 'Minuman', 'unit', 'pcs', 'price', 5000, 'cost', 3000, 'taxable', true, 'track_stock', true,
      'stock', jsonb_build_object('PST', '7')),
    jsonb_build_object('row', 3, 'product_name', 'Dup Stock Uji', 'variant_name', 'Default', 'sku', 'DUP-210',
      'category', 'Minuman', 'unit', 'pcs', 'price', 5000, 'cost', 3000, 'taxable', true, 'track_stock', true,
      'stock', jsonb_build_object('PST', '12')))) ->> 'stock_lines')::int,
  1, 'Low #2: import_catalog deduplicates duplicate SKU stock rows per store');

-- =============================================================================
-- 12. BUG-27: customer_statement auth, email & cross-store ledger masking
-- =============================================================================
select tests.act_as_postgres();
insert into public.loyalty_ledger (id, customer_id, store_id, entry_type, points, note, employee_id)
values (tests.uuid('210:led:bks'), tests.customer(1), tests.id('store.bks'), 'adjust', 5, 'BKS bonus', tests.id('emp.citra'));

select tests.act_as(tests.uuid('210:user:kitchen'));
-- [45]
select throws_like(
  $$select public.customer_statement(tests.customer(1))$$,
  'permission_denied%', 'BUG-27: kitchen-only staff cannot call customer_statement');

select tests.act_as(tests.id('user.manager_pst'));
-- [46]
select is(
  (select jsonb_build_array(
     s -> 'customer' ->> 'email',
     (select l ->> 'store_name' from jsonb_array_elements(s -> 'ledger') l where (l ->> 'id')::uuid = tests.uuid('210:led:bks')),
     (select l ->> 'employee_name' from jsonb_array_elements(s -> 'ledger') l where (l ->> 'id')::uuid = tests.uuid('210:led:bks')))
   from (select public.customer_statement(tests.customer(1)) as s) x),
  '["sari@contoh.test", null, null]'::jsonb,
  'BUG-27: customer_statement returns email and masks cross-store ledger store/employee');

-- =============================================================================
-- 13. BUG-28..BUG-32: Payment Gateway SQL hardening
-- =============================================================================
select tests.act_as(tests.id('user.device_pst'));
select public.sync_push(tests.uuid('210:hold:' || x), 'order', 'upsert',
  tests.order_payload(tests.uuid('210:ord:' || x), tests.id('store.pst'), tests.uuid('210:shift:pst'),
    tests.id('emp.eko'), num, '[{"sku":"MNM-AIR-600","qty":"1"}]', 'held', 1))
from (values ('gw1','PST-GW-1'), ('gw_a','PST-GW-A')) q(x,num);
select public.gateway_charge_open(jsonb_build_object(
  'id', tests.uuid('210:chg:1'), 'order_version', 1, 'store_id', tests.id('store.pst'),
  'payment_method_id', (select value #>> '{}' from t_v where name = 'qris_dyn'),
  'order_id', tests.uuid('210:ord:gw1'), 'order_number', 'PST-GW-1', 'amount', 4000));

select tests.act_as(tests.id('user.manager_pst'));
-- [47]
select throws_like(
  $$select public.gateway_charge_cancel_authorize(tests.uuid('210:chg:1'))$$,
  'permission_denied%', 'BUG-28: back-office manager cannot authorize cancelling a terminal QRIS charge');

select tests.act_as(tests.id('user.device_pst'));
-- [48]
select is(public.gateway_charge_cancel_authorize(tests.uuid('210:chg:1')) ->> 'status', 'pending',
  'BUG-28: owning paired terminal can authorize cancel');

select pg_temp.act_as_service();
-- [49]
select throws_like(
  $$select public.gateway_charge_settle(tests.uuid('210:chg:1'), 'paid', null)$$,
  'invalid_amount%', 'BUG-30: gateway_charge_settle refuses marking paid when p_gross_amount is null');

select public.gateway_charge_log_mismatch(tests.uuid('210:chg:1'), 9999, 'paid');
select tests.act_as_postgres();
-- [50]
select is(
  (select count(*)::int from public.audit_log
   where action = 'payment.gateway_mismatch' and entity_id = tests.uuid('210:chg:1')),
  1, 'BUG-29: gateway_charge_log_mismatch persists mismatch audit row');

-- BUG-32: late attach does not overwrite cancelled charge
select pg_temp.act_as_service();
select public.gateway_charge_settle(tests.uuid('210:chg:1'), 'cancelled');
-- [51]
select is(
  (select jsonb_build_array(r ->> 'status', r ->> 'qr_string')
   from (select public.gateway_charge_attach(tests.uuid('210:chg:1'), 'mt-late', 'QR-LATE', now() + interval '5 min') as r) x),
  '["cancelled", null]'::jsonb,
  'BUG-32: gateway_charge_attach ignores non-pending (cancelled) charge');

-- BUG-31: cannot rebind a paid QRIS charge from Order A onto Order B
select tests.act_as(tests.id('user.device_pst'));
select public.gateway_charge_open(jsonb_build_object(
  'id', md5(tests.uuid('210:ord:gw_b')::text || ':pay:1')::uuid,
  'store_id', tests.id('store.pst'),
  'payment_method_id', (select value #>> '{}' from t_v where name = 'qris_dyn'),
  'order_id', tests.uuid('210:ord:gw_a'), 'order_number', 'PST-GW-A', 'order_version', 1, 'amount', 4000));
select pg_temp.act_as_service();
select public.gateway_charge_settle(md5(tests.uuid('210:ord:gw_b')::text || ':pay:1')::uuid, 'paid', 4000, 'mt-rebind-1');
select tests.act_as(tests.id('user.device_pst'));
-- [52]
select is(
  public.sync_push(tests.uuid('210:push:rebind'), 'order', 'upsert',
    tests.order_payload(tests.uuid('210:ord:gw_b'), tests.id('store.pst'), tests.uuid('210:shift:pst'),
      tests.id('emp.eko'), 'PST-T1-261108-0099', '[{"sku":"MNM-AIR-600","qty":"1"}]'::jsonb, 'completed', 1,
      '{"payments":[{"method":"qris_dynamic"}]}'::jsonb)) ->> 'code',
  'gateway_unconfirmed', 'BUG-31: paid QRIS charge for Order A cannot be rebound to Order B');

-- Medium #18: disabled store payment method rejected by gateway_charge_open
select tests.act_as_postgres();
update public.store_payment_methods set is_enabled = false
 where store_id = tests.id('store.pst')
   and payment_method_id = (select (value #>> '{}')::uuid from t_v where name = 'qris_dyn');
select tests.act_as(tests.id('user.device_pst'));
-- [53]
select throws_like(
  $$select public.gateway_charge_open(jsonb_build_object(
      'id', tests.uuid('210:chg:disabled'), 'store_id', tests.id('store.pst'),
      'payment_method_id', (select value #>> '{}' from t_v where name = 'qris_dyn'),
      'order_id', tests.uuid('210:ord:gw_dis'), 'amount', 4000))$$,
  'payment_method_invalid%', 'Medium #18: gateway_charge_open refuses disabled store payment method');

-- =============================================================================
-- 14. BUG-34 & Medium/Low SQL Fixes
-- =============================================================================
-- BUG-34: promotion_stores tombstone has store_id = NULL
select tests.act_as(tests.id('user.owner'));
select public.save_promotion(jsonb_build_object(
  'id', tests.uuid('210:promo:tomb'), 'name', 'Promo Tombstone', 'promo_type', 'min_purchase',
  'rules', jsonb_build_object('min_subtotal', 50000, 'discount', jsonb_build_object('type', 'fixed', 'amount', 5000)),
  'store_ids', jsonb_build_array(tests.id('store.bks'))));
select public.save_promotion(jsonb_build_object(
  'id', tests.uuid('210:promo:tomb'), 'name', 'Promo Tombstone', 'promo_type', 'min_purchase',
  'rules', jsonb_build_object('min_subtotal', 50000, 'discount', jsonb_build_object('type', 'fixed', 'amount', 5000)),
  'store_ids', '[]'::jsonb));
select tests.act_as_postgres();
-- [54]
select is(
  (select store_id from public.sync_tombstones
   where table_name = 'promotion_stores' and (row_pk ->> 'promotion_id')::uuid = tests.uuid('210:promo:tomb')
   order by id desc limit 1),
  null::uuid, 'BUG-34: promotion_stores delete writes a company-wide (store_id = NULL) tombstone');

-- Medium #7: adjust_points allows positive credit when balance is negative
insert into public.loyalty_ledger (customer_id, store_id, entry_type, points, note)
values (tests.customer(5), tests.id('store.tgr'), 'adjust', -30, 'force negative');
select tests.act_as(tests.id('user.manager_pst'));
-- [55]
select is(
  (public.adjust_points(tests.customer(5), 10, 'Koreksi positif') ->> 'points_balance')::int,
  -10, 'Medium #7: adjust_points allows positive credit when balance is negative');

-- Medium #8: transfer_detail masks stock_at_sender for requesting store
insert into t_v values ('trf', to_jsonb((
  public.request_stock_transfer(tests.id('store.bks'), tests.id('store.pst'),
    jsonb_build_array(jsonb_build_object('variant_id', tests.variant('MNM-AIR-600'), 'quantity', 2)), 'Need stock')
  ->> 'transfer_id')));
-- [56]
select is(
  public.transfer_detail((select (value #>> '{}')::uuid from t_v where name = 'trf')) -> 'items' -> 0 ->> 'stock_at_sender',
  null, 'Medium #8: transfer_detail masks stock_at_sender when caller lacks access to sender store');

-- Medium #14: verify_employee_pin resets failed_attempts after lockout expires
select tests.act_as_postgres();
update public.employee_pins
   set failed_attempts = 5, locked_until = now() - interval '1 minute'
 where employee_id = tests.id('emp.fitri');
select tests.act_as(tests.id('user.device_pst'));
-- [57]
select is(
  (public.verify_employee_pin(tests.id('emp.fitri'), '000000') ->> 'attempts_left')::int,
  4, 'Medium #14: expired lockout resets failed_attempts before counting next mismatch');

-- Medium #13: sync_dining_table_status blocks moving occupied table with open order to 'cleaning'
select tests.act_as_postgres();
update public.stores set fnb_mode = true where id = tests.id('store.tgr');
insert into public.dining_tables (id, store_id, name, area, capacity)
values (tests.uuid('210:tbl:tgr'), tests.id('store.tgr'), 'Meja 210', 'Dalam', 4);
select tests.act_as(tests.id('user.device_tgr'));
select public.sync_push(tests.uuid('210:push:dine1'), 'order', 'upsert',
  jsonb_set(
    tests.order_payload(tests.uuid('210:order:dine'), tests.id('store.tgr'), tests.uuid('210:shift:tgr'),
      tests.id('emp.indra'), 'TGR-T1-261108-0020', '[{"sku":"MIE-GRG-ORI","qty":"1"}]'::jsonb, 'open', 1,
      '{"order_type":"dine_in"}'::jsonb) || jsonb_build_object('table_id', tests.uuid('210:tbl:tgr')),
    '{items,0,kitchen_station}', '"kitchen"'));
-- [58]
select is(
  public.sync_push(tests.uuid('210:push:tblclean'), 'dining_table', 'status',
    jsonb_build_object('table_id', tests.uuid('210:tbl:tgr'), 'status', 'cleaning',
                       'employee_id', tests.id('emp.indra'))) ->> 'code',
  'table_has_open_order', 'Medium #13: cannot move table with open order directly to cleaning');

-- Medium #10: sync_push refuses replaying another device's client_uuid
select tests.act_as(tests.id('user.device_bks'));
-- [59]
select is(
  public.sync_push(tests.uuid('210:push:base'), 'audit', 'log', '{"action":"receipt.reprinted"}'::jsonb) ->> 'code',
  'permission_denied', 'Medium #10: sync_push refuses another terminal replaying a client_uuid');

-- Low #4: save_promotion guards JSON null store_ids and deduplicates duplicate store_ids
select tests.act_as(tests.id('user.owner'));
-- [60]
select is(
  jsonb_build_array(
    (public.save_promotion(jsonb_build_object(
      'id', tests.uuid('210:promo:null'), 'name', 'Promo Null Stores', 'promo_type', 'min_purchase',
      'rules', jsonb_build_object('min_subtotal', 10000, 'discount', jsonb_build_object('type', 'fixed', 'amount', 1000)),
      'store_ids', null)) ->> 'store_count')::int,
    (public.save_promotion(jsonb_build_object(
      'id', tests.uuid('210:promo:null'), 'name', 'Promo Dup Stores', 'promo_type', 'min_purchase',
      'rules', jsonb_build_object('min_subtotal', 10000, 'discount', jsonb_build_object('type', 'fixed', 'amount', 1000)),
      'store_ids', jsonb_build_array(tests.id('store.pst'), tests.id('store.pst')))) ->> 'store_count')::int),
  '[0, 1]'::jsonb, 'Low #4: save_promotion handles JSON null store_ids and deduplicates store_ids');

-- Low #6: kitchen_queue omits ghost empty tickets after station items are removed
select tests.act_as(tests.id('user.device_tgr'));
select public.sync_push(tests.uuid('210:push:dine2'), 'order', 'upsert',
  jsonb_set(
    tests.order_payload(tests.uuid('210:order:dine'), tests.id('store.tgr'), tests.uuid('210:shift:tgr'),
      tests.id('emp.indra'), 'TGR-T1-261108-0020', '[{"sku":"MNM-TEH-350","qty":"1"}]'::jsonb, 'open', 2,
      '{"order_type":"dine_in"}'::jsonb) || jsonb_build_object('table_id', tests.uuid('210:tbl:tgr')),
    '{items,0,kitchen_station}', '"bar"'));
-- [61]
select is(
  (select count(*)::int from jsonb_array_elements(public.kitchen_queue('kitchen')) q
   where (q ->> 'order_id')::uuid = tests.uuid('210:order:dine')),
  0, 'Low #6: kitchen_queue omits empty ghost ticket after kitchen items were removed');

-- Medium #17: guard_recipe_depth checks modifier_recipe_items too
select tests.act_as_postgres();
insert into public.modifier_recipe_items (modifier_id, ingredient_variant_id, quantity)
values (md5('cashiera:modifier:gift-paper')::uuid, tests.variant('SNK-CKL-60'), 1);
-- [62]
select throws_like(
  $$insert into public.recipe_items (variant_id, ingredient_variant_id, quantity)
    values (tests.variant('SNK-CKL-60'), tests.variant('MNM-AIR-600'), 1)$$,
  'recipe_nested%', 'Medium #17: guard_recipe_depth blocks recipe on a variant used in modifier_recipe_items');

select * from finish();
rollback;
