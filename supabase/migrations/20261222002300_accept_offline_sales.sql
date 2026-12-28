-- Sales that were made must be booked.
--
-- A till works offline, so its sales can arrive after the shop changed
-- something: a promo, voucher or kasbon was switched off, the points or
-- discount rules changed, the cashier was deactivated, or the terminal was
-- revoked and paired again. The server used to refuse those sales for good,
-- and a refused sale also stops stock updates on that till. They are now
-- booked and flagged (orders.needs_review plus a SALE_REVIEW alert). Numbers
-- that no version of the rules allowed are still refused.
--
-- Also: gateway_charge_list reports QRIS money that has to be given back by
-- hand after a void or a refund.

alter table public.alerts drop constraint alerts_alert_type_check;
alter table public.alerts add constraint alerts_alert_type_check check (alert_type in (
  'LOW_STOCK', 'STOCK_DISCREPANCY', 'TRANSFER_DISCREPANCY', 'CASH_DISCREPANCY',
  'LOYALTY_NEGATIVE', 'KASBON_OVERPAID', 'KASBON_LIMIT', 'VOUCHER_OVERUSED',
  'CUSTOMER_DUPLICATE', 'LATE_SYNC', 'SALE_REVIEW'));

-- ---------------------------------------------------------------------------
-- Earlier versions of the rules a sale is checked against
-- ---------------------------------------------------------------------------
create table app.settings_history (
  id bigint generated always as identity primary key,
  source text not null check (source in ('business_profile', 'store_settings', 'vouchers')),
  row_id text not null,
  old_row jsonb not null,
  changed_at timestamptz not null default now()
);
create index settings_history_row_idx on app.settings_history (source, row_id, changed_at desc);
comment on table app.settings_history is
  'Replaced versions of the points, discount and voucher rules, for sales that arrive late. Internal: no client access.';
alter table app.settings_history enable row level security;
revoke all on app.settings_history from public, anon, authenticated;

create or replace function app.keep_old_settings()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into app.settings_history (source, row_id, old_row)
  values (tg_table_name, to_jsonb(old) ->> tg_argv[0], to_jsonb(old));
  return null;
end;
$$;

create trigger business_profile_keep_old
  after update on public.business_profile
  for each row
  when ((old.loyalty_enabled, old.loyalty_earn_amount, old.loyalty_point_value, old.loyalty_min_redeem_points)
        is distinct from
        (new.loyalty_enabled, new.loyalty_earn_amount, new.loyalty_point_value, new.loyalty_min_redeem_points))
  execute function app.keep_old_settings('id');

create trigger store_settings_keep_old
  after update on public.store_settings
  for each row
  when (old.discount_approval_bps is distinct from new.discount_approval_bps)
  execute function app.keep_old_settings('store_id');

create trigger vouchers_keep_old
  after update on public.vouchers
  for each row
  when ((old.discount_type, old.discount_value, old.max_discount, old.min_subtotal, old.starts_at, old.ends_at)
        is distinct from
        (new.discount_type, new.discount_value, new.max_discount, new.min_subtotal, new.starts_at, new.ends_at))
  execute function app.keep_old_settings('id');

-- ---------------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------------

-- Marks a booked sale for review and tells the shop.
create or replace function app.flag_sale(p_order_id uuid, p_reasons text[])
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  o public.orders%rowtype;
  v_reasons text;
begin
  select string_agg(distinct x, '; ' order by x) into v_reasons from unnest(p_reasons) x;
  if v_reasons is null then
    return;
  end if;
  update public.orders
     set needs_review = true,
         review_reason = concat_ws('; ', nullif(review_reason, ''), v_reasons)
   where id = p_order_id
  returning * into o;
  insert into public.alerts (store_id, alert_type, severity, reference_type, reference_id, message, details)
  values (o.store_id, 'SALE_REVIEW', 'warning', 'order', o.id,
          format('Order %s was booked but needs a look: %s', o.order_number, v_reasons),
          jsonb_build_object('reasons', v_reasons, 'cashier_id', o.cashier_id));
end;
$$;

create or replace function app.employee_is_active(p_employee_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from public.employees e where e.id = p_employee_id and e.is_active)
$$;

-- app.employee_can, except that work a terminal did earlier and sends now
-- (sync_push) may name someone who was deactivated since. Their role and
-- store must still fit.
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
              and (r.scope = 'all_stores'
                   or exists (select 1 from public.employee_stores es
                              where es.employee_id = e.id and es.store_id = p_store_id))
              and (r.code = 'owner'
                   or exists (select 1 from public.role_permissions rp
                              where rp.role_id = r.id and rp.permission_code = p_permission))))
$$;

-- This terminal, or a revoked one of the same store: a till that was paired
-- again is a new device and still has to send and close its old shift.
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
           or (not d.is_active and d.store_id = app.current_device_store_id())))
$$;

-- What is wrong with a voucher discount under this version of the voucher.
create or replace function app.voucher_problem(v public.vouchers, p_at timestamptz, p_subtotal bigint, p_amount bigint)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_cap bigint;
begin
  if (v.starts_at is not null and p_at < v.starts_at) or (v.ends_at is not null and p_at >= v.ends_at) then
    return 'voucher is outside its valid period';
  end if;
  if p_subtotal < v.min_subtotal then
    return format('voucher requires minimum subtotal Rp %s', v.min_subtotal);
  end if;
  v_cap := case
    when v.discount_type = 'fixed' then v.discount_value
    else least(coalesce(v.max_discount, 9223372036854775807),
               ceil(greatest(p_subtotal, 0)::numeric * v.discount_value / 10000)::bigint)
  end;
  if p_amount > v_cap then
    return format('voucher discount %s exceeds limit %s', p_amount, v_cap);
  end if;
  return null;
end;
$$;

-- The error code when the points on a sale break this points rule, else null.
create or replace function app.loyalty_rule_problem(o public.orders, bp public.business_profile)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
    when not bp.loyalty_enabled then
      case when o.points_redeemed > 0 or o.points_earned > 0 then 'loyalty_disabled' end
    when o.points_earned <> floor(o.net_total::numeric / bp.loyalty_earn_amount)::integer then 'points_earned_mismatch'
    when o.points_discount <> o.points_redeemed::bigint * bp.loyalty_point_value then 'points_value_mismatch'
    when o.points_redeemed > 0 and o.points_redeemed < bp.loyalty_min_redeem_points then 'points_below_minimum'
  end
$$;

create or replace function app.loyalty_problem(o public.orders)
returns text
language sql
stable
security definer
set search_path = ''
as $$
  select app.loyalty_rule_problem(o, bp) from public.business_profile bp where bp.id = 1
$$;

create or replace function app.loyalty_rule_was_valid(o public.orders)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from app.settings_history h
    where h.source = 'business_profile'
      and h.changed_at > now() - interval '90 days'
      and app.loyalty_rule_problem(o, jsonb_populate_record(null::public.business_profile, h.old_row)) is null)
$$;

-- ---------------------------------------------------------------------------
-- Permission checks: accept staff deactivated since (app.staff_can)
-- ---------------------------------------------------------------------------
create or replace function app.assert_actor(p_employee_id uuid, p_store_id uuid, p_permission text, p_label text default 'employee')
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if p_employee_id is null then
    perform app.fail('invalid_input', p_label || ' is required');
  end if;
  if not app.is_device() and p_employee_id is distinct from app.current_employee_id() then
    perform app.fail('actor_mismatch', 'back-office callers act as themselves');
  end if;
  if not app.staff_can(p_employee_id, p_store_id, p_permission) then
    perform app.fail('permission_denied', format('%s lacks %s at this store', p_label, p_permission));
  end if;
end;
$$;

create or replace function app.assert_approver(p_employee_id uuid, p_store_id uuid, p_permission text)
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if p_employee_id is null then
    perform app.fail('approval_required', 'needs approval: ' || p_permission);
  end if;
  -- Only a paired terminal checks another employee's PIN before naming
  -- them. Staff signed in elsewhere (back office, API) approve as
  -- themselves only.
  if not app.is_device() and p_employee_id is distinct from app.current_employee_id() then
    perform app.fail('approval_requires_terminal',
      'another employee''s approval needs their PIN on a paired terminal');
  end if;
  if not app.staff_can(p_employee_id, p_store_id, p_permission) then
    perform app.fail('approval_denied', format('approver lacks %s at this store', p_permission));
  end if;
end;
$$;

-- ---------------------------------------------------------------------------
-- Booking sales: as in 20261108002200, but late sales are flagged
-- ---------------------------------------------------------------------------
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
  v_problem text;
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
    v_problem := app.loyalty_problem(o);
    -- The till may have used the points rule from before a change it had not
    -- seen yet. complete_order flags those sales.
    if v_problem is not null and not app.loyalty_rule_was_valid(o) then
      perform app.fail(v_problem, format('points_earned %s, points_redeemed %s for Rp %s, net %s',
        o.points_earned, o.points_redeemed, o.points_discount, o.net_total));
    end if;
  end if;
end;
$$;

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
  v_voucher_problem text;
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
  end if;

  select * into v_settings from public.store_settings where store_id = v_store;
  -- The highest limit in force lately: a till offline since then used it.
  select max((h.old_row ->> 'discount_approval_bps')::integer) into v_old_approval_bps
  from app.settings_history h
  where h.source = 'store_settings' and h.row_id = v_store::text and h.changed_at > now() - interval '90 days';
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
      -- Off, or no longer for this store: the till had not heard yet.
      if not v_promo.is_active
         or (exists (select 1 from public.promotion_stores ps where ps.promotion_id = v_promo.id)
             and not exists (select 1 from public.promotion_stores ps
                             where ps.promotion_id = v_promo.id and ps.store_id = v_store)) then
        v_reviews := v_reviews || 'promotion_inactive'::text;
      end if;
    elsif v_disc ->> 'source' = 'voucher' then
      select * into v_voucher from public.vouchers vo where vo.id = (v_disc ->> 'voucher_id')::uuid;
      if not found then
        perform app.fail('voucher_invalid', 'voucher not found');
      end if;
      if not v_voucher.is_active then
        v_reviews := v_reviews || 'voucher_inactive'::text;
      end if;
      v_voucher_problem := app.voucher_problem(v_voucher, v_ordered_at, v_bill_base, (v_disc ->> 'amount')::bigint);
      if v_voucher_problem is not null then
        if not exists (
          select 1 from app.settings_history h
          where h.source = 'vouchers' and h.row_id = v_voucher.id::text and h.changed_at > now() - interval '90 days'
            and app.voucher_problem(jsonb_populate_record(null::public.vouchers, h.old_row), v_ordered_at, v_bill_base,
                                    (v_disc ->> 'amount')::bigint) is null) then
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

-- ---------------------------------------------------------------------------
-- Shifts of a revoked terminal (app.is_own_or_retired_device)
-- ---------------------------------------------------------------------------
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
  if app.is_device() and not app.is_own_or_retired_device(s.device_id) then
    perform app.fail('shift_other_device', 'the shift belongs to another terminal');
  end if;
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
  v_expected bigint;
begin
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
    if app.is_device() and not app.is_own_or_retired_device(v_shift_row.device_id) then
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
    if app.is_device() and not app.is_own_or_retired_device(v_shift.device_id) then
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
    if (app.is_device() and not app.is_own_or_retired_device(v_inbox.device_id))
       or (not app.is_device() and v_inbox.auth_user_id is distinct from auth.uid()) then
      return jsonb_build_object('status', 'rejected', 'code', 'permission_denied',
                                'message', 'client_uuid belongs to another principal');
    end if;
    return jsonb_build_object('status', 'duplicate', 'result', v_inbox.result);
  end if;

  begin
    -- See app.staff_can. An error undoes this setting with the rest.
    perform set_config('app.in_sync', '1', true);
    v_result := coalesce(app.sync_dispatch(p_entity, p_action, p_payload), '{}'::jsonb);
    perform set_config('app.in_sync', '', true);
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
      return jsonb_build_object('status', 'rejected', 'code', v_code, 'message', v_message, 'sqlstate', v_state);
  end;

  update public.devices set last_seen_at = now() where id = app.current_device_id();
  return jsonb_build_object('status', 'applied', 'result', v_result);
end;
$$;

-- ---------------------------------------------------------------------------
-- return_due: QRIS money to give back by hand (a void or a QRIS refund only
-- changes the books; nothing here sends money to the customer)
-- ---------------------------------------------------------------------------
drop function public.gateway_charge_list(uuid, date, date);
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
  matched boolean,
  return_due bigint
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
         exists (select 1 from public.payments pay where pay.id = c.id),
         case
           when not exists (select 1 from public.payments pay where pay.id = c.id) then 0
           when o.status = 'voided' then c.amount
           else least(c.amount, coalesce((select sum(r.amount) from public.refunds r
                                          where r.order_id = o.id and r.method_type = 'qris'), 0))
         end::bigint
  from public.gateway_charges c
  join public.stores s on s.id = c.store_id
  left join public.orders o on o.id = c.order_id
  where c.store_id = any (v_allowed)
    and (p_store_id is null or c.store_id = p_store_id)
    and (c.created_at at time zone s.timezone)::date between p_from and p_to
  order by c.created_at desc
  limit 500;
end;
$$;

revoke execute on function public.gateway_charge_list(uuid, date, date) from public, anon;
grant execute on function public.gateway_charge_list(uuid, date, date) to authenticated, service_role;

revoke execute on function
  app.keep_old_settings(),
  app.flag_sale(uuid, text[]),
  app.employee_is_active(uuid),
  app.staff_can(uuid, uuid, text),
  app.is_own_or_retired_device(uuid),
  app.voucher_problem(public.vouchers, timestamptz, bigint, bigint),
  app.loyalty_rule_problem(public.orders, public.business_profile),
  app.loyalty_problem(public.orders),
  app.loyalty_rule_was_valid(public.orders)
from public, anon, authenticated;
grant execute on function
  app.keep_old_settings(),
  app.flag_sale(uuid, text[]),
  app.employee_is_active(uuid),
  app.staff_can(uuid, uuid, text),
  app.is_own_or_retired_device(uuid),
  app.voucher_problem(public.vouchers, timestamptz, bigint, bigint),
  app.loyalty_rule_problem(public.orders, public.business_profile),
  app.loyalty_problem(public.orders),
  app.loyalty_rule_was_valid(public.orders)
to service_role;

-- ---------------------------------------------------------------------------
-- A till that lost its login pairs as a new device while its earlier self is
-- still active, so the old shift would look like another terminal's. Right
-- after pairing (with a manager's code) it may retire that earlier device.
-- ---------------------------------------------------------------------------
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
  select * into v_new from public.devices where id = app.current_device_id();
  if not found or v_new.paired_at < now() - interval '15 minutes' then
    perform app.fail('permission_denied', 'only a terminal that was just paired can retire its earlier self');
  end if;
  select * into v_old from public.devices where id = p_device_id for update;
  if not found or v_old.store_id <> v_new.store_id or v_old.id = v_new.id then
    perform app.fail('device_not_found');
  end if;
  if not v_old.is_active then
    return;
  end if;
  update public.devices set is_active = false, revoked_at = now(), revoked_by = v_new.paired_by where id = v_old.id;
  insert into public.audit_log (store_id, device_id, actor_employee_id, action, entity_type, entity_id, details)
  values (v_old.store_id, v_new.id, v_new.paired_by, 'device.replaced', 'device', v_old.id,
          jsonb_build_object('code', v_old.code, 'new_code', v_new.code));
end;
$$;
revoke execute on function public.retire_previous_device(uuid) from public, anon;
grant execute on function public.retire_previous_device(uuid) to authenticated, service_role;
