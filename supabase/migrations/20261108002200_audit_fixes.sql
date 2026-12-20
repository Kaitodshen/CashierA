-- =============================================================================
-- CashierA · 2200 · Security, concurrency, integrity & reporting audit fixes
--
-- Fixes verified findings from the workspace audit without altering historical
-- migrations (000100..002100). Every SECURITY DEFINER function pins
-- `set search_path = ''` and schema-qualifies every object reference.
-- =============================================================================

-- =============================================================================
-- 1. Identity, Access Helpers & Employee Privilege Escalation Guards (BUG-02)
-- =============================================================================

-- Prevent terminal-to-employee split-brain: a paired terminal is never also an
-- employee or owner, even if an auth_user_id were ever shared.
create or replace function app.current_employee_id()
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select case
    when app.is_device() then null
    else (select e.id from public.employees e
          where e.auth_user_id = auth.uid() and e.is_active)
  end
$$;

create or replace function app.is_owner()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select not app.is_device() and exists (
    select 1
    from public.employees e
    join public.roles r on r.id = e.role_id
    where e.auth_user_id = auth.uid() and e.is_active and r.code = 'owner'
  )
$$;

-- Non-owners with employee.manage can only manage non-all_stores employees
-- whose assigned stores are a SUBSET of the actor's stores (including newly
-- created employees with no store assigned yet).
create or replace function app.can_manage_employee(p_actor uuid, p_target uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select
    exists (
      select 1 from public.employees e join public.roles r on r.id = e.role_id
      where e.id = p_actor and e.is_active and r.code = 'owner'
    )
    or (
      app.employee_has_permission(p_actor, 'employee.manage')
      and exists (
        select 1 from public.employees t join public.roles r on r.id = t.role_id
        where t.id = p_target and r.scope <> 'all_stores'
      )
      and not exists (
        select 1 from public.employee_stores es
        where es.employee_id = p_target
          and not (es.store_id = any (app.employee_store_ids(p_actor)))
      )
    )
$$;

-- Harden employee mutation guards:
--   * Never allow linking a paired terminal's auth_user_id to an employee.
--   * Only owners can create/change all_stores employees or change auth_user_id
--     on an existing employee.
--   * Non-owners cannot assign a role whose permissions exceed their own.
--   * Last active owner guard locks active owner rows FOR UPDATE and also
--     blocks clearing auth_user_id on the last active signed-in owner.
create or replace function app.guard_employee_changes()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_new_scope text;
  v_old_scope text;
  v_old_is_owner boolean := false;
  v_actor uuid;
  v_is_owner boolean;
begin
  if new.auth_user_id is not null and exists (
    select 1 from public.devices d where d.auth_user_id = new.auth_user_id
  ) then
    perform app.fail('auth_user_is_device', 'a terminal sign-in cannot be linked to an employee');
  end if;

  if auth.uid() is null then
    return new;
  end if;

  v_actor := app.current_employee_id();
  v_is_owner := app.is_owner();

  select r.scope into v_new_scope from public.roles r where r.id = new.role_id;
  if tg_op = 'UPDATE' then
    select r.scope, r.code = 'owner' into v_old_scope, v_old_is_owner
    from public.roles r where r.id = old.role_id;
  end if;

  if (v_new_scope = 'all_stores' or v_old_scope = 'all_stores') and not v_is_owner then
    perform app.fail('owner_only', 'only an owner can create or change an all-stores employee');
  end if;

  if not v_is_owner and (tg_op = 'INSERT' or new.role_id is distinct from old.role_id) then
    if v_actor is null or exists (
      select 1
      from public.role_permissions rp
      where rp.role_id = new.role_id
        and not app.employee_has_permission(v_actor, rp.permission_code)
    ) then
      perform app.fail('role_escalation', 'you cannot assign a role with permissions you do not hold');
    end if;
  end if;

  if tg_op = 'UPDATE' and new.auth_user_id is distinct from old.auth_user_id and not v_is_owner then
    perform app.fail('owner_only', 'only an owner can change an employee sign-in');
  end if;

  if tg_op = 'UPDATE' and v_old_is_owner and old.is_active
     and (not new.is_active
          or new.role_id <> old.role_id
          or (old.auth_user_id is not null and new.auth_user_id is null)) then
    perform 1
    from public.employees e
    join public.roles r on r.id = e.role_id
    where r.code = 'owner' and e.is_active
    order by e.id
    for update of e;

    if not exists (
      select 1
      from public.employees e
      join public.roles r on r.id = e.role_id
      where r.code = 'owner'
        and e.is_active
        and e.auth_user_id is not null
        and e.id <> old.id
    ) then
      perform app.fail('last_owner', 'at least one active owner with a sign-in is required');
    end if;
  end if;

  return new;
end;
$$;

-- =============================================================================
-- 2. PIN Lockout Expiry Reset (Medium #14)
-- =============================================================================

create or replace function public.verify_employee_pin(p_employee_id uuid, p_pin text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pin public.employee_pins%rowtype;
  v_ok boolean;
  v_prior_attempts smallint;
begin
  if app.is_device() then
    if not app.employee_can_access_store(p_employee_id, app.current_device_store_id()) then
      perform app.fail('permission_denied', 'employee is not assigned to this store');
    end if;
  elsif app.current_employee_id() is distinct from p_employee_id then
    perform app.fail('permission_denied', 'you can only check your own PIN');
  end if;

  select * into v_pin from public.employee_pins where employee_id = p_employee_id for update;
  if not found then
    return jsonb_build_object('ok', false, 'reason', 'no_pin');
  end if;
  if v_pin.locked_until is not null and v_pin.locked_until > now() then
    return jsonb_build_object('ok', false, 'reason', 'locked', 'locked_until', v_pin.locked_until);
  end if;

  v_prior_attempts := case
    when v_pin.locked_until is not null and v_pin.locked_until <= now() then 0
    else v_pin.failed_attempts
  end;

  v_ok := extensions.crypt(coalesce(p_pin, ''), v_pin.pin_hash) = v_pin.pin_hash;
  if v_ok then
    update public.employee_pins set failed_attempts = 0, locked_until = null where employee_id = p_employee_id;
    return jsonb_build_object('ok', true);
  end if;

  update public.employee_pins
     set failed_attempts = v_prior_attempts + 1,
         locked_until = case when v_prior_attempts + 1 >= 5 then now() + interval '5 minutes' else null end
   where employee_id = p_employee_id;
  return jsonb_build_object('ok', false, 'reason', 'mismatch',
                            'attempts_left', greatest(0, 4 - v_prior_attempts));
end;
$$;

-- =============================================================================
-- 3. Purchasing & Goods Receiving Hardening (BUG-01, BUG-03, BUG-19, Medium #17)
-- =============================================================================

alter table public.purchase_orders
  alter column order_date set default (now() at time zone 'Asia/Jakarta')::date;

create or replace function app.recalc_purchase_order_total()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_po uuid := coalesce(new.purchase_order_id, old.purchase_order_id);
begin
  perform set_config('app.in_po_total_trigger', 'on', true);
  update public.purchase_orders po
     set total_amount = coalesce((
       select sum(round(i.quantity_ordered * i.unit_cost)) from public.purchase_order_items i
       where i.purchase_order_id = po.id), 0)
   where po.id = v_po;
  perform set_config('app.in_po_total_trigger', 'off', true);
  return null;
end;
$$;

create or replace function app.guard_purchase_order()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_in_total boolean := coalesce(current_setting('app.in_po_total_trigger', true), '') = 'on';
  v_in_receipt boolean := coalesce(current_setting('app.in_goods_receipt', true), '') = 'on';
begin
  if tg_op = 'INSERT' then
    if auth.uid() is not null and not app.is_device()
       and new.created_by is distinct from app.current_employee_id() then
      perform app.fail('actor_mismatch', 'created_by must be the current employee');
    end if;
    if auth.uid() is not null and new.total_amount <> 0 and not v_in_total then
      perform app.fail('po_total_immutable', 'total_amount is calculated from purchase order items');
    end if;
    if auth.uid() is not null and new.status not in ('draft', 'ordered') then
      perform app.fail('po_invalid_transition', 'new purchase orders must be draft or ordered');
    end if;
    return new;
  end if;

  -- UPDATE
  if new.store_id is distinct from old.store_id then
    perform app.fail('po_immutable', 'purchase order store cannot change');
  end if;
  if new.created_by is distinct from old.created_by then
    perform app.fail('po_immutable', 'purchase order creator cannot change');
  end if;
  if auth.uid() is not null and new.total_amount is distinct from old.total_amount and not v_in_total then
    perform app.fail('po_total_immutable', 'total_amount is calculated from purchase order items');
  end if;

  if new.status is distinct from old.status then
    if old.status in ('received', 'cancelled') then
      perform app.fail('po_invalid_transition', format('%s -> %s is not allowed', old.status, new.status));
    end if;
    if old.status = 'ordered' and new.status = 'draft' then
      perform app.fail('po_invalid_transition', 'ordered -> draft is not allowed');
    end if;
    if new.status in ('draft', 'cancelled')
       and (old.status = 'partially_received'
            or exists (select 1 from public.purchase_order_items i
                       where i.purchase_order_id = old.id and i.quantity_received > 0)) then
      perform app.fail('po_invalid_transition', 'goods were already received on this purchase order');
    end if;
    if new.status in ('partially_received', 'received') and auth.uid() is not null and not v_in_receipt then
      perform app.fail('po_invalid_transition', 'receiving status is updated only by goods receipts');
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists purchase_orders_guard on public.purchase_orders;
create trigger purchase_orders_guard
before insert or update on public.purchase_orders
for each row execute function app.guard_purchase_order();

create or replace function app.guard_purchase_order_item()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_in_receipt boolean := coalesce(current_setting('app.in_goods_receipt', true), '') = 'on';
begin
  if tg_op = 'INSERT' then
    if new.quantity_received <> 0 and not v_in_receipt then
      perform app.fail('po_item_immutable', 'quantity_received is managed by goods receipts');
    end if;
    return new;
  elsif tg_op = 'UPDATE' then
    if new.purchase_order_id is distinct from old.purchase_order_id then
      perform app.fail('po_item_immutable', 'purchase_order_id cannot change');
    end if;
    if new.quantity_received is distinct from old.quantity_received and not v_in_receipt then
      perform app.fail('po_item_immutable', 'quantity_received is managed by goods receipts');
    end if;
    if old.quantity_received > 0
       and (new.variant_id, new.quantity_ordered, new.unit_cost)
           is distinct from (old.variant_id, old.quantity_ordered, old.unit_cost) then
      perform app.fail('po_locked', 'cannot edit a line after goods have been received');
    end if;
    return new;
  else
    if old.quantity_received > 0 then
      perform app.fail('po_locked', 'cannot delete a line after goods have been received');
    end if;
    return old;
  end if;
end;
$$;

drop trigger if exists purchase_order_items_guard on public.purchase_order_items;
create trigger purchase_order_items_guard
before insert or update or delete on public.purchase_order_items
for each row execute function app.guard_purchase_order_item();

create or replace function app.guard_goods_receipt()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and (new.store_id is distinct from old.store_id
                           or new.purchase_order_id is distinct from old.purchase_order_id) then
    perform app.fail('immutable', 'goods receipt store and purchase order cannot change');
  end if;
  if new.purchase_order_id is not null and not exists (
    select 1 from public.purchase_orders po
    where po.id = new.purchase_order_id and po.store_id = new.store_id
  ) then
    perform app.fail('store_mismatch', 'goods receipt store differs from the purchase order store');
  end if;
  if auth.uid() is not null and not app.is_device()
     and new.received_by is distinct from app.current_employee_id() then
    perform app.fail('actor_mismatch', 'received_by must be the current employee');
  end if;
  return new;
end;
$$;

drop trigger if exists goods_receipts_guard on public.goods_receipts;
create trigger goods_receipts_guard
before insert or update on public.goods_receipts
for each row execute function app.guard_goods_receipt();

create or replace function app.on_goods_receipt_item()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  g public.goods_receipts%rowtype;
  poi public.purchase_order_items%rowtype;
  v_po_status text;
  v_po_store uuid;
  v_on_hand numeric;
  v_cost bigint;
begin
  select * into g from public.goods_receipts where id = new.goods_receipt_id;
  if new.store_id <> g.store_id then
    perform app.fail('store_mismatch', 'item store differs from the goods receipt');
  end if;

  if g.purchase_order_id is not null then
    select po.status, po.store_id into v_po_status, v_po_store
    from public.purchase_orders po
    where po.id = g.purchase_order_id
    for update;
    if v_po_store is distinct from g.store_id then
      perform app.fail('store_mismatch', 'goods receipt store differs from the purchase order store');
    end if;
    if v_po_status not in ('ordered', 'partially_received') then
      perform app.fail('po_not_open', 'the purchase order is ' || coalesce(v_po_status, 'unknown'));
    end if;
    if new.purchase_order_item_id is null then
      perform app.fail('receipt_po_mismatch', 'purchase_order_item_id is required when receiving against a purchase order');
    end if;
  end if;

  if new.purchase_order_item_id is not null then
    select * into poi from public.purchase_order_items where id = new.purchase_order_item_id for update;
    if not found or poi.purchase_order_id is distinct from g.purchase_order_id or poi.variant_id <> new.variant_id then
      perform app.fail('receipt_po_mismatch', 'the line does not belong to this purchase order');
    end if;
    if poi.quantity_received + new.quantity > poi.quantity_ordered then
      perform app.fail('receipt_exceeds_order',
        format('at most %s left to receive on this line', poi.quantity_ordered - poi.quantity_received));
    end if;
    perform set_config('app.in_goods_receipt', 'on', true);
    update public.purchase_order_items set quantity_received = quantity_received + new.quantity where id = poi.id;
    perform set_config('app.in_goods_receipt', 'off', true);
  end if;

  -- Weighted average cost across all stores. The variant row lock serializes receipts.
  select pv.cost into v_cost from public.product_variants pv where pv.id = new.variant_id for update;
  select coalesce(sum(greatest(sl.quantity, 0)), 0) into v_on_hand
  from public.stock_levels sl where sl.variant_id = new.variant_id;
  update public.product_variants
     set cost = case
       when v_on_hand + new.quantity > 0
         then round((v_on_hand * v_cost + new.quantity * new.unit_cost) / (v_on_hand + new.quantity))
       else new.unit_cost
     end
   where id = new.variant_id;

  perform app.lock_stock_rows(g.store_id, array[new.variant_id]);
  perform app.apply_stock_delta(g.store_id, new.variant_id, new.quantity, 'purchase_receive', 'goods_receipt',
                                g.id, g.received_by, null, new.unit_cost);

  if g.purchase_order_id is not null then
    perform set_config('app.in_goods_receipt', 'on', true);
    update public.purchase_orders po
       set status = case
         when exists (
           select 1 from public.purchase_order_items i
           where i.purchase_order_id = po.id and i.quantity_received < i.quantity_ordered)
         then 'partially_received'
         else 'received'
       end
     where po.id = g.purchase_order_id;
    perform set_config('app.in_goods_receipt', 'off', true);
  end if;
  return new;
end;
$$;

-- BUG-01: explicit v_store is null check and IS DISTINCT FROM comparison.
create or replace function public.save_purchase_order(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := coalesce((p ->> 'id')::uuid, gen_random_uuid());
  v_store uuid := (p ->> 'store_id')::uuid;
  v_employee uuid := app.current_employee_id();
  po public.purchase_orders%rowtype;
  v_item jsonb;
begin
  if v_employee is null or v_store is null
     or not (v_store = any (app.store_ids_with(array['purchase.manage'], false))) then
    perform app.fail('permission_denied', 'purchase.manage is required for this store');
  end if;
  if not exists (select 1 from public.suppliers s where s.id = (p ->> 'supplier_id')::uuid and s.is_active) then
    perform app.fail('invalid_input', 'choose an active supplier');
  end if;
  if jsonb_typeof(p -> 'items') is distinct from 'array' or jsonb_array_length(p -> 'items') = 0 then
    perform app.fail('invalid_input', 'a purchase order needs at least one item');
  end if;
  for v_item in select value from jsonb_array_elements(p -> 'items') loop
    if coalesce((v_item ->> 'quantity_ordered')::numeric, 0) <= 0
       or coalesce((v_item ->> 'unit_cost')::bigint, -1) < 0 then
      perform app.fail('invalid_input', 'every line needs a quantity above 0 and a cost of 0 or more');
    end if;
  end loop;

  select * into po from public.purchase_orders where id = v_id for update;
  if found then
    if po.store_id is distinct from v_store then
      perform app.fail('store_mismatch', 'the purchase order belongs to another store');
    end if;
    if po.status not in ('draft', 'ordered')
       or exists (select 1 from public.purchase_order_items i where i.purchase_order_id = po.id and i.quantity_received > 0) then
      perform app.fail('po_locked', 'the purchase order is ' || po.status || ' and can no longer be changed');
    end if;
    update public.purchase_orders
       set supplier_id = (p ->> 'supplier_id')::uuid,
           expected_date = (p ->> 'expected_date')::date,
           note = nullif(trim(p ->> 'note'), '')
     where id = v_id;
    delete from public.purchase_order_items where purchase_order_id = v_id;
  else
    insert into public.purchase_orders (id, store_id, supplier_id, expected_date, note, created_by)
    values (v_id, v_store, (p ->> 'supplier_id')::uuid, (p ->> 'expected_date')::date,
            nullif(trim(p ->> 'note'), ''), v_employee);
  end if;

  insert into public.purchase_order_items (purchase_order_id, variant_id, quantity_ordered, unit_cost)
  select v_id, (x.value ->> 'variant_id')::uuid, (x.value ->> 'quantity_ordered')::numeric,
         (x.value ->> 'unit_cost')::bigint
  from jsonb_array_elements(p -> 'items') x;

  select * into po from public.purchase_orders where id = v_id;
  return jsonb_build_object('purchase_order_id', po.id, 'po_number', po.po_number, 'status', po.status,
                            'total_amount', po.total_amount);
end;
$$;

-- BUG-03 / Medium #17 / Low #4: deterministic variant_id lock order & JSON null guard.
create or replace function public.receive_purchase_order(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  po public.purchase_orders%rowtype;
  v_employee uuid := app.current_employee_id();
  v_receipt uuid := gen_random_uuid();
  v_number text;
  v_items jsonb := case when jsonb_typeof(p -> 'items') = 'array' then p -> 'items' else '[]'::jsonb end;
  v_item jsonb;
  poi public.purchase_order_items%rowtype;
  v_qty numeric;
  v_lines integer := 0;
begin
  select * into po from public.purchase_orders where id = (p ->> 'purchase_order_id')::uuid for update;
  if not found then
    perform app.fail('po_not_found');
  end if;
  if v_employee is null or not (po.store_id = any (app.store_ids_with(array['inventory.receive'], false))) then
    perform app.fail('permission_denied', 'inventory.receive is required for this store');
  end if;
  if po.status not in ('ordered', 'partially_received') then
    perform app.fail('po_not_open', 'the purchase order is ' || po.status);
  end if;

  v_number := 'GR-' || (select s.code from public.stores s where s.id = po.store_id) || '-'
              || to_char(now() at time zone 'Asia/Jakarta', 'YYMMDD') || '-'
              || lpad(nextval('public.goods_receipt_seq')::text, 3, '0');
  insert into public.goods_receipts (id, store_id, purchase_order_id, supplier_id, receipt_number, received_by, note)
  values (v_receipt, po.store_id, po.id, po.supplier_id, v_number, v_employee, nullif(trim(p ->> 'note'), ''));

  for v_item in
    select x.value
    from jsonb_array_elements(v_items) with ordinality as x(value, ord)
    left join public.purchase_order_items p2
      on p2.id = (x.value ->> 'purchase_order_item_id')::uuid and p2.purchase_order_id = po.id
    order by p2.variant_id nulls last, x.ord
  loop
    v_qty := coalesce((v_item ->> 'quantity')::numeric, 0);
    continue when v_qty = 0;
    select * into poi from public.purchase_order_items
    where id = (v_item ->> 'purchase_order_item_id')::uuid and purchase_order_id = po.id;
    if not found then
      perform app.fail('invalid_input', 'the line is not on this purchase order');
    end if;
    if v_qty < 0 or poi.quantity_received + v_qty > poi.quantity_ordered then
      perform app.fail('receipt_exceeds_order',
        format('at most %s left to receive on this line', poi.quantity_ordered - poi.quantity_received));
    end if;
    insert into public.goods_receipt_items (goods_receipt_id, store_id, variant_id, purchase_order_item_id, quantity, unit_cost)
    values (v_receipt, po.store_id, poi.variant_id, poi.id, v_qty,
            coalesce((v_item ->> 'unit_cost')::bigint, poi.unit_cost));
    v_lines := v_lines + 1;
  end loop;
  if v_lines = 0 then
    perform app.fail('invalid_input', 'receive at least one item');
  end if;

  insert into public.audit_log (store_id, actor_employee_id, action, entity_type, entity_id, details)
  values (po.store_id, v_employee, 'purchase.received', 'purchase_order', po.id,
          jsonb_build_object('po_number', po.po_number, 'receipt_number', v_number, 'lines', v_lines));
  select * into po from public.purchase_orders where id = po.id;
  return jsonb_build_object('goods_receipt_id', v_receipt, 'receipt_number', v_number, 'status', po.status);
end;
$$;

-- =============================================================================
-- 4. Stock Opname Cross-Store Isolation & Guards (BUG-04)
-- =============================================================================

drop policy if exists stock_opname_items_insert on public.stock_opname_items;
drop policy if exists stock_opname_items_update on public.stock_opname_items;
drop policy if exists stock_opname_items_delete on public.stock_opname_items;

create policy stock_opname_items_insert on public.stock_opname_items
  for insert to authenticated
  with check (
    store_id in (select unnest(app.store_ids_with(array['inventory.opname'], false)))
    and exists (
      select 1 from public.stock_opnames so
      where so.id = opname_id and so.store_id = stock_opname_items.store_id and so.status = 'draft'
    )
  );

create policy stock_opname_items_update on public.stock_opname_items
  for update to authenticated
  using (
    store_id in (select unnest(app.store_ids_with(array['inventory.opname'], false)))
    and exists (
      select 1 from public.stock_opnames so
      where so.id = opname_id and so.store_id = stock_opname_items.store_id and so.status = 'draft'
    )
  )
  with check (
    store_id in (select unnest(app.store_ids_with(array['inventory.opname'], false)))
    and exists (
      select 1 from public.stock_opnames so
      where so.id = opname_id and so.store_id = stock_opname_items.store_id and so.status = 'draft'
    )
  );

create policy stock_opname_items_delete on public.stock_opname_items
  for delete to authenticated
  using (
    store_id in (select unnest(app.store_ids_with(array['inventory.opname'], false)))
    and exists (
      select 1 from public.stock_opnames so
      where so.id = opname_id and so.store_id = stock_opname_items.store_id and so.status = 'draft'
    )
  );

create or replace function app.guard_stock_opname()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    if auth.uid() is not null and not app.is_device()
       and new.created_by is distinct from app.current_employee_id() then
      perform app.fail('actor_mismatch', 'created_by must be the current employee');
    end if;
    return new;
  end if;

  if new.store_id is distinct from old.store_id or new.created_by is distinct from old.created_by then
    perform app.fail('immutable', 'opname store and creator cannot change');
  end if;
  return new;
end;
$$;

drop trigger if exists stock_opnames_guard on public.stock_opnames;
create trigger stock_opnames_guard
before insert or update on public.stock_opnames
for each row execute function app.guard_stock_opname();

create or replace function app.guard_opname_items()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_op public.stock_opnames%rowtype;
begin
  select * into v_op
  from public.stock_opnames so
  where so.id = coalesce(new.opname_id, old.opname_id);
  if not found or v_op.status is distinct from 'draft' then
    perform app.fail('opname_not_draft', 'counts can only change while the opname is a draft');
  end if;
  if coalesce(new.store_id, old.store_id) is distinct from v_op.store_id then
    perform app.fail('store_mismatch', 'opname item store differs from the opname store');
  end if;
  if tg_op = 'UPDATE' and (new.opname_id is distinct from old.opname_id
                           or new.store_id is distinct from old.store_id) then
    perform app.fail('immutable', 'opname item store and opname cannot change');
  end if;
  return coalesce(new, old);
end;
$$;

-- =============================================================================
-- 5. Recipe Depth, Low-Stock Auto-Resolve, Order Lifecycle & Kasbon Lock
--    (Medium #11, #15, #17, BUG-25 support)
-- =============================================================================

create or replace function app.guard_recipe_depth()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if exists (select 1 from public.recipe_items r where r.variant_id = new.ingredient_variant_id) then
    perform app.fail('recipe_nested', 'an ingredient cannot itself have a recipe');
  end if;
  if tg_table_name = 'recipe_items' then
    if exists (select 1 from public.recipe_items r where r.ingredient_variant_id = new.variant_id)
       or exists (select 1 from public.modifier_recipe_items mr where mr.ingredient_variant_id = new.variant_id) then
      perform app.fail('recipe_nested', 'this variant is already used as an ingredient');
    end if;
  end if;
  return new;
end;
$$;

create or replace function app.check_low_stock()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_reorder numeric;
begin
  select s.reorder_point into v_reorder
  from public.store_variant_settings s
  where s.store_id = new.store_id and s.variant_id = new.variant_id;

  if v_reorder is null or new.quantity > v_reorder then
    perform set_config('app.in_system_alert_resolve', 'on', true);
    update public.alerts
       set status = 'resolved',
           resolved_at = now(),
           resolution_note = case
             when v_reorder is null then 'auto: reorder point cleared'
             else 'auto: restocked above reorder point'
           end
     where store_id = new.store_id and variant_id = new.variant_id
       and alert_type = 'LOW_STOCK' and status <> 'resolved';
    perform set_config('app.in_system_alert_resolve', 'off', true);
  else
    insert into public.alerts (store_id, alert_type, severity, variant_id, reference_type, message, details)
    values (new.store_id, 'LOW_STOCK', 'info', new.variant_id, 'stock_level',
            format('Stock %s is at or below the reorder point %s', new.quantity, v_reorder),
            jsonb_build_object('quantity', new.quantity, 'reorder_point', v_reorder))
    on conflict (store_id, variant_id) where alert_type = 'LOW_STOCK' and status <> 'resolved'
    do nothing;
  end if;
  return new;
end;
$$;

-- Lock customers row FOR UPDATE before checking kasbon_limit (Medium #17).
create or replace function app.complete_order(p_order_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  o public.orders%rowtype;
  v_negative integer;
  v_kasbon bigint;
  v_due_days integer;
  v_limit bigint;
  v_outstanding bigint;
  v_reasons text[] := '{}';
begin
  select * into o from public.orders where id = p_order_id;
  perform app.validate_order_totals(p_order_id);

  v_negative := app.deduct_order_stock(p_order_id);
  if v_negative > 0 then
    v_reasons := v_reasons || 'stock_negative'::text;
  end if;

  if o.customer_id is not null then
    if o.points_redeemed > 0 then
      insert into public.loyalty_ledger (customer_id, store_id, order_id, entry_type, points, employee_id)
      values (o.customer_id, o.store_id, o.id, 'redeem', -o.points_redeemed, o.cashier_id)
      on conflict (order_id, entry_type) where order_id is not null and refund_id is null do nothing;
    end if;
    if o.points_earned > 0 then
      insert into public.loyalty_ledger (customer_id, store_id, order_id, entry_type, points, employee_id)
      values (o.customer_id, o.store_id, o.id, 'earn', o.points_earned, o.cashier_id)
      on conflict (order_id, entry_type) where order_id is not null and refund_id is null do nothing;
    end if;
  end if;

  select coalesce(sum(p.amount), 0) into v_kasbon
  from public.payments p
  where p.order_id = o.id and p.method_type = 'kasbon';

  if v_kasbon > 0 then
    select bp.kasbon_default_due_days into v_due_days from public.business_profile bp where bp.id = 1;
    select c.kasbon_limit into v_limit from public.customers c where c.id = o.customer_id for update;
    select coalesce(sum(r.amount - r.paid_amount), 0) into v_outstanding
    from public.receivables r
    where r.customer_id = o.customer_id and r.status in ('open', 'partial');

    insert into public.receivables (store_id, customer_id, order_id, amount, due_date)
    values (o.store_id, o.customer_id, o.id, v_kasbon,
            coalesce(o.kasbon_due_date, o.business_date + coalesce(v_due_days, 30)))
    on conflict (order_id) do nothing;

    if v_limit is not null and v_outstanding + v_kasbon > v_limit then
      v_reasons := v_reasons || 'kasbon_limit_exceeded'::text;
      insert into public.alerts (store_id, alert_type, severity, reference_type, reference_id, message, details)
      values (o.store_id, 'KASBON_LIMIT', 'warning', 'order', o.id,
              format('Kasbon limit Rp %s exceeded (outstanding Rp %s)', v_limit, v_outstanding + v_kasbon),
              jsonb_build_object('customer_id', o.customer_id, 'limit', v_limit, 'outstanding', v_outstanding + v_kasbon));
    end if;
  end if;

  insert into public.voucher_redemptions (voucher_id, order_id, store_id, customer_id, amount)
  select d.voucher_id, o.id, o.store_id, o.customer_id, sum(d.amount)
  from public.order_discounts d
  where d.order_id = o.id and d.voucher_id is not null
  group by d.voucher_id
  on conflict (voucher_id, order_id) do nothing;

  if o.table_id is not null then
    update public.dining_tables
       set status = 'cleaning', current_order_id = null
     where id = o.table_id and (current_order_id = o.id or current_order_id is null);
  end if;

  if cardinality(v_reasons) > 0 then
    update public.orders
       set needs_review = true,
           review_reason = array_to_string(array_remove(array[nullif(review_reason, '')] || v_reasons, null), '; ')
     where id = o.id;
  end if;
end;
$$;

-- Set app.in_order_lifecycle around system KDS cancellation so guard_order_status_update
-- permits cancelling tickets on void/cancel while blocking direct client cancellations.
create or replace function app.void_order_effects(p_order_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  o public.orders%rowtype;
  r public.receivables%rowtype;
begin
  select * into o from public.orders where id = p_order_id;

  if o.refunded_total > 0 then
    perform app.fail('void_after_refund', 'this order already has refunds');
  end if;

  select * into r from public.receivables where order_id = p_order_id for update;
  if found then
    if r.paid_amount > 0 then
      perform app.fail('void_with_kasbon_payments', 'kasbon repayments exist; refund instead');
    end if;
    update public.receivables set status = 'void' where id = r.id;
  end if;

  perform app.reverse_order_stock(p_order_id, o.voided_by);

  if o.customer_id is not null then
    insert into public.loyalty_ledger (customer_id, store_id, order_id, entry_type, points, employee_id, note)
    select o.customer_id, o.store_id, o.id, 'reverse_earn', -l.points, o.voided_by, 'void'
    from public.loyalty_ledger l
    where l.order_id = o.id and l.refund_id is null and l.entry_type = 'earn'
    on conflict (order_id, entry_type) where order_id is not null and refund_id is null do nothing;

    insert into public.loyalty_ledger (customer_id, store_id, order_id, entry_type, points, employee_id, note)
    select o.customer_id, o.store_id, o.id, 'reverse_redeem', -l.points, o.voided_by, 'void'
    from public.loyalty_ledger l
    where l.order_id = o.id and l.refund_id is null and l.entry_type = 'redeem'
    on conflict (order_id, entry_type) where order_id is not null and refund_id is null do nothing;
  end if;

  update public.voucher_redemptions set is_reversed = true where order_id = o.id and not is_reversed;
  perform set_config('app.in_order_lifecycle', 'on', true);
  update public.order_status set status = 'cancelled' where order_id = o.id and status not in ('served', 'cancelled');
  perform set_config('app.in_order_lifecycle', 'off', true);
end;
$$;

create or replace function app.release_order_resources(p_order_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  update public.dining_tables
     set status = 'available', current_order_id = null
   where current_order_id = p_order_id;
  perform set_config('app.in_order_lifecycle', 'on', true);
  update public.order_status
     set status = 'cancelled'
   where order_id = p_order_id and status not in ('served', 'cancelled');
  perform set_config('app.in_order_lifecycle', 'off', true);
end;
$$;

-- Raise STOCK_DISCREPANCY if shipping a transfer drives sender stock negative (Medium #11).
create or replace function app.on_transfer_status_change()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_ids uuid[];
  v_line record;
  v_balance numeric;
  v_diff jsonb;
begin
  if new.status = 'in_transit' then
    select coalesce(array_agg(i.variant_id order by i.variant_id), '{}') into v_ids
    from public.stock_transfer_items i
    where i.transfer_id = new.id and coalesce(i.quantity_shipped, 0) > 0;
    perform app.lock_stock_rows(new.from_store_id, v_ids);
    for v_line in
      select i.variant_id, i.quantity_shipped from public.stock_transfer_items i
      where i.transfer_id = new.id and coalesce(i.quantity_shipped, 0) > 0
      order by i.variant_id
    loop
      v_balance := app.apply_stock_delta(new.from_store_id, v_line.variant_id, -v_line.quantity_shipped,
                                         'transfer_out', 'stock_transfer', new.id, new.shipped_by);
      if v_balance < 0 then
        insert into public.alerts (store_id, alert_type, severity, variant_id, reference_type, reference_id, message, details)
        values (new.from_store_id, 'STOCK_DISCREPANCY', 'warning', v_line.variant_id, 'stock_transfer', new.id,
                format('Stock fell to %s after shipping transfer %s', v_balance, new.transfer_number),
                jsonb_build_object('balance_after', v_balance, 'quantity_shipped', v_line.quantity_shipped,
                                   'transfer_number', new.transfer_number));
      end if;
    end loop;

  elsif new.status = 'received' then
    select coalesce(array_agg(i.variant_id order by i.variant_id), '{}') into v_ids
    from public.stock_transfer_items i
    where i.transfer_id = new.id and coalesce(i.quantity_received, 0) > 0;
    perform app.lock_stock_rows(new.to_store_id, v_ids);
    for v_line in
      select i.variant_id, i.quantity_received from public.stock_transfer_items i
      where i.transfer_id = new.id and coalesce(i.quantity_received, 0) > 0
      order by i.variant_id
    loop
      perform app.apply_stock_delta(new.to_store_id, v_line.variant_id, v_line.quantity_received,
                                    'transfer_in', 'stock_transfer', new.id, new.received_by);
    end loop;

    select jsonb_agg(jsonb_build_object('variant_id', i.variant_id,
                                        'shipped', coalesce(i.quantity_shipped, 0),
                                        'received', coalesce(i.quantity_received, 0)))
      into v_diff
      from public.stock_transfer_items i
     where i.transfer_id = new.id
       and coalesce(i.quantity_received, 0) <> coalesce(i.quantity_shipped, 0);
    if v_diff is not null then
      insert into public.alerts (store_id, alert_type, severity, reference_type, reference_id, message, details)
      values (new.to_store_id, 'TRANSFER_DISCREPANCY', 'warning', 'stock_transfer', new.id,
              format('Transfer %s: received quantities differ from shipped', new.transfer_number),
              jsonb_build_object('from_store_id', new.from_store_id, 'lines', v_diff));
    end if;
  end if;
  return new;
end;
$$;

-- =============================================================================
-- 6. Direct-Write Table Guards (BUG-23 & BUG-25)
-- =============================================================================

-- BUG-23: Cashiers hold customer.manage + kasbon.manage, so require loyalty.adjust
-- (held by owners & managers) to set/change kasbon_limit or is_active.
create or replace function app.guard_customer_changes()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    return new;
  end if;

  if tg_op = 'INSERT' then
    if (new.kasbon_limit is not null or new.is_active is distinct from true)
       and not app.has_permission('loyalty.adjust') then
      perform app.fail('permission_denied', 'manager permission is required to set kasbon_limit or is_active');
    end if;
  else
    if (new.kasbon_limit is distinct from old.kasbon_limit
        or new.is_active is distinct from old.is_active) then
      if not app.has_permission('loyalty.adjust') then
        perform app.fail('permission_denied', 'manager permission is required to change kasbon_limit or is_active');
      end if;
      insert into public.audit_log (actor_employee_id, action, entity_type, entity_id, details)
      values (app.current_employee_id(), 'customer.settings_updated', 'customer', new.id,
              jsonb_build_object(
                'kasbon_limit', jsonb_build_object('old', old.kasbon_limit, 'new', new.kasbon_limit),
                'is_active', jsonb_build_object('old', old.is_active, 'new', new.is_active)));
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists customers_guard on public.customers;
create trigger customers_guard
before insert or update on public.customers
for each row execute function app.guard_customer_changes();

-- BUG-25: alerts update guard (only status & resolution fields may change).
create or replace function app.guard_alerts_update()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_in_system boolean := coalesce(current_setting('app.in_system_alert_resolve', true), '') = 'on';
begin
  if (new.store_id, new.alert_type, new.severity, new.variant_id, new.reference_type,
      new.reference_id, new.message, new.details, new.created_at)
     is distinct from
     (old.store_id, old.alert_type, old.severity, old.variant_id, old.reference_type,
      old.reference_id, old.message, old.details, old.created_at) then
    perform app.fail('alert_immutable', 'alert content cannot be modified; only resolution fields may change');
  end if;

  if auth.uid() is not null and not v_in_system then
    if old.status = 'resolved' and new.status is distinct from 'resolved' then
      perform app.fail('alert_immutable', 'resolved alerts cannot be reopened');
    end if;
    if new.status = 'resolved' then
      if new.resolved_by is distinct from app.current_employee_id() then
        perform app.fail('actor_mismatch', 'resolved_by must be the current employee');
      end if;
      new.resolved_at := coalesce(new.resolved_at, now());
    elsif new.resolved_by is not null and new.resolved_by is distinct from app.current_employee_id() then
      perform app.fail('actor_mismatch', 'resolved_by must be the current employee');
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists alerts_guard_update on public.alerts;
create trigger alerts_guard_update
before update on public.alerts
for each row execute function app.guard_alerts_update();

-- BUG-25: order_status update guard (valid transitions & updated_by).
create or replace function app.guard_order_status_update()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_in_lifecycle boolean := coalesce(current_setting('app.in_order_lifecycle', true), '') = 'on';
begin
  if (new.order_id, new.store_id, new.station) is distinct from (old.order_id, old.store_id, old.station) then
    perform app.fail('ticket_immutable', 'order_id, store_id and station cannot change');
  end if;
  if old.status in ('served', 'cancelled') and new.status is distinct from old.status then
    perform app.fail('ticket_closed', 'the ticket is already ' || old.status);
  end if;

  if auth.uid() is not null and not app.is_device() and not v_in_lifecycle then
    if new.status = 'cancelled' and old.status <> 'cancelled' then
      perform app.fail('ticket_invalid_transition', 'tickets are cancelled only when the order is cancelled or voided');
    end if;
    if new.updated_by is null then
      new.updated_by := app.current_employee_id();
    elsif new.updated_by is distinct from app.current_employee_id() then
      perform app.fail('actor_mismatch', 'updated_by must be the current employee');
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists order_status_guard_update on public.order_status;
create trigger order_status_guard_update
before update on public.order_status
for each row execute function app.guard_order_status_update();

-- BUG-25: expenses guard (store immutability, employee_id, cash_movement_id store).
create or replace function app.guard_expense()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and new.store_id is distinct from old.store_id then
    perform app.fail('immutable', 'expense store cannot change');
  end if;
  if new.cash_movement_id is not null and not exists (
    select 1 from public.cash_movements cm
    where cm.id = new.cash_movement_id and cm.store_id = new.store_id
  ) then
    perform app.fail('store_mismatch', 'cash_movement_id does not belong to this store');
  end if;

  if auth.uid() is not null and not app.is_device() then
    if tg_op = 'INSERT' and new.employee_id is distinct from app.current_employee_id() then
      perform app.fail('actor_mismatch', 'employee_id must be the current employee');
    elsif tg_op = 'UPDATE' and new.employee_id is distinct from old.employee_id then
      perform app.fail('actor_mismatch', 'employee_id cannot be reassigned');
    end if;
  end if;

  return new;
end;
$$;

drop trigger if exists expenses_guard on public.expenses;
create trigger expenses_guard
before insert or update on public.expenses
for each row execute function app.guard_expense();

-- BUG-25: dining_tables guard (current_order_id belongs to same store).
create or replace function app.guard_dining_table()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and new.store_id is distinct from old.store_id then
    perform app.fail('immutable', 'dining table store cannot change');
  end if;
  if new.current_order_id is not null and not exists (
    select 1 from public.orders o
    where o.id = new.current_order_id and o.store_id = new.store_id
  ) then
    perform app.fail('store_mismatch', 'current_order_id does not belong to this store');
  end if;
  return new;
end;
$$;

drop trigger if exists dining_tables_guard on public.dining_tables;
create trigger dining_tables_guard
before insert or update on public.dining_tables
for each row execute function app.guard_dining_table();

-- BUG-25: printers guard (device_id belongs to same store).
create or replace function app.guard_printer()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and new.store_id is distinct from old.store_id then
    perform app.fail('immutable', 'printer store cannot change');
  end if;
  if new.device_id is not null and not exists (
    select 1 from public.devices d
    where d.id = new.device_id and d.store_id = new.store_id
  ) then
    perform app.fail('store_mismatch', 'device_id does not belong to this store');
  end if;
  return new;
end;
$$;

drop trigger if exists printers_guard on public.printers;
create trigger printers_guard
before insert or update on public.printers
for each row execute function app.guard_printer();

-- =============================================================================
-- 7. Order Totals & Sync Handlers (BUG-15b, BUG-18, BUG-21, BUG-22, BUG-24,
--    Medium #1, #10, #12, #13, #16, Low #1)
-- =============================================================================

-- BUG-18: validate per-item discount sums and prevent cross-order order_item_id.
create or replace function app.validate_order_totals(p_order_id uuid)
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  o public.orders%rowtype;
  v_items record;
  v_disc record;
  v_pay record;
  v_base bigint;
  v_service bigint;
  v_tax bigint;
  v_bp public.business_profile%rowtype;
begin
  select * into o from public.orders where id = p_order_id;

  select count(*) as n,
         coalesce(sum(gross_amount), 0) as gross,
         coalesce(sum(item_discount_amount), 0) as item_disc,
         coalesce(sum(bill_discount_amount), 0) as bill_disc,
         coalesce(sum(net_amount), 0) as net,
         coalesce(sum(tax_amount), 0) as tax,
         coalesce(sum(net_amount) filter (where is_taxable), 0) as taxable_net
    into v_items
    from public.order_items
   where order_id = p_order_id;

  if v_items.n = 0 then
    perform app.fail('order_empty', o.order_number);
  end if;
  if v_items.gross <> o.gross_total then
    perform app.fail('order_totals_mismatch', format('lines gross %s <> gross_total %s', v_items.gross, o.gross_total));
  end if;
  if v_items.item_disc <> o.item_discount_total then
    perform app.fail('order_totals_mismatch', format('lines item discounts %s <> item_discount_total %s', v_items.item_disc, o.item_discount_total));
  end if;
  if v_items.bill_disc <> o.bill_discount_total + o.points_discount then
    perform app.fail('order_totals_mismatch', format('lines bill discounts %s <> bill_discount_total + points_discount %s',
      v_items.bill_disc, o.bill_discount_total + o.points_discount));
  end if;
  if v_items.net <> o.net_total then
    perform app.fail('order_totals_mismatch', format('lines net %s <> net_total %s', v_items.net, o.net_total));
  end if;
  if v_items.taxable_net > 0 and v_items.tax <> o.tax_total then
    perform app.fail('order_totals_mismatch', format('lines tax %s <> tax_total %s', v_items.tax, o.tax_total));
  end if;
  if v_items.taxable_net = 0 and v_items.tax <> 0 then
    perform app.fail('order_totals_mismatch', format('lines tax %s with no taxable net', v_items.tax));
  end if;

  select coalesce(sum(amount) filter (where order_item_id is not null), 0) as item_disc,
         coalesce(sum(amount) filter (where order_item_id is null and source <> 'points'), 0) as bill_disc,
         coalesce(sum(amount) filter (where source = 'points'), 0) as points
    into v_disc
    from public.order_discounts
   where order_id = p_order_id;

  if (v_disc.item_disc, v_disc.bill_disc, v_disc.points)
     is distinct from (o.item_discount_total, o.bill_discount_total, o.points_discount) then
    perform app.fail('order_discounts_mismatch', format(
      'discount rows item/bill/points %s/%s/%s <> header %s/%s/%s',
      v_disc.item_disc, v_disc.bill_disc, v_disc.points,
      o.item_discount_total, o.bill_discount_total, o.points_discount));
  end if;

  if exists (
    select 1
    from public.order_discounts d
    left join public.order_items oi on oi.id = d.order_item_id
    where d.order_id = p_order_id
      and d.order_item_id is not null
      and (oi.id is null or oi.order_id <> p_order_id)
  ) then
    perform app.fail('order_discounts_mismatch', 'a discount references an item outside this order');
  end if;

  if exists (
    select 1
    from public.order_items oi
    left join (
      select d.order_item_id, sum(d.amount)::bigint as amt
      from public.order_discounts d
      where d.order_id = p_order_id and d.order_item_id is not null
      group by d.order_item_id
    ) dm on dm.order_item_id = oi.id
    where oi.order_id = p_order_id
      and oi.item_discount_amount <> coalesce(dm.amt, 0)
  ) then
    perform app.fail('order_discounts_mismatch', 'item discount rows do not match per-line item_discount_amount');
  end if;

  v_service := round(o.net_total::numeric * o.service_charge_bps / 10000);
  if o.service_charge_total <> v_service then
    perform app.fail('service_charge_mismatch', format('service %s <> expected %s', o.service_charge_total, v_service));
  end if;

  v_base := v_items.taxable_net + case when o.service_charge_taxable then o.service_charge_total else 0 end;
  v_tax := case
    when o.tax_rate_bps = 0 then 0
    when o.tax_inclusive then round(v_base::numeric * o.tax_rate_bps / (10000 + o.tax_rate_bps))
    else round(v_base::numeric * o.tax_rate_bps / 10000)
  end;
  if o.tax_total <> v_tax then
    perform app.fail('tax_mismatch', format('tax %s <> expected %s on base %s', o.tax_total, v_tax, v_base));
  end if;

  select count(*) filter (where status <> 'paid') as unpaid,
         coalesce(sum(amount) filter (where status = 'paid'), 0) as applied,
         coalesce(sum(amount) filter (where status = 'paid' and method_type <> 'kasbon'), 0) as paid,
         coalesce(sum(change_amount) filter (where status = 'paid'), 0) as change,
         count(*) filter (where method_type = 'kasbon') as kasbon_rows
    into v_pay
    from public.payments
   where order_id = p_order_id;

  if v_pay.unpaid > 0 then
    perform app.fail('payment_pending', 'every payment must be paid before the order completes');
  end if;
  if v_pay.applied <> o.grand_total then
    perform app.fail('payment_mismatch', format('payments %s <> grand_total %s', v_pay.applied, o.grand_total));
  end if;
  if v_pay.paid <> o.paid_total then
    perform app.fail('payment_mismatch', format('non-kasbon payments %s <> paid_total %s', v_pay.paid, o.paid_total));
  end if;
  if v_pay.change <> o.change_total then
    perform app.fail('payment_mismatch', format('change %s <> change_total %s', v_pay.change, o.change_total));
  end if;
  if v_pay.kasbon_rows > 0 and o.customer_id is null then
    perform app.fail('kasbon_requires_customer', 'kasbon needs a customer');
  end if;
  if (o.points_redeemed > 0 or o.points_earned > 0) and o.customer_id is null then
    perform app.fail('loyalty_requires_customer', 'points need a customer');
  end if;

  if o.customer_id is not null then
    select * into v_bp from public.business_profile where id = 1;
    if not v_bp.loyalty_enabled then
      if o.points_redeemed > 0 or o.points_earned > 0 then
        perform app.fail('loyalty_disabled', 'loyalty is switched off');
      end if;
    else
      if o.points_earned <> floor(o.net_total::numeric / v_bp.loyalty_earn_amount)::integer then
        perform app.fail('points_earned_mismatch',
          format('points_earned %s <> floor(net %s / %s)', o.points_earned, o.net_total, v_bp.loyalty_earn_amount));
      end if;
      if o.points_discount <> o.points_redeemed::bigint * v_bp.loyalty_point_value then
        perform app.fail('points_value_mismatch',
          format('points_discount %s <> %s points x Rp %s', o.points_discount, o.points_redeemed, v_bp.loyalty_point_value));
      end if;
      if o.points_redeemed > 0 and o.points_redeemed < v_bp.loyalty_min_redeem_points then
        perform app.fail('points_below_minimum',
          format('at least %s points must be redeemed', v_bp.loyalty_min_redeem_points));
      end if;
    end if;
  end if;
end;
$$;

-- BUG-20: scope shift_expected_cash when called by authenticated users.
create or replace function app.shift_expected_cash(p_shift_id uuid)
returns bigint
language sql
stable
security definer
set search_path = ''
as $$
  select s.opening_cash
    + coalesce((select sum(p.amount) from public.payments p
                join public.orders o on o.id = p.order_id
                where p.shift_id = s.id and p.method_type = 'cash' and p.status = 'paid'
                  and o.status in ('completed', 'voided')), 0)
    - coalesce((select sum(p.amount) from public.payments p
                join public.orders o on o.id = p.order_id
                where o.voided_shift_id = s.id and p.method_type = 'cash' and p.status = 'paid'), 0)
    - coalesce((select sum(r.amount) from public.refunds r
                where r.shift_id = s.id and r.method_type = 'cash'), 0)
    + coalesce((select sum(rp.amount) from public.receivable_payments rp
                where rp.shift_id = s.id and rp.method_type = 'cash'), 0)
    + coalesce((select sum(case cm.movement_type when 'in' then cm.amount else -cm.amount end)
                from public.cash_movements cm where cm.shift_id = s.id), 0)
  from public.shifts s
  where s.id = p_shift_id
    and (auth.uid() is null
         or auth.role() = 'service_role'
         or s.store_id = any (app.store_ids_with()))
$$;

-- BUG-21: lock shift row FOR UPDATE (must be VOLATILE) to serialize against shift close.
create or replace function app.assert_open_shift(p_shift_id uuid, p_store_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  s public.shifts%rowtype;
begin
  select * into s from public.shifts where id = p_shift_id for update;
  if not found or s.store_id <> p_store_id then
    perform app.fail('shift_required', 'an open shift of this store is required');
  end if;
  if s.status <> 'open' then
    perform app.fail('shift_closed', 'the shift is already closed');
  end if;
  if app.is_device() and s.device_id <> app.current_device_id() then
    perform app.fail('shift_other_device', 'the shift belongs to another terminal');
  end if;
end;
$$;

-- Medium #10: verify store ownership before returning noop.
create or replace function app.sync_shift_open(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := (p ->> 'id')::uuid;
  v_store uuid := (p ->> 'store_id')::uuid;
  v_by uuid := (p ->> 'opened_by')::uuid;
  v_device uuid := app.current_device_id();
  v_existing public.shifts%rowtype;
begin
  if v_device is null then
    perform app.fail('device_required', 'shifts are opened on a paired terminal');
  end if;
  perform app.assert_write_scope(v_store);
  perform app.assert_actor(v_by, v_store, 'shift.manage', 'opened_by');

  select * into v_existing from public.shifts where id = v_id;
  if found then
    if v_existing.store_id <> v_store or v_existing.device_id <> v_device then
      perform app.fail('store_mismatch', 'the shift belongs to another terminal or store');
    end if;
    return jsonb_build_object('shift_id', v_id, 'status', v_existing.status, 'noop', true);
  end if;

  insert into public.shifts (id, store_id, device_id, opened_by, opened_at, opening_cash)
  values (v_id, v_store, v_device, v_by, coalesce((p ->> 'opened_at')::timestamptz, now()),
          (p ->> 'opening_cash')::bigint);

  insert into public.audit_log (occurred_at, store_id, device_id, actor_employee_id, action, entity_type, entity_id, details)
  values (coalesce((p ->> 'opened_at')::timestamptz, now()), v_store, v_device, v_by, 'shift.opened', 'shift', v_id,
          jsonb_build_object('opening_cash', (p ->> 'opening_cash')::bigint));

  return jsonb_build_object('shift_id', v_id, 'status', 'open');
end;
$$;

-- Medium #10: authorize device & actor BEFORE returning closed shift cash numbers on noop.
create or replace function app.sync_shift_close(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_shift public.shifts%rowtype;
  v_by uuid := (p ->> 'closed_by')::uuid;
  v_counted bigint := (p ->> 'counted_cash')::bigint;
  v_client bigint := (p ->> 'client_expected_cash')::bigint;
  v_expected bigint;
begin
  select * into v_shift from public.shifts where id = (p ->> 'id')::uuid for update;
  if not found then
    perform app.fail('shift_not_found');
  end if;
  perform app.assert_write_scope(v_shift.store_id);
  if app.is_device() and v_shift.device_id <> app.current_device_id() then
    perform app.fail('shift_other_device', 'the shift belongs to another terminal');
  end if;
  perform app.assert_actor(v_by, v_shift.store_id, 'shift.manage', 'closed_by');

  if v_shift.status = 'closed' then
    return jsonb_build_object('shift_id', v_shift.id, 'status', 'closed', 'expected_cash', v_shift.expected_cash,
                              'counted_cash', v_shift.counted_cash, 'cash_difference', v_shift.cash_difference,
                              'noop', true);
  end if;
  if v_counted is null or v_counted < 0 then
    perform app.fail('invalid_input', 'counted_cash must be zero or more');
  end if;

  v_expected := app.shift_expected_cash(v_shift.id);

  update public.shifts
     set status = 'closed',
         closed_by = v_by,
         closed_at = coalesce((p ->> 'closed_at')::timestamptz, now()),
         counted_cash = v_counted,
         expected_cash = v_expected,
         client_expected_cash = v_client,
         cash_difference = v_counted - v_expected,
         close_note = p ->> 'note'
   where id = v_shift.id;

  if v_client is not null and v_client <> v_expected then
    insert into public.alerts (store_id, alert_type, severity, reference_type, reference_id, message, details)
    values (v_shift.store_id, 'CASH_DISCREPANCY', 'critical', 'shift', v_shift.id,
            format('Terminal expected Rp %s but the server computed Rp %s; some transactions may be missing',
                   v_client, v_expected),
            jsonb_build_object('client_expected_cash', v_client, 'expected_cash', v_expected));
  end if;

  insert into public.audit_log (occurred_at, store_id, device_id, actor_employee_id, action, entity_type, entity_id, details)
  values (coalesce((p ->> 'closed_at')::timestamptz, now()), v_shift.store_id, app.current_device_id(), v_by,
          'shift.closed', 'shift', v_shift.id,
          jsonb_build_object('expected_cash', v_expected, 'counted_cash', v_counted,
                             'cash_difference', v_counted - v_expected));

  return jsonb_build_object('shift_id', v_shift.id, 'status', 'closed', 'expected_cash', v_expected,
                            'counted_cash', v_counted, 'cash_difference', v_counted - v_expected);
end;
$$;

-- Medium #10: authorize before returning noop on cash_movement.
create or replace function app.sync_cash_movement(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := (p ->> 'id')::uuid;
  v_existing public.cash_movements%rowtype;
  v_shift public.shifts%rowtype;
  v_by uuid := (p ->> 'employee_id')::uuid;
begin
  select * into v_existing from public.cash_movements cm where cm.id = v_id;
  if found then
    perform app.assert_write_scope(v_existing.store_id);
    perform app.assert_actor(v_by, v_existing.store_id, 'shift.cash_movement', 'employee');
    return jsonb_build_object('cash_movement_id', v_id, 'noop', true);
  end if;
  select * into v_shift from public.shifts where id = (p ->> 'shift_id')::uuid;
  if not found then
    perform app.fail('shift_not_found');
  end if;
  perform app.assert_write_scope(v_shift.store_id);
  perform app.assert_open_shift(v_shift.id, v_shift.store_id);
  perform app.assert_actor(v_by, v_shift.store_id, 'shift.cash_movement', 'employee');
  if (p ->> 'approved_by') is not null then
    perform app.assert_approver((p ->> 'approved_by')::uuid, v_shift.store_id, 'shift.cash_movement');
  end if;

  insert into public.cash_movements (id, store_id, shift_id, movement_type, amount, reason, employee_id, approved_by, occurred_at)
  values (v_id, v_shift.store_id, v_shift.id, p ->> 'movement_type', (p ->> 'amount')::bigint,
          trim(p ->> 'reason'), v_by, (p ->> 'approved_by')::uuid,
          coalesce((p ->> 'occurred_at')::timestamptz, now()));

  insert into public.audit_log (occurred_at, store_id, device_id, actor_employee_id, approver_employee_id, action, entity_type, entity_id, details)
  values (coalesce((p ->> 'occurred_at')::timestamptz, now()), v_shift.store_id, app.current_device_id(), v_by,
          (p ->> 'approved_by')::uuid, 'cash.movement_' || (p ->> 'movement_type'), 'cash_movement', v_id,
          jsonb_build_object('amount', (p ->> 'amount')::bigint, 'reason', trim(p ->> 'reason')));

  return jsonb_build_object('cash_movement_id', v_id);
end;
$$;

-- BUG-18, BUG-21, Medium #1, #12, #13:
--   * Lock shift FOR UPDATE when v_shift_id is not null.
--   * Fix "unit_cost": null via ->> 'unit_cost' is not null.
--   * Release prior table when an open/held order moves to another table or takeaway.
--   * Validate every order_discounts.order_item_id belongs to v_id.
--   * Validate promotion_id / voucher_id (existence, store scope, active, cap).
--   * Validate approved_by whenever non-null (even below threshold).
--   * Check cumulative manual discounts per order_item_id and at bill level.
create or replace function app.sync_order_upsert(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := (p ->> 'id')::uuid;
  v_store uuid := (p ->> 'store_id')::uuid;
  v_status text := coalesce(p ->> 'status', 'open');
  v_version integer := coalesce((p ->> 'version')::integer, 1);
  v_cashier uuid := (p ->> 'cashier_id')::uuid;
  v_shift_id uuid := (p ->> 'shift_id')::uuid;
  v_table uuid := (p ->> 'table_id')::uuid;
  v_cancel jsonb := p -> 'cancel';
  v_ordered_at timestamptz := coalesce((p ->> 'ordered_at')::timestamptz, now());
  v_exists boolean;
  v_existing public.orders%rowtype;
  v_shift public.shifts%rowtype;
  v_settings public.store_settings%rowtype;
  v_fnb boolean;
  v_late boolean := false;
  v_item jsonb;
  v_mod jsonb;
  v_disc jsonb;
  v_pay jsonb;
  v_mod_total bigint;
  v_unit_cost bigint;
  v_cost_amount bigint;
  v_base bigint;
  v_bill_base bigint;
  v_bps integer;
  v_disc_group record;
  v_promo public.promotions%rowtype;
  v_voucher public.vouchers%rowtype;
  v_voucher_cap bigint;
  v_result public.orders%rowtype;
begin
  if v_id is null then
    perform app.fail('invalid_input', 'order id is required');
  end if;
  if v_status not in ('open', 'held', 'completed', 'cancelled') then
    perform app.fail('invalid_input', 'status must be open, held, completed or cancelled');
  end if;
  perform app.assert_write_scope(v_store);
  perform app.assert_actor(v_cashier, v_store, 'pos.sell', 'cashier');

  select * into v_existing from public.orders where id = v_id for update;
  v_exists := found;

  if v_exists then
    if v_existing.store_id <> v_store then
      perform app.fail('store_mismatch', 'the order belongs to another store');
    end if;
    if v_existing.status in ('completed', 'voided', 'cancelled') then
      if v_version <= v_existing.version then
        return jsonb_build_object('order_id', v_id, 'status', v_existing.status,
                                  'version', v_existing.version, 'noop', true);
      end if;
      perform app.fail('order_closed', format('the order is %s; use order.void or refund.create', v_existing.status));
    end if;
    if v_version <= v_existing.version then
      return jsonb_build_object('order_id', v_id, 'status', v_existing.status,
                                'version', v_existing.version, 'noop', true);
    end if;
  end if;

  select * into v_settings from public.store_settings where store_id = v_store;
  select s.fnb_mode into v_fnb from public.stores s where s.id = v_store;

  if v_shift_id is not null then
    select * into v_shift from public.shifts where id = v_shift_id for update;
    if not found or v_shift.store_id <> v_store then
      perform app.fail('shift_invalid', 'shift not found in this store');
    end if;
    if app.is_device() and v_shift.device_id <> app.current_device_id() then
      perform app.fail('shift_other_device', 'the shift belongs to another terminal');
    end if;
    v_late := v_shift.status = 'closed';
  elsif v_status = 'completed' then
    perform app.fail('shift_required', 'completed orders need a shift');
  end if;

  if v_table is not null and not exists (
       select 1 from public.dining_tables t where t.id = v_table and t.store_id = v_store) then
    perform app.fail('table_invalid', 'table not found in this store');
  end if;

  -- Header -----------------------------------------------------------------
  if not v_exists then
    insert into public.orders (
      id, store_id, device_id, shift_id, order_number, order_type, status, table_id, customer_id,
      cashier_id, guest_count, note, gross_total, item_discount_total, bill_discount_total,
      points_redeemed, points_discount, net_total, service_charge_total, tax_total, tax_inclusive,
      tax_rate_bps, service_charge_bps, service_charge_taxable, rounding_amount, grand_total,
      paid_total, change_total, points_earned, kasbon_due_date, version, ordered_at,
      receipt_printed_at, split_from_order_id)
    values (
      v_id, v_store, app.current_device_id(), v_shift_id, p ->> 'order_number',
      coalesce(p ->> 'order_type', 'takeaway'),
      case when v_status = 'held' then 'held' else 'open' end,
      v_table, (p ->> 'customer_id')::uuid, v_cashier, (p ->> 'guest_count')::smallint, p ->> 'note',
      coalesce((p ->> 'gross_total')::bigint, 0), coalesce((p ->> 'item_discount_total')::bigint, 0),
      coalesce((p ->> 'bill_discount_total')::bigint, 0), coalesce((p ->> 'points_redeemed')::integer, 0),
      coalesce((p ->> 'points_discount')::bigint, 0), coalesce((p ->> 'net_total')::bigint, 0),
      coalesce((p ->> 'service_charge_total')::bigint, 0), coalesce((p ->> 'tax_total')::bigint, 0),
      coalesce((p ->> 'tax_inclusive')::boolean, v_settings.tax_inclusive),
      coalesce((p ->> 'tax_rate_bps')::integer, 0), coalesce((p ->> 'service_charge_bps')::integer, 0),
      coalesce((p ->> 'service_charge_taxable')::boolean, v_settings.service_charge_taxable),
      coalesce((p ->> 'rounding_amount')::bigint, 0), coalesce((p ->> 'grand_total')::bigint, 0),
      coalesce((p ->> 'paid_total')::bigint, 0), coalesce((p ->> 'change_total')::bigint, 0),
      coalesce((p ->> 'points_earned')::integer, 0), (p ->> 'kasbon_due_date')::date, v_version,
      v_ordered_at, (p ->> 'receipt_printed_at')::timestamptz,
      (p ->> 'split_from_order_id')::uuid);
  else
    update public.orders set
      shift_id = v_shift_id,
      order_type = coalesce(p ->> 'order_type', order_type),
      status = case when v_status in ('open', 'held') then v_status else status end,
      table_id = v_table,
      customer_id = (p ->> 'customer_id')::uuid,
      cashier_id = v_cashier,
      guest_count = (p ->> 'guest_count')::smallint,
      note = p ->> 'note',
      gross_total = coalesce((p ->> 'gross_total')::bigint, 0),
      item_discount_total = coalesce((p ->> 'item_discount_total')::bigint, 0),
      bill_discount_total = coalesce((p ->> 'bill_discount_total')::bigint, 0),
      points_redeemed = coalesce((p ->> 'points_redeemed')::integer, 0),
      points_discount = coalesce((p ->> 'points_discount')::bigint, 0),
      net_total = coalesce((p ->> 'net_total')::bigint, 0),
      service_charge_total = coalesce((p ->> 'service_charge_total')::bigint, 0),
      tax_total = coalesce((p ->> 'tax_total')::bigint, 0),
      tax_inclusive = coalesce((p ->> 'tax_inclusive')::boolean, tax_inclusive),
      tax_rate_bps = coalesce((p ->> 'tax_rate_bps')::integer, 0),
      service_charge_bps = coalesce((p ->> 'service_charge_bps')::integer, 0),
      service_charge_taxable = coalesce((p ->> 'service_charge_taxable')::boolean, service_charge_taxable),
      rounding_amount = coalesce((p ->> 'rounding_amount')::bigint, 0),
      grand_total = coalesce((p ->> 'grand_total')::bigint, 0),
      paid_total = coalesce((p ->> 'paid_total')::bigint, 0),
      change_total = coalesce((p ->> 'change_total')::bigint, 0),
      points_earned = coalesce((p ->> 'points_earned')::integer, 0),
      kasbon_due_date = (p ->> 'kasbon_due_date')::date,
      version = v_version,
      ordered_at = coalesce((p ->> 'ordered_at')::timestamptz, ordered_at),
      receipt_printed_at = coalesce((p ->> 'receipt_printed_at')::timestamptz, receipt_printed_at)
    where id = v_id;

    delete from public.order_discounts where order_id = v_id;
    delete from public.order_items where order_id = v_id;
  end if;

  -- Lines --------------------------------------------------------------------
  for v_item in
    select value from jsonb_array_elements(
      case when jsonb_typeof(p -> 'items') = 'array' then p -> 'items' else '[]'::jsonb end
    )
  loop
    if not exists (
         select 1 from public.product_variants pv
         where pv.id = (v_item ->> 'variant_id')::uuid and pv.product_id = (v_item ->> 'product_id')::uuid) then
      perform app.fail('variant_product_mismatch', coalesce(v_item ->> 'sku', v_item ->> 'variant_id'));
    end if;

    select coalesce(sum((m.value ->> 'price_delta')::bigint), 0) into v_mod_total
    from jsonb_array_elements(
      case when jsonb_typeof(v_item -> 'modifiers') = 'array' then v_item -> 'modifiers' else '[]'::jsonb end
    ) m;
    if v_mod_total <> coalesce((v_item ->> 'modifiers_unit_total')::bigint, 0) then
      perform app.fail('modifiers_mismatch', format('%s: modifiers %s <> modifiers_unit_total %s',
        v_item ->> 'sku', v_mod_total, coalesce((v_item ->> 'modifiers_unit_total')::bigint, 0)));
    end if;

    -- COGS snapshot: the terminal's non-null value, else the current variant cost.
    if (v_item ->> 'unit_cost') is not null then
      v_unit_cost := (v_item ->> 'unit_cost')::bigint;
      v_cost_amount := coalesce((v_item ->> 'cost_amount')::bigint, round(v_unit_cost * (v_item ->> 'quantity')::numeric));
    else
      select pv.cost into v_unit_cost from public.product_variants pv where pv.id = (v_item ->> 'variant_id')::uuid;
      v_cost_amount := round(v_unit_cost * (v_item ->> 'quantity')::numeric);
    end if;

    insert into public.order_items (
      id, order_id, store_id, product_id, variant_id, product_name, variant_name, sku, quantity,
      unit_price, modifiers_unit_total, gross_amount, item_discount_amount, bill_discount_amount,
      net_amount, tax_amount, is_taxable, unit_cost, cost_amount, note, discount_note,
      kitchen_station, sort_order)
    values (
      (v_item ->> 'id')::uuid, v_id, v_store, (v_item ->> 'product_id')::uuid,
      (v_item ->> 'variant_id')::uuid, v_item ->> 'product_name', v_item ->> 'variant_name',
      v_item ->> 'sku', (v_item ->> 'quantity')::numeric, (v_item ->> 'unit_price')::bigint,
      coalesce((v_item ->> 'modifiers_unit_total')::bigint, 0), (v_item ->> 'gross_amount')::bigint,
      coalesce((v_item ->> 'item_discount_amount')::bigint, 0),
      coalesce((v_item ->> 'bill_discount_amount')::bigint, 0), (v_item ->> 'net_amount')::bigint,
      coalesce((v_item ->> 'tax_amount')::bigint, 0), coalesce((v_item ->> 'is_taxable')::boolean, true),
      v_unit_cost, v_cost_amount, v_item ->> 'note', v_item ->> 'discount_note',
      v_item ->> 'kitchen_station', coalesce((v_item ->> 'sort_order')::integer, 0));

    for v_mod in
      select value from jsonb_array_elements(
        case when jsonb_typeof(v_item -> 'modifiers') = 'array' then v_item -> 'modifiers' else '[]'::jsonb end
      )
    loop
      insert into public.order_item_modifiers (id, order_item_id, store_id, modifier_id, group_name, modifier_name, price_delta)
      values ((v_mod ->> 'id')::uuid, (v_item ->> 'id')::uuid, v_store, (v_mod ->> 'modifier_id')::uuid,
              v_mod ->> 'group_name', v_mod ->> 'modifier_name', coalesce((v_mod ->> 'price_delta')::bigint, 0));
    end loop;
  end loop;

  -- Discounts ---------------------------------------------------------------
  v_bill_base := coalesce((p ->> 'gross_total')::bigint, 0) - coalesce((p ->> 'item_discount_total')::bigint, 0);

  for v_disc in
    select value from jsonb_array_elements(
      case when jsonb_typeof(p -> 'discounts') = 'array' then p -> 'discounts' else '[]'::jsonb end
    )
  loop
    if (v_disc ->> 'order_item_id') is not null and not exists (
      select 1 from public.order_items oi
      where oi.id = (v_disc ->> 'order_item_id')::uuid and oi.order_id = v_id
    ) then
      perform app.fail('discount_item_mismatch', 'discount references an item not on this order');
    end if;

    if (v_disc ->> 'approved_by') is not null then
      perform app.assert_approver((v_disc ->> 'approved_by')::uuid, v_store, 'pos.discount_override');
    end if;

    if v_disc ->> 'source' = 'manual' then
      if not app.employee_has_permission(v_cashier, 'pos.discount') then
        perform app.fail('permission_denied', 'cashier lacks pos.discount');
      end if;
    elsif v_disc ->> 'source' = 'promotion' then
      select * into v_promo from public.promotions pr where pr.id = (v_disc ->> 'promotion_id')::uuid;
      if not found or not v_promo.is_active then
        perform app.fail('promotion_invalid', 'promotion not found or inactive');
      end if;
      if exists (select 1 from public.promotion_stores ps where ps.promotion_id = v_promo.id)
         and not exists (select 1 from public.promotion_stores ps
                         where ps.promotion_id = v_promo.id and ps.store_id = v_store) then
        perform app.fail('promotion_invalid', 'promotion does not apply to this store');
      end if;
    elsif v_disc ->> 'source' = 'voucher' then
      select * into v_voucher from public.vouchers vo where vo.id = (v_disc ->> 'voucher_id')::uuid;
      if not found or not v_voucher.is_active then
        perform app.fail('voucher_invalid', 'voucher not found or inactive');
      end if;
      if (v_voucher.starts_at is not null and v_ordered_at < v_voucher.starts_at)
         or (v_voucher.ends_at is not null and v_ordered_at >= v_voucher.ends_at) then
        perform app.fail('voucher_invalid', 'voucher is outside its valid period');
      end if;
      if v_bill_base < v_voucher.min_subtotal then
        perform app.fail('voucher_invalid', format('voucher requires minimum subtotal Rp %s', v_voucher.min_subtotal));
      end if;
      v_voucher_cap := case
        when v_voucher.discount_type = 'fixed' then v_voucher.discount_value
        else least(coalesce(v_voucher.max_discount, 9223372036854775807),
                   ceil(greatest(v_bill_base, 0)::numeric * v_voucher.discount_value / 10000)::bigint)
      end;
      if (v_disc ->> 'amount')::bigint > v_voucher_cap then
        perform app.fail('voucher_invalid', format('voucher discount %s exceeds limit %s',
          (v_disc ->> 'amount')::bigint, v_voucher_cap));
      end if;
    end if;

    insert into public.order_discounts (
      id, order_id, store_id, order_item_id, source, promotion_id, voucher_id, description, amount,
      discount_bps, approved_by)
    values (
      (v_disc ->> 'id')::uuid, v_id, v_store, (v_disc ->> 'order_item_id')::uuid, v_disc ->> 'source',
      (v_disc ->> 'promotion_id')::uuid, (v_disc ->> 'voucher_id')::uuid, v_disc ->> 'description',
      (v_disc ->> 'amount')::bigint, (v_disc ->> 'discount_bps')::integer, (v_disc ->> 'approved_by')::uuid);
  end loop;

  -- Cumulative manual item-level discount approval check.
  for v_disc_group in
    select d.order_item_id,
           oi.gross_amount as base_amount,
           sum(d.amount)::bigint as total_amount,
           max(coalesce(d.discount_bps, 0)) as max_bps,
           bool_or(d.approved_by is null) as has_unapproved,
           max(d.approved_by::text)::uuid as any_approver
    from public.order_discounts d
    join public.order_items oi on oi.id = d.order_item_id
    where d.order_id = v_id and d.source = 'manual' and d.order_item_id is not null
    group by d.order_item_id, oi.gross_amount
  loop
    v_bps := case when coalesce(v_disc_group.base_amount, 0) > 0
                  then ceil(v_disc_group.total_amount::numeric * 10000 / v_disc_group.base_amount)::integer
                  else 10000 end;
    v_bps := greatest(v_bps, v_disc_group.max_bps);
    if v_bps > v_settings.discount_approval_bps then
      if v_disc_group.has_unapproved then
        perform app.assert_approver(null, v_store, 'pos.discount_override');
      end if;
      insert into public.audit_log (store_id, device_id, actor_employee_id, approver_employee_id, action, entity_type, entity_id, details)
      values (v_store, app.current_device_id(), v_cashier, v_disc_group.any_approver,
              'pos.discount_override', 'order', v_id,
              jsonb_build_object('order_item_id', v_disc_group.order_item_id,
                                 'amount', v_disc_group.total_amount, 'effective_bps', v_bps,
                                 'threshold_bps', v_settings.discount_approval_bps));
    end if;
  end loop;

  -- Cumulative manual bill-level discount approval check.
  select sum(d.amount)::bigint as total_amount,
         max(coalesce(d.discount_bps, 0)) as max_bps,
         bool_or(d.approved_by is null) as has_unapproved,
         max(d.approved_by::text)::uuid as any_approver
    into v_disc_group
    from public.order_discounts d
   where d.order_id = v_id and d.source = 'manual' and d.order_item_id is null;

  if coalesce(v_disc_group.total_amount, 0) > 0 then
    v_base := v_bill_base;
    v_bps := case when coalesce(v_base, 0) > 0
                  then ceil(v_disc_group.total_amount::numeric * 10000 / v_base)::integer
                  else 10000 end;
    v_bps := greatest(v_bps, v_disc_group.max_bps);
    if v_bps > v_settings.discount_approval_bps then
      if v_disc_group.has_unapproved then
        perform app.assert_approver(null, v_store, 'pos.discount_override');
      end if;
      insert into public.audit_log (store_id, device_id, actor_employee_id, approver_employee_id, action, entity_type, entity_id, details)
      values (v_store, app.current_device_id(), v_cashier, v_disc_group.any_approver,
              'pos.discount_override', 'order', v_id,
              jsonb_build_object('amount', v_disc_group.total_amount, 'effective_bps', v_bps,
                                 'threshold_bps', v_settings.discount_approval_bps));
    end if;
  end if;

  -- Payments: upsert by id; a gateway-confirmed payment is never downgraded.
  delete from public.payments pay
   where pay.order_id = v_id
     and not exists (
       select 1 from jsonb_array_elements(
         case when jsonb_typeof(p -> 'payments') = 'array' then p -> 'payments' else '[]'::jsonb end
       ) x
       where (x.value ->> 'id')::uuid = pay.id);

  for v_pay in
    select value from jsonb_array_elements(
      case when jsonb_typeof(p -> 'payments') = 'array' then p -> 'payments' else '[]'::jsonb end
    )
  loop
    if not exists (
         select 1 from public.payment_methods pm
         where pm.id = (v_pay ->> 'payment_method_id')::uuid and pm.method_type = v_pay ->> 'method_type') then
      perform app.fail('payment_method_invalid', coalesce(v_pay ->> 'method_type', 'missing method_type'));
    end if;
    if v_pay ->> 'method_type' = 'kasbon' then
      if not v_settings.kasbon_enabled then
        perform app.fail('kasbon_disabled', 'kasbon is switched off for this store');
      end if;
      if not app.employee_has_permission(v_cashier, 'kasbon.manage') then
        perform app.fail('permission_denied', 'cashier lacks kasbon.manage');
      end if;
    end if;

    insert into public.payments (
      id, order_id, store_id, shift_id, payment_method_id, method_type, amount, tendered_amount,
      change_amount, reference, provider, provider_ref, status, paid_at)
    values (
      (v_pay ->> 'id')::uuid, v_id, v_store, v_shift_id, (v_pay ->> 'payment_method_id')::uuid,
      v_pay ->> 'method_type', (v_pay ->> 'amount')::bigint, (v_pay ->> 'tendered_amount')::bigint,
      coalesce((v_pay ->> 'change_amount')::bigint, 0), v_pay ->> 'reference', v_pay ->> 'provider',
      v_pay ->> 'provider_ref', coalesce(v_pay ->> 'status', 'paid'),
      coalesce((v_pay ->> 'paid_at')::timestamptz,
               case when coalesce(v_pay ->> 'status', 'paid') = 'paid'
                    then coalesce((p ->> 'completed_at')::timestamptz, now()) end))
    on conflict (id) do update set
      shift_id = excluded.shift_id,
      payment_method_id = excluded.payment_method_id,
      method_type = excluded.method_type,
      amount = excluded.amount,
      tendered_amount = excluded.tendered_amount,
      change_amount = excluded.change_amount,
      reference = excluded.reference,
      status = case when public.payments.provider is not null and public.payments.status = 'paid'
                    then 'paid' else excluded.status end,
      paid_at = coalesce(public.payments.paid_at, excluded.paid_at)
    where public.payments.order_id = v_id;
  end loop;

  -- Floor plan and kitchen tickets -------------------------------------------
  if v_status in ('open', 'held') then
    update public.dining_tables
       set status = 'available', current_order_id = null
     where current_order_id = v_id and (v_table is null or id <> v_table);
    if v_table is not null then
      update public.dining_tables
         set status = 'occupied', current_order_id = v_id
       where id = v_table and (current_order_id is null or current_order_id = v_id);
    end if;
  end if;

  if v_fnb then
    insert into public.order_status (order_id, store_id, station)
    select distinct v_id, v_store, oi.kitchen_station
    from public.order_items oi
    where oi.order_id = v_id and oi.kitchen_station is not null
    on conflict (order_id, station) do nothing;
  end if;

  -- Transitions ----------------------------------------------------------------
  if v_status = 'completed' then
    update public.orders
       set status = 'completed', completed_at = coalesce((p ->> 'completed_at')::timestamptz, now())
     where id = v_id;

    if v_late then
      update public.orders
         set needs_review = true,
             review_reason = concat_ws('; ', nullif(review_reason, ''), 'late_sync_after_shift_close')
       where id = v_id;
      perform app.recompute_closed_shift(v_shift_id);
      insert into public.alerts (store_id, alert_type, severity, reference_type, reference_id, message, details)
      values (v_store, 'LATE_SYNC', 'warning', 'order', v_id,
              format('Order %s arrived after its shift was closed; the shift cash was recomputed', p ->> 'order_number'),
              jsonb_build_object('shift_id', v_shift_id));
    end if;

  elsif v_status = 'cancelled' then
    if v_cancel is null or (v_cancel ->> 'cancelled_by') is null
       or coalesce(length(trim(v_cancel ->> 'reason')), 0) < 3 then
      perform app.fail('invalid_input', 'cancel.cancelled_by and cancel.reason are required');
    end if;
    perform app.assert_actor((v_cancel ->> 'cancelled_by')::uuid, v_store, 'pos.void', 'cancelled_by');
    if (p ->> 'receipt_printed_at') is not null or v_existing.receipt_printed_at is not null then
      perform app.assert_approver((v_cancel ->> 'approved_by')::uuid, v_store, 'pos.void_after_print');
    end if;

    update public.orders
       set status = 'cancelled',
           cancelled_at = coalesce((v_cancel ->> 'cancelled_at')::timestamptz, now()),
           cancelled_by = (v_cancel ->> 'cancelled_by')::uuid,
           cancel_reason = trim(v_cancel ->> 'reason'),
           void_approved_by = (v_cancel ->> 'approved_by')::uuid,
           merged_into_order_id = (p ->> 'merged_into_order_id')::uuid
     where id = v_id;

    insert into public.audit_log (store_id, device_id, actor_employee_id, approver_employee_id, action, entity_type, entity_id, details)
    values (v_store, app.current_device_id(), (v_cancel ->> 'cancelled_by')::uuid, (v_cancel ->> 'approved_by')::uuid,
            'order.cancelled', 'order', v_id,
            jsonb_build_object('reason', trim(v_cancel ->> 'reason'), 'order_number', p ->> 'order_number',
                               'merged_into_order_id', p ->> 'merged_into_order_id'));
  end if;

  select * into v_result from public.orders where id = v_id;
  return jsonb_build_object('order_id', v_id, 'status', v_result.status, 'version', v_result.version,
                            'needs_review', v_result.needs_review, 'business_date', v_result.business_date);
end;
$$;

-- BUG-21, BUG-22, Medium #10, Low #1: lock shift FOR UPDATE, validate device_id,
-- authorize before noop, fix stale printed flag in audit_log.
create or replace function app.sync_order_void(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  o public.orders%rowtype;
  v_shift_row public.shifts%rowtype;
  v_by uuid := (p ->> 'voided_by')::uuid;
  v_approver uuid := (p ->> 'approved_by')::uuid;
  v_shift uuid := (p ->> 'shift_id')::uuid;
  v_printed boolean;
begin
  select * into o from public.orders where id = (p ->> 'order_id')::uuid for update;
  if not found then
    perform app.fail('order_not_found');
  end if;
  perform app.assert_write_scope(o.store_id);
  perform app.assert_actor(v_by, o.store_id, 'pos.void', 'voided_by');
  if o.status = 'voided' then
    return jsonb_build_object('order_id', o.id, 'status', 'voided', 'noop', true);
  end if;
  if o.status <> 'completed' then
    perform app.fail('order_not_completed', 'only completed orders are voided; cancel open orders instead');
  end if;
  v_printed := o.receipt_printed_at is not null or (p ->> 'receipt_printed_at') is not null;
  if v_printed then
    perform app.assert_approver(v_approver, o.store_id, 'pos.void_after_print');
  end if;
  if coalesce(length(trim(p ->> 'reason')), 0) < 3 then
    perform app.fail('invalid_input', 'a void reason is required');
  end if;
  if v_shift is not null then
    select * into v_shift_row from public.shifts s where s.id = v_shift for update;
    if not found or v_shift_row.store_id <> o.store_id then
      perform app.fail('shift_invalid', 'shift not found in this store');
    end if;
    if app.is_device() and v_shift_row.device_id <> app.current_device_id() then
      perform app.fail('shift_other_device', 'the shift belongs to another terminal');
    end if;
  elsif o.shift_id is not null then
    perform 1 from public.shifts s where s.id = o.shift_id for update;
  end if;

  update public.orders
     set status = 'voided',
         voided_at = coalesce((p ->> 'voided_at')::timestamptz, now()),
         voided_by = v_by,
         void_approved_by = v_approver,
         void_reason = trim(p ->> 'reason'),
         voided_shift_id = coalesce(v_shift, o.shift_id),
         receipt_printed_at = coalesce(o.receipt_printed_at, (p ->> 'receipt_printed_at')::timestamptz)
   where id = o.id;

  perform app.recompute_closed_shift(coalesce(v_shift, o.shift_id));

  insert into public.audit_log (occurred_at, store_id, device_id, actor_employee_id, approver_employee_id, action, entity_type, entity_id, details)
  values (coalesce((p ->> 'voided_at')::timestamptz, now()), o.store_id, app.current_device_id(), v_by, v_approver,
          'order.voided', 'order', o.id,
          jsonb_build_object('reason', trim(p ->> 'reason'), 'order_number', o.order_number,
                             'grand_total', o.grand_total, 'printed', v_printed));

  return jsonb_build_object('order_id', o.id, 'status', 'voided');
end;
$$;

-- BUG-15b, BUG-22, Medium #10, #16:
--   * Authorize before returning noop.
--   * Validate non-cash shift_id belongs to o.store_id (and device_id for terminals).
--   * Allow prorated exclusive tax/service/rounding share per line up to grand_total.
--   * Compute cumulative earned-point reversal across partial refunds.
create or replace function app.sync_refund_create(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := (p ->> 'id')::uuid;
  v_amount bigint := (p ->> 'amount')::bigint;
  v_by uuid := (p ->> 'employee_id')::uuid;
  v_existing public.refunds%rowtype;
  v_shift public.shifts%rowtype;
  o public.orders%rowtype;
  oi public.order_items%rowtype;
  v_item jsonb;
  v_received bigint;
  v_items_total bigint := 0;
  v_prev bigint;
  v_line_cap bigint;
  v_points integer := 0;
  v_reversed integer;
  v_restock_ids uuid[];
begin
  select * into v_existing from public.refunds r where r.id = v_id;
  if found then
    perform app.assert_write_scope(v_existing.store_id);
    perform app.assert_actor(v_by, v_existing.store_id, 'pos.sell', 'employee');
    return jsonb_build_object('refund_id', v_id, 'noop', true);
  end if;

  select * into o from public.orders where id = (p ->> 'order_id')::uuid for update;
  if not found then
    perform app.fail('order_not_found');
  end if;
  perform app.assert_write_scope(o.store_id);
  if o.status <> 'completed' then
    perform app.fail('refund_order_not_completed', 'only completed orders can be refunded');
  end if;
  perform app.assert_actor(v_by, o.store_id, 'pos.sell', 'employee');
  perform app.assert_approver((p ->> 'approved_by')::uuid, o.store_id, 'pos.refund');
  if v_amount is null or v_amount <= 0 then
    perform app.fail('invalid_input', 'amount must be positive');
  end if;

  v_received := o.paid_total + coalesce((select r.paid_amount from public.receivables r where r.order_id = o.id), 0);
  if o.refunded_total + v_amount > v_received then
    perform app.fail('refund_exceeds_received',
      format('at most Rp %s was received and not yet refunded', v_received - o.refunded_total));
  end if;

  if p ->> 'method_type' = 'cash' then
    perform app.assert_open_shift((p ->> 'shift_id')::uuid, o.store_id);
  elsif (p ->> 'shift_id') is not null then
    select * into v_shift from public.shifts where id = (p ->> 'shift_id')::uuid for update;
    if not found or v_shift.store_id <> o.store_id then
      perform app.fail('shift_invalid', 'shift not found in this store');
    end if;
    if app.is_device() and v_shift.device_id <> app.current_device_id() then
      perform app.fail('shift_other_device', 'the shift belongs to another terminal');
    end if;
  end if;

  if jsonb_typeof(p -> 'items') is distinct from 'array' or jsonb_array_length(p -> 'items') = 0 then
    perform app.fail('invalid_input', 'a refund needs at least one item');
  end if;

  for v_item in select value from jsonb_array_elements(p -> 'items') loop
    select * into oi from public.order_items where id = (v_item ->> 'order_item_id')::uuid;
    if not found or oi.order_id <> o.id then
      perform app.fail('refund_item_mismatch', 'the item belongs to another order');
    end if;
    select coalesce(sum(ri.amount), 0) into v_prev from public.refund_items ri where ri.order_item_id = oi.id;
    v_line_cap := case
      when o.grand_total > o.net_total and o.net_total > 0
        then ceil(oi.net_amount::numeric * o.grand_total / o.net_total)::bigint
      else oi.net_amount
    end;
    if v_prev + (v_item ->> 'amount')::bigint > v_line_cap then
      perform app.fail('refund_item_amount_exceeded',
        format('%s: at most Rp %s left to refund', oi.sku, greatest(0, v_line_cap - v_prev)));
    end if;
    v_items_total := v_items_total + (v_item ->> 'amount')::bigint;
  end loop;
  if v_items_total <> v_amount then
    perform app.fail('refund_totals_mismatch', format('items %s <> amount %s', v_items_total, v_amount));
  end if;

  -- Cumulative earned-point reversal across partial refunds.
  if o.points_earned > 0 and o.grand_total > 0 then
    select coalesce(-sum(l.points), 0) into v_reversed
    from public.loyalty_ledger l
    where l.order_id = o.id and l.refund_id is not null and l.entry_type = 'reverse_earn';
    v_points := greatest(0, least(
      floor(o.points_earned::numeric * (o.refunded_total + v_amount) / o.grand_total)::integer - v_reversed,
      o.points_earned - v_reversed));
  end if;

  if coalesce((p ->> 'restock')::boolean, true) then
    select coalesce(array_agg(distinct oi2.variant_id), '{}') into v_restock_ids
    from jsonb_array_elements(p -> 'items') x
    join public.order_items oi2 on oi2.id = (x.value ->> 'order_item_id')::uuid;
    perform app.lock_stock_rows(o.store_id, v_restock_ids);
  end if;

  insert into public.refunds (id, order_id, store_id, shift_id, device_id, refund_number, reason, amount,
                              method_type, restock, points_reversed, employee_id, approved_by, refunded_at)
  values (v_id, o.id, o.store_id, (p ->> 'shift_id')::uuid, app.current_device_id(), p ->> 'refund_number',
          trim(p ->> 'reason'), v_amount, p ->> 'method_type', coalesce((p ->> 'restock')::boolean, true),
          v_points, v_by, (p ->> 'approved_by')::uuid, coalesce((p ->> 'refunded_at')::timestamptz, now()));

  for v_item in
    select value from jsonb_array_elements(p -> 'items') order by value ->> 'order_item_id'
  loop
    insert into public.refund_items (id, refund_id, store_id, order_item_id, quantity, amount)
    values ((v_item ->> 'id')::uuid, v_id, o.store_id, (v_item ->> 'order_item_id')::uuid,
            (v_item ->> 'quantity')::numeric, (v_item ->> 'amount')::bigint);
  end loop;

  insert into public.audit_log (occurred_at, store_id, device_id, actor_employee_id, approver_employee_id, action, entity_type, entity_id, details)
  values (coalesce((p ->> 'refunded_at')::timestamptz, now()), o.store_id, app.current_device_id(), v_by,
          (p ->> 'approved_by')::uuid, 'order.refunded', 'order', o.id,
          jsonb_build_object('refund_id', v_id, 'amount', v_amount, 'method_type', p ->> 'method_type',
                             'reason', trim(p ->> 'reason')));

  return jsonb_build_object('refund_id', v_id, 'amount', v_amount, 'points_reversed', v_points);
end;
$$;

-- BUG-22 & Medium #10: authorize before noop and validate non-cash shift_id.
create or replace function app.sync_receivable_payment(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := (p ->> 'id')::uuid;
  v_by uuid := (p ->> 'employee_id')::uuid;
  r public.receivables%rowtype;
  v_shift public.shifts%rowtype;
begin
  if exists (select 1 from public.receivable_payments rp where rp.id = v_id) then
    select rv.* into r from public.receivables rv
    join public.receivable_payments rp on rp.receivable_id = rv.id where rp.id = v_id;
    perform app.assert_write_scope(r.store_id);
    perform app.assert_actor(v_by, r.store_id, 'kasbon.manage', 'employee');
    return jsonb_build_object('payment_id', v_id, 'receivable_id', r.id, 'paid_amount', r.paid_amount,
                              'balance', greatest(r.amount - r.paid_amount, 0), 'status', r.status, 'noop', true);
  end if;

  if (p ->> 'receivable_id') is not null then
    select * into r from public.receivables where id = (p ->> 'receivable_id')::uuid;
  else
    select * into r from public.receivables where order_id = (p ->> 'order_id')::uuid;
  end if;
  if not found then
    perform app.fail('receivable_not_found');
  end if;

  perform app.assert_write_scope(r.store_id);
  perform app.assert_actor(v_by, r.store_id, 'kasbon.manage', 'employee');
  if p ->> 'method_type' = 'cash' then
    perform app.assert_open_shift((p ->> 'shift_id')::uuid, r.store_id);
  elsif (p ->> 'shift_id') is not null then
    select * into v_shift from public.shifts where id = (p ->> 'shift_id')::uuid for update;
    if not found or v_shift.store_id <> r.store_id then
      perform app.fail('shift_invalid', 'shift not found in this store');
    end if;
    if app.is_device() and v_shift.device_id <> app.current_device_id() then
      perform app.fail('shift_other_device', 'the shift belongs to another terminal');
    end if;
  end if;

  insert into public.receivable_payments (id, receivable_id, store_id, shift_id, amount, method_type, reference, employee_id, note, paid_at)
  values (v_id, r.id, r.store_id, (p ->> 'shift_id')::uuid, (p ->> 'amount')::bigint, p ->> 'method_type',
          p ->> 'reference', v_by, p ->> 'note', coalesce((p ->> 'paid_at')::timestamptz, now()));

  select * into r from public.receivables where id = r.id;

  insert into public.audit_log (store_id, device_id, actor_employee_id, action, entity_type, entity_id, details)
  values (r.store_id, app.current_device_id(), v_by, 'kasbon.repayment', 'receivable', r.id,
          jsonb_build_object('payment_id', v_id, 'amount', (p ->> 'amount')::bigint, 'method_type', p ->> 'method_type'));

  return jsonb_build_object('payment_id', v_id, 'receivable_id', r.id, 'paid_amount', r.paid_amount,
                            'balance', greatest(r.amount - r.paid_amount, 0), 'status', r.status);
end;
$$;

-- Medium #10: authorize before noop on stock_adjustment and stock_opname.
create or replace function app.sync_stock_adjustment(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := (p ->> 'id')::uuid;
  v_store uuid := (p ->> 'store_id')::uuid;
  v_by uuid := (p ->> 'employee_id')::uuid;
  v_existing public.stock_adjustments%rowtype;
  v_item jsonb;
  v_ids uuid[];
begin
  select * into v_existing from public.stock_adjustments a where a.id = v_id;
  if found then
    perform app.assert_write_scope(v_existing.store_id);
    perform app.assert_actor(v_by, v_existing.store_id, 'inventory.adjust', 'employee');
    return jsonb_build_object('adjustment_id', v_id, 'noop', true);
  end if;
  perform app.assert_write_scope(v_store);
  perform app.assert_actor(v_by, v_store, 'inventory.adjust', 'employee');
  if jsonb_typeof(p -> 'items') is distinct from 'array' or jsonb_array_length(p -> 'items') = 0 then
    perform app.fail('invalid_input', 'an adjustment needs at least one item');
  end if;
  if (p ->> 'approved_by') is not null then
    perform app.assert_approver((p ->> 'approved_by')::uuid, v_store, 'inventory.adjust');
  end if;

  insert into public.stock_adjustments (id, store_id, adjustment_number, reason, note, employee_id, approved_by, occurred_at)
  values (v_id, v_store, p ->> 'adjustment_number', p ->> 'reason', p ->> 'note', v_by,
          (p ->> 'approved_by')::uuid, coalesce((p ->> 'occurred_at')::timestamptz, now()));

  select coalesce(array_agg((x.value ->> 'variant_id')::uuid), '{}') into v_ids
  from jsonb_array_elements(p -> 'items') x;
  perform app.lock_stock_rows(v_store, v_ids);

  for v_item in
    select value from jsonb_array_elements(p -> 'items') order by value ->> 'variant_id'
  loop
    insert into public.stock_adjustment_items (id, adjustment_id, store_id, variant_id, quantity_delta, unit_cost)
    values ((v_item ->> 'id')::uuid, v_id, v_store, (v_item ->> 'variant_id')::uuid,
            (v_item ->> 'quantity_delta')::numeric, (v_item ->> 'unit_cost')::bigint);
  end loop;

  return jsonb_build_object('adjustment_id', v_id, 'lines', jsonb_array_length(p -> 'items'));
end;
$$;

create or replace function app.sync_stock_opname_submit(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := (p ->> 'id')::uuid;
  v_store uuid := (p ->> 'store_id')::uuid;
  v_by uuid := (p ->> 'employee_id')::uuid;
  v_existing public.stock_opnames%rowtype;
begin
  perform app.assert_write_scope(v_store);
  perform app.assert_actor(v_by, v_store, 'inventory.opname', 'employee');

  select * into v_existing from public.stock_opnames so where so.id = v_id;
  if found then
    if v_existing.store_id <> v_store then
      perform app.fail('store_mismatch', 'this opname belongs to another store');
    end if;
    if v_existing.status = 'completed' then
      return jsonb_build_object('opname_id', v_id, 'noop', true);
    end if;
    perform app.fail('opname_exists', 'this opname already exists as ' || v_existing.status);
  end if;
  if jsonb_typeof(p -> 'items') is distinct from 'array' or jsonb_array_length(p -> 'items') = 0 then
    perform app.fail('invalid_input', 'count at least one item');
  end if;

  insert into public.stock_opnames (id, store_id, opname_number, note, created_by)
  values (v_id, v_store, p ->> 'opname_number', p ->> 'note', v_by);

  insert into public.stock_opname_items (opname_id, store_id, variant_id, counted_qty)
  select v_id, v_store, (x.value ->> 'variant_id')::uuid, (x.value ->> 'counted_qty')::numeric
  from jsonb_array_elements(p -> 'items') x;

  return app.complete_opname(v_id, v_by);
end;
$$;

-- BUG-24: block server-owned audit prefixes, require actor on terminals,
-- and validate approver_employee_id whenever non-null.
create or replace function app.sync_audit_log(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_store uuid := coalesce(app.current_device_store_id(), (p ->> 'store_id')::uuid);
  v_action text := p ->> 'action';
  v_actor uuid;
  v_approver uuid := (p ->> 'approver_employee_id')::uuid;
  v_id uuid := coalesce((p ->> 'id')::uuid, gen_random_uuid());
begin
  perform app.assert_write_scope(v_store);
  if v_action is null
     or v_action like 'data.%'
     or v_action like 'order.%'
     or v_action like 'shift.%'
     or v_action like 'cash.%'
     or v_action like 'device.%'
     or v_action like 'employee.%'
     or v_action like 'loyalty.%'
     or v_action like 'kasbon.%'
     or v_action like 'payment.%'
     or v_action like 'purchase.%'
     or v_action like 'transfer.%'
     or v_action like 'stock.%'
     or v_action like 'catalog.%'
     or v_action like 'customer.%'
     or v_action = 'pos.discount_override' then
    perform app.fail('invalid_input', 'action is required and server-owned prefixes are reserved');
  end if;

  v_actor := case when app.is_device() then (p ->> 'actor_employee_id')::uuid else app.current_employee_id() end;
  if v_actor is null then
    perform app.fail('invalid_input', 'actor_employee_id is required');
  end if;
  if not app.employee_can_access_store(v_actor, v_store) then
    perform app.fail('permission_denied', 'the actor is not assigned to this store');
  end if;

  if v_action = 'pos.drawer_open_no_sale' then
    perform app.assert_approver(v_approver, v_store, 'pos.open_drawer');
  elsif v_approver is not null then
    if not app.is_device() and v_approver is distinct from app.current_employee_id() then
      perform app.fail('approval_requires_terminal',
        'another employee''s approval needs their PIN on a paired terminal');
    end if;
    if not app.employee_can_access_store(v_approver, v_store) then
      perform app.fail('approval_denied', 'approver is not an active employee at this store');
    end if;
  end if;

  insert into public.audit_log (id, occurred_at, store_id, device_id, actor_employee_id, approver_employee_id,
                                action, entity_type, entity_id, details)
  values (v_id, coalesce((p ->> 'occurred_at')::timestamptz, now()), v_store, app.current_device_id(), v_actor,
          v_approver, v_action, p ->> 'entity_type', (p ->> 'entity_id')::uuid,
          coalesce(p -> 'details', '{}'::jsonb))
  on conflict (id) do nothing;

  return jsonb_build_object('audit_id', v_id);
end;
$$;

-- Medium #13: include 'cleaning' in the table_has_open_order guard.
create or replace function app.sync_dining_table_status(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  t public.dining_tables%rowtype;
  v_status text := p ->> 'status';
begin
  select * into t from public.dining_tables where id = (p ->> 'table_id')::uuid for update;
  if not found then
    perform app.fail('table_not_found');
  end if;
  perform app.assert_write_scope(t.store_id);
  perform app.assert_actor((p ->> 'employee_id')::uuid, t.store_id, 'pos.sell', 'employee');
  if v_status is null or v_status not in ('available', 'occupied', 'reserved', 'cleaning') then
    perform app.fail('invalid_input', 'status must be available, occupied, reserved or cleaning');
  end if;
  if v_status in ('available', 'reserved', 'cleaning') and t.current_order_id is not null and exists (
       select 1 from public.orders o where o.id = t.current_order_id and o.status in ('open', 'held')) then
    perform app.fail('table_has_open_order', 'close or move the open order first');
  end if;

  update public.dining_tables
     set status = v_status,
         current_order_id = case when v_status = 'occupied' then current_order_id end
   where id = t.id;
  return jsonb_build_object('table_id', t.id, 'status', v_status);
end;
$$;

-- Medium #10: verify sync_inbox principal ownership before returning cached duplicate result.
create or replace function public.sync_push(p_client_uuid uuid, p_entity text, p_action text, p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_inbox public.sync_inbox%rowtype;
  v_result jsonb;
  v_state text;
  v_message text;
  v_hint text;
  v_code text;
begin
  if p_client_uuid is null or p_entity is null or p_action is null
     or p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    return jsonb_build_object('status', 'rejected', 'code', 'invalid_request',
                              'message', 'client_uuid, entity, action and an object payload are required');
  end if;
  if not app.is_member() then
    return jsonb_build_object('status', 'rejected', 'code', 'not_a_member',
                              'message', 'sign in as staff or pair this terminal first');
  end if;

  select * into v_inbox from public.sync_inbox si where si.client_uuid = p_client_uuid;
  if found then
    if (app.is_device() and v_inbox.device_id is distinct from app.current_device_id())
       or (not app.is_device() and v_inbox.auth_user_id is distinct from auth.uid()) then
      return jsonb_build_object('status', 'rejected', 'code', 'permission_denied',
                                'message', 'client_uuid belongs to another principal');
    end if;
    return jsonb_build_object('status', 'duplicate', 'result', v_inbox.result);
  end if;

  begin
    v_result := coalesce(app.sync_dispatch(p_entity, p_action, p_payload), '{}'::jsonb);
    insert into public.sync_inbox (client_uuid, device_id, auth_user_id, entity, action, result)
    values (p_client_uuid, app.current_device_id(), auth.uid(), p_entity, p_action, v_result);
  exception
    when sqlstate 'P0001' or integrity_constraint_violation or data_exception then
      get stacked diagnostics v_state = returned_sqlstate, v_message = message_text, v_hint = pg_exception_hint;

      select * into v_inbox from public.sync_inbox si where si.client_uuid = p_client_uuid;
      if found then
        if (app.is_device() and v_inbox.device_id is distinct from app.current_device_id())
           or (not app.is_device() and v_inbox.auth_user_id is distinct from auth.uid()) then
          return jsonb_build_object('status', 'rejected', 'code', 'permission_denied',
                                    'message', 'client_uuid belongs to another principal');
        end if;
        return jsonb_build_object('status', 'duplicate', 'result', v_inbox.result);
      end if;

      v_code := case when v_state = 'P0001'
                     then coalesce(nullif(v_hint, ''), split_part(v_message, ':', 1))
                     else 'db_' || v_state end;
      insert into public.sync_rejections (client_uuid, device_id, auth_user_id, entity, action, error_code, error_message, payload)
      values (p_client_uuid, app.current_device_id(), auth.uid(), p_entity, p_action, v_code, v_message, p_payload);
      return jsonb_build_object('status', 'rejected', 'code', v_code, 'message', v_message, 'sqlstate', v_state);
  end;

  update public.devices set last_seen_at = now() where id = app.current_device_id();
  return jsonb_build_object('status', 'applied', 'result', v_result);
end;
$$;

-- =============================================================================
-- 8. Stock Transfer Cancel Auth & Audit Store + Transfer Detail Masking
--    (Medium #8, Medium #11)
-- =============================================================================

create or replace function public.transition_stock_transfer(
  p_transfer_id uuid,
  p_status text,
  p_items jsonb default null,
  p_note text default null,
  p_employee_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  t public.stock_transfers%rowtype;
  v_actor uuid := app.resolve_actor(p_employee_id);
  v_items jsonb := case when jsonb_typeof(p_items) = 'array' then p_items else '[]'::jsonb end;
  v_audit_store uuid;
begin
  select * into t from public.stock_transfers where id = p_transfer_id for update;
  if not found then
    perform app.fail('transfer_not_found');
  end if;

  if p_status in ('approved', 'rejected', 'in_transit') then
    if app.is_device() then
      perform app.assert_write_scope(t.from_store_id);
    end if;
    perform app.assert_actor(v_actor, t.from_store_id, 'transfer.approve', 'employee');
  elsif p_status = 'received' then
    if app.is_device() then
      perform app.assert_write_scope(t.to_store_id);
    end if;
    perform app.assert_actor(v_actor, t.to_store_id, 'inventory.receive', 'employee');
  elsif p_status = 'cancelled' then
    if v_actor is null then
      perform app.fail('invalid_input', 'employee is required');
    end if;
    if app.is_device() and app.current_device_store_id() not in (t.from_store_id, t.to_store_id) then
      perform app.fail('store_mismatch', 'this terminal is not part of the transfer');
    end if;
    if not ((v_actor = t.requested_by and app.employee_can_access_store(v_actor, t.to_store_id))
            or app.employee_can(v_actor, t.from_store_id, 'transfer.approve')
            or app.employee_can(v_actor, t.to_store_id, 'transfer.approve')) then
      perform app.fail('permission_denied', 'only an active requester or approver can cancel');
    end if;
  else
    perform app.fail('invalid_input', 'status must be approved, rejected, in_transit, received or cancelled');
  end if;

  if p_status = 'approved' then
    update public.stock_transfers
       set status = 'approved', approved_by = v_actor, approved_at = now(), note = coalesce(p_note, note)
     where id = t.id;
  elsif p_status = 'rejected' then
    if coalesce(length(trim(p_note)), 0) < 3 then
      perform app.fail('invalid_input', 'a rejection reason is required');
    end if;
    update public.stock_transfers
       set status = 'rejected', rejected_by = v_actor, rejected_at = now(), reject_reason = trim(p_note)
     where id = t.id;
  elsif p_status = 'in_transit' then
    update public.stock_transfer_items i
       set quantity_shipped = coalesce(
         (select (x.value ->> 'quantity')::numeric from jsonb_array_elements(v_items) x
          where (x.value ->> 'variant_id')::uuid = i.variant_id limit 1),
         i.quantity_requested)
     where i.transfer_id = t.id;
    update public.stock_transfers
       set status = 'in_transit', shipped_by = v_actor, shipped_at = now()
     where id = t.id;
  elsif p_status = 'received' then
    update public.stock_transfer_items i
       set quantity_received = coalesce(
         (select (x.value ->> 'quantity')::numeric from jsonb_array_elements(v_items) x
          where (x.value ->> 'variant_id')::uuid = i.variant_id limit 1),
         i.quantity_shipped, 0)
     where i.transfer_id = t.id;
    update public.stock_transfers
       set status = 'received', received_by = v_actor, received_at = now()
     where id = t.id;
  elsif p_status = 'cancelled' then
    update public.stock_transfers
       set status = 'cancelled', cancelled_by = v_actor, cancelled_at = now()
     where id = t.id;
  end if;

  v_audit_store := case
    when p_status = 'received' then t.to_store_id
    when p_status = 'cancelled' then
      case
        when app.is_device() then app.current_device_store_id()
        when app.employee_can_access_store(v_actor, t.from_store_id)
             and not app.employee_can_access_store(v_actor, t.to_store_id) then t.from_store_id
        when app.employee_can_access_store(v_actor, t.to_store_id)
             and not app.employee_can_access_store(v_actor, t.from_store_id) then t.to_store_id
        when v_actor = t.requested_by then t.to_store_id
        else t.from_store_id
      end
    else t.from_store_id
  end;

  insert into public.audit_log (store_id, device_id, actor_employee_id, action, entity_type, entity_id, details)
  values (v_audit_store, app.current_device_id(), v_actor, 'transfer.' || p_status, 'stock_transfer', t.id,
          jsonb_build_object('transfer_number', t.transfer_number, 'note', p_note));

  return jsonb_build_object('transfer_id', t.id, 'status', p_status);
end;
$$;

create or replace function public.transfer_detail(p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  t public.stock_transfers%rowtype;
  v_stores uuid[] := app.store_ids_with(
    array['inventory.view', 'transfer.request', 'transfer.approve', 'reports.view'], false);
begin
  select * into t from public.stock_transfers where id = p_id;
  if not found or not (t.from_store_id = any (v_stores) or t.to_store_id = any (v_stores)) then
    perform app.fail('transfer_not_found');
  end if;
  return jsonb_build_object(
    'transfer_id', t.id, 'transfer_number', t.transfer_number, 'status', t.status, 'note', t.note,
    'from_store_id', t.from_store_id,
    'from_store', (select s.code || ' · ' || s.name from public.stores s where s.id = t.from_store_id),
    'to_store_id', t.to_store_id,
    'to_store', (select s.code || ' · ' || s.name from public.stores s where s.id = t.to_store_id),
    'reject_reason', t.reject_reason,
    'events', jsonb_strip_nulls(jsonb_build_object(
      'requested', jsonb_build_object('at', t.requested_at, 'by', (select full_name from public.employees where id = t.requested_by)),
      'approved', case when t.approved_at is not null then jsonb_build_object('at', t.approved_at, 'by', (select full_name from public.employees where id = t.approved_by)) end,
      'shipped', case when t.shipped_at is not null then jsonb_build_object('at', t.shipped_at, 'by', (select full_name from public.employees where id = t.shipped_by)) end,
      'received', case when t.received_at is not null then jsonb_build_object('at', t.received_at, 'by', (select full_name from public.employees where id = t.received_by)) end,
      'rejected', case when t.rejected_at is not null then jsonb_build_object('at', t.rejected_at, 'by', (select full_name from public.employees where id = t.rejected_by)) end,
      'cancelled', case when t.cancelled_at is not null then jsonb_build_object('at', t.cancelled_at, 'by', (select full_name from public.employees where id = t.cancelled_by)) end)),
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
               'variant_id', i.variant_id, 'name', p.name || coalesce(' ' || nullif(v.name, 'Default'), ''),
               'sku', v.sku, 'quantity_requested', i.quantity_requested, 'quantity_shipped', i.quantity_shipped,
               'quantity_received', i.quantity_received,
               'stock_at_sender', case
                 when t.from_store_id = any (v_stores) then
                   (select sl.quantity from public.stock_levels sl
                    where sl.store_id = t.from_store_id and sl.variant_id = i.variant_id)
                 else null
               end)
             order by p.name, v.name)
      from public.stock_transfer_items i
      join public.product_variants v on v.id = i.variant_id
      join public.products p on p.id = v.product_id
      where i.transfer_id = t.id), '[]'::jsonb)
  );
end;
$$;

-- =============================================================================
-- 9. Catalog, Promotions & Kitchen Queue Fixes
--    (BUG-12, BUG-26, BUG-34, Low #2, #4, #6)
-- =============================================================================

-- BUG-34: record promotion_stores tombstones with store_id = NULL so every
-- terminal sees removed store restrictions.
create or replace function app.record_tombstone()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_old jsonb := to_jsonb(old);
  v_pk jsonb := '{}'::jsonb;
  v_col text;
begin
  foreach v_col in array tg_argv loop
    v_pk := v_pk || jsonb_build_object(v_col, v_old -> v_col);
  end loop;
  insert into public.sync_tombstones (table_name, row_pk, store_id)
  values (
    tg_table_name,
    v_pk,
    case
      when tg_table_name = 'promotion_stores' then null
      when v_old ? 'store_id' then (v_old ->> 'store_id')::uuid
    end
  );
  return old;
end;
$$;

-- BUG-12, BUG-26, Low #2: preserve omitted product columns on update, enforce
-- store scope on store_settings, and allow SKU/barcode swaps between variants.
create or replace function public.save_product(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := coalesce((p ->> 'id')::uuid, gen_random_uuid());
  v_variant jsonb;
  v_variant_id uuid;
  v_sku text;
  v_barcode text;
  v_payload_ids uuid[] := '{}';
  v_seen_skus text[] := '{}';
  v_seen_barcodes text[] := '{}';
  v_keep uuid[] := '{}';
  v_setting jsonb;
  v_setting_store uuid;
  v_allowed_stores uuid[] := app.store_ids_with(array['catalog.manage', 'pricing.store_override'], false);
  v_store_settings jsonb := case when jsonb_typeof(p -> 'store_settings') = 'array' then p -> 'store_settings' else '[]'::jsonb end;
begin
  if not app.has_permission('catalog.manage') then
    perform app.fail('permission_denied', 'catalog.manage is required');
  end if;
  if coalesce(length(trim(p ->> 'name')), 0) = 0 then
    perform app.fail('invalid_input', 'product name is required');
  end if;
  if jsonb_typeof(p -> 'variants') is distinct from 'array' or jsonb_array_length(p -> 'variants') = 0 then
    perform app.fail('invalid_input', 'a product needs at least one variant');
  end if;

  insert into public.products (id, category_id, unit_id, name, description, product_type, track_stock,
                               is_taxable, kitchen_station, image_path, is_active)
  values (v_id, (p ->> 'category_id')::uuid, (p ->> 'unit_id')::uuid, trim(p ->> 'name'), p ->> 'description',
          coalesce(p ->> 'product_type', 'standard'), coalesce((p ->> 'track_stock')::boolean, true),
          coalesce((p ->> 'is_taxable')::boolean, true), p ->> 'kitchen_station', p ->> 'image_path',
          coalesce((p ->> 'is_active')::boolean, true))
  on conflict (id) do update set
    category_id = case when p ? 'category_id' then excluded.category_id else public.products.category_id end,
    unit_id = excluded.unit_id,
    name = excluded.name,
    description = case when p ? 'description' then excluded.description else public.products.description end,
    product_type = case when p ? 'product_type' then excluded.product_type else public.products.product_type end,
    track_stock = case when p ? 'track_stock' then excluded.track_stock else public.products.track_stock end,
    is_taxable = case when p ? 'is_taxable' then excluded.is_taxable else public.products.is_taxable end,
    kitchen_station = case when p ? 'kitchen_station' then excluded.kitchen_station else public.products.kitchen_station end,
    image_path = case when p ? 'image_path' then excluded.image_path else public.products.image_path end,
    is_active = case when p ? 'is_active' then excluded.is_active else public.products.is_active end;

  -- Pre-validate payload variants (duplicates within payload, ownership, and collisions outside payload).
  for v_variant in select value from jsonb_array_elements(p -> 'variants') loop
    v_variant_id := (v_variant ->> 'id')::uuid;
    v_sku := trim(coalesce(v_variant ->> 'sku', ''));
    v_barcode := nullif(trim(v_variant ->> 'barcode'), '');

    if upper(v_sku) = any (v_seen_skus) then
      perform app.fail('duplicate_sku', v_sku);
    end if;
    v_seen_skus := v_seen_skus || upper(v_sku);

    if v_barcode is not null then
      if v_barcode = any (v_seen_barcodes) then
        perform app.fail('duplicate_barcode', v_barcode);
      end if;
      v_seen_barcodes := v_seen_barcodes || v_barcode;
    end if;

    if v_variant_id is not null then
      if exists (select 1 from public.product_variants x where x.id = v_variant_id and x.product_id <> v_id) then
        perform app.fail('invalid_input', 'variant belongs to another product');
      end if;
      v_payload_ids := v_payload_ids || v_variant_id;
    end if;
  end loop;

  for v_variant in select value from jsonb_array_elements(p -> 'variants') loop
    v_sku := trim(coalesce(v_variant ->> 'sku', ''));
    v_barcode := nullif(trim(v_variant ->> 'barcode'), '');

    if exists (select 1 from public.product_variants x
               where upper(x.sku) = upper(v_sku)
                 and not (x.id = any (v_payload_ids))) then
      perform app.fail('duplicate_sku', v_sku);
    end if;
    if v_barcode is not null and exists (
         select 1 from public.product_variants x
         where x.barcode = v_barcode
           and not (x.id = any (v_payload_ids))) then
      perform app.fail('duplicate_barcode', v_barcode);
    end if;
  end loop;

  -- Park SKUs/barcodes temporarily only for variants participating in an in-product swap.
  if cardinality(v_payload_ids) > 0 then
    update public.product_variants pv
       set sku = 'TMP-' || replace(pv.id::text, '-', ''),
           barcode = null
     where pv.product_id = v_id
       and pv.id = any (v_payload_ids)
       and (
         exists (
           select 1 from jsonb_array_elements(p -> 'variants') x
           where upper(trim(coalesce(x.value ->> 'sku', ''))) = upper(pv.sku)
             and (x.value ->> 'id')::uuid is distinct from pv.id
         )
         or (pv.barcode is not null and exists (
           select 1 from jsonb_array_elements(p -> 'variants') x
           where nullif(trim(x.value ->> 'barcode'), '') = pv.barcode
             and (x.value ->> 'id')::uuid is distinct from pv.id
         ))
       );
  end if;

  for v_variant in select value from jsonb_array_elements(p -> 'variants') loop
    v_variant_id := coalesce((v_variant ->> 'id')::uuid, gen_random_uuid());

    insert into public.product_variants (id, product_id, name, sku, barcode, price, cost, sort_order, is_active)
    values (v_variant_id, v_id, coalesce(nullif(trim(v_variant ->> 'name'), ''), 'Default'), trim(v_variant ->> 'sku'),
            nullif(trim(v_variant ->> 'barcode'), ''), (v_variant ->> 'price')::bigint,
            coalesce((v_variant ->> 'cost')::bigint, 0), coalesce((v_variant ->> 'sort_order')::integer, 0),
            coalesce((v_variant ->> 'is_active')::boolean, true))
    on conflict (id) do update set
      name = excluded.name,
      sku = excluded.sku,
      barcode = excluded.barcode,
      price = excluded.price,
      cost = excluded.cost,
      sort_order = excluded.sort_order,
      is_active = excluded.is_active;
    v_keep := v_keep || v_variant_id;
  end loop;

  update public.product_variants
     set is_active = false
   where product_id = v_id and not (id = any (v_keep)) and is_active;

  for v_setting in select value from jsonb_array_elements(v_store_settings) loop
    v_setting_store := (v_setting ->> 'store_id')::uuid;
    if v_setting_store is null or not (v_setting_store = any (v_allowed_stores)) then
      perform app.fail('permission_denied', 'pricing.store_override or catalog.manage is required for this store');
    end if;
    if not ((v_setting ->> 'variant_id')::uuid = any (v_keep)) then
      perform app.fail('invalid_input', 'store setting for a variant not in this product');
    end if;
    insert into public.store_variant_settings (store_id, variant_id, price_override, reorder_point, is_available)
    values (v_setting_store, (v_setting ->> 'variant_id')::uuid,
            (v_setting ->> 'price_override')::bigint, (v_setting ->> 'reorder_point')::numeric,
            coalesce((v_setting ->> 'is_available')::boolean, true))
    on conflict (store_id, variant_id) do update set
      price_override = excluded.price_override,
      reorder_point = excluded.reorder_point,
      is_available = excluded.is_available;
  end loop;

  return jsonb_build_object('product_id', v_id, 'variants', cardinality(v_keep));
end;
$$;

-- BUG-26, Low #2: restrict store_variant_settings to caller's authorized stores
-- and deduplicate duplicate SKU stock rows per store before opname insert.
create or replace function public.import_catalog(p_rows jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_employee uuid := app.current_employee_id();
  v_allowed_stores uuid[] := app.store_ids_with(array['catalog.manage', 'inventory.opname'], false);
  r jsonb;
  v_row text;
  v_unit uuid;
  v_category uuid;
  v_product uuid;
  v_variant uuid;
  v_created_products uuid[] := '{}';
  v_updated_products uuid[] := '{}';
  v_categories_created integer := 0;
  v_variants_created integer := 0;
  v_variants_updated integer := 0;
  v_stock jsonb := '{}'::jsonb;
  v_code text;
  v_lines jsonb;
  v_store uuid;
  v_opname uuid;
  v_inserted_lines integer;
  v_stock_lines integer := 0;
  v_stamp text := to_char(now() at time zone 'Asia/Jakarta', 'YYMMDDHH24MISS');
begin
  if v_employee is null or not app.has_permission('catalog.manage') then
    perform app.fail('permission_denied', 'catalog.manage is required to import');
  end if;
  if jsonb_typeof(p_rows) is distinct from 'array' or jsonb_array_length(p_rows) = 0 then
    perform app.fail('invalid_input', 'nothing to import');
  end if;
  if jsonb_array_length(p_rows) > 5000 then
    perform app.fail('invalid_input', 'at most 5000 rows per import');
  end if;

  for r in select value from jsonb_array_elements(p_rows) loop
    v_row := coalesce(r ->> 'row', '?');

    select u.id into v_unit from public.units u where u.code = lower(trim(r ->> 'unit'));
    if v_unit is null then
      perform app.fail('import_invalid', format('row %s: unknown unit "%s"', v_row, r ->> 'unit'));
    end if;

    select c.id into v_category
    from public.categories c
    where c.parent_id is null and lower(c.name) = lower(trim(r ->> 'category'));
    if v_category is null then
      insert into public.categories (name, sort_order)
      values (trim(r ->> 'category'), coalesce((select max(sort_order) from public.categories), 0) + 10)
      returning id into v_category;
      v_categories_created := v_categories_created + 1;
    end if;

    v_variant := null;
    v_product := null;
    select pv.id, pv.product_id into v_variant, v_product
    from public.product_variants pv where upper(pv.sku) = upper(trim(r ->> 'sku'));

    if v_product is null then
      select x.id into v_product
      from public.products x
      where lower(x.name) = lower(trim(r ->> 'product_name'))
      order by x.is_active desc, x.created_at
      limit 1;
    end if;

    if v_product is null then
      insert into public.products (category_id, unit_id, name, track_stock, is_taxable)
      values (v_category, v_unit, trim(r ->> 'product_name'), (r ->> 'track_stock')::boolean,
              (r ->> 'taxable')::boolean)
      returning id into v_product;
      v_created_products := v_created_products || v_product;
    else
      update public.products
         set name = trim(r ->> 'product_name'), category_id = v_category, unit_id = v_unit,
             track_stock = (r ->> 'track_stock')::boolean, is_taxable = (r ->> 'taxable')::boolean,
             is_active = true
       where id = v_product;
      if not (v_product = any (v_created_products)) and not (v_product = any (v_updated_products)) then
        v_updated_products := v_updated_products || v_product;
      end if;
    end if;

    if nullif(trim(r ->> 'barcode'), '') is not null and exists (
         select 1 from public.product_variants x
         where x.barcode = trim(r ->> 'barcode') and x.id is distinct from v_variant) then
      perform app.fail('import_invalid', format('row %s: barcode %s is already used by SKU %s', v_row,
        trim(r ->> 'barcode'),
        (select x.sku from public.product_variants x where x.barcode = trim(r ->> 'barcode'))));
    end if;

    if v_variant is null then
      insert into public.product_variants (product_id, name, sku, barcode, price, cost, sort_order)
      values (v_product, coalesce(nullif(trim(r ->> 'variant_name'), ''), 'Default'), trim(r ->> 'sku'),
              nullif(trim(r ->> 'barcode'), ''), (r ->> 'price')::bigint, (r ->> 'cost')::bigint,
              (select count(*) from public.product_variants x where x.product_id = v_product))
      returning id into v_variant;
      v_variants_created := v_variants_created + 1;
    else
      update public.product_variants
         set product_id = v_product, name = coalesce(nullif(trim(r ->> 'variant_name'), ''), 'Default'),
             barcode = nullif(trim(r ->> 'barcode'), ''), price = (r ->> 'price')::bigint,
             cost = (r ->> 'cost')::bigint, is_active = true
       where id = v_variant;
      v_variants_updated := v_variants_updated + 1;
    end if;

    if nullif(r ->> 'reorder_point', '') is not null then
      insert into public.store_variant_settings (store_id, variant_id, reorder_point)
      select s.id, v_variant, (r ->> 'reorder_point')::numeric
      from public.stores s
      where s.is_active and s.id = any (v_allowed_stores)
      on conflict (store_id, variant_id) do update set reorder_point = excluded.reorder_point;
    end if;

    if (r ->> 'track_stock')::boolean and jsonb_typeof(r -> 'stock') = 'object' then
      for v_code in select jsonb_object_keys(r -> 'stock') loop
        if nullif(r -> 'stock' ->> v_code, '') is not null then
          v_stock := jsonb_set(v_stock, array[v_code],
            coalesce(v_stock -> v_code, '[]'::jsonb)
              || jsonb_build_array(jsonb_build_object('variant_id', v_variant, 'qty', r -> 'stock' ->> v_code)));
        end if;
      end loop;
    end if;
  end loop;

  for v_code, v_lines in select key, value from jsonb_each(v_stock) loop
    select s.id into v_store from public.stores s where s.code = upper(v_code);
    if v_store is null then
      perform app.fail('import_invalid', format('unknown store code %s in a stock column', v_code));
    end if;
    if not app.employee_can(v_employee, v_store, 'inventory.opname') then
      perform app.fail('permission_denied', format('inventory.opname is required at %s', upper(v_code)));
    end if;
    insert into public.stock_opnames (store_id, opname_number, note, created_by)
    values (v_store,
            'IMPORT-' || v_stamp || '-' || upper(v_code) || '-' || substr(md5(gen_random_uuid()::text), 1, 4),
            'Impor katalog', v_employee)
    returning id into v_opname;

    insert into public.stock_opname_items (opname_id, store_id, variant_id, counted_qty)
    select v_opname, v_store, d.variant_id, d.counted_qty
    from (
      select distinct on ((l.val ->> 'variant_id')::uuid)
             (l.val ->> 'variant_id')::uuid as variant_id,
             (l.val ->> 'qty')::numeric as counted_qty
      from jsonb_array_elements(v_lines) with ordinality as l(val, ord)
      order by (l.val ->> 'variant_id')::uuid, l.ord desc
    ) d;
    get diagnostics v_inserted_lines = row_count;

    perform app.complete_opname(v_opname, v_employee);
    v_stock_lines := v_stock_lines + v_inserted_lines;
  end loop;

  insert into public.audit_log (actor_employee_id, action, entity_type, details)
  values (v_employee, 'catalog.imported', 'catalog', jsonb_build_object(
    'rows', jsonb_array_length(p_rows), 'variants_created', v_variants_created,
    'variants_updated', v_variants_updated, 'stock_lines', v_stock_lines));

  return jsonb_build_object(
    'categories_created', v_categories_created,
    'products_created', cardinality(v_created_products),
    'products_updated', cardinality(v_updated_products),
    'variants_created', v_variants_created,
    'variants_updated', v_variants_updated,
    'stock_lines', v_stock_lines);
end;
$$;

-- Low #4: guard store_ids against JSON 'null'::jsonb and deduplicate with DISTINCT.
create or replace function public.save_promotion(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := coalesce((p ->> 'id')::uuid, gen_random_uuid());
  v_stores uuid[];
begin
  if not app.has_permission('promo.manage') then
    perform app.fail('permission_denied', 'promo.manage is required');
  end if;
  if coalesce(length(trim(p ->> 'name')), 0) = 0 then
    perform app.fail('invalid_input', 'promotion name is required');
  end if;
  if not app.promotion_rules_valid(p ->> 'promo_type', p -> 'rules') then
    perform app.fail('promotion_rules_invalid', coalesce(p ->> 'promo_type', 'missing promo_type'));
  end if;

  select coalesce(array_agg(distinct e.value::uuid), '{}') into v_stores
  from jsonb_array_elements_text(
    case when jsonb_typeof(p -> 'store_ids') = 'array' then p -> 'store_ids' else '[]'::jsonb end
  ) as e(value);
  if exists (select 1 from unnest(v_stores) s(id) where not exists (select 1 from public.stores st where st.id = s.id)) then
    perform app.fail('invalid_input', 'unknown store in store_ids');
  end if;

  insert into public.promotions (id, name, description, promo_type, rules, priority, is_stackable,
                                 starts_at, ends_at, days_of_week, start_time, end_time, is_active)
  values (v_id, trim(p ->> 'name'), nullif(trim(p ->> 'description'), ''), p ->> 'promo_type', p -> 'rules',
          coalesce((p ->> 'priority')::integer, 100), coalesce((p ->> 'is_stackable')::boolean, false),
          (p ->> 'starts_at')::timestamptz, (p ->> 'ends_at')::timestamptz,
          case when jsonb_typeof(p -> 'days_of_week') = 'array'
               then (select array_agg(d.value::smallint) from jsonb_array_elements_text(p -> 'days_of_week') d(value))
          end,
          (p ->> 'start_time')::time, (p ->> 'end_time')::time, coalesce((p ->> 'is_active')::boolean, true))
  on conflict (id) do update set
    name = excluded.name,
    description = excluded.description,
    promo_type = excluded.promo_type,
    rules = excluded.rules,
    priority = excluded.priority,
    is_stackable = excluded.is_stackable,
    starts_at = excluded.starts_at,
    ends_at = excluded.ends_at,
    days_of_week = excluded.days_of_week,
    start_time = excluded.start_time,
    end_time = excluded.end_time,
    is_active = excluded.is_active;

  delete from public.promotion_stores ps
   where ps.promotion_id = v_id and not (ps.store_id = any (v_stores));
  insert into public.promotion_stores (promotion_id, store_id)
  select v_id, s.id from unnest(v_stores) s(id)
  on conflict do nothing;

  return jsonb_build_object('promotion_id', v_id, 'store_count', cardinality(v_stores));
end;
$$;

-- Low #6: omit ghost empty kitchen tickets whose station items were removed.
create or replace function public.kitchen_queue(p_station text default null, p_store_id uuid default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_store uuid := coalesce(app.current_device_store_id(), p_store_id);
begin
  if v_store is null or not (v_store = any (app.store_ids_with(array['kitchen.view']))) then
    perform app.fail('permission_denied', 'kitchen.view is required for this store');
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'order_id', o.id, 'order_number', o.order_number, 'station', k.station, 'status', k.status,
             'order_type', o.order_type, 'table_name', dt.name, 'guest_count', o.guest_count, 'note', o.note,
             'created_at', k.created_at, 'updated_at', k.updated_at,
             'items', (
               select coalesce(jsonb_agg(jsonb_build_object(
                        'name', oi.product_name || coalesce(' ' || nullif(oi.variant_name, 'Default'), ''),
                        'quantity', oi.quantity, 'note', oi.note,
                        'modifiers', (select coalesce(jsonb_agg(m.modifier_name order by m.modifier_name), '[]'::jsonb)
                                      from public.order_item_modifiers m where m.order_item_id = oi.id))
                      order by oi.sort_order), '[]'::jsonb)
               from public.order_items oi
               where oi.order_id = o.id and oi.kitchen_station = k.station))
           order by k.created_at, o.order_number)
    from public.order_status k
    join public.orders o on o.id = k.order_id
    left join public.dining_tables dt on dt.id = o.table_id
    where k.store_id = v_store and k.status in ('new', 'preparing', 'ready')
      and o.status not in ('cancelled', 'voided')
      and (p_station is null or k.station = p_station)
      and exists (select 1 from public.order_items oi
                  where oi.order_id = o.id and oi.kitchen_station = k.station)), '[]'::jsonb);
end;
$$;

-- =============================================================================
-- 10. Loyalty & Customer Statement Fixes (BUG-27, Medium #6, #7)
-- =============================================================================

-- Medium #7: allow positive point credits when balance is negative.
create or replace function public.adjust_points(p_customer_id uuid, p_points integer, p_note text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  c public.customers%rowtype;
  v_employee uuid := app.current_employee_id();
  v_balance integer;
begin
  if v_employee is null or not app.has_permission('loyalty.adjust') then
    perform app.fail('permission_denied', 'loyalty.adjust is required');
  end if;
  if p_points is null or p_points = 0 then
    perform app.fail('invalid_input', 'points must not be 0');
  end if;
  if coalesce(length(trim(p_note)), 0) < 3 then
    perform app.fail('invalid_input', 'a note of at least 3 characters is required');
  end if;
  select * into c from public.customers where id = p_customer_id for update;
  if not found then
    perform app.fail('customer_not_found');
  end if;
  if p_points < 0 and c.points_balance + p_points < 0 then
    perform app.fail('points_insufficient', format('the balance is %s points', c.points_balance));
  end if;

  insert into public.loyalty_ledger (customer_id, entry_type, points, note, employee_id)
  values (c.id, 'adjust', p_points, trim(p_note), v_employee);
  select points_balance into v_balance from public.customers where id = c.id;

  insert into public.audit_log (actor_employee_id, action, entity_type, entity_id, details)
  values (v_employee, 'loyalty.adjusted', 'customer', c.id,
          jsonb_build_object('points', p_points, 'note', trim(p_note), 'balance', v_balance));
  return jsonb_build_object('customer_id', c.id, 'points_balance', v_balance);
end;
$$;

-- Medium #6: use each store's own timezone when p_as_of is null.
create or replace function public.kasbon_overview(p_store_id uuid default null, p_as_of date default null)
returns table (
  store_id uuid,
  store_name text,
  customer_id uuid,
  customer_name text,
  customer_phone text,
  kasbon_limit bigint,
  open_count bigint,
  outstanding bigint,
  overdue bigint,
  oldest_due date
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_stores uuid[] := app.store_ids_with(array['kasbon.manage', 'reports.view'], false);
begin
  if p_store_id is not null and not (p_store_id = any (v_stores)) then
    perform app.fail('permission_denied', 'kasbon.manage or reports.view is required for this store');
  end if;
  return query
  select r.store_id, s.name, c.id, c.name, c.phone, c.kasbon_limit,
         count(*), sum(r.amount - r.paid_amount)::bigint,
         coalesce(sum(r.amount - r.paid_amount)
                  filter (where r.due_date < coalesce(p_as_of, (now() at time zone s.timezone)::date)), 0)::bigint,
         min(r.due_date)
  from public.receivables r
  join public.customers c on c.id = r.customer_id
  join public.stores s on s.id = r.store_id
  where r.status in ('open', 'partial')
    and r.store_id = any (v_stores)
    and (p_store_id is null or r.store_id = p_store_id)
  group by r.store_id, s.name, c.id, c.name, c.phone, c.kasbon_limit
  order by 9 desc, 10, 4;
end;
$$;

-- BUG-27 & BUG-45a: enforce permissions, include email, mask cross-store ledger details.
create or replace function public.customer_statement(p_customer_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  c public.customers%rowtype;
  v_stores uuid[] := app.store_ids_with(array['kasbon.manage', 'reports.view'], false);
  v_visible_stores uuid[] := app.store_ids_with(null, false);
begin
  if app.current_employee_id() is null
     or not app.has_any_permission(array['customer.manage', 'kasbon.manage', 'pos.sell', 'reports.view']) then
    perform app.fail('permission_denied', 'customer.manage, kasbon.manage, pos.sell or reports.view is required');
  end if;
  select * into c from public.customers where id = p_customer_id;
  if not found then
    perform app.fail('customer_not_found');
  end if;
  return jsonb_build_object(
    'customer', jsonb_build_object('id', c.id, 'code', c.code, 'name', c.name, 'phone', c.phone, 'email', c.email,
                                   'points_balance', c.points_balance, 'kasbon_limit', c.kasbon_limit,
                                   'is_active', c.is_active),
    'kasbon', coalesce((
      select jsonb_agg(jsonb_build_object(
               'receivable_id', r.id, 'store_id', r.store_id, 'store_name', s.name, 'order_id', r.order_id,
               'order_number', o.order_number, 'amount', r.amount, 'paid_amount', r.paid_amount,
               'due_date', r.due_date, 'status', r.status, 'created_at', r.created_at,
               'payments', coalesce((
                 select jsonb_agg(jsonb_build_object('id', rp.id, 'amount', rp.amount, 'method_type', rp.method_type,
                                                     'paid_at', rp.paid_at, 'employee_name', e.full_name)
                                  order by rp.paid_at)
                 from public.receivable_payments rp
                 left join public.employees e on e.id = rp.employee_id
                 where rp.receivable_id = r.id), '[]'::jsonb))
             order by r.due_date, r.created_at)
      from public.receivables r
      join public.stores s on s.id = r.store_id
      join public.orders o on o.id = r.order_id
      where r.customer_id = c.id and r.store_id = any (v_stores)), '[]'::jsonb),
    'ledger', coalesce((
      select jsonb_agg(x.e order by x.created_at desc)
      from (
        select l.created_at,
               jsonb_build_object(
                 'id', l.id, 'entry_type', l.entry_type, 'points', l.points, 'note', l.note,
                 'created_at', l.created_at,
                 'order_number', case when l.store_id is null or l.store_id = any (v_visible_stores) then o.order_number end,
                 'store_name', case when l.store_id is null or l.store_id = any (v_visible_stores) then s.name end,
                 'employee_name', case
                   when l.store_id is not null and l.store_id = any (v_visible_stores) then e.full_name
                   when l.store_id is null and (app.is_owner() or app.can_see_employee(l.employee_id)) then e.full_name
                 end
               ) as e
        from public.loyalty_ledger l
        left join public.orders o on o.id = l.order_id
        left join public.stores s on s.id = l.store_id
        left join public.employees e on e.id = l.employee_id
        where l.customer_id = c.id
        order by l.created_at desc
        limit 100
      ) x), '[]'::jsonb)
  );
end;
$$;

-- =============================================================================
-- 11. Reports & Shift Summary Fixes (Medium #2, #3, #4, #5, #6, #9, Low #5)
-- =============================================================================

-- Medium #5: shift_summary top_items net of refunds, exclude 0-qty, Dart tie-breaker.
create or replace function public.shift_summary(p_shift_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  s public.shifts%rowtype;
begin
  select * into s from public.shifts where id = p_shift_id;
  if not found then
    perform app.fail('shift_not_found');
  end if;
  if not (s.store_id = any (app.store_ids_with(array['shift.manage', 'reports.view']))) then
    perform app.fail('permission_denied', 'shift.manage or reports.view is required for this store');
  end if;

  return jsonb_build_object(
    'report', case when s.status = 'open' then 'X' else 'Z' end,
    'shift', jsonb_build_object(
      'id', s.id, 'store_id', s.store_id, 'device_id', s.device_id, 'status', s.status,
      'business_date', s.business_date, 'opened_by', s.opened_by, 'opened_at', s.opened_at,
      'closed_by', s.closed_by, 'closed_at', s.closed_at,
      'device_code', (select d.code from public.devices d where d.id = s.device_id),
      'store_name', (select st.name from public.stores st where st.id = s.store_id),
      'opened_by_name', (select e.full_name from public.employees e where e.id = s.opened_by),
      'closed_by_name', (select e.full_name from public.employees e where e.id = s.closed_by),
      'opening_cash', s.opening_cash, 'close_note', s.close_note),
    'sales', (
      select jsonb_build_object(
        'orders', count(*),
        'gross_total', coalesce(sum(o.gross_total), 0),
        'discount_total', coalesce(sum(o.item_discount_total + o.bill_discount_total + o.points_discount), 0),
        'net_total', coalesce(sum(o.net_total), 0),
        'service_charge_total', coalesce(sum(o.service_charge_total), 0),
        'tax_total', coalesce(sum(o.tax_total), 0),
        'rounding_total', coalesce(sum(o.rounding_amount), 0),
        'grand_total', coalesce(sum(o.grand_total), 0),
        'average_basket', coalesce(round(avg(o.grand_total)), 0))
      from public.orders o
      where o.shift_id = s.id and o.status = 'completed'),
    'voids', (
      select jsonb_build_object('orders', count(*), 'grand_total', coalesce(sum(o.grand_total), 0))
      from public.orders o
      where o.voided_shift_id = s.id and o.status = 'voided'),
    'cancelled_orders', (
      select count(*) from public.orders o where o.shift_id = s.id and o.status = 'cancelled'),
    'payments', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'payment_method_id', x.payment_method_id, 'name', x.name, 'method_type', x.method_type,
               'count', x.n, 'amount', x.amount) order by x.sort_order), '[]'::jsonb)
      from (
        select p.payment_method_id, pm.name, p.method_type, pm.sort_order, count(*) as n, sum(p.amount) as amount
        from public.payments p
        join public.orders o on o.id = p.order_id
        join public.payment_methods pm on pm.id = p.payment_method_id
        where p.shift_id = s.id and p.status = 'paid' and o.status = 'completed'
        group by p.payment_method_id, pm.name, p.method_type, pm.sort_order
      ) x),
    'refunds', (
      select jsonb_build_object(
        'count', count(*),
        'amount', coalesce(sum(r.amount), 0),
        'cash_amount', coalesce(sum(r.amount) filter (where r.method_type = 'cash'), 0))
      from public.refunds r where r.shift_id = s.id),
    'kasbon', jsonb_build_object(
      'issued', (select coalesce(sum(p.amount), 0) from public.payments p
                 join public.orders o on o.id = p.order_id
                 where p.shift_id = s.id and p.method_type = 'kasbon' and o.status = 'completed'),
      'repaid', (select coalesce(sum(rp.amount), 0) from public.receivable_payments rp where rp.shift_id = s.id),
      'repaid_cash', (select coalesce(sum(rp.amount), 0) from public.receivable_payments rp
                      where rp.shift_id = s.id and rp.method_type = 'cash')),
    'cash', jsonb_build_object(
      'opening_cash', s.opening_cash,
      'cash_sales', (select coalesce(sum(p.amount), 0) from public.payments p
                     join public.orders o on o.id = p.order_id
                     where p.shift_id = s.id and p.method_type = 'cash' and p.status = 'paid'
                       and o.status in ('completed', 'voided')),
      'voided_cash', (select coalesce(sum(p.amount), 0) from public.payments p
                      join public.orders o on o.id = p.order_id
                      where o.voided_shift_id = s.id and p.method_type = 'cash' and p.status = 'paid'),
      'cash_refunds', (select coalesce(sum(r.amount), 0) from public.refunds r
                       where r.shift_id = s.id and r.method_type = 'cash'),
      'kasbon_cash', (select coalesce(sum(rp.amount), 0) from public.receivable_payments rp
                      where rp.shift_id = s.id and rp.method_type = 'cash'),
      'cash_in', (select coalesce(sum(cm.amount), 0) from public.cash_movements cm
                  where cm.shift_id = s.id and cm.movement_type = 'in'),
      'cash_out', (select coalesce(sum(cm.amount), 0) from public.cash_movements cm
                   where cm.shift_id = s.id and cm.movement_type = 'out'),
      'expected_cash', app.shift_expected_cash(s.id),
      'counted_cash', s.counted_cash,
      'cash_difference', s.cash_difference),
    'top_items', (
      select coalesce(jsonb_agg(jsonb_build_object('variant_id', x.variant_id, 'name', x.name,
                                                   'quantity', x.qty, 'net_amount', x.net)
                                order by x.qty desc, x.name), '[]'::jsonb)
      from (
        select oi.variant_id,
               min(oi.product_name || coalesce(' ' || nullif(oi.variant_name, 'Default'), '')) as name,
               sum(oi.quantity - oi.refunded_quantity) as qty,
               sum(greatest(0, oi.net_amount - coalesce((select sum(ri.amount) from public.refund_items ri where ri.order_item_id = oi.id), 0))) as net
        from public.order_items oi
        join public.orders o on o.id = oi.order_id
        where o.shift_id = s.id and o.status = 'completed'
        group by oi.variant_id
        having sum(oi.quantity - oi.refunded_quantity) > 0
        order by sum(oi.quantity - oi.refunded_quantity) desc,
                 min(oi.product_name || coalesce(' ' || nullif(oi.variant_name, 'Default'), ''))
        limit 10
      ) x)
  );
end;
$$;

-- Medium #4: filter voids by store-local voided_at date instead of order date.
create or replace function public.report_sales(p_store_id uuid, p_from date, p_to date)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_stores uuid[] := app.report_stores(p_store_id);
begin
  perform app.report_period(p_from, p_to);
  return (
    with sales as (
      select o.* from public.orders o
      where o.store_id = any (v_stores) and o.status = 'completed'
        and o.business_date between p_from and p_to
    ),
    refunds as (
      select r.* from public.refunds r
      where r.store_id = any (v_stores) and r.business_date between p_from and p_to
    ),
    voids as (
      select o.* from public.orders o
      where o.store_id = any (v_stores) and o.status = 'voided'
        and app.store_local_date(o.store_id, o.voided_at) between p_from and p_to
    )
    select jsonb_build_object(
      'totals', (
        select jsonb_build_object(
          'orders', count(*),
          'items', coalesce((select sum(oi.quantity) from public.order_items oi
                             where oi.order_id in (select id from sales)), 0),
          'gross', coalesce(sum(s.gross_total), 0),
          'discounts', coalesce(sum(s.item_discount_total + s.bill_discount_total + s.points_discount), 0),
          'net', coalesce(sum(s.net_total), 0),
          'service', coalesce(sum(s.service_charge_total), 0),
          'tax', coalesce(sum(s.tax_total), 0),
          'rounding', coalesce(sum(s.rounding_amount), 0),
          'grand', coalesce(sum(s.grand_total), 0),
          'average', coalesce(round(avg(s.grand_total)), 0),
          'refund_count', (select count(*) from refunds),
          'refunds', (select coalesce(sum(amount), 0) from refunds),
          'net_sales', coalesce(sum(s.grand_total), 0) - (select coalesce(sum(amount), 0) from refunds),
          'void_count', (select count(*) from voids),
          'voids', (select coalesce(sum(grand_total), 0) from voids))
        from sales s),
      'by_day', (
        select jsonb_agg(jsonb_build_object(
                 'date', d::date,
                 'orders', (select count(*) from sales s where s.business_date = d::date),
                 'grand', (select coalesce(sum(s.grand_total), 0) from sales s where s.business_date = d::date),
                 'refunds', (select coalesce(sum(r.amount), 0) from refunds r where r.business_date = d::date))
               order by d)
        from generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') d),
      'by_hour', (
        select jsonb_agg(jsonb_build_object(
                 'hour', h,
                 'orders', coalesce(x.orders, 0),
                 'grand', coalesce(x.grand, 0))
               order by h)
        from generate_series(0, 23) h
        left join (
          select extract(hour from coalesce(s.completed_at, s.ordered_at) at time zone st.timezone)::int as hour,
                 count(*) as orders, sum(s.grand_total) as grand
          from sales s join public.stores st on st.id = s.store_id
          group by 1
        ) x on x.hour = h),
      'by_store', coalesce((
        select jsonb_agg(jsonb_build_object(
                 'store_id', st.id, 'store_name', st.name, 'store_code', st.code,
                 'orders', (select count(*) from sales s where s.store_id = st.id),
                 'grand', (select coalesce(sum(s.grand_total), 0) from sales s where s.store_id = st.id),
                 'refunds', (select coalesce(sum(r.amount), 0) from refunds r where r.store_id = st.id))
               order by st.code)
        from public.stores st where st.id = any (v_stores)), '[]'::jsonb)
    )
  );
end;
$$;

-- Medium #2 & Low #5: cap p_limit at 1000 and add ex_tax_net / ex_tax_margin
-- alongside existing margin for backward compatibility.
create or replace function public.report_products(p_store_id uuid, p_from date, p_to date, p_limit integer default 100)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_stores uuid[] := app.report_stores(p_store_id);
begin
  perform app.report_period(p_from, p_to);
  return (
    with lines as (
      select oi.*, p.category_id, o.tax_inclusive,
             case when o.tax_inclusive then oi.net_amount - oi.tax_amount else oi.net_amount end as ex_tax_net_amount,
             coalesce((select sum(ri.amount) from public.refund_items ri where ri.order_item_id = oi.id), 0)
               as refunded_amount
      from public.order_items oi
      join public.orders o on o.id = oi.order_id
      join public.products p on p.id = oi.product_id
      where o.store_id = any (v_stores) and o.status = 'completed'
        and o.business_date between p_from and p_to
    )
    select jsonb_build_object(
      'variants', coalesce((
        select jsonb_agg(v order by (v ->> 'net')::bigint desc, v ->> 'name')
        from (
          select jsonb_build_object(
                   'variant_id', l.variant_id,
                   'name', min(l.product_name || coalesce(' ' || nullif(l.variant_name, 'Default'), '')),
                   'sku', min(l.sku),
                   'category', (select c.name from public.categories c where c.id = min(l.category_id::text)::uuid),
                   'quantity', sum(l.quantity),
                   'refunded_quantity', sum(l.refunded_quantity),
                   'net', sum(l.net_amount),
                   'ex_tax_net', sum(l.ex_tax_net_amount),
                   'refunded', sum(l.refunded_amount),
                   'cost', sum(l.cost_amount),
                   'margin', sum(l.net_amount) - sum(l.cost_amount),
                   'ex_tax_margin', sum(l.ex_tax_net_amount) - sum(l.cost_amount)) as v
          from lines l
          group by l.variant_id
          order by sum(l.net_amount) desc, min(l.product_name)
          limit least(greatest(coalesce(p_limit, 100), 1), 1000)
        ) x), '[]'::jsonb),
      'variant_count', (select count(distinct variant_id) from lines),
      'categories', coalesce((
        select jsonb_agg(jsonb_build_object(
                 'category_id', x.category_id, 'name', coalesce(c.name, '-'),
                 'quantity', x.quantity, 'net', x.net, 'ex_tax_net', x.ex_tax_net,
                 'cost', x.cost, 'margin', x.net - x.cost, 'ex_tax_margin', x.ex_tax_net - x.cost)
               order by x.net desc, c.name)
        from (
          select l.category_id, sum(l.quantity) as quantity, sum(l.net_amount) as net,
                 sum(l.ex_tax_net_amount) as ex_tax_net, sum(l.cost_amount) as cost
          from lines l group by l.category_id
        ) x left join public.categories c on c.id = x.category_id), '[]'::jsonb),
      'totals', (
        select jsonb_build_object(
          'quantity', coalesce(sum(l.quantity), 0),
          'net', coalesce(sum(l.net_amount), 0),
          'ex_tax_net', coalesce(sum(l.ex_tax_net_amount), 0),
          'refunded', coalesce(sum(l.refunded_amount), 0),
          'cost', coalesce(sum(l.cost_amount), 0),
          'margin', coalesce(sum(l.net_amount) - sum(l.cost_amount), 0),
          'ex_tax_margin', coalesce(sum(l.ex_tax_net_amount) - sum(l.cost_amount), 0))
        from lines l)
    )
  );
end;
$$;

-- Medium #4: filter voids by store-local voided_at date.
create or replace function public.report_staff(p_store_id uuid, p_from date, p_to date)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_stores uuid[] := app.report_stores(p_store_id);
begin
  perform app.report_period(p_from, p_to);
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'employee_id', e.id, 'name', e.full_name,
             'orders', coalesce(s.orders, 0), 'grand', coalesce(s.grand, 0),
             'average', case when coalesce(s.orders, 0) = 0 then 0 else round(s.grand::numeric / s.orders) end,
             'discounts', coalesce(s.discounts, 0),
             'void_count', coalesce(v.n, 0), 'voids', coalesce(v.amount, 0),
             'refund_count', coalesce(r.n, 0), 'refunds', coalesce(r.amount, 0))
           order by coalesce(s.grand, 0) desc, e.full_name)
    from public.employees e
    left join (
      select o.cashier_id as id, count(*) as orders, sum(o.grand_total) as grand,
             sum(o.item_discount_total + o.bill_discount_total) as discounts
      from public.orders o
      where o.store_id = any (v_stores) and o.status = 'completed' and o.business_date between p_from and p_to
      group by o.cashier_id
    ) s on s.id = e.id
    left join (
      select o.voided_by as id, count(*) as n, sum(o.grand_total) as amount
      from public.orders o
      where o.store_id = any (v_stores) and o.status = 'voided'
        and app.store_local_date(o.store_id, o.voided_at) between p_from and p_to
      group by o.voided_by
    ) v on v.id = e.id
    left join (
      select rf.employee_id as id, count(*) as n, sum(rf.amount) as amount
      from public.refunds rf
      where rf.store_id = any (v_stores) and rf.business_date between p_from and p_to
      group by rf.employee_id
    ) r on r.id = e.id
    where s.id is not null or v.id is not null or r.id is not null), '[]'::jsonb);
end;
$$;

-- Medium #3: include non-taxable service charge in exempt; classify tax_rate_bps = 0 as exempt.
create or replace function public.report_tax(p_store_id uuid, p_from date, p_to date)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_stores uuid[] := app.report_stores(p_store_id);
begin
  perform app.report_period(p_from, p_to);
  return (
    with per_order as (
      select o.business_date, o.tax_total, o.tax_inclusive,
             case
               when o.tax_rate_bps = 0 then 0::bigint
               else coalesce((select sum(oi.net_amount) from public.order_items oi
                              where oi.order_id = o.id and oi.is_taxable), 0)
                    + case when o.service_charge_taxable then o.service_charge_total else 0 end
             end as base,
             case
               when o.tax_rate_bps = 0 then o.net_total + o.service_charge_total
               else coalesce((select sum(oi.net_amount) from public.order_items oi
                              where oi.order_id = o.id and not oi.is_taxable), 0)
                    + case when not o.service_charge_taxable then o.service_charge_total else 0 end
             end as exempt
      from public.orders o
      where o.store_id = any (v_stores) and o.status = 'completed' and o.business_date between p_from and p_to
    ),
    days as (
      select d::date as day,
             coalesce(sum(p.base), 0) as base,
             coalesce(sum(p.tax_total), 0) as tax,
             coalesce(sum(case when p.tax_inclusive then p.base - p.tax_total else p.base end), 0) as dpp,
             coalesce(sum(p.exempt), 0) as exempt
      from generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') d
      left join per_order p on p.business_date = d::date
      group by d
    )
    select jsonb_build_object(
      'by_day', jsonb_agg(jsonb_build_object('date', day, 'base', base, 'dpp', dpp, 'tax', tax, 'exempt', exempt)
                          order by day),
      'totals', jsonb_build_object('base', sum(base), 'dpp', sum(dpp), 'tax', sum(tax), 'exempt', sum(exempt)))
    from days
  );
end;
$$;

-- Medium #9: exclude inactive products and include zero-stock variants with reorder_point.
create or replace function public.report_stock_value(p_store_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_stores uuid[] := app.report_stores(p_store_id);
begin
  return (
    with rows as (
      select st.id as store_id, st.code as store_code, pv.id as variant_id,
             p.name || coalesce(' ' || nullif(pv.name, 'Default'), '') as name, pv.sku,
             coalesce(sl.quantity, 0)::numeric(14,3) as quantity, pv.cost,
             round(coalesce(sl.quantity, 0) * pv.cost)::bigint as value,
             s.reorder_point
      from public.stores st
      cross join public.product_variants pv
      join public.products p on p.id = pv.product_id
      left join public.stock_levels sl on sl.store_id = st.id and sl.variant_id = pv.id
      left join public.store_variant_settings s on s.store_id = st.id and s.variant_id = pv.id
      where st.id = any (v_stores)
        and p.is_active and p.track_stock and pv.is_active
        and (sl.variant_id is not null or s.reorder_point is not null)
    )
    select jsonb_build_object(
      'items', coalesce(jsonb_agg(jsonb_build_object(
                 'store_code', store_code, 'variant_id', variant_id, 'name', name, 'sku', sku,
                 'quantity', quantity, 'cost', cost, 'value', value) order by value desc, name), '[]'::jsonb),
      'totals', jsonb_build_object(
        'quantity', coalesce(sum(quantity), 0),
        'value', coalesce(sum(value) filter (where value > 0), 0),
        'negative_count', count(*) filter (where quantity < 0),
        'low_count', count(*) filter (where reorder_point is not null and quantity <= reorder_point)))
    from rows
  );
end;
$$;

-- Medium #6: resolve default today using store timezone rather than hardcoding Asia/Jakarta.
create or replace function public.dashboard_summary(p_store_id uuid, p_today date)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_stores uuid[] := app.report_stores(p_store_id);
  v_today date;
begin
  if p_today is not null then
    v_today := p_today;
  else
    select (now() at time zone s.timezone)::date into v_today
    from public.stores s
    where s.id = coalesce(p_store_id, v_stores[1]);
    v_today := coalesce(v_today, (now() at time zone 'Asia/Jakarta')::date);
  end if;

  return jsonb_build_object(
    'today', public.report_sales(p_store_id, v_today, v_today) -> 'totals',
    'yesterday', public.report_sales(p_store_id, v_today - 1, v_today - 1) -> 'totals',
    'last7', public.report_sales(p_store_id, v_today - 6, v_today) -> 'by_day',
    'top_products', coalesce((
      select jsonb_agg(v) from (
        select v from jsonb_array_elements(public.report_products(p_store_id, v_today, v_today, 5) -> 'variants') v
      ) x), '[]'::jsonb),
    'payments', public.report_payments(p_store_id, v_today, v_today) -> 'methods',
    'open_shifts', (select count(*) from public.shifts s where s.store_id = any (v_stores) and s.status = 'open'),
    'low_stock', (select count(*) from public.alerts a
                  where a.store_id = any (v_stores) and a.alert_type = 'LOW_STOCK' and a.status <> 'resolved'),
    'open_alerts', (select count(*) from public.alerts a
                    where a.store_id = any (v_stores) and a.alert_type <> 'LOW_STOCK' and a.status <> 'resolved'),
    'overdue_kasbon', (select coalesce(sum(r.amount - r.paid_amount), 0)
                       from public.receivables r
                       join public.stores s on s.id = r.store_id
                       where r.store_id = any (v_stores)
                         and r.status in ('open', 'partial')
                         and r.due_date < coalesce(p_today, (now() at time zone s.timezone)::date))
  );
end;
$$;

-- =============================================================================
-- 12. Payment Gateway Hardening (BUG-28..BUG-32, Medium #18, Low #5)
-- =============================================================================

-- Backfill qris_dynamic into store_payment_methods for any pre-existing stores.
insert into public.store_payment_methods (store_id, payment_method_id, sort_order)
select s.id, pm.id, pm.sort_order
from public.stores s
join public.payment_methods pm on pm.code = 'qris_dynamic' and pm.is_active
on conflict (store_id, payment_method_id) do nothing;

-- BUG-32 & Medium #18: check store_payment_methods.is_enabled, handle concurrent
-- retries with ON CONFLICT DO NOTHING, and verify payment_method_id on retry.
create or replace function public.gateway_charge_open(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := (p ->> 'id')::uuid;
  v_store uuid := (p ->> 'store_id')::uuid;
  v_order_id uuid := (p ->> 'order_id')::uuid;
  v_amount bigint := (p ->> 'amount')::bigint;
  v_method public.payment_methods%rowtype;
  c public.gateway_charges%rowtype;
begin
  if not app.is_device() then
    perform app.fail('permission_denied', 'only a paired terminal can take gateway payments');
  end if;
  perform app.assert_write_scope(v_store);
  if v_id is null or v_order_id is null then
    perform app.fail('invalid_input', 'id and order_id are required');
  end if;
  if v_amount is null or v_amount <= 0 then
    perform app.fail('invalid_input', 'amount must be positive');
  end if;
  select * into v_method from public.payment_methods
  where id = (p ->> 'payment_method_id')::uuid and is_active and gateway is not null;
  if not found then
    perform app.fail('payment_method_invalid', 'not an active gateway method');
  end if;
  if not exists (
    select 1 from public.store_payment_methods spm
    where spm.store_id = v_store and spm.payment_method_id = v_method.id and spm.is_enabled
  ) then
    perform app.fail('payment_method_invalid', 'this payment method is disabled for this store');
  end if;

  insert into public.gateway_charges (id, store_id, device_id, payment_method_id, order_id, order_number,
                                      amount, provider)
  values (v_id, v_store, app.current_device_id(), v_method.id, v_order_id,
          p ->> 'order_number', v_amount, v_method.gateway)
  on conflict (id) do nothing;

  select * into c from public.gateway_charges where id = v_id;
  if c.store_id <> v_store or c.amount <> v_amount
     or c.order_id <> v_order_id or c.payment_method_id <> v_method.id then
    perform app.fail('invalid_input', 'this charge id is already used for another payment');
  end if;

  return jsonb_build_object('id', c.id, 'status', c.status, 'amount', c.amount, 'provider', c.provider,
                            'provider_ref', c.provider_ref, 'qr_string', c.qr_string, 'expires_at', c.expires_at);
end;
$$;

-- BUG-32: only attach while status = 'pending' so late attaches never overwrite
-- cancelled or paid charges.
create or replace function public.gateway_charge_attach(
  p_id uuid,
  p_provider_ref text,
  p_qr_string text,
  p_expires_at timestamptz,
  p_raw jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  c public.gateway_charges%rowtype;
begin
  update public.gateway_charges
     set provider_ref = coalesce(p_provider_ref, provider_ref),
         qr_string = coalesce(p_qr_string, qr_string),
         expires_at = coalesce(p_expires_at, expires_at),
         raw = raw || jsonb_build_object('charge', coalesce(p_raw, '{}'::jsonb)),
         updated_at = now()
   where id = p_id and status = 'pending'
  returning * into c;
  if not found then
    select * into c from public.gateway_charges where id = p_id;
    if not found then
      perform app.fail('charge_not_found');
    end if;
  end if;
  return jsonb_build_object('id', c.id, 'status', c.status, 'amount', c.amount, 'provider_ref', c.provider_ref,
                            'qr_string', c.qr_string, 'expires_at', c.expires_at);
end;
$$;

-- BUG-29 & BUG-30: require non-null p_gross_amount when settling as 'paid'.
create or replace function public.gateway_charge_settle(
  p_id uuid,
  p_status text,
  p_gross_amount bigint default null,
  p_transaction_id text default null,
  p_raw jsonb default '{}'::jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  c public.gateway_charges%rowtype;
  v_changed boolean := false;
begin
  if p_status not in ('pending', 'paid', 'failed', 'expired', 'cancelled') then
    perform app.fail('invalid_input', 'unknown status ' || coalesce(p_status, 'null'));
  end if;
  if p_status = 'paid' and p_gross_amount is null then
    perform app.fail('invalid_amount', 'gross_amount is required to settle a paid charge');
  end if;
  select * into c from public.gateway_charges where id = p_id for update;
  if not found then
    perform app.fail('charge_not_found');
  end if;
  if p_gross_amount is not null and p_gross_amount <> c.amount then
    perform app.fail('amount_mismatch', format('charge is %s, gateway reported %s', c.amount, p_gross_amount));
  end if;

  if c.status <> 'paid' and p_status <> 'pending' and p_status <> c.status then
    v_changed := true;
    update public.gateway_charges
       set status = p_status,
           paid_at = case when p_status = 'paid' then now() end,
           provider_ref = coalesce(p_transaction_id, provider_ref),
           raw = raw || jsonb_build_object(p_status, coalesce(p_raw, '{}'::jsonb)),
           updated_at = now()
     where id = c.id
    returning * into c;
    insert into public.audit_log (store_id, device_id, action, entity_type, entity_id, details)
    values (c.store_id, c.device_id, 'payment.gateway_' || p_status, 'gateway_charge', c.id,
            jsonb_build_object('amount', c.amount, 'order_number', c.order_number,
                               'provider_ref', c.provider_ref));
  end if;
  return jsonb_build_object('id', c.id, 'status', c.status, 'changed', v_changed, 'amount', c.amount,
                            'provider_ref', c.provider_ref, 'paid_at', c.paid_at);
end;
$$;

-- BUG-28: device-only cancel authorization for qris-cancel Edge Function.
create or replace function public.gateway_charge_cancel_authorize(p_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  c public.gateway_charges%rowtype;
begin
  if auth.role() <> 'service_role' and not app.is_device() then
    perform app.fail('permission_denied', 'only a paired terminal can cancel gateway charges');
  end if;
  select * into c from public.gateway_charges where id = p_id;
  if not found or (auth.role() <> 'service_role' and c.store_id <> app.current_device_store_id()) then
    perform app.fail('charge_not_found');
  end if;
  return jsonb_build_object('id', c.id, 'status', c.status, 'amount', c.amount, 'provider', c.provider,
                            'provider_ref', c.provider_ref, 'qr_string', c.qr_string,
                            'expires_at', c.expires_at, 'paid_at', c.paid_at);
end;
$$;

-- BUG-29: persistent audit logger for gateway amount mismatches (runs outside
-- the rolled-back gateway_charge_settle transaction).
create or replace function public.gateway_charge_log_mismatch(
  p_id uuid,
  p_reported bigint,
  p_status text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  c public.gateway_charges%rowtype;
begin
  select * into c from public.gateway_charges where id = p_id;
  if not found then
    perform app.fail('charge_not_found');
  end if;
  insert into public.audit_log (store_id, device_id, action, entity_type, entity_id, details)
  values (c.store_id, c.device_id, 'payment.gateway_mismatch', 'gateway_charge', c.id,
          jsonb_build_object('expected', c.amount, 'reported', p_reported, 'status', p_status));
end;
$$;

-- Low #5: validate period with app.report_period.
create or replace function public.gateway_charge_list(p_store_id uuid, p_from date, p_to date)
returns table (
  charge_id uuid,
  store_id uuid,
  store_code text,
  order_number text,
  amount bigint,
  status text,
  provider_ref text,
  created_at timestamptz,
  paid_at timestamptz,
  matched boolean
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_allowed uuid[] := app.store_ids_with(array['reports.view'], false);
begin
  perform app.report_period(p_from, p_to);
  if p_store_id is not null and not (p_store_id = any (v_allowed)) then
    perform app.fail('permission_denied', 'reports.view is required for this store');
  end if;
  return query
  select c.id, c.store_id, s.code, c.order_number, c.amount, c.status, c.provider_ref, c.created_at, c.paid_at,
         exists (select 1 from public.payments pay where pay.id = c.id)
  from public.gateway_charges c
  join public.stores s on s.id = c.store_id
  where c.store_id = any (v_allowed)
    and (p_store_id is null or c.store_id = p_store_id)
    and (c.created_at at time zone s.timezone)::date between p_from and p_to
  order by c.created_at desc
  limit 500;
end;
$$;

-- BUG-31: bind gateway payments strictly to order_id, payment_method_id, store_id,
-- amount, and provider; cover order_id and store_id in the UPDATE trigger.
create or replace function app.check_gateway_payment()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_gateway text;
  c public.gateway_charges%rowtype;
begin
  select pm.gateway into v_gateway from public.payment_methods pm where pm.id = new.payment_method_id;
  if v_gateway is null and new.provider is null then
    return new;
  end if;
  select * into c from public.gateway_charges g where g.id = new.id;
  if not found
     or c.status <> 'paid'
     or c.amount <> new.amount
     or c.store_id <> new.store_id
     or c.order_id <> new.order_id
     or c.payment_method_id <> new.payment_method_id
     or (v_gateway is not null and v_gateway <> c.provider) then
    perform app.fail('gateway_unconfirmed',
                     format('payment %s has no paid gateway charge for %s', new.id, new.amount));
  end if;
  new.provider := c.provider;
  new.provider_ref := c.provider_ref;
  new.status := 'paid';
  new.paid_at := coalesce(c.paid_at, new.paid_at);
  return new;
end;
$$;

drop trigger if exists payments_gateway_check on public.payments;
create trigger payments_gateway_check
before insert or update of order_id, store_id, amount, status, provider, provider_ref, payment_method_id
on public.payments
for each row execute function app.check_gateway_payment();

-- =============================================================================
-- 13. Function Privileges (BUG-20 & Gateway RPC Grants)
-- =============================================================================

-- Gateway RPC grants.
revoke execute on function
  public.gateway_charge_open(jsonb),
  public.gateway_charge_status(uuid),
  public.gateway_charge_cancel_authorize(uuid),
  public.gateway_charge_list(uuid, date, date),
  public.gateway_charge_attach(uuid, text, text, timestamptz, jsonb),
  public.gateway_charge_settle(uuid, text, bigint, text, jsonb),
  public.gateway_charge_log_mismatch(uuid, bigint, text)
from public, anon, authenticated;

grant execute on function
  public.gateway_charge_open(jsonb),
  public.gateway_charge_status(uuid),
  public.gateway_charge_cancel_authorize(uuid),
  public.gateway_charge_list(uuid, date, date)
to authenticated, service_role;

grant execute on function
  public.gateway_charge_attach(uuid, text, text, timestamptz, jsonb),
  public.gateway_charge_settle(uuid, text, bigint, text, jsonb),
  public.gateway_charge_log_mismatch(uuid, bigint, text)
to service_role;

-- BUG-20: revoke EXECUTE on all internal app.* functions from authenticated,
-- granting EXECUTE ONLY on the read-only RLS/CHECK helpers and scoped helpers
-- actually invoked by authenticated queries/constraints.
revoke execute on all functions in schema app from public, anon, authenticated;
grant execute on all functions in schema app to service_role;

grant execute on function
  app.is_member(),
  app.is_owner(),
  app.is_device(),
  app.current_employee_id(),
  app.current_device_id(),
  app.current_device_store_id(),
  app.has_permission(text),
  app.has_any_permission(text[]),
  app.store_ids_with(text[], boolean),
  app.can_see_employee(uuid),
  app.can_manage_employee(uuid, uuid),
  app.shift_expected_cash(uuid),
  app.is_positive_int(jsonb),
  app.promo_scope_valid(jsonb),
  app.promo_discount_valid(jsonb),
  app.promotion_rules_valid(text, jsonb),
  app.fail(text, text)
to authenticated;
