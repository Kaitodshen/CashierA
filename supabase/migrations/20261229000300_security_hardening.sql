-- =============================================================================
-- CashierA · 20261229000300 · Security & Integrity Hardening
--
-- Addresses Phase 1 security audit findings (C-1, C-2, H-1..H-6, M-1..M-4,
-- M-6, M-7, L-1..L-3) without altering historical migrations.
-- Every SECURITY DEFINER function pins `set search_path = ''`.
-- =============================================================================

-- =============================================================================
-- 1. Identity, Employee Auth Binding & Deactivation Tracking (H-2, H-4)
-- =============================================================================

alter table public.employees
  add column if not exists deactivated_at timestamptz;

update public.employees
   set deactivated_at = updated_at
 where not is_active and deactivated_at is null;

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
  if tg_op = 'INSERT' then
    if not new.is_active then
      new.deactivated_at := coalesce(new.deactivated_at, now());
    else
      new.deactivated_at := null;
    end if;
  elsif tg_op = 'UPDATE' then
    if old.is_active and not new.is_active then
      new.deactivated_at := now();
    elsif not old.is_active and new.is_active then
      new.deactivated_at := null;
    end if;
  end if;

  if new.auth_user_id is not null then
    if exists (select 1 from public.devices d where d.auth_user_id = new.auth_user_id) then
      perform app.fail('auth_user_is_device', 'a terminal sign-in cannot be linked to an employee');
    end if;
    if exists (select 1 from auth.users u where u.id = new.auth_user_id and coalesce(u.is_anonymous, false)) then
      perform app.fail('auth_user_is_anonymous', 'an anonymous sign-in cannot be linked to an employee');
    end if;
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

  -- H-2: Block non-owners from binding auth_user_id on INSERT as well as UPDATE.
  if ((tg_op = 'INSERT' and new.auth_user_id is not null)
      or (tg_op = 'UPDATE' and new.auth_user_id is distinct from old.auth_user_id))
     and not v_is_owner then
    perform app.fail('owner_only', 'only an owner can set or change an employee sign-in');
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

-- H-2: Atomic employee + store assignment creation to eliminate the cross-store
-- unassigned-employee capture window.
create or replace function public.create_employee(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := app.current_employee_id();
  v_is_owner boolean := app.is_owner();
  v_allowed uuid[] := app.store_ids_with(array['employee.manage'], false);
  v_id uuid := coalesce((p ->> 'id')::uuid, gen_random_uuid());
  v_role_id uuid := (p ->> 'role_id')::uuid;
  v_scope text;
  v_stores uuid[];
  v_store uuid;
begin
  if v_actor is null or not app.has_permission('employee.manage') then
    perform app.fail('permission_denied', 'employee.manage is required');
  end if;
  if coalesce(length(trim(p ->> 'full_name')), 0) = 0 or v_role_id is null then
    perform app.fail('invalid_input', 'full_name and role_id are required');
  end if;
  select r.scope into v_scope from public.roles r where r.id = v_role_id;
  if not found then
    perform app.fail('invalid_input', 'unknown role_id');
  end if;

  select coalesce(array_agg(distinct x.value::uuid), '{}') into v_stores
  from jsonb_array_elements_text(
    case when jsonb_typeof(p -> 'store_ids') = 'array' then p -> 'store_ids' else '[]'::jsonb end
  ) x(value);

  if not v_is_owner and v_scope <> 'all_stores' and cardinality(v_stores) = 0 then
    perform app.fail('invalid_input', 'assign at least one store');
  end if;
  foreach v_store in array v_stores loop
    if not (v_store = any (v_allowed)) then
      perform app.fail('store_forbidden', 'you cannot assign employees to this store');
    end if;
  end loop;

  insert into public.employees (id, role_id, full_name, email, phone)
  values (v_id, v_role_id, trim(p ->> 'full_name'), nullif(lower(trim(p ->> 'email')), ''),
          nullif(trim(p ->> 'phone'), ''));

  insert into public.employee_stores (employee_id, store_id)
  select v_id, s from unnest(v_stores) s
  on conflict do nothing;

  return jsonb_build_object('employee_id', v_id, 'store_count', cardinality(v_stores));
end;
$$;
revoke execute on function public.create_employee(jsonb) from public, anon;
grant execute on function public.create_employee(jsonb) to authenticated, service_role;

-- =============================================================================
-- 2. PIN Hygiene Hardening (H-6)
-- =============================================================================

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
  if p_pin is null or p_pin !~ '^[0-9]{4,6}$' then
    perform app.fail('invalid_pin', 'PIN must be 4 to 6 digits');
  end if;
  if p_pin ~ '^(.)\1+$'
     or p_pin ~ '^([0-9]{2})\1+$'
     or p_pin ~ '^([0-9]{3})\1$'
     or p_pin ~ '^([0-9])\1([0-9])\2(?:([0-9])\3)?$'
     or '0123456789' like '%' || p_pin || '%'
     or '9876543210' like '%' || p_pin || '%'
     or p_pin in ('0001', '1000', '2580', '0852', '1379', '1990', '2000', '2024', '2025', '2026') then
    perform app.fail('weak_pin', 'choose a PIN that is not a repeated digit, pair or simple sequence');
  end if;

  insert into public.employee_pins (employee_id, pin_hash)
  values (p_employee_id, extensions.crypt(p_pin, extensions.gen_salt('bf', 10)))
  on conflict (employee_id) do update
    set pin_hash = excluded.pin_hash, failed_attempts = 0, locked_until = null, updated_at = now();

  insert into public.audit_log (
    store_id, actor_employee_id, action, entity_type, entity_id
  ) values (
    (select min(es.store_id::text)::uuid from public.employee_stores es where es.employee_id = p_employee_id),
    v_actor, 'employee.pin_set', 'employee', p_employee_id
  );
end;
$$;

-- =============================================================================
-- 3. Pairing Hygiene & retire_previous_device Hardening (H-1, L-3)
-- =============================================================================

alter table public.device_pairing_codes
  add column if not exists replaces_device_id uuid references public.devices (id);

alter table public.devices
  add column if not exists replaces_device_id uuid references public.devices (id),
  add column if not exists retired_device_id uuid references public.devices (id),
  add column if not exists replaced_by_device_id uuid references public.devices (id);

drop function if exists public.create_device_pairing_code(uuid, text);
create or replace function public.create_device_pairing_code(
  p_store_id uuid,
  p_device_name text,
  p_replaces_device_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  c_alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  v_employee uuid := app.current_employee_id();
  v_bytes bytea := extensions.gen_random_bytes(8);
  v_code text := '';
  v_expires timestamptz := now() + interval '15 minutes';
  i integer;
begin
  if v_employee is null or not app.employee_can(v_employee, p_store_id, 'device.manage') then
    perform app.fail('permission_denied', 'device.manage is required for this store');
  end if;
  if not exists (select 1 from public.stores s where s.id = p_store_id and s.is_active) then
    perform app.fail('invalid_input', 'store is not active');
  end if;
  if coalesce(length(trim(p_device_name)), 0) = 0 then
    perform app.fail('invalid_input', 'device name is required');
  end if;
  if p_replaces_device_id is not null and not exists (
    select 1 from public.devices d where d.id = p_replaces_device_id and d.store_id = p_store_id
  ) then
    perform app.fail('device_not_found', 'replaces_device_id does not belong to this store');
  end if;

  if (select count(*) from public.device_pairing_codes pc
      where pc.store_id = p_store_id and pc.used_at is null and pc.expires_at > now()) >= 10 then
    perform app.fail('rate_limited', 'too many active pairing codes for this store');
  end if;

  for i in 0..7 loop
    v_code := v_code || substr(c_alphabet, (get_byte(v_bytes, i) % 32) + 1, 1);
  end loop;

  insert into public.device_pairing_codes (code_hash, store_id, device_name, created_by, expires_at, replaces_device_id)
  values (encode(extensions.digest(v_code, 'sha256'), 'hex'), p_store_id, trim(p_device_name),
          v_employee, v_expires, p_replaces_device_id);

  insert into public.audit_log (store_id, actor_employee_id, action, entity_type, details)
  values (p_store_id, v_employee, 'device.pairing_code_created', 'store',
          jsonb_build_object('device_name', trim(p_device_name), 'expires_at', v_expires,
                             'replaces_device_id', p_replaces_device_id));

  return jsonb_build_object('code', v_code, 'expires_at', v_expires);
end;
$$;
revoke execute on function public.create_device_pairing_code(uuid, text, uuid) from public, anon;
grant execute on function public.create_device_pairing_code(uuid, text, uuid) to authenticated, service_role;

create or replace function public.pair_device(p_code text, p_platform text default null, p_app_version text default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := auth.uid();
  v_pc public.device_pairing_codes%rowtype;
  v_next integer;
  v_device public.devices%rowtype;
begin
  if v_uid is null then
    perform app.fail('not_authenticated', 'sign in (anonymously) before pairing');
  end if;
  if exists (select 1 from public.employees e where e.auth_user_id = v_uid) then
    perform app.fail('pairing_not_allowed', 'staff accounts cannot be paired as terminals');
  end if;
  if exists (select 1 from public.devices d where d.auth_user_id = v_uid) then
    perform app.fail('already_paired', 'this sign-in is already a terminal');
  end if;

  select * into v_pc
  from public.device_pairing_codes pc
  where pc.code_hash = encode(extensions.digest(upper(trim(coalesce(p_code, ''))), 'sha256'), 'hex')
  for update;

  if not found or v_pc.used_at is not null or v_pc.expires_at < now() then
    perform app.fail('pairing_code_invalid', 'the code is wrong, expired or already used');
  end if;
  if not exists (select 1 from public.stores s where s.id = v_pc.store_id and s.is_active)
     or not app.employee_can(v_pc.created_by, v_pc.store_id, 'device.manage') then
    perform app.fail('pairing_code_invalid', 'the pairing code is no longer valid');
  end if;

  perform 1 from public.stores s where s.id = v_pc.store_id for update;
  select coalesce(max(substr(d.code, 2)::integer), 0) + 1 into v_next
  from public.devices d where d.store_id = v_pc.store_id;

  insert into public.devices (store_id, auth_user_id, code, name, platform, app_version,
                              paired_by, last_seen_at, replaces_device_id)
  values (v_pc.store_id, v_uid, 'T' || v_next, v_pc.device_name, p_platform, p_app_version,
          v_pc.created_by, now(), v_pc.replaces_device_id)
  returning * into v_device;

  update public.device_pairing_codes set used_at = now(), device_id = v_device.id where id = v_pc.id;

  insert into public.audit_log (store_id, device_id, actor_employee_id, action, entity_type, entity_id, details)
  values (v_device.store_id, v_device.id, v_pc.created_by, 'device.paired', 'device', v_device.id,
          jsonb_build_object('name', v_device.name, 'platform', p_platform, 'app_version', p_app_version,
                             'replaces_device_id', v_pc.replaces_device_id));

  return jsonb_build_object('device_id', v_device.id, 'device_code', v_device.code,
                            'store_id', v_device.store_id, 'name', v_device.name);
end;
$$;

-- H-1: Restrict retire_previous_device to at most 1 device, enforce explicit
-- replaces_device_id when set, block retiring terminals active after pairing,
-- and isolate retired device ownership to the replacing device.
create or replace function public.retire_previous_device(p_device_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_new public.devices%rowtype;
  v_old public.devices%rowtype;
begin
  select * into v_new from public.devices where id = app.current_device_id() for update;
  if not found or v_new.paired_at < now() - interval '15 minutes' then
    perform app.fail('permission_denied', 'only a terminal that was just paired can retire its earlier self');
  end if;
  if v_new.replaces_device_id is not null and v_new.replaces_device_id <> p_device_id then
    perform app.fail('permission_denied', 'this pairing code only authorizes retiring its designated device');
  end if;
  if v_new.retired_device_id is not null and v_new.retired_device_id <> p_device_id then
    perform app.fail('permission_denied', 'this terminal has already retired its previous registration');
  end if;

  select * into v_old from public.devices where id = p_device_id for update;
  if not found or v_old.store_id <> v_new.store_id or v_old.id = v_new.id then
    perform app.fail('device_not_found');
  end if;
  if not v_old.is_active then
    return;
  end if;
  if v_new.replaces_device_id is null then
    if v_old.paired_at > v_new.paired_at then
      perform app.fail('permission_denied', 'cannot retire a terminal paired after this one');
    end if;
    if v_old.last_seen_at is not null and v_old.last_seen_at > v_new.paired_at then
      perform app.fail('permission_denied', 'cannot retire a terminal that is still actively syncing');
    end if;
  end if;

  update public.devices
     set is_active = false,
         revoked_at = now(),
         revoked_by = case when v_new.replaces_device_id = v_old.id then v_new.paired_by else null end,
         replaced_by_device_id = v_new.id
   where id = v_old.id;

  update public.devices
     set retired_device_id = v_old.id
   where id = v_new.id;

  insert into public.audit_log (store_id, device_id, actor_employee_id, action, entity_type, entity_id, details)
  values (v_old.store_id, v_new.id,
          case when v_new.replaces_device_id = v_old.id then v_new.paired_by else null end,
          'device.replaced', 'device', v_old.id,
          jsonb_build_object('code', v_old.code, 'new_code', v_new.code, 'new_device_id', v_new.id,
                             'paired_by', v_new.paired_by,
                             'authorized_replacement', v_new.replaces_device_id = v_old.id));
end;
$$;

create or replace function app.is_own_or_retired_device(p_device_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.devices d
    where d.id = p_device_id
      and (d.id = app.current_device_id()
           or (not d.is_active
               and d.store_id = app.current_device_store_id()
               and (d.replaced_by_device_id is null
                    or d.replaced_by_device_id = app.current_device_id()))))
$$;

-- =============================================================================
-- 4. Bounded Deactivated-Staff Grace (H-4) & Timestamp Guard (M-3)
-- =============================================================================

create or replace function app.assert_valid_timestamp(p_ts timestamptz, p_label text default 'timestamp')
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if p_ts is not null and p_ts > now() + interval '15 minutes' then
    perform app.fail('invalid_timestamp', p_label || ' cannot be in the future');
  end if;
end;
$$;
revoke execute on function app.assert_valid_timestamp(timestamptz, text) from public, anon, authenticated;
grant execute on function app.assert_valid_timestamp(timestamptz, text) to service_role;

-- H-4: Deactivated-staff grace applies ONLY during offline device sync of
-- completed sales and petty cash, bounded by deactivated_at (<= 30 days ago
-- and event timestamp <= deactivated_at + 1 hour). High-risk actions (voids,
-- refunds, shift open, drawer open) always require active staff.
create or replace function app.staff_can(p_employee_id uuid, p_store_id uuid, p_permission text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select app.employee_can(p_employee_id, p_store_id, p_permission)
      or (coalesce(current_setting('app.in_sync', true), '') = '1'
          and app.is_device()
          and exists (
            select 1
            from public.employees e
            join public.roles r on r.id = e.role_id
            where e.id = p_employee_id
              and not e.is_active
              and coalesce(e.deactivated_at, e.updated_at) >= now() - interval '30 days'
              and coalesce(nullif(current_setting('app.sync_event_at', true), '')::timestamptz, now())
                  <= coalesce(e.deactivated_at, e.updated_at) + interval '1 hour'
              and (r.scope = 'all_stores'
                   or exists (select 1 from public.employee_stores es
                              where es.employee_id = e.id and es.store_id = p_store_id))
              and (r.code = 'owner'
                   or exists (select 1 from public.role_permissions rp
                              where rp.role_id = r.id and rp.permission_code = p_permission))))
$$;

-- =============================================================================
-- 5. Settings History Extension & Promotion/Pricing/Voucher/Discount Hardening
--    (C-1, C-2, M-1, M-3, M-6)
-- =============================================================================

alter table app.settings_history drop constraint settings_history_source_check;
alter table app.settings_history add constraint settings_history_source_check check (source in (
  'business_profile', 'store_settings', 'vouchers', 'promotions',
  'products', 'product_variants', 'store_variant_settings', 'modifiers'));

create or replace function app.keep_old_settings()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_row_id text;
begin
  if tg_nargs = 2 then
    v_row_id := (to_jsonb(old) ->> tg_argv[0]) || ':' || (to_jsonb(old) ->> tg_argv[1]);
  else
    v_row_id := to_jsonb(old) ->> tg_argv[0];
  end if;
  insert into app.settings_history (source, row_id, old_row)
  values (tg_table_name, v_row_id, to_jsonb(old));
  return null;
end;
$$;

drop trigger if exists store_settings_keep_old on public.store_settings;
create trigger store_settings_keep_old
  after update on public.store_settings
  for each row
  when ((old.discount_approval_bps, old.tax_enabled, old.tax_rate_bps, old.tax_inclusive,
         old.service_charge_enabled, old.service_charge_bps, old.service_charge_taxable,
         old.rounding_mode, old.rounding_unit)
        is distinct from
        (new.discount_approval_bps, new.tax_enabled, new.tax_rate_bps, new.tax_inclusive,
         new.service_charge_enabled, new.service_charge_bps, new.service_charge_taxable,
         new.rounding_mode, new.rounding_unit))
  execute function app.keep_old_settings('store_id');

drop trigger if exists promotions_keep_old on public.promotions;
create trigger promotions_keep_old
  after update on public.promotions
  for each row
  when ((old.promo_type, old.rules, old.starts_at, old.ends_at, old.days_of_week, old.start_time, old.end_time)
        is distinct from
        (new.promo_type, new.rules, new.starts_at, new.ends_at, new.days_of_week, new.start_time, new.end_time))
  execute function app.keep_old_settings('id');

drop trigger if exists products_keep_old on public.products;
create trigger products_keep_old
  after update on public.products
  for each row
  when (old.is_taxable is distinct from new.is_taxable)
  execute function app.keep_old_settings('id');

drop trigger if exists product_variants_keep_old on public.product_variants;
create trigger product_variants_keep_old
  after update on public.product_variants
  for each row
  when ((old.price, old.cost) is distinct from (new.price, new.cost))
  execute function app.keep_old_settings('id');

drop trigger if exists store_variant_settings_keep_old on public.store_variant_settings;
create trigger store_variant_settings_keep_old
  after update or delete on public.store_variant_settings
  for each row
  execute function app.keep_old_settings('store_id', 'variant_id');

drop trigger if exists modifiers_keep_old on public.modifiers;
create trigger modifiers_keep_old
  after update on public.modifiers
  for each row
  when (old.price_delta is distinct from new.price_delta)
  execute function app.keep_old_settings('id');

-- C-1: Prevent stacking the same voucher multiple times on one order or on item lines.
create unique index if not exists order_discounts_order_voucher_key
  on public.order_discounts (order_id, voucher_id)
  where voucher_id is not null;

alter table public.order_discounts
  drop constraint if exists order_discounts_voucher_bill_chk;
alter table public.order_discounts
  add constraint order_discounts_voucher_bill_chk
  check (source <> 'voucher' or order_item_id is null);

-- M-3: Historical loyalty fallback applies only to offline device syncs dated
-- on or before the setting change.
create or replace function app.loyalty_rule_was_valid(o public.orders)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select app.is_device() and exists (
    select 1 from app.settings_history h
    where h.source = 'business_profile'
      and h.changed_at > now() - interval '90 days'
      and o.ordered_at <= h.changed_at
      and app.loyalty_rule_problem(o, jsonb_populate_record(null::public.business_profile, h.old_row)) is null)
$$;

-- C-2: Expected rounding delta matching store_settings (none, nearest, up, down).
create or replace function app.expected_rounding(p_raw bigint, p_mode text, p_unit integer)
returns bigint
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_rem bigint;
  v_rounded bigint;
begin
  if p_mode = 'none' or p_unit is null or p_unit <= 0 or p_raw = 0 then
    return 0;
  end if;
  v_rem := mod(p_raw, p_unit);
  if v_rem = 0 then
    return 0;
  end if;
  if p_mode = 'down' then
    v_rounded := p_raw - v_rem;
  elsif p_mode = 'up' then
    v_rounded := p_raw + (p_unit - v_rem);
  else -- nearest (half up)
    if v_rem * 2 >= p_unit then
      v_rounded := p_raw + (p_unit - v_rem);
    else
      v_rounded := p_raw - v_rem;
    end if;
  end if;
  return v_rounded - p_raw;
end;
$$;
revoke execute on function app.expected_rounding(bigint, text, integer) from public, anon, authenticated;
grant execute on function app.expected_rounding(bigint, text, integer) to service_role;

-- C-1: Scope matcher & server-side promotion ceiling validator.
create or replace function app.promo_item_matches_scope(
  p_scope jsonb,
  p_product_id uuid,
  p_variant_id uuid,
  p_category_id uuid
)
returns boolean
language sql
immutable
set search_path = ''
as $$
  select case
    when p_scope is null or jsonb_typeof(p_scope) <> 'object' then false
    when (p_scope ? 'all') and jsonb_typeof(p_scope -> 'all') = 'boolean' and (p_scope ->> 'all')::boolean then true
    else (
      (p_scope ? 'variant_ids' and exists (
        select 1 from jsonb_array_elements_text(p_scope -> 'variant_ids') x(v)
        where x.v::uuid = p_variant_id))
      or (p_scope ? 'product_ids' and exists (
        select 1 from jsonb_array_elements_text(p_scope -> 'product_ids') x(v)
        where x.v::uuid = p_product_id))
      or (p_category_id is not null and p_scope ? 'category_ids' and exists (
        select 1 from jsonb_array_elements_text(p_scope -> 'category_ids') x(v)
        where x.v::uuid = p_category_id))
    )
  end
$$;
revoke execute on function app.promo_item_matches_scope(jsonb, uuid, uuid, uuid) from public, anon, authenticated;
grant execute on function app.promo_item_matches_scope(jsonb, uuid, uuid, uuid) to service_role;

create or replace function app.promotion_problem(
  v_promo public.promotions,
  p_order_id uuid,
  p_store_id uuid,
  p_at timestamptz,
  p_gross_total bigint,
  p_bill_base bigint,
  p_claimed_amount bigint
)
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_tz text;
  v_local_ts timestamp;
  v_local_time time;
  v_dow smallint;
  v_rules jsonb := v_promo.rules;
  v_scope jsonb;
  v_disc jsonb;
  v_qty numeric := 0;
  v_gross bigint := 0;
  v_max_unit bigint := 0;
  v_buy_qty numeric := 0;
  v_get_qty numeric := 0;
  v_buy_req numeric;
  v_get_req numeric;
  v_max_apps numeric;
  v_apps numeric;
  v_cap bigint := 0;
  v_comp jsonb;
  v_comp_qty numeric;
  v_comp_max_unit bigint;
  v_bundle_unit_sum numeric := 0;
  v_tier jsonb;
  v_best_disc jsonb := null;
  v_min_sub bigint;
begin
  if p_claimed_amount is null or p_claimed_amount <= 0 then
    return 'promotion amount must be positive';
  end if;
  if (v_promo.starts_at is not null and p_at < v_promo.starts_at)
     or (v_promo.ends_at is not null and p_at >= v_promo.ends_at) then
    return 'promotion is outside its valid period';
  end if;

  select s.timezone into v_tz from public.stores s where s.id = p_store_id;
  v_local_ts := p_at at time zone coalesce(v_tz, 'Asia/Jakarta');
  v_dow := extract(isodow from v_local_ts)::smallint;
  v_local_time := v_local_ts::time;

  if v_promo.days_of_week is not null and not (v_dow = any (v_promo.days_of_week)) then
    return 'promotion is not valid on this day of week';
  end if;
  if v_promo.start_time is not null and v_promo.end_time is not null then
    if v_promo.start_time <= v_promo.end_time then
      if v_local_time < v_promo.start_time or v_local_time > v_promo.end_time then
        return 'promotion is outside its daily time window';
      end if;
    else
      if v_local_time < v_promo.start_time and v_local_time > v_promo.end_time then
        return 'promotion is outside its daily time window';
      end if;
    end if;
  end if;

  if v_promo.promo_type = 'happy_hour' then
    v_scope := v_rules -> 'scope';
    v_disc := v_rules -> 'discount';
    if exists (
      select 1
      from public.order_discounts d
      join public.order_items oi on oi.id = d.order_item_id
      join public.products pr on pr.id = oi.product_id
      where d.order_id = p_order_id and d.promotion_id = v_promo.id and d.order_item_id is not null
        and not app.promo_item_matches_scope(v_scope, oi.product_id, oi.variant_id, pr.category_id)
    ) then
      return 'promotion applied to an item outside its scope';
    end if;
    select coalesce(sum(oi.quantity), 0), coalesce(sum(oi.gross_amount), 0)
      into v_qty, v_gross
      from public.order_items oi
      join public.products pr on pr.id = oi.product_id
     where oi.order_id = p_order_id
       and app.promo_item_matches_scope(v_scope, oi.product_id, oi.variant_id, pr.category_id);
    if v_qty <= 0 then
      return 'no eligible items for promotion';
    end if;
    v_cap := case
      when v_disc ->> 'type' = 'percent' then
        ceil(v_gross::numeric * (v_disc ->> 'bps')::numeric / 10000)::bigint
      else
        least(v_gross, ceil(v_qty * (v_disc ->> 'amount')::numeric)::bigint)
    end;

  elsif v_promo.promo_type = 'min_purchase' then
    v_min_sub := (v_rules ->> 'min_subtotal')::bigint;
    v_disc := v_rules -> 'discount';
    if greatest(p_gross_total, p_bill_base) < v_min_sub then
      return format('promotion requires minimum subtotal Rp %s', v_min_sub);
    end if;
    v_cap := case
      when v_disc ->> 'type' = 'percent' then
        ceil(greatest(p_gross_total, 0)::numeric * (v_disc ->> 'bps')::numeric / 10000)::bigint
      else
        (v_disc ->> 'amount')::bigint
    end;
    if (v_rules ->> 'max_discount') is not null then
      v_cap := least(v_cap, (v_rules ->> 'max_discount')::bigint);
    end if;
    v_cap := least(v_cap, greatest(p_gross_total, 0));

  elsif v_promo.promo_type = 'buy_x_get_y' then
    v_buy_req := (v_rules #>> '{buy,quantity}')::numeric;
    v_get_req := (v_rules #>> '{get,quantity}')::numeric;
    v_disc := v_rules #> '{get,discount}';
    if exists (
      select 1
      from public.order_discounts d
      join public.order_items oi on oi.id = d.order_item_id
      join public.products pr on pr.id = oi.product_id
      where d.order_id = p_order_id and d.promotion_id = v_promo.id and d.order_item_id is not null
        and not app.promo_item_matches_scope(v_rules #> '{get,scope}', oi.product_id, oi.variant_id, pr.category_id)
    ) then
      return 'promotion applied to an item outside its reward scope';
    end if;
    select coalesce(sum(oi.quantity), 0) into v_buy_qty
      from public.order_items oi
      join public.products pr on pr.id = oi.product_id
     where oi.order_id = p_order_id
       and app.promo_item_matches_scope(v_rules #> '{buy,scope}', oi.product_id, oi.variant_id, pr.category_id);
    select coalesce(sum(oi.quantity), 0),
           coalesce(max(oi.unit_price + oi.modifiers_unit_total), 0),
           coalesce(sum(oi.gross_amount), 0)
      into v_get_qty, v_max_unit, v_gross
      from public.order_items oi
      join public.products pr on pr.id = oi.product_id
     where oi.order_id = p_order_id
       and app.promo_item_matches_scope(v_rules #> '{get,scope}', oi.product_id, oi.variant_id, pr.category_id);
    if (v_rules #> '{buy,scope}') = (v_rules #> '{get,scope}') then
      v_apps := floor(v_buy_qty / (v_buy_req + v_get_req));
    else
      v_apps := least(floor(v_buy_qty / v_buy_req), floor(v_get_qty / v_get_req));
    end if;
    v_max_apps := nullif(v_rules ->> 'max_applications', '')::numeric;
    if v_max_apps is not null then
      v_apps := least(v_apps, v_max_apps);
    end if;
    if v_apps <= 0 then
      return 'order does not meet buy_x_get_y quantities';
    end if;
    v_cap := case
      when v_disc ->> 'type' = 'percent' then
        least(v_gross, ceil(v_apps * v_get_req * v_max_unit * (v_disc ->> 'bps')::numeric / 10000)::bigint)
      else
        least(v_gross, ceil(v_apps * v_get_req * (v_disc ->> 'amount')::numeric)::bigint)
    end;

  elsif v_promo.promo_type = 'bundle' then
    v_apps := 999999999;
    for v_comp in select value from jsonb_array_elements(v_rules -> 'components') loop
      select coalesce(sum(oi.quantity), 0), coalesce(max(oi.unit_price + oi.modifiers_unit_total), 0)
        into v_comp_qty, v_comp_max_unit
        from public.order_items oi
        join public.products pr on pr.id = oi.product_id
       where oi.order_id = p_order_id
         and app.promo_item_matches_scope(v_comp -> 'scope', oi.product_id, oi.variant_id, pr.category_id);
      v_apps := least(v_apps, floor(v_comp_qty / (v_comp ->> 'quantity')::numeric));
      v_bundle_unit_sum := v_bundle_unit_sum + (v_comp ->> 'quantity')::numeric * v_comp_max_unit;
    end loop;
    v_max_apps := nullif(v_rules ->> 'max_applications', '')::numeric;
    if v_max_apps is not null then
      v_apps := least(v_apps, v_max_apps);
    end if;
    if v_apps <= 0 then
      return 'order does not contain all bundle components';
    end if;
    v_cap := greatest(0, ceil(v_apps * (v_bundle_unit_sum - (v_rules ->> 'bundle_price')::numeric))::bigint);
    v_cap := least(v_cap, greatest(p_gross_total, 0));

  elsif v_promo.promo_type = 'tiered_qty' then
    v_scope := v_rules -> 'scope';
    if exists (
      select 1
      from public.order_discounts d
      join public.order_items oi on oi.id = d.order_item_id
      join public.products pr on pr.id = oi.product_id
      where d.order_id = p_order_id and d.promotion_id = v_promo.id and d.order_item_id is not null
        and not app.promo_item_matches_scope(v_scope, oi.product_id, oi.variant_id, pr.category_id)
    ) then
      return 'promotion applied to an item outside its scope';
    end if;
    select coalesce(sum(oi.quantity), 0), coalesce(sum(oi.gross_amount), 0)
      into v_qty, v_gross
      from public.order_items oi
      join public.products pr on pr.id = oi.product_id
     where oi.order_id = p_order_id
       and app.promo_item_matches_scope(v_scope, oi.product_id, oi.variant_id, pr.category_id);
    for v_tier in select value from jsonb_array_elements(v_rules -> 'tiers') loop
      if v_qty >= (v_tier ->> 'min_quantity')::numeric then
        v_best_disc := v_tier -> 'discount';
      end if;
    end loop;
    if v_best_disc is null then
      return 'order does not reach minimum tiered quantity';
    end if;
    v_cap := case
      when v_best_disc ->> 'type' = 'percent' then
        ceil(v_gross::numeric * (v_best_disc ->> 'bps')::numeric / 10000)::bigint
      else
        least(v_gross, ceil(v_qty * (v_best_disc ->> 'amount')::numeric)::bigint)
    end;
  end if;

  if p_claimed_amount > v_cap then
    return format('promotion discount %s exceeds limit %s', p_claimed_amount, v_cap);
  end if;
  return null;
end;
$$;
revoke execute on function app.promotion_problem(public.promotions, uuid, uuid, timestamptz, bigint, bigint, bigint)
  from public, anon, authenticated;
grant execute on function app.promotion_problem(public.promotions, uuid, uuid, timestamptz, bigint, bigint, bigint)
  to service_role;

-- M-6: Harden complete_order for inactive customers and loyalty point overdrafts.
create or replace function app.complete_order(p_order_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  o public.orders%rowtype;
  v_customer public.customers%rowtype;
  v_negative integer;
  v_kasbon bigint;
  v_due_days integer;
  v_outstanding bigint;
  v_reasons text[] := '{}';
begin
  select * into o from public.orders where id = p_order_id;
  perform app.validate_order_totals(p_order_id);

  v_negative := app.deduct_order_stock(p_order_id);
  if v_negative > 0 then
    v_reasons := v_reasons || 'stock_negative'::text;
  end if;

  select coalesce(sum(p.amount), 0) into v_kasbon
  from public.payments p
  where p.order_id = o.id and p.method_type = 'kasbon';

  if o.customer_id is not null then
    if o.points_redeemed > 0 or v_kasbon > 0 then
      select * into v_customer from public.customers c where c.id = o.customer_id for update;
      if not v_customer.is_active then
        if not app.is_device() then
          perform app.fail('customer_inactive', 'inactive customer cannot redeem points or use kasbon');
        end if;
        v_reasons := v_reasons || 'customer_inactive'::text;
      end if;
      if o.points_redeemed > 0 and v_customer.points_balance < o.points_redeemed then
        if not app.is_device() then
          perform app.fail('points_insufficient', format('customer only has %s points', v_customer.points_balance));
        end if;
        v_reasons := v_reasons || 'loyalty_negative'::text;
      end if;
    end if;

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

  if v_kasbon > 0 then
    select bp.kasbon_default_due_days into v_due_days from public.business_profile bp where bp.id = 1;
    select coalesce(sum(r.amount - r.paid_amount), 0) into v_outstanding
    from public.receivables r
    where r.customer_id = o.customer_id and r.status in ('open', 'partial');

    insert into public.receivables (store_id, customer_id, order_id, amount, due_date)
    values (o.store_id, o.customer_id, o.id, v_kasbon,
            coalesce(o.kasbon_due_date, o.business_date + coalesce(v_due_days, 30)))
    on conflict (order_id) do nothing;

    if v_customer.kasbon_limit is not null and v_outstanding + v_kasbon > v_customer.kasbon_limit then
      v_reasons := v_reasons || 'kasbon_limit_exceeded'::text;
      insert into public.alerts (store_id, alert_type, severity, reference_type, reference_id, message, details)
      values (o.store_id, 'KASBON_LIMIT', 'warning', 'order', o.id,
              format('Kasbon limit Rp %s exceeded (outstanding Rp %s)', v_customer.kasbon_limit, v_outstanding + v_kasbon),
              jsonb_build_object('customer_id', o.customer_id, 'limit', v_customer.kasbon_limit,
                                 'outstanding', v_outstanding + v_kasbon));
    end if;
  end if;

  insert into public.voucher_redemptions (voucher_id, order_id, store_id, customer_id, amount)
  select d.voucher_id, o.id, o.store_id, o.customer_id, sum(d.amount)
  from public.order_discounts d
  where d.order_id = o.id and d.voucher_id is not null
  group by d.voucher_id
  on conflict (voucher_id, order_id) do nothing;

  if o.customer_id is not null and app.loyalty_problem(o) is not null then
    perform app.flag_sale(o.id, array['loyalty_rule_changed']);
  end if;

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

-- C-1, C-2, H-4, M-1, M-3, L-3: Hardened sync_order_upsert.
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
  v_customer uuid := (p ->> 'customer_id')::uuid;
  v_cancel jsonb := p -> 'cancel';
  v_ordered_at timestamptz := coalesce((p ->> 'ordered_at')::timestamptz, now());
  v_completed_at timestamptz := (p ->> 'completed_at')::timestamptz;
  v_printed_at timestamptz := (p ->> 'receipt_printed_at')::timestamptz;
  v_exists boolean;
  v_existing public.orders%rowtype;
  v_has_paid_qris boolean := false;
  v_prev_items_fp jsonb;
  v_new_items_fp jsonb;
  v_shift public.shifts%rowtype;
  v_settings public.store_settings%rowtype;
  v_fnb boolean;
  v_late boolean := false;
  v_item jsonb;
  v_mod jsonb;
  v_disc jsonb;
  v_pay jsonb;
  v_mod_total bigint;
  v_expected_price bigint;
  v_expected_cost bigint;
  v_expected_taxable boolean;
  v_item_price bigint;
  v_item_taxable boolean;
  v_unit_cost bigint;
  v_cost_amount bigint;
  v_mod_price bigint;
  v_mod_expected bigint;
  v_tax_rate integer;
  v_tax_inc boolean;
  v_sc_bps integer;
  v_sc_taxable boolean;
  v_rounding bigint;
  v_pre_round bigint;
  v_base bigint;
  v_bill_base bigint;
  v_gross_total bigint;
  v_bps integer;
  v_disc_group record;
  v_promo public.promotions%rowtype;
  v_promo_group record;
  v_promo_problem text;
  v_voucher public.vouchers%rowtype;
  v_voucher_problem text;
  v_voucher_uses integer;
  v_pm public.payment_methods%rowtype;
  v_reviews text[] := '{}';
  v_old_approval_bps integer;
  v_result public.orders%rowtype;
begin
  if v_id is null then
    perform app.fail('invalid_input', 'order id is required');
  end if;
  if v_status not in ('open', 'held', 'completed', 'cancelled') then
    perform app.fail('invalid_input', 'status must be open, held, completed or cancelled');
  end if;
  perform app.assert_valid_timestamp(v_ordered_at, 'ordered_at');
  perform app.assert_valid_timestamp(v_completed_at, 'completed_at');
  perform app.assert_valid_timestamp(v_printed_at, 'receipt_printed_at');
  if v_completed_at is not null and v_completed_at < v_ordered_at then
    perform app.fail('invalid_timestamp', 'completed_at cannot precede ordered_at');
  end if;

  -- H-4: Only completed offline device sales get bounded deactivated-staff grace.
  if v_status = 'completed' then
    perform set_config('app.sync_event_at', v_ordered_at::text, true);
  else
    perform set_config('app.in_sync', '', true);
    perform set_config('app.sync_event_at', '', true);
  end if;

  perform app.assert_write_scope(v_store);
  perform app.assert_actor(v_cashier, v_store, 'pos.sell', 'cashier');

  if not app.employee_is_active(v_cashier) then
    v_reviews := v_reviews || 'staff_inactive'::text;
  end if;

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

    v_has_paid_qris := exists (
      select 1 from public.gateway_charges g where g.order_id = v_id and g.status = 'paid'
    );
    if v_has_paid_qris then
      -- M-1: Preserve shift, customer, totals, and line composition once QRIS is paid.
      if v_shift_id is distinct from v_existing.shift_id
         or v_customer is distinct from v_existing.customer_id
         or coalesce((p ->> 'gross_total')::bigint, 0) <> v_existing.gross_total
         or coalesce((p ->> 'net_total')::bigint, 0) <> v_existing.net_total
         or coalesce((p ->> 'tax_total')::bigint, 0) <> v_existing.tax_total
         or coalesce((p ->> 'service_charge_total')::bigint, 0) <> v_existing.service_charge_total
         or coalesce((p ->> 'rounding_amount')::bigint, 0) <> v_existing.rounding_amount
         or coalesce((p ->> 'grand_total')::bigint, 0) <> v_existing.grand_total then
        perform app.fail('gateway_unconfirmed', 'preserve verified payments and bill contents on the original order');
      end if;
      select coalesce(jsonb_agg(jsonb_build_array(oi.variant_id, oi.quantity, oi.unit_price, oi.modifiers_unit_total, oi.net_amount)
                                order by oi.variant_id, oi.sort_order, oi.id), '[]'::jsonb)
        into v_prev_items_fp
        from public.order_items oi where oi.order_id = v_id;
    end if;
  end if;

  select * into v_settings from public.store_settings where store_id = v_store;
  -- M-3: Historical discount threshold only applies to offline devices for orders <= changed_at.
  if app.is_device() then
    select max((h.old_row ->> 'discount_approval_bps')::integer) into v_old_approval_bps
    from app.settings_history h
    where h.source = 'store_settings' and h.row_id = v_store::text
      and h.changed_at > now() - interval '90 days'
      and v_ordered_at <= h.changed_at;
  end if;
  select s.fnb_mode into v_fnb from public.stores s where s.id = v_store;

  if v_shift_id is not null then
    select * into v_shift from public.shifts where id = v_shift_id for update;
    if not found or v_shift.store_id <> v_store then
      perform app.fail('shift_invalid', 'shift not found in this store');
    end if;
    if app.is_device() and not app.is_own_or_retired_device(v_shift.device_id) then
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

  -- C-2: Validate store tax, service charge, and rounding settings (with 90d offline grace).
  v_tax_rate := coalesce((p ->> 'tax_rate_bps')::integer, 0);
  v_tax_inc := coalesce((p ->> 'tax_inclusive')::boolean, v_settings.tax_inclusive);
  v_sc_bps := coalesce((p ->> 'service_charge_bps')::integer, 0);
  v_sc_taxable := coalesce((p ->> 'service_charge_taxable')::boolean, v_settings.service_charge_taxable);
  v_rounding := coalesce((p ->> 'rounding_amount')::bigint, 0);
  v_pre_round := coalesce((p ->> 'net_total')::bigint, 0)
                 + coalesce((p ->> 'service_charge_total')::bigint, 0)
                 + case when v_tax_inc then 0 else coalesce((p ->> 'tax_total')::bigint, 0) end;

  if v_status in ('held', 'completed') then
    if v_tax_rate <> (case when v_settings.tax_enabled then v_settings.tax_rate_bps else 0 end)
       or v_tax_inc <> v_settings.tax_inclusive
       or v_sc_bps <> (case when v_settings.service_charge_enabled then v_settings.service_charge_bps else 0 end)
       or (v_sc_bps > 0 and v_sc_taxable <> v_settings.service_charge_taxable)
       or v_rounding <> app.expected_rounding(v_pre_round, v_settings.rounding_mode, v_settings.rounding_unit) then
      if not (app.is_device() and exists (
        select 1 from app.settings_history h
        where h.source = 'store_settings' and h.row_id = v_store::text
          and h.changed_at > now() - interval '90 days'
          and v_ordered_at <= h.changed_at
          and v_tax_rate = (case when (h.old_row ->> 'tax_enabled')::boolean
                                 then (h.old_row ->> 'tax_rate_bps')::integer else 0 end)
          and v_tax_inc = (h.old_row ->> 'tax_inclusive')::boolean
          and v_sc_bps = (case when (h.old_row ->> 'service_charge_enabled')::boolean
                               then (h.old_row ->> 'service_charge_bps')::integer else 0 end)
          and (v_sc_bps = 0 or v_sc_taxable = (h.old_row ->> 'service_charge_taxable')::boolean)
          and v_rounding = app.expected_rounding(
                v_pre_round, h.old_row ->> 'rounding_mode', (h.old_row ->> 'rounding_unit')::integer)
      )) then
        perform app.fail('order_settings_mismatch', 'tax, service charge or rounding does not match store settings');
      end if;
      v_reviews := v_reviews || 'settings_changed'::text;
    end if;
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
      v_table, v_customer, v_cashier, (p ->> 'guest_count')::smallint, p ->> 'note',
      coalesce((p ->> 'gross_total')::bigint, 0), coalesce((p ->> 'item_discount_total')::bigint, 0),
      coalesce((p ->> 'bill_discount_total')::bigint, 0), coalesce((p ->> 'points_redeemed')::integer, 0),
      coalesce((p ->> 'points_discount')::bigint, 0), coalesce((p ->> 'net_total')::bigint, 0),
      coalesce((p ->> 'service_charge_total')::bigint, 0), coalesce((p ->> 'tax_total')::bigint, 0),
      v_tax_inc, v_tax_rate, v_sc_bps, v_sc_taxable,
      v_rounding, coalesce((p ->> 'grand_total')::bigint, 0),
      coalesce((p ->> 'paid_total')::bigint, 0), coalesce((p ->> 'change_total')::bigint, 0),
      coalesce((p ->> 'points_earned')::integer, 0), (p ->> 'kasbon_due_date')::date, v_version,
      v_ordered_at, v_printed_at, (p ->> 'split_from_order_id')::uuid);
  else
    update public.orders set
      shift_id = v_shift_id,
      order_type = coalesce(p ->> 'order_type', order_type),
      status = case when v_status in ('open', 'held') then v_status else status end,
      table_id = v_table,
      customer_id = v_customer,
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
      tax_inclusive = v_tax_inc,
      tax_rate_bps = v_tax_rate,
      service_charge_bps = v_sc_bps,
      service_charge_taxable = v_sc_taxable,
      rounding_amount = v_rounding,
      grand_total = coalesce((p ->> 'grand_total')::bigint, 0),
      paid_total = coalesce((p ->> 'paid_total')::bigint, 0),
      change_total = coalesce((p ->> 'change_total')::bigint, 0),
      points_earned = coalesce((p ->> 'points_earned')::integer, 0),
      kasbon_due_date = (p ->> 'kasbon_due_date')::date,
      version = v_version,
      ordered_at = coalesce((p ->> 'ordered_at')::timestamptz, ordered_at),
      receipt_printed_at = coalesce(v_printed_at, receipt_printed_at)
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
    select coalesce(svs.price_override, pv.price), pv.cost, pr.is_taxable
      into v_expected_price, v_expected_cost, v_expected_taxable
      from public.product_variants pv
      join public.products pr on pr.id = pv.product_id
      left join public.store_variant_settings svs
        on svs.variant_id = pv.id and svs.store_id = v_store
     where pv.id = (v_item ->> 'variant_id')::uuid
       and pv.product_id = (v_item ->> 'product_id')::uuid;
    if not found then
      perform app.fail('variant_product_mismatch', coalesce(v_item ->> 'sku', v_item ->> 'variant_id'));
    end if;

    v_item_price := (v_item ->> 'unit_price')::bigint;
    v_item_taxable := coalesce((v_item ->> 'is_taxable')::boolean, true);

    -- C-2: Validate unit_price against catalog / store override (or 90d offline history).
    if v_item_price is distinct from v_expected_price then
      if not (app.is_device() and (
        exists (
          select 1 from app.settings_history h
          where h.source = 'store_variant_settings'
            and h.row_id = v_store::text || ':' || (v_item ->> 'variant_id')
            and h.changed_at > now() - interval '90 days'
            and v_ordered_at <= h.changed_at
            and (h.old_row ->> 'price_override')::bigint = v_item_price
        )
        or exists (
          select 1 from app.settings_history h
          where h.source = 'product_variants'
            and h.row_id = (v_item ->> 'variant_id')
            and h.changed_at > now() - interval '90 days'
            and v_ordered_at <= h.changed_at
            and (h.old_row ->> 'price')::bigint = v_item_price
        )
        or (exists (
          select 1 from public.store_variant_settings svs
          where svs.store_id = v_store and svs.variant_id = (v_item ->> 'variant_id')::uuid
            and svs.price_override is not null and svs.created_at > now() - interval '90 days'
            and v_ordered_at <= svs.created_at
        ) and exists (
          select 1 from public.product_variants pv
          where pv.id = (v_item ->> 'variant_id')::uuid and pv.price = v_item_price
        ))
      )) then
        perform app.fail('price_mismatch', format('%s: unit_price %s <> catalog %s',
          coalesce(v_item ->> 'sku', v_item ->> 'variant_id'), v_item_price, v_expected_price));
      end if;
      v_reviews := v_reviews || 'price_changed'::text;
    end if;

    -- C-2: Validate is_taxable against product catalog (or 90d offline history).
    if v_item_taxable is distinct from v_expected_taxable then
      if not (app.is_device() and exists (
        select 1 from app.settings_history h
        where h.source = 'products' and h.row_id = (v_item ->> 'product_id')
          and h.changed_at > now() - interval '90 days'
          and v_ordered_at <= h.changed_at
          and (h.old_row ->> 'is_taxable')::boolean = v_item_taxable
      )) then
        perform app.fail('tax_mismatch', format('%s: is_taxable %s <> catalog %s',
          coalesce(v_item ->> 'sku', v_item ->> 'variant_id'), v_item_taxable, v_expected_taxable));
      end if;
      v_reviews := v_reviews || 'tax_rule_changed'::text;
    end if;

    select coalesce(sum((m.value ->> 'price_delta')::bigint), 0) into v_mod_total
    from jsonb_array_elements(
      case when jsonb_typeof(v_item -> 'modifiers') = 'array' then v_item -> 'modifiers' else '[]'::jsonb end
    ) m;
    if v_mod_total <> coalesce((v_item ->> 'modifiers_unit_total')::bigint, 0) then
      perform app.fail('modifiers_mismatch', format('%s: modifiers %s <> modifiers_unit_total %s',
        v_item ->> 'sku', v_mod_total, coalesce((v_item ->> 'modifiers_unit_total')::bigint, 0)));
    end if;

    -- C-2: Server-authoritative COGS (accept client cost only if it matches current or 90d history).
    if (v_item ->> 'unit_cost') is not null and (
      (v_item ->> 'unit_cost')::bigint = v_expected_cost
      or (app.is_device() and exists (
        select 1 from app.settings_history h
        where h.source = 'product_variants' and h.row_id = (v_item ->> 'variant_id')
          and h.changed_at > now() - interval '90 days'
          and v_ordered_at <= h.changed_at
          and (h.old_row ->> 'cost')::bigint = (v_item ->> 'unit_cost')::bigint
      ))
    ) then
      v_unit_cost := (v_item ->> 'unit_cost')::bigint;
    else
      v_unit_cost := v_expected_cost;
    end if;
    v_cost_amount := round(v_unit_cost * (v_item ->> 'quantity')::numeric);

    insert into public.order_items (
      id, order_id, store_id, product_id, variant_id, product_name, variant_name, sku, quantity,
      unit_price, modifiers_unit_total, gross_amount, item_discount_amount, bill_discount_amount,
      net_amount, tax_amount, is_taxable, unit_cost, cost_amount, note, discount_note,
      kitchen_station, sort_order)
    values (
      (v_item ->> 'id')::uuid, v_id, v_store, (v_item ->> 'product_id')::uuid,
      (v_item ->> 'variant_id')::uuid, v_item ->> 'product_name', v_item ->> 'variant_name',
      v_item ->> 'sku', (v_item ->> 'quantity')::numeric, v_item_price,
      coalesce((v_item ->> 'modifiers_unit_total')::bigint, 0), (v_item ->> 'gross_amount')::bigint,
      coalesce((v_item ->> 'item_discount_amount')::bigint, 0),
      coalesce((v_item ->> 'bill_discount_amount')::bigint, 0), (v_item ->> 'net_amount')::bigint,
      coalesce((v_item ->> 'tax_amount')::bigint, 0), v_item_taxable,
      v_unit_cost, v_cost_amount, v_item ->> 'note', v_item ->> 'discount_note',
      v_item ->> 'kitchen_station', coalesce((v_item ->> 'sort_order')::integer, 0));

    for v_mod in
      select value from jsonb_array_elements(
        case when jsonb_typeof(v_item -> 'modifiers') = 'array' then v_item -> 'modifiers' else '[]'::jsonb end
      )
    loop
      v_mod_price := coalesce((v_mod ->> 'price_delta')::bigint, 0);
      -- C-2: Validate modifier membership and price_delta against catalog.
      select m.price_delta into v_mod_expected
      from public.modifiers m
      join public.product_modifier_groups pmg on pmg.group_id = m.group_id
      where m.id = (v_mod ->> 'modifier_id')::uuid
        and pmg.product_id = (v_item ->> 'product_id')::uuid;
      if not found then
        perform app.fail('modifiers_mismatch', 'modifier does not belong to this product');
      end if;
      if v_mod_price <> v_mod_expected then
        if not (app.is_device() and exists (
          select 1 from app.settings_history h
          where h.source = 'modifiers' and h.row_id = (v_mod ->> 'modifier_id')
            and h.changed_at > now() - interval '90 days'
            and v_ordered_at <= h.changed_at
            and (h.old_row ->> 'price_delta')::bigint = v_mod_price
        )) then
          perform app.fail('modifiers_mismatch', format('modifier price_delta %s <> catalog %s', v_mod_price, v_mod_expected));
        end if;
        v_reviews := v_reviews || 'price_changed'::text;
      end if;

      insert into public.order_item_modifiers (id, order_item_id, store_id, modifier_id, group_name, modifier_name, price_delta)
      values ((v_mod ->> 'id')::uuid, (v_item ->> 'id')::uuid, v_store, (v_mod ->> 'modifier_id')::uuid,
              v_mod ->> 'group_name', v_mod ->> 'modifier_name', v_mod_price);
    end loop;
  end loop;

  if v_has_paid_qris then
    select coalesce(jsonb_agg(jsonb_build_array(oi.variant_id, oi.quantity, oi.unit_price, oi.modifiers_unit_total, oi.net_amount)
                              order by oi.variant_id, oi.sort_order, oi.id), '[]'::jsonb)
      into v_new_items_fp
      from public.order_items oi where oi.order_id = v_id;
    if v_new_items_fp is distinct from v_prev_items_fp then
      perform app.fail('gateway_unconfirmed', 'cannot modify items after a QRIS payment has been confirmed');
    end if;
  end if;

  -- Discounts ---------------------------------------------------------------
  v_gross_total := coalesce((p ->> 'gross_total')::bigint, 0);
  v_bill_base := v_gross_total - coalesce((p ->> 'item_discount_total')::bigint, 0);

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
      if not app.employee_is_active((v_disc ->> 'approved_by')::uuid) then
        v_reviews := v_reviews || 'staff_inactive'::text;
      end if;
    end if;

    if v_disc ->> 'source' = 'manual' then
      if not app.staff_can(v_cashier, v_store, 'pos.discount') then
        perform app.fail('permission_denied', 'cashier lacks pos.discount');
      end if;
    elsif v_disc ->> 'source' = 'promotion' then
      select * into v_promo from public.promotions pr where pr.id = (v_disc ->> 'promotion_id')::uuid;
      if not found then
        perform app.fail('promotion_invalid', 'promotion not found');
      end if;
      if not v_promo.is_active
         or (exists (select 1 from public.promotion_stores ps where ps.promotion_id = v_promo.id)
             and not exists (select 1 from public.promotion_stores ps
                             where ps.promotion_id = v_promo.id and ps.store_id = v_store)) then
        v_reviews := v_reviews || 'promotion_inactive'::text;
      end if;
    elsif v_disc ->> 'source' = 'voucher' then
      if (v_disc ->> 'order_item_id') is not null then
        perform app.fail('voucher_invalid', 'vouchers apply to the bill, not individual items');
      end if;
      if v_ordered_at < now() - interval '30 days' then
        perform app.fail('voucher_invalid', 'voucher orders cannot be backdated beyond 30 days');
      end if;
      select * into v_voucher from public.vouchers vo where vo.id = (v_disc ->> 'voucher_id')::uuid;
      if not found then
        perform app.fail('voucher_invalid', 'voucher not found');
      end if;
      if exists (select 1 from public.order_discounts d where d.order_id = v_id and d.voucher_id = v_voucher.id) then
        perform app.fail('voucher_invalid', 'a voucher can only be applied once per order');
      end if;
      if not v_voucher.is_active then
        v_reviews := v_reviews || 'voucher_inactive'::text;
      end if;
      if v_voucher.per_customer_limit is not null then
        if v_customer is null then
          perform app.fail('voucher_invalid', 'this voucher requires a customer');
        end if;
        select count(*)::integer into v_voucher_uses
        from public.voucher_redemptions vr
        where vr.voucher_id = v_voucher.id and vr.customer_id = v_customer
          and not vr.is_reversed and vr.order_id <> v_id;
        if v_voucher_uses >= v_voucher.per_customer_limit then
          perform app.fail('voucher_invalid', 'voucher per-customer limit reached');
        end if;
      end if;
      v_voucher_problem := app.voucher_problem(v_voucher, v_ordered_at, v_bill_base, (v_disc ->> 'amount')::bigint);
      if v_voucher_problem is not null then
        if not (app.is_device() and exists (
          select 1 from app.settings_history h
          where h.source = 'vouchers' and h.row_id = v_voucher.id::text
            and h.changed_at > now() - interval '90 days'
            and v_ordered_at <= h.changed_at
            and app.voucher_problem(jsonb_populate_record(null::public.vouchers, h.old_row), v_ordered_at, v_bill_base,
                                    (v_disc ->> 'amount')::bigint) is null)) then
          perform app.fail('voucher_invalid', v_voucher_problem);
        end if;
        v_reviews := v_reviews || 'voucher_changed'::text;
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

  -- C-1: Cumulative per-promotion rule validation (prevents arbitrary promo discounts & stacking).
  for v_promo_group in
    select d.promotion_id, sum(d.amount)::bigint as total_amount
    from public.order_discounts d
    where d.order_id = v_id and d.source = 'promotion'
    group by d.promotion_id
  loop
    select * into v_promo from public.promotions pr where pr.id = v_promo_group.promotion_id;
    v_promo_problem := app.promotion_problem(
      v_promo, v_id, v_store, v_ordered_at, v_gross_total, v_bill_base, v_promo_group.total_amount);
    if v_promo_problem is not null then
      if not (app.is_device() and exists (
        select 1 from app.settings_history h
        where h.source = 'promotions' and h.row_id = v_promo.id::text
          and h.changed_at > now() - interval '90 days'
          and v_ordered_at <= h.changed_at
          and app.promotion_problem(
                jsonb_populate_record(null::public.promotions, h.old_row),
                v_id, v_store, v_ordered_at, v_gross_total, v_bill_base, v_promo_group.total_amount) is null
      )) then
        perform app.fail('promotion_invalid', v_promo_problem);
      end if;
      v_reviews := v_reviews || 'promotion_changed'::text;
    end if;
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
        if v_bps > coalesce(v_old_approval_bps, 0) then
          perform app.assert_approver(null, v_store, 'pos.discount_override');
        end if;
        v_reviews := v_reviews || 'discount_limit_changed'::text;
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
        if v_bps > coalesce(v_old_approval_bps, 0) then
          perform app.assert_approver(null, v_store, 'pos.discount_override');
        end if;
        v_reviews := v_reviews || 'discount_limit_changed'::text;
      end if;
      insert into public.audit_log (store_id, device_id, actor_employee_id, approver_employee_id, action, entity_type, entity_id, details)
      values (v_store, app.current_device_id(), v_cashier, v_disc_group.any_approver,
              'pos.discount_override', 'order', v_id,
              jsonb_build_object('amount', v_disc_group.total_amount, 'effective_bps', v_bps,
                                 'threshold_bps', v_settings.discount_approval_bps));
    end if;
  end if;

  -- C-1 / #10 H2: Combined manual discount (item + bill stacked) approval check.
  select sum(d.amount)::bigint as total_amount,
         bool_or(d.approved_by is null) as has_unapproved,
         max(d.approved_by::text)::uuid as any_approver
    into v_disc_group
    from public.order_discounts d
   where d.order_id = v_id and d.source = 'manual';

  if coalesce(v_disc_group.total_amount, 0) > 0 and v_disc_group.has_unapproved then
    v_bps := case when v_gross_total > 0
                  then ceil(v_disc_group.total_amount::numeric * 10000 / v_gross_total)::integer
                  else 10000 end;
    if v_bps > v_settings.discount_approval_bps then
      if v_bps > coalesce(v_old_approval_bps, 0) then
        perform app.assert_approver(null, v_store, 'pos.discount_override');
      end if;
      v_reviews := v_reviews || 'discount_limit_changed'::text;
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
    select * into v_pm from public.payment_methods pm
    where pm.id = (v_pay ->> 'payment_method_id')::uuid and pm.method_type = v_pay ->> 'method_type';
    if not found then
      perform app.fail('payment_method_invalid', coalesce(v_pay ->> 'method_type', 'missing method_type'));
    end if;
    if v_pm.requires_reference and nullif(btrim(v_pay ->> 'reference'), '') is null then
      perform app.fail('payment_reference_required', v_pm.name || ' requires a payment reference');
    end if;
    if v_pay ->> 'method_type' = 'kasbon' then
      if not v_settings.kasbon_enabled then
        v_reviews := v_reviews || 'kasbon_disabled'::text;
      end if;
      if not app.staff_can(v_cashier, v_store, 'kasbon.manage') then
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
                    then coalesce(v_completed_at, now()) end))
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
       set status = 'completed', completed_at = coalesce(v_completed_at, now())
     where id = v_id;

    perform app.flag_sale(v_id, v_reviews);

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
    perform app.assert_valid_timestamp((v_cancel ->> 'cancelled_at')::timestamptz, 'cancelled_at');
    perform app.assert_actor((v_cancel ->> 'cancelled_by')::uuid, v_store, 'pos.void', 'cancelled_by');
    if v_printed_at is not null or v_existing.receipt_printed_at is not null then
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

-- M-1: Strengthen QRIS order guard (block detaching shift_id or altering totals/customer)
-- and shift handover guard (catch detached bills & always enforce note vs server expected).
create or replace function app.guard_qris_order()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if old.status not in ('open', 'held') then return new; end if;
  if exists (select 1 from public.gateway_charges where order_id = old.id and status = 'pending') then
    perform app.fail('gateway_unconfirmed', 'resolve the pending payment first');
  end if;
  if exists (select 1 from public.gateway_charges g where g.order_id = old.id and g.status = 'paid'
      and (new.grand_total <> old.grand_total or new.net_total <> old.net_total
        or new.tax_total <> old.tax_total or new.status = 'cancelled'
        or new.device_id is distinct from old.device_id
        or new.shift_id is distinct from old.shift_id
        or new.customer_id is distinct from old.customer_id
        or (app.is_device() and g.device_id is distinct from app.current_device_id())
        or (new.status = 'completed' and not exists (
          select 1 from public.payments p where p.id = g.id and p.order_id = old.id
            and p.provider = g.provider and p.amount = g.amount and p.status = 'paid')))) then
    perform app.fail('gateway_unconfirmed', 'preserve verified payments on the original bill');
  end if;
  return new;
end;
$$;

drop trigger if exists orders_guard_qris on public.orders;
create trigger orders_guard_qris
before update of version, status, grand_total, net_total, tax_total, device_id, shift_id, customer_id
on public.orders for each row execute function app.guard_qris_order();

create or replace function app.guard_shift_handover()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if old.status = 'open' and new.status = 'closed' then
    if (new.counted_cash <> new.expected_cash
        or new.counted_cash <> coalesce(new.client_expected_cash, new.expected_cash))
       and nullif(btrim(new.close_note), '') is null then
      perform app.fail('shift_note_required');
    end if;
    if exists (select 1 from public.orders o
      join public.gateway_charges g on g.order_id = o.id
      where (o.shift_id = new.id or (o.shift_id is null and o.device_id = new.device_id))
        and o.status in ('open', 'held')
        and g.status in ('pending','paid')) then
      perform app.fail('split_pending', 'resolve QRIS bills before closing the shift');
    end if;
  end if;
  return new;
end;
$$;

-- =============================================================================
-- 6. QRIS Gateway Hardening (H-3, M-5): Per-Device Cap, Backoff, Cancel Cooldown,
--    Deadlock-Safe Lock Order, & created_at Exposure
-- =============================================================================

alter table public.gateway_charges
  add column if not exists check_attempts smallint not null default 0,
  add column if not exists next_cancel_at timestamptz;

create or replace function public.gateway_charge_open(p jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_id uuid := (p ->> 'id')::uuid;
  v_device uuid := app.current_device_id();
  v_store uuid := (p ->> 'store_id')::uuid;
  v_method uuid := (p ->> 'payment_method_id')::uuid;
  v_order uuid := (p ->> 'order_id')::uuid;
  v_version integer := (p ->> 'order_version')::integer;
  v_amount bigint := (p ->> 'amount')::bigint;
  o public.orders%rowtype;
  c public.gateway_charges%rowtype;
begin
  if v_device is null or not app.is_device() then
    perform app.fail('permission_denied', 'only a paired terminal can take gateway payments');
  end if;
  perform app.assert_write_scope(v_store);
  if v_id is null or v_order is null or v_amount is null or v_amount <= 0 then
    perform app.fail('invalid_input');
  end if;

  select * into o from public.orders where id = v_order and store_id = v_store for update;
  select * into c from public.gateway_charges where id = v_id;
  if found then
    if c.device_id is distinct from v_device or c.store_id is distinct from v_store
       or c.order_id is distinct from v_order or c.amount is distinct from v_amount
       or c.payment_method_id is distinct from v_method
       or c.order_version is distinct from v_version then
      perform app.fail('charge_conflict');
    end if;
    return public.gateway_charge_cancel_authorize(v_id);
  end if;
  if not exists (
    select 1 from public.payment_methods m join public.store_payment_methods s on s.payment_method_id = m.id
    where m.id = v_method and m.is_active and m.method_type = 'qris' and m.gateway = 'midtrans'
      and s.store_id = v_store and s.is_enabled
  ) then
    perform app.fail('payment_method_invalid');
  end if;
  if (select count(*) from public.gateway_charges g
      where g.device_id = v_device and g.status = 'pending') >= 10 then
    perform app.fail('rate_limited', 'too many pending QRIS charges on this terminal');
  end if;
  perform 1 from public.shifts s where s.id = o.shift_id
    and s.device_id = v_device and s.store_id = v_store and s.status = 'open' for share;
  if not found or o.id is null or o.status <> 'held' or o.device_id is distinct from v_device
     or o.version is distinct from v_version or o.order_number is distinct from (p ->> 'order_number')
     or not app.employee_is_active(o.cashier_id) then
    perform app.fail('bill_not_ready', 'sync the held bill on its original register first');
  end if;
  perform app.assert_actor(o.cashier_id, v_store, 'pos.sell', 'cashier');
  perform app.validate_order_pricing(o.id);
  if exists (select 1 from public.gateway_charges g where g.order_id = o.id and g.status = 'pending') then
    perform app.fail('charge_in_progress');
  end if;
  if v_amount > o.grand_total - (select coalesce(sum(g.amount),0) from public.gateway_charges g
                                   where g.order_id = o.id and g.status = 'paid')
     or exists (select 1 from public.payments where order_id = o.id and provider is null) then
    perform app.fail('balance_exceeded');
  end if;
  insert into public.gateway_charges (id, store_id, device_id, payment_method_id, order_id,
    order_number, order_version, amount, provider)
  values (v_id, v_store, v_device, v_method, o.id, o.order_number, o.version, v_amount, 'midtrans')
  returning * into c;
  return jsonb_build_object('id', c.id, 'status', c.status, 'amount', c.amount,
                            'provider', c.provider, 'created_at', c.created_at);
end;
$$;

create or replace function public.gateway_charge_status(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare c public.gateway_charges%rowtype;
begin
  select * into c from public.gateway_charges where id = p_id;
  if not found or (auth.role() is distinct from 'service_role' and
    (not app.is_device() or c.device_id is null or c.device_id is distinct from app.current_device_id()
     or c.store_id is distinct from app.current_device_store_id())) then
    perform app.fail('charge_not_found');
  end if;
  return jsonb_build_object('id', c.id, 'status', c.status, 'amount', c.amount, 'provider', c.provider,
    'provider_ref', c.provider_ref, 'qr_string', case when c.status = 'pending' then c.qr_string end,
    'expires_at', c.expires_at, 'paid_at', c.paid_at, 'created_at', c.created_at);
end;
$$;

-- H-3: Lock public.orders BEFORE public.gateway_charges to match gateway_charge_open
-- and eliminate AB-BA deadlocks under concurrent settlement & retry.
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
  v_order_id uuid;
  c public.gateway_charges%rowtype;
  v_changed boolean := false;
  v_settlement text;
  v_paid_at timestamptz;
begin
  if p_status not in ('pending', 'paid', 'failed', 'expired', 'cancelled') then
    perform app.fail('invalid_input', 'unknown status ' || coalesce(p_status, 'null'));
  end if;
  if p_status = 'paid' and p_gross_amount is null then
    perform app.fail('invalid_amount', 'gross_amount is required to settle a paid charge');
  end if;

  select g.order_id into v_order_id from public.gateway_charges g where g.id = p_id;
  if not found then
    perform app.fail('charge_not_found');
  end if;
  if v_order_id is not null then
    perform 1 from public.orders o where o.id = v_order_id for update;
  end if;

  select * into c from public.gateway_charges where id = p_id for update;
  if not found then
    perform app.fail('charge_not_found');
  end if;
  if p_gross_amount is not null and p_gross_amount <> c.amount then
    perform app.fail('amount_mismatch', format('charge is %s, gateway reported %s', c.amount, p_gross_amount));
  end if;

  if c.status <> 'paid' and p_status <> 'pending' and p_status <> c.status then
    -- Record the time of settlement even when verification runs the next day.
    -- https://docs.midtrans.com/docs/get-status-api-requests
    if p_status = 'paid' then
      v_settlement := trim(p_raw ->> 'settlement_time');
      v_paid_at := case
        when v_settlement ~ '^\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d(\.\d+)?$'
          and pg_input_is_valid(v_settlement, 'timestamp')
          then v_settlement::timestamp at time zone 'Asia/Jakarta'
        when v_settlement ~ '^\d{4}-\d\d-\d\d[ T]\d\d:\d\d:\d\d(\.\d+)?(Z|[+-]\d\d:?\d\d)$'
          and pg_input_is_valid(v_settlement, 'timestamptz')
          then v_settlement::timestamptz
        else now()
      end;
    end if;
    v_changed := true;
    update public.gateway_charges
       set status = p_status,
           paid_at = v_paid_at,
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
                            'provider_ref', c.provider_ref, 'paid_at', c.paid_at, 'created_at', c.created_at);
end;
$$;

-- H-3: Exponential backoff so stuck pending charges cannot hammer Midtrans or starve peers.
create or replace function public.gateway_charge_claim_check(p_id uuid)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  update public.gateway_charges
     set next_check_at = clock_timestamp() + make_interval(
           secs => least(900, (16 * power(2, least(check_attempts, 6)))::integer)),
         check_attempts = least(check_attempts + 1, 32767)::smallint
   where id = p_id and status = 'pending' and (next_check_at is null or next_check_at <= clock_timestamp());
  return found;
end;
$$;

-- M-5: Dedicated short cooldown for qris-cancel (independent of refreshQris next_check_at).
create or replace function public.gateway_charge_claim_cancel(p_id uuid)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  update public.gateway_charges
     set next_cancel_at = clock_timestamp() + interval '3 seconds'
   where id = p_id and status = 'pending' and (next_cancel_at is null or next_cancel_at <= clock_timestamp());
  return found;
end;
$$;
revoke execute on function public.gateway_charge_claim_cancel(uuid) from public, anon, authenticated;
grant execute on function public.gateway_charge_claim_cancel(uuid) to service_role;

create or replace function public.gateway_charges_due()
returns uuid[] language sql stable security definer set search_path = '' as $$
  select array(
    select id from public.gateway_charges
    where status = 'pending'
      and created_at <= now() - interval '10 seconds'
      and created_at >= now() - interval '48 hours'
      and coalesce(next_check_at, created_at) <= now()
    order by check_attempts asc, coalesce(next_check_at, created_at), id
    limit 12
  )
$$;

-- =============================================================================
-- 7. Goods Receipts & Items Hardening (H-5, L-2)
-- =============================================================================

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
  if auth.uid() is not null and new.purchase_order_id is null then
    perform app.fail('po_required', 'goods receipts require a purchase order');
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

drop trigger if exists goods_receipts_audit on public.goods_receipts;
create trigger goods_receipts_audit
after insert or update or delete on public.goods_receipts
for each row execute function app.audit_row_change();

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
  v_in_rpc boolean := coalesce(current_setting('app.in_receive_po', true), '') = 'on';
begin
  select * into g from public.goods_receipts where id = new.goods_receipt_id;
  if new.store_id <> g.store_id then
    perform app.fail('store_mismatch', 'item store differs from the goods receipt');
  end if;

  -- H-5: Prevent appending items to another employee's receipt or a sealed historical receipt.
  if auth.uid() is not null and not v_in_rpc then
    if not app.is_device() and g.received_by is distinct from app.current_employee_id() then
      perform app.fail('actor_mismatch', 'cannot append items to another employee''s goods receipt');
    end if;
    if g.created_at < now() - interval '5 minutes' then
      perform app.fail('immutable', 'goods receipt is sealed');
    end if;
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
  elsif auth.uid() is not null then
    perform app.fail('po_required', 'goods receipts require a purchase order');
  end if;

  if new.purchase_order_item_id is not null then
    select * into poi from public.purchase_order_items where id = new.purchase_order_item_id for update;
    if not found or poi.purchase_order_id is distinct from g.purchase_order_id or poi.variant_id <> new.variant_id then
      perform app.fail('receipt_po_mismatch', 'the line does not belong to this purchase order');
    end if;
    if auth.uid() is not null and new.unit_cost <> poi.unit_cost
       and not app.has_any_permission(array['purchase.manage', 'catalog.manage']) then
      perform app.fail('permission_denied', 'purchase.manage or catalog.manage is required to override PO unit cost');
    end if;
    if poi.quantity_received + new.quantity > poi.quantity_ordered then
      perform app.fail('receipt_exceeds_order',
        format('at most %s left to receive on this line', poi.quantity_ordered - poi.quantity_received));
    end if;
    perform set_config('app.in_goods_receipt', 'on', true);
    update public.purchase_order_items set quantity_received = quantity_received + new.quantity where id = poi.id;
    perform set_config('app.in_goods_receipt', 'off', true);
  end if;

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

create or replace function public.receive_purchase_order(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  po public.purchase_orders%rowtype;
  v_employee uuid := app.current_employee_id();
  v_allowed uuid[] := app.store_ids_with(array['inventory.receive'], false);
  v_receipt uuid := gen_random_uuid();
  v_number text;
  v_items jsonb := case when jsonb_typeof(p -> 'items') = 'array' then p -> 'items' else '[]'::jsonb end;
  v_item jsonb;
  poi public.purchase_order_items%rowtype;
  v_qty numeric;
  v_lines integer := 0;
begin
  if v_employee is null or cardinality(v_allowed) = 0 then
    perform app.fail('permission_denied', 'inventory.receive is required');
  end if;
  select * into po from public.purchase_orders where id = (p ->> 'purchase_order_id')::uuid for update;
  if not found then
    perform app.fail('po_not_found');
  end if;
  if not (po.store_id = any (v_allowed)) then
    perform app.fail('permission_denied', 'inventory.receive is required for this store');
  end if;
  if po.status not in ('ordered', 'partially_received') then
    perform app.fail('po_not_open', 'the purchase order is ' || po.status);
  end if;

  v_number := 'GR-' || (select s.code from public.stores s where s.id = po.store_id) || '-'
              || to_char(now() at time zone 'Asia/Jakarta', 'YYMMDD') || '-'
              || lpad(nextval('public.goods_receipt_seq')::text, 3, '0');
  perform set_config('app.in_receive_po', 'on', true);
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
  perform set_config('app.in_receive_po', 'off', true);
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
-- 8. Sync Handlers Hardening: Voids, Refunds, Shifts, Cash, Audit, Customers,
--    Mark Printed & sync_push (M-2, M-3, M-6, L-1, L-2)
-- =============================================================================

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
  v_opened_at timestamptz := coalesce((p ->> 'opened_at')::timestamptz, now());
  v_existing public.shifts%rowtype;
begin
  if v_device is null then
    perform app.fail('device_required', 'shifts are opened on a paired terminal');
  end if;
  perform app.assert_valid_timestamp(v_opened_at, 'opened_at');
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
  values (v_id, v_store, v_device, v_by, v_opened_at, (p ->> 'opening_cash')::bigint);

  insert into public.audit_log (occurred_at, store_id, device_id, actor_employee_id, action, entity_type, entity_id, details)
  values (least(v_opened_at, now()), v_store, v_device, v_by, 'shift.opened', 'shift', v_id,
          jsonb_build_object('opening_cash', (p ->> 'opening_cash')::bigint));

  return jsonb_build_object('shift_id', v_id, 'status', 'open');
end;
$$;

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
  v_closed_at timestamptz := coalesce((p ->> 'closed_at')::timestamptz, now());
  v_expected bigint;
begin
  perform app.assert_valid_timestamp(v_closed_at, 'closed_at');
  select * into v_shift from public.shifts where id = (p ->> 'id')::uuid for update;
  if not found then
    perform app.fail('shift_not_found');
  end if;
  perform app.assert_write_scope(v_shift.store_id);
  if app.is_device() and not app.is_own_or_retired_device(v_shift.device_id) then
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
         closed_at = v_closed_at,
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
  values (least(v_closed_at, now()), v_shift.store_id, app.current_device_id(), v_by,
          'shift.closed', 'shift', v_shift.id,
          jsonb_build_object('expected_cash', v_expected, 'counted_cash', v_counted,
                             'cash_difference', v_counted - v_expected));

  return jsonb_build_object('shift_id', v_shift.id, 'status', 'closed', 'expected_cash', v_expected,
                            'counted_cash', v_counted, 'cash_difference', v_counted - v_expected);
end;
$$;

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
  v_occurred_at timestamptz := coalesce((p ->> 'occurred_at')::timestamptz, now());
begin
  perform app.assert_valid_timestamp(v_occurred_at, 'occurred_at');
  perform set_config('app.sync_event_at', v_occurred_at::text, true);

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
          trim(p ->> 'reason'), v_by, (p ->> 'approved_by')::uuid, v_occurred_at);

  if not app.employee_is_active(v_by) then
    insert into public.alerts (store_id, alert_type, severity, reference_type, reference_id, message, details)
    values (v_shift.store_id, 'SALE_REVIEW', 'warning', 'cash_movement', v_id,
            'Petty cash movement synced for a deactivated employee',
            jsonb_build_object('reasons', 'staff_inactive', 'employee_id', v_by, 'amount', (p ->> 'amount')::bigint));
  end if;

  insert into public.audit_log (occurred_at, store_id, device_id, actor_employee_id, approver_employee_id, action, entity_type, entity_id, details)
  values (least(v_occurred_at, now()), v_shift.store_id, app.current_device_id(), v_by,
          (p ->> 'approved_by')::uuid, 'cash.movement_' || (p ->> 'movement_type'), 'cash_movement', v_id,
          jsonb_build_object('amount', (p ->> 'amount')::bigint, 'reason', trim(p ->> 'reason')));

  return jsonb_build_object('cash_movement_id', v_id);
end;
$$;

-- M-2 & M-3: Enforce is_own_or_retired_device on coalesce(v_shift, o.shift_id),
-- alert on closed-shift recomputation, and enforce causal/bounded voided_at.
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

-- L-1: Require pos.sell for back-office callers on mark_printed; bound printed_at.
create or replace function app.sync_order_mark_printed(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  o public.orders%rowtype;
  v_printed_at timestamptz := coalesce((p ->> 'printed_at')::timestamptz, now());
begin
  perform app.assert_valid_timestamp(v_printed_at, 'printed_at');
  select * into o from public.orders where id = (p ->> 'order_id')::uuid for update;
  if not found then
    perform app.fail('order_not_found');
  end if;
  perform app.assert_write_scope(o.store_id);
  if not app.is_device() and not app.has_permission('pos.sell') then
    perform app.fail('permission_denied', 'pos.sell is required to mark an order printed');
  end if;
  if app.is_device() and (p ->> 'employee_id') is not null then
    perform app.assert_actor((p ->> 'employee_id')::uuid, o.store_id, 'pos.sell', 'employee');
  end if;
  update public.orders
     set receipt_printed_at = coalesce(receipt_printed_at, v_printed_at)
   where id = o.id
  returning * into o;
  return jsonb_build_object('order_id', o.id, 'receipt_printed_at', o.receipt_printed_at);
end;
$$;

-- M-3: Enforce bounded causal refunded_at and capped audit occurred_at.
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
  v_refunded_at timestamptz := coalesce((p ->> 'refunded_at')::timestamptz, now());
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
  perform app.assert_valid_timestamp(v_refunded_at, 'refunded_at');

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
  if v_refunded_at < o.completed_at then
    perform app.fail('invalid_timestamp', 'refunded_at cannot precede order completion');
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
    if app.is_device() and not app.is_own_or_retired_device(v_shift.device_id) then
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
          v_points, v_by, (p ->> 'approved_by')::uuid, v_refunded_at);

  for v_item in
    select value from jsonb_array_elements(p -> 'items') order by value ->> 'order_item_id'
  loop
    insert into public.refund_items (id, refund_id, store_id, order_item_id, quantity, amount)
    values ((v_item ->> 'id')::uuid, v_id, o.store_id, (v_item ->> 'order_item_id')::uuid,
            (v_item ->> 'quantity')::numeric, (v_item ->> 'amount')::bigint);
  end loop;

  insert into public.audit_log (occurred_at, store_id, device_id, actor_employee_id, approver_employee_id, action, entity_type, entity_id, details)
  values (least(v_refunded_at, now()), o.store_id, app.current_device_id(), v_by,
          (p ->> 'approved_by')::uuid, 'order.refunded', 'order', o.id,
          jsonb_build_object('refund_id', v_id, 'amount', v_amount, 'method_type', p ->> 'method_type',
                             'reason', trim(p ->> 'reason')));

  return jsonb_build_object('refund_id', v_id, 'amount', v_amount, 'points_reversed', v_points);
end;
$$;

create or replace function app.sync_receivable_payment(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := (p ->> 'id')::uuid;
  v_by uuid := (p ->> 'employee_id')::uuid;
  v_paid_at timestamptz := coalesce((p ->> 'paid_at')::timestamptz, now());
  r public.receivables%rowtype;
  v_shift public.shifts%rowtype;
begin
  perform app.assert_valid_timestamp(v_paid_at, 'paid_at');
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
    if app.is_device() and not app.is_own_or_retired_device(v_shift.device_id) then
      perform app.fail('shift_other_device', 'the shift belongs to another terminal');
    end if;
  end if;

  insert into public.receivable_payments (id, receivable_id, store_id, shift_id, amount, method_type, reference, employee_id, note, paid_at)
  values (v_id, r.id, r.store_id, (p ->> 'shift_id')::uuid, (p ->> 'amount')::bigint, p ->> 'method_type',
          p ->> 'reference', v_by, p ->> 'note', v_paid_at);

  select * into r from public.receivables where id = r.id;

  insert into public.audit_log (occurred_at, store_id, device_id, actor_employee_id, action, entity_type, entity_id, details)
  values (least(v_paid_at, now()), r.store_id, app.current_device_id(), v_by, 'kasbon.repayment', 'receivable', r.id,
          jsonb_build_object('payment_id', v_id, 'amount', (p ->> 'amount')::bigint, 'method_type', p ->> 'method_type'));

  return jsonb_build_object('payment_id', v_id, 'receivable_id', r.id, 'paid_amount', r.paid_amount,
                            'balance', greatest(r.amount - r.paid_amount, 0), 'status', r.status);
end;
$$;

-- M-3: Reject future occurred_at and cap audit_log.occurred_at <= now().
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

-- M-6: Enforce store scope on sync_customer_upsert to prevent cross-store alert injection.
create or replace function app.sync_customer_upsert(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := (p ->> 'id')::uuid;
  v_store uuid := coalesce(app.current_device_store_id(), (p ->> 'store_id')::uuid);
  v_c public.customers%rowtype;
  v_dup uuid;
begin
  if v_id is null then
    perform app.fail('invalid_input', 'customer id is required');
  end if;
  if app.is_device() and (p ->> 'store_id') is not null
     and (p ->> 'store_id')::uuid is distinct from app.current_device_store_id() then
    perform app.fail('store_mismatch', 'customer store_id does not match terminal store');
  end if;
  if v_store is not null then
    perform app.assert_write_scope(v_store);
  end if;
  if app.is_device() then
    perform app.assert_actor((p ->> 'employee_id')::uuid, v_store, 'customer.manage', 'employee');
  elsif not app.has_permission('customer.manage') then
    perform app.fail('permission_denied', 'customer.manage is required');
  end if;

  select * into v_c from public.customers where id = v_id for update;
  if found then
    update public.customers set
      name = coalesce(nullif(trim(p ->> 'name'), ''), name),
      phone = case when p ? 'phone' then nullif(trim(p ->> 'phone'), '') else phone end,
      email = case when p ? 'email' then nullif(trim(p ->> 'email'), '') else email end,
      birth_date = case when p ? 'birth_date' then (p ->> 'birth_date')::date else birth_date end,
      address = case when p ? 'address' then p ->> 'address' else address end,
      notes = case when p ? 'notes' then p ->> 'notes' else notes end
    where id = v_id
    returning * into v_c;
  else
    insert into public.customers (id, name, phone, email, birth_date, address, notes, created_store_id)
    values (v_id, trim(p ->> 'name'), nullif(trim(p ->> 'phone'), ''), nullif(trim(p ->> 'email'), ''),
            (p ->> 'birth_date')::date, p ->> 'address', p ->> 'notes', v_store)
    returning * into v_c;
  end if;

  if v_c.phone is not null then
    select c.id into v_dup
    from public.customers c
    where c.phone = v_c.phone and c.id <> v_c.id and c.is_active
    limit 1;
    if v_dup is not null then
      insert into public.alerts (store_id, alert_type, severity, reference_type, reference_id, message, details)
      values (v_store, 'CUSTOMER_DUPLICATE', 'info', 'customer', v_c.id,
              format('Phone %s belongs to more than one customer', v_c.phone),
              jsonb_build_object('other_customer_id', v_dup));
    end if;
  end if;

  return jsonb_build_object('customer_id', v_c.id, 'code', v_c.code, 'points_balance', v_c.points_balance);
end;
$$;

-- H-4 & L-2: Narrow app.in_sync to completed sales / petty cash, cap payload size,
-- and sanitize raw Postgres error messages returned to callers.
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
  v_key text;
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
  if pg_column_size(p_payload) > 262144 then
    return jsonb_build_object('status', 'rejected', 'code', 'payload_too_large',
                              'message', 'sync payload exceeds maximum allowed size');
  end if;

  select * into v_inbox from public.sync_inbox si where si.client_uuid = p_client_uuid;
  if found then
    if (app.is_device() and not app.is_own_or_retired_device(v_inbox.device_id))
       or (not app.is_device() and v_inbox.auth_user_id is distinct from auth.uid()) then
      return jsonb_build_object('status', 'rejected', 'code', 'permission_denied',
                                'message', 'client_uuid belongs to another principal');
    end if;
    return jsonb_build_object('status', 'duplicate', 'result', v_inbox.result);
  end if;

  v_key := p_entity || '.' || p_action;
  begin
    if v_key in ('order.upsert', 'cash_movement.create') then
      perform set_config('app.in_sync', '1', true);
    else
      perform set_config('app.in_sync', '', true);
    end if;
    perform set_config('app.sync_event_at', '', true);

    v_result := coalesce(app.sync_dispatch(p_entity, p_action, p_payload), '{}'::jsonb);

    perform set_config('app.in_sync', '', true);
    perform set_config('app.sync_event_at', '', true);

    insert into public.sync_inbox (client_uuid, device_id, auth_user_id, entity, action, result)
    values (p_client_uuid, app.current_device_id(), auth.uid(), p_entity, p_action, v_result);
  exception
    when sqlstate 'P0001' or integrity_constraint_violation or data_exception then
      get stacked diagnostics v_state = returned_sqlstate, v_message = message_text, v_hint = pg_exception_hint;

      select * into v_inbox from public.sync_inbox si where si.client_uuid = p_client_uuid;
      if found then
        if (app.is_device() and not app.is_own_or_retired_device(v_inbox.device_id))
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
      return jsonb_build_object(
        'status', 'rejected',
        'code', v_code,
        'message', case when v_state = 'P0001' then v_message else 'request failed database validation' end,
        'sqlstate', v_state);
  end;

  update public.devices set last_seen_at = now() where id = app.current_device_id();
  return jsonb_build_object('status', 'applied', 'result', v_result);
end;
$$;

-- =============================================================================
-- 9. Staff Invites & Staff Overview Hardening (M-4, L-1)
-- =============================================================================

create or replace function public.prepare_staff_invite(p_employee_id uuid, p_email text)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor uuid := app.current_employee_id();
  v_email text := lower(trim(coalesce(p_email, '')));
  v_target public.employees%rowtype;
  v_login_email text;
  v_login_confirmed timestamptz;
  v_recent_invites integer;
begin
  if v_actor is null or not app.can_manage_employee(v_actor, p_employee_id) then
    perform app.fail('permission_denied', 'you cannot invite this employee');
  end if;

  select * into v_target from public.employees where id = p_employee_id;
  if not found then
    perform app.fail('not_found', 'employee not found');
  end if;
  if not v_target.is_active then
    perform app.fail('employee_inactive', 'cannot invite an inactive employee');
  end if;

  if v_email !~* '^[^@\s]+@[^@\s]+\.[^@\s]+$' then
    perform app.fail('invalid_email', 'not an email address');
  end if;

  select count(*)::integer into v_recent_invites
  from public.audit_log a
  where a.entity_type = 'employee' and a.entity_id = p_employee_id
    and a.action in ('employee.invited', 'employee.invite_resent')
    and a.occurred_at > now() - interval '15 minutes';
  if v_recent_invites >= 3 then
    perform app.fail('rate_limited', 'too many invitation attempts for this employee; wait 15 minutes');
  end if;

  if v_target.auth_user_id is not null then
    select lower(u.email), u.email_confirmed_at into v_login_email, v_login_confirmed
    from auth.users u where u.id = v_target.auth_user_id;
    if v_login_confirmed is not null or v_login_email is distinct from v_email then
      perform app.fail('already_linked', 'this employee already has a login');
    end if;
    return true;
  end if;

  if exists (select 1 from public.employees e where lower(e.email) = v_email and e.id <> p_employee_id)
     or exists (select 1 from auth.users u where lower(u.email) = v_email) then
    perform app.fail('email_taken', 'this email already belongs to someone');
  end if;

  return false;
end;
$$;

drop function if exists public.link_staff_login(uuid, uuid, text);
create or replace function public.link_staff_login(
  p_employee_id uuid,
  p_auth_user_id uuid,
  p_email text,
  p_actor_employee_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_store uuid;
  v_target public.employees%rowtype;
  v_email text := lower(btrim(p_email));
begin
  -- Concurrent invitations must agree on the same login before either
  -- updates the employee or records an invitation.
  select * into v_target from public.employees where id = p_employee_id for update;
  if not found then
    perform app.fail('not_found', 'employee not found');
  end if;
  if not v_target.is_active or (v_target.auth_user_id is not null
      and v_target.auth_user_id is distinct from p_auth_user_id) then
    perform app.fail('already_linked', 'this employee is inactive or already has a login');
  end if;
  if nullif(v_email, '') is null or not exists (
    select 1 from auth.users u where u.id = p_auth_user_id and lower(u.email) = v_email
      and u.is_anonymous is false and u.deleted_at is null
  ) then
    perform app.fail('invalid_email', 'invitation does not match the login');
  end if;
  if v_target.auth_user_id = p_auth_user_id then return; end if;

  update public.employees
     set auth_user_id = p_auth_user_id, email = v_email, updated_at = now()
   where id = p_employee_id;

  select min(es.store_id::text)::uuid into v_store
  from public.employee_stores es where es.employee_id = p_employee_id;

  insert into public.audit_log (store_id, actor_employee_id, action, entity_type, entity_id, details)
  values (v_store, p_actor_employee_id, 'employee.invited', 'employee', p_employee_id,
          jsonb_build_object('email', lower(trim(p_email))));
end;
$$;
revoke execute on function public.link_staff_login(uuid, uuid, text, uuid) from public, anon, authenticated;
grant execute on function public.link_staff_login(uuid, uuid, text, uuid) to service_role;

create or replace function public.audit_staff_invite_resend(
  p_employee_id uuid,
  p_email text,
  p_actor_employee_id uuid default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_store uuid;
begin
  select min(es.store_id::text)::uuid into v_store
  from public.employee_stores es where es.employee_id = p_employee_id;

  insert into public.audit_log (store_id, actor_employee_id, action, entity_type, entity_id, details)
  values (v_store, p_actor_employee_id, 'employee.invite_resent', 'employee', p_employee_id,
          jsonb_build_object('email', lower(trim(p_email))));
end;
$$;
revoke execute on function public.audit_staff_invite_resend(uuid, text, uuid) from public, anon, authenticated;
grant execute on function public.audit_staff_invite_resend(uuid, text, uuid) to service_role;

-- L-1: Restrict staff_overview to holders of employee.manage.
-- Existing staff-management installations also expose can_manage. Retain
-- the installed result type and its grants without dropping the RPC.
do $upgrade$
begin
  if pg_get_function_result('public.staff_overview()'::regprocedure) =
    'TABLE(employee_id uuid, has_pin boolean, login_confirmed boolean, can_manage boolean)' then
    create or replace function public.staff_overview()
    returns table (employee_id uuid, has_pin boolean, login_confirmed boolean, can_manage boolean)
    language sql stable security definer set search_path = '' as $$
      select e.id,
             exists (select 1 from public.employee_pins p where p.employee_id = e.id),
             exists (select 1 from auth.users u where u.id = e.auth_user_id and u.email_confirmed_at is not null),
             app.can_manage_employee(app.current_employee_id(), e.id)
      from public.employees e
      where app.has_permission('employee.manage') and app.can_see_employee(e.id);
    $$;
  else
    create or replace function public.staff_overview()
    returns table (employee_id uuid, has_pin boolean, login_confirmed boolean)
    language sql stable security definer set search_path = '' as $$
      select e.id,
             exists (select 1 from public.employee_pins p where p.employee_id = e.id),
             exists (select 1 from auth.users u where u.id = e.auth_user_id and u.email_confirmed_at is not null)
      from public.employees e
      where app.has_permission('employee.manage') and app.can_see_employee(e.id);
    $$;
  end if;
end;
$upgrade$;

-- =============================================================================
-- 10. Customer/Loyalty RLS Tightening (M-6) & Storage SVG Removal (M-7)
-- =============================================================================

drop policy if exists customers_select on public.customers;
create policy customers_select on public.customers
  for select to authenticated
  using ((select app.is_device())
         or (select app.has_any_permission(array[
              'customer.manage', 'kasbon.manage', 'pos.sell', 'reports.view', 'loyalty.adjust'])));

drop policy if exists customers_insert on public.customers;
create policy customers_insert on public.customers
  for insert to authenticated
  with check ((select app.has_permission('customer.manage'))
              and (created_store_id is null
                   or created_store_id in (select unnest(app.store_ids_with(array['customer.manage'], false)))));

drop policy if exists loyalty_ledger_select on public.loyalty_ledger;
create policy loyalty_ledger_select on public.loyalty_ledger
  for select to authenticated
  using ((select app.is_device())
         or (select app.has_any_permission(array[
              'customer.manage', 'kasbon.manage', 'pos.sell', 'reports.view', 'loyalty.adjust'])));

-- M-7: Disallow image/svg+xml in public business-assets bucket (XSS risk).
update storage.buckets
   set allowed_mime_types = array['image/png', 'image/jpeg', 'image/webp']
 where id = 'business-assets';

-- =============================================================================
-- 11. Auth-Before-Lookup on Standalone RPCs (L-2) & import_catalog Case Fix (L-3)
-- =============================================================================

create or replace function public.revoke_device(p_device_id uuid, p_reason text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_employee uuid := app.current_employee_id();
  v_device public.devices%rowtype;
begin
  if v_employee is null or not app.has_permission('device.manage') then
    perform app.fail('permission_denied', 'device.manage is required');
  end if;
  select * into v_device from public.devices where id = p_device_id for update;
  if not found then
    perform app.fail('device_not_found');
  end if;
  if not app.employee_can(v_employee, v_device.store_id, 'device.manage') then
    perform app.fail('permission_denied', 'device.manage is required for this store');
  end if;
  if not v_device.is_active then
    return;
  end if;

  update public.devices
     set is_active = false, revoked_at = now(), revoked_by = v_employee
   where id = p_device_id;

  insert into public.audit_log (store_id, device_id, actor_employee_id, action, entity_type, entity_id, details)
  values (v_device.store_id, v_device.id, v_employee, 'device.revoked', 'device', v_device.id,
          jsonb_build_object('reason', p_reason));
end;
$$;

create or replace function public.set_purchase_order_status(p_id uuid, p_status text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  po public.purchase_orders%rowtype;
  v_employee uuid := app.current_employee_id();
  v_allowed uuid[] := app.store_ids_with(array['purchase.manage'], false);
begin
  if v_employee is null or cardinality(v_allowed) = 0 then
    perform app.fail('permission_denied', 'purchase.manage is required');
  end if;
  select * into po from public.purchase_orders where id = p_id for update;
  if not found then
    perform app.fail('po_not_found');
  end if;
  if not (po.store_id = any (v_allowed)) then
    perform app.fail('permission_denied', 'purchase.manage is required for this store');
  end if;
  if not ((po.status = 'draft' and p_status in ('ordered', 'cancelled'))
          or (po.status = 'ordered' and p_status = 'cancelled')) then
    perform app.fail('po_invalid_transition', format('%s -> %s is not allowed', po.status, p_status));
  end if;
  if p_status = 'cancelled' and exists (
       select 1 from public.purchase_order_items i where i.purchase_order_id = po.id and i.quantity_received > 0) then
    perform app.fail('po_invalid_transition', 'goods were already received on this order');
  end if;
  update public.purchase_orders set status = p_status where id = po.id;
  insert into public.audit_log (store_id, actor_employee_id, action, entity_type, entity_id, details)
  values (po.store_id, v_employee, 'purchase.' || p_status, 'purchase_order', po.id,
          jsonb_build_object('po_number', po.po_number, 'total_amount', po.total_amount));
  return jsonb_build_object('purchase_order_id', po.id, 'status', p_status);
end;
$$;

create or replace function public.complete_stock_opname(p_opname_id uuid, p_employee_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_store uuid;
  v_actor uuid := app.resolve_actor(p_employee_id);
begin
  if not app.is_member() or v_actor is null then
    perform app.fail('permission_denied', 'sign in as staff or pair this terminal first');
  end if;
  select so.store_id into v_store from public.stock_opnames so where so.id = p_opname_id;
  if v_store is null then
    perform app.fail('opname_not_found');
  end if;
  perform app.assert_write_scope(v_store);
  perform app.assert_actor(v_actor, v_store, 'inventory.opname', 'employee');
  return app.complete_opname(p_opname_id, v_actor);
end;
$$;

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
  if not app.is_member() or v_actor is null then
    perform app.fail('permission_denied', 'sign in as staff or pair this terminal first');
  end if;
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

create or replace function public.shift_summary(p_shift_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  s public.shifts%rowtype;
  v_allowed uuid[] := app.store_ids_with(array['shift.manage', 'reports.view']);
begin
  if cardinality(v_allowed) = 0 then
    perform app.fail('permission_denied', 'shift.manage or reports.view is required');
  end if;
  select * into s from public.shifts where id = p_shift_id;
  if not found then
    perform app.fail('shift_not_found');
  end if;
  if not (s.store_id = any (v_allowed)) then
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

-- L-3: Normalize store code case in import_catalog stock map so mixed-case columns
-- do not create duplicate opnames for the same store.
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
  v_norm_code text;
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
          v_norm_code := upper(trim(v_code));
          v_stock := jsonb_set(v_stock, array[v_norm_code],
            coalesce(v_stock -> v_norm_code, '[]'::jsonb)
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
