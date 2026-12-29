-- Split the existing totals validator at the payment checks so held bills
-- receive exactly the same line, discount and tax validation as sales.
create or replace function app.validate_order_pricing(p_order_id uuid)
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
  v_base bigint;
  v_service bigint;
  v_tax bigint;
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
end;
$$;
revoke execute on function app.validate_order_pricing(uuid) from public, anon, authenticated;

create or replace function app.validate_order_totals(p_order_id uuid)
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  o public.orders%rowtype;
  v_pay record;
  v_problem text;
begin
  select * into o from public.orders where id = p_order_id;

  perform app.validate_order_pricing(p_order_id);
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

-- A register must sync its held order before requesting a QR. Keep the same
-- order lock as order.upsert to serialize new attempts, edits and completion.
alter table public.gateway_charges add column order_version integer,
  add column next_check_at timestamptz;
create index gateway_charges_order_idx on public.gateway_charges (order_id, status);
-- Preserve existing unmatched records for reconciliation. Only new
-- versioned reservations participate in this additional uniqueness check.
create unique index gateway_one_pending_per_bill on public.gateway_charges (order_id)
  where status = 'pending' and order_version is not null;

-- Terminals can watch their own charge. Provider payloads stay server-side.
revoke select on public.gateway_charges from authenticated;
grant select (id, store_id, device_id, order_id, status, amount, updated_at)
  on public.gateway_charges to authenticated;
alter policy gateway_charges_select on public.gateway_charges using (
  device_id = (select app.current_device_id()) and store_id = (select app.current_device_store_id())
);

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
    -- A lost response must still be recoverable when the shift or method closes.
    return public.gateway_charge_cancel_authorize(v_id);
  end if;
  if not exists (
    select 1 from public.payment_methods m join public.store_payment_methods s on s.payment_method_id = m.id
    where m.id = v_method and m.is_active and m.method_type = 'qris' and m.gateway = 'midtrans'
      and s.store_id = v_store and s.is_enabled
  ) then
    perform app.fail('payment_method_invalid');
  end if;
  -- Serialize new attempts with the shift handover check.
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
  values (v_id, v_store, v_device, v_method, o.id, o.order_number, o.version, v_amount, 'midtrans');
  return jsonb_build_object('id', v_id, 'status', 'pending', 'amount', v_amount, 'provider', 'midtrans');
end;
$$;

-- Verification and cancellation both require the originating device.
create or replace function public.gateway_charge_cancel_authorize(p_id uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if auth.role() is distinct from 'service_role' and not app.is_device() then
    perform app.fail('permission_denied');
  end if;
  return public.gateway_charge_status(p_id);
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
    'expires_at', c.expires_at, 'paid_at', c.paid_at);
end;
$$;

-- One 15s upstream timeout plus a safety margin, shared by all Edge instances.
create function public.gateway_charge_claim_check(p_id uuid)
returns boolean language plpgsql security definer set search_path = '' as $$
begin
  update public.gateway_charges set next_check_at = clock_timestamp() + interval '16 seconds'
   where id = p_id and status = 'pending' and (next_check_at is null or next_check_at <= clock_timestamp());
  return found;
end;
$$;
revoke execute on function public.gateway_charge_claim_check(uuid) from public, anon, authenticated;
grant execute on function public.gateway_charge_claim_check(uuid) to service_role;

-- A server job can recheck parked bills with no terminal connected. The
-- per-attempt lease above is shared with the register's manual status button.
create index gateway_charges_due_idx on public.gateway_charges
  ((coalesce(next_check_at, created_at))) where status = 'pending';
create function public.gateway_charges_due()
returns uuid[] language sql stable security definer set search_path = '' as $$
  select array(
    select id from public.gateway_charges
    where status = 'pending' and created_at <= now() - interval '10 seconds'
      and coalesce(next_check_at, created_at) <= now()
    order by coalesce(next_check_at, created_at), id limit 12
  )
$$;
revoke execute on function public.gateway_charges_due() from public, anon, authenticated;
grant execute on function public.gateway_charges_due() to service_role;

-- A status arriving before attach may establish the reference first. A later
-- response must never replace it. Serialize paid transitions with reservation.
create function app.guard_gateway_reference()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if (old.provider_ref is not null and new.provider_ref is distinct from old.provider_ref)
     or (new.status = 'paid' and nullif(btrim(new.provider_ref), '') is null)
     or (old.qr_string is not null and new.qr_string is distinct from old.qr_string) then
    perform app.fail('charge_conflict');
  end if;
  if new.status = 'paid' and old.status <> 'paid' then
    perform 1 from public.orders where id = new.order_id for update;
  end if;
  return new;
end;
$$;
create trigger gateway_reference_guard before update of provider_ref, qr_string, status
on public.gateway_charges for each row execute function app.guard_gateway_reference();

-- Prevent old clients or a second register from switching an unresolved QR to
-- cash. A completed order must actually apply every recorded QRIS payment.
create function app.guard_qris_order()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if old.status not in ('open', 'held') then return new; end if;
  if exists (select 1 from public.gateway_charges where order_id = old.id and status = 'pending') then
    perform app.fail('gateway_unconfirmed', 'resolve the pending payment first');
  end if;
  if exists (select 1 from public.gateway_charges g where g.order_id = old.id and g.status = 'paid'
      and (new.grand_total <> old.grand_total or new.status = 'cancelled'
        or new.device_id is distinct from old.device_id
        or (app.is_device() and g.device_id is distinct from app.current_device_id())
        or (new.status = 'completed' and not exists (
          select 1 from public.payments p where p.id = g.id and p.order_id = old.id
            and p.provider = g.provider and p.amount = g.amount and p.status = 'paid')))) then
    perform app.fail('gateway_unconfirmed', 'preserve verified payments on the original bill');
  end if;
  return new;
end;
$$;
create trigger orders_guard_qris before update of version, status, grand_total, device_id
on public.orders for each row execute function app.guard_qris_order();
revoke execute on function app.guard_gateway_reference(), app.guard_qris_order() from public, anon, authenticated;

-- Enforce the store's explicit manual electronic tender settings during
-- sync. A previously verified payment must remain bookable after a shutdown.
-- Repayments have only a method type and cannot carry a gateway charge.
create function app.check_manual_electronic_method()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_method uuid;
begin
  if new.method_type not in ('qris', 'card', 'transfer', 'ewallet') then
    return new;
  end if;
  if tg_table_name = 'payments' then
    v_method := new.payment_method_id;
    if exists (select 1 from public.payment_methods where id = v_method and gateway is not null) then
      -- The separate payments_gateway_check trigger verifies all such rows.
      return new;
    end if;
  end if;
  if not exists (
    select 1 from public.payment_methods m
    join public.store_payment_methods s on s.payment_method_id = m.id
    where s.store_id = new.store_id and s.is_enabled and m.is_active
      and m.gateway is null and m.method_type = new.method_type
      and (v_method is null or m.id = v_method)
  ) then
    perform app.fail('payment_method_invalid', 'manual electronic method disabled at this store');
  end if;
  return new;
end;
$$;
revoke execute on function app.check_manual_electronic_method() from public, anon, authenticated;
create trigger payments_manual_method before insert or update of payment_method_id, method_type, store_id
on public.payments for each row execute function app.check_manual_electronic_method();
create trigger repayments_manual_method before insert or update of method_type, store_id
on public.receivable_payments for each row execute function app.check_manual_electronic_method();
