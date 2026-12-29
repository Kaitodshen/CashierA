-- =============================================================================
-- CashierA Security Hardening Part 2
-- -----------------------------------------------------------------------------
-- Completes remaining policy-hardening items from the defensive security audit:
--   - HIGH-6: Enforce 6-digit PINs (bcrypt cost 12) and omit all_stores Owners'
--             offline pin_hash from branch device_staff() unless explicitly
--             assigned to that store in public.employee_stores.
--   - HIGH-9: Enforce dual-control (independent_approval) on post-print order
--             voids and no-sale cash drawer openings whenever another active
--             authorized colleague exists at the store.
-- =============================================================================

-- HIGH-6: Require exact 6-digit PINs and bcrypt cost 12.
create or replace function public.set_employee_pin(p_employee_id uuid, p_pin text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := app.current_employee_id();
begin
  if v_actor is null then
    perform app.fail('permission_denied', 'sign in as staff to set PINs');
  end if;
  if v_actor <> p_employee_id and not app.can_manage_employee(v_actor, p_employee_id) then
    perform app.fail('permission_denied', 'you cannot manage this employee');
  end if;
  if p_pin is null or p_pin !~ '^[0-9]{6}$' then
    perform app.fail('invalid_pin', 'PIN must be 6 digits');
  end if;
  if p_pin ~ '^(.)\1+$'
     or p_pin ~ '^([0-9]{2})\1+$'
     or p_pin ~ '^([0-9]{3})\1$'
     or p_pin ~ '^([0-9])\1([0-9])\2([0-9])\3$'
     or '0123456789' like '%' || p_pin || '%'
     or '9876543210' like '%' || p_pin || '%'
     or p_pin in ('000001', '100000', '123321', '112211', '258025', '085208', '137913', '202420', '202520', '202620') then
    perform app.fail('weak_pin', 'choose a PIN that is not a repeated digit, pair or simple sequence');
  end if;

  insert into public.employee_pins (employee_id, pin_hash)
  values (p_employee_id, extensions.crypt(p_pin, extensions.gen_salt('bf', 12)))
  on conflict (employee_id) do update
    set pin_hash = excluded.pin_hash, failed_attempts = 0, locked_until = null, updated_at = now();

  insert into public.audit_log (actor_employee_id, action, entity_type, entity_id)
  values (v_actor, 'employee.pin_set', 'employee', p_employee_id);
end;
$$;

-- HIGH-6: Do not broadcast all_stores owners' offline pin_hash to unassigned
-- branch terminals. Owners still appear in the roster and can verify online
-- via verify_employee_pin, or opt a specific branch in via employee_stores.
create or replace function public.device_staff()
returns table (
  employee_id uuid,
  full_name text,
  role_code text,
  permissions text[],
  pin_hash text,
  is_active boolean
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_store uuid := app.current_device_store_id();
begin
  if v_store is null then
    perform app.fail('device_required', 'only paired terminals can download the staff roster');
  end if;
  return query
    select e.id,
           e.full_name,
           r.code,
           case when r.code = 'owner'
                then (select array_agg(p.code order by p.code) from public.permissions p)
                else coalesce((select array_agg(rp.permission_code order by rp.permission_code)
                               from public.role_permissions rp where rp.role_id = r.id), '{}'::text[])
           end,
           case when exists (
                  select 1 from public.employee_stores es
                  where es.employee_id = e.id and es.store_id = v_store)
                then ep.pin_hash
                else null
           end,
           e.is_active
    from public.employees e
    join public.roles r on r.id = e.role_id
    left join public.employee_pins ep on ep.employee_id = e.id
    where e.is_active
      and (r.scope = 'all_stores'
           or exists (select 1 from public.employee_stores es
                      where es.employee_id = e.id and es.store_id = v_store))
    order by e.full_name;
end;
$$;

-- HIGH-9: Check whether another active employee assigned to this store holds
-- p_permission (enforcing dual-control when multi-staff, without deadlocking
-- solo-manager shifts where no second authorized colleague is assigned).
create or replace function app.has_other_approver(
  p_store_id uuid,
  p_actor_id uuid,
  p_permission text
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from public.employees e
    join public.roles r on r.id = e.role_id
    join public.employee_stores es on es.employee_id = e.id and es.store_id = p_store_id
    where e.is_active
      and e.id <> p_actor_id
      and (
        r.code = 'owner'
        or exists (
          select 1 from public.role_permissions rp
          where rp.role_id = r.id and rp.permission_code = p_permission
        )
      )
  );
$$;

-- HIGH-9: Enforce independent_approval on post-print order voids when another
-- active authorized employee is assigned to the store.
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
  v_target_shift uuid;
  v_voided_at timestamptz := coalesce((p ->> 'voided_at')::timestamptz, now());
  v_printed_at timestamptz := (p ->> 'receipt_printed_at')::timestamptz;
  v_printed boolean;
begin
  perform app.assert_valid_timestamp(v_voided_at, 'voided_at');
  perform app.assert_valid_timestamp(v_printed_at, 'receipt_printed_at');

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
  if v_voided_at < o.completed_at then
    perform app.fail('invalid_timestamp', 'voided_at cannot precede order completion');
  end if;
  v_printed := o.receipt_printed_at is not null or v_printed_at is not null;
  if v_printed then
    perform app.assert_approver(v_approver, o.store_id, 'pos.void_after_print');
    if v_approver = v_by and app.has_other_approver(o.store_id, v_by, 'pos.void_after_print') then
      perform app.fail('independent_approval', 'another authorized employee must approve a post-print void');
    end if;
  end if;
  if coalesce(length(trim(p ->> 'reason')), 0) < 3 then
    perform app.fail('invalid_input', 'a void reason is required');
  end if;

  v_target_shift := coalesce(v_shift, o.shift_id);
  if v_target_shift is not null then
    select * into v_shift_row from public.shifts s where s.id = v_target_shift for update;
    if not found or v_shift_row.store_id <> o.store_id then
      perform app.fail('shift_invalid', 'shift not found in this store');
    end if;
    if app.is_device() and not app.is_own_or_retired_device(v_shift_row.device_id) then
      perform app.fail('shift_other_device', 'the shift belongs to another terminal');
    end if;
  end if;

  update public.orders
     set status = 'voided',
         voided_at = v_voided_at,
         voided_by = v_by,
         void_approved_by = v_approver,
         void_reason = trim(p ->> 'reason'),
         voided_shift_id = v_target_shift,
         receipt_printed_at = coalesce(o.receipt_printed_at, v_printed_at)
   where id = o.id;

  if v_target_shift is not null and v_shift_row.status = 'closed' then
    perform app.recompute_closed_shift(v_target_shift);
    insert into public.alerts (store_id, alert_type, severity, reference_type, reference_id, message, details)
    values (o.store_id, 'LATE_SYNC', 'warning', 'order', o.id,
            format('Order %s was voided against a closed shift; shift cash was recomputed', o.order_number),
            jsonb_build_object('shift_id', v_target_shift, 'voided_by', v_by));
  end if;

  insert into public.audit_log (occurred_at, store_id, device_id, actor_employee_id, approver_employee_id, action, entity_type, entity_id, details)
  values (least(v_voided_at, now()), o.store_id, app.current_device_id(), v_by, v_approver,
          'order.voided', 'order', o.id,
          jsonb_build_object('reason', trim(p ->> 'reason'), 'order_number', o.order_number,
                             'grand_total', o.grand_total, 'printed', v_printed));

  return jsonb_build_object('order_id', o.id, 'status', 'voided');
end;
$$;

-- HIGH-9: Enforce independent_approval on pos.drawer_open_no_sale when another
-- active authorized employee is assigned to the store.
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
  v_occurred_at timestamptz := coalesce((p ->> 'occurred_at')::timestamptz, now());
begin
  perform app.assert_valid_timestamp(v_occurred_at, 'occurred_at');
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
    if v_approver = v_actor and app.has_other_approver(v_store, v_actor, 'pos.open_drawer') then
      perform app.fail('independent_approval', 'another authorized employee must approve opening the drawer without a sale');
    end if;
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
  values (v_id, least(v_occurred_at, now()), v_store, app.current_device_id(), v_actor,
          v_approver, v_action, p ->> 'entity_type', (p ->> 'entity_id')::uuid,
          coalesce(p -> 'details', '{}'::jsonb))
  on conflict (id) do nothing;

  return jsonb_build_object('audit_id', v_id);
end;
$$;
