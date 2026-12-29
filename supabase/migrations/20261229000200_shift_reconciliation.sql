-- A return goes back by its original method. Keep separate approval and
-- count previous returns, including returns still owed by a provider.
create function app.guard_refund_method()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_received bigint;
  v_returned bigint;
begin
  if new.approved_by is null or new.employee_id = new.approved_by then
    perform app.fail('independent_approval', 'a different employee must approve the refund');
  end if;
  -- Include electronic returns in the shift in which staff recorded them.
  if new.method_type <> 'cash' then
    perform app.assert_open_shift(new.shift_id, new.store_id);
  end if;
  perform 1 from public.orders where id = new.order_id for update;
  select coalesce(sum(p.amount), 0) into v_received from public.payments p
   where p.order_id = new.order_id and p.status = 'paid' and p.method_type = new.method_type;
  select v_received + coalesce(sum(p.amount), 0) into v_received
    from public.receivables r join public.receivable_payments p on p.receivable_id = r.id
   where r.order_id = new.order_id and p.method_type = new.method_type;
  select coalesce(sum(r.amount), 0) into v_returned from public.refunds r
    where r.order_id = new.order_id and r.method_type = new.method_type;
  if new.amount > v_received - v_returned then
    perform app.fail('refund_method_limit', 'refund exceeds the amount received by this method');
  end if;
  return new;
end;
$$;
create trigger refunds_method_limit before insert on public.refunds
  for each row execute function app.guard_refund_method();

-- A till must explain a difference it counted. A difference caused by a
-- later offline sync is handled by the existing server reconciliation alert.
create function app.guard_shift_handover()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if old.status = 'open' and new.status = 'closed' then
    if new.counted_cash <> coalesce(new.client_expected_cash, new.expected_cash)
       and nullif(btrim(new.close_note), '') is null then
      perform app.fail('shift_note_required');
    end if;
    if exists (select 1 from public.orders o
      join public.gateway_charges g on g.order_id = o.id
      where o.shift_id = new.id and o.status in ('open', 'held')
        and g.status in ('pending','paid')) then
      perform app.fail('split_pending', 'resolve QRIS bills before closing the shift');
    end if;
  end if;
  return new;
end;
$$;
create trigger shifts_require_handover before update of status on public.shifts
  for each row execute function app.guard_shift_handover();
revoke execute on function app.guard_refund_method(), app.guard_shift_handover() from public, anon, authenticated;

-- Apply each QRIS refund once, oldest paid charge first. Determine earlier
-- allocations across all dates before filtering the report period.
create function app.qris_allocated_return(p_charge uuid)
returns bigint language sql stable security definer set search_path = '' as $$
  select case when o.status = 'voided' then c.amount
    else least(c.amount, greatest(0,
      coalesce((select sum(r.amount) from public.refunds r
                 where r.order_id = c.order_id and r.method_type = 'qris'), 0) -
      coalesce((select sum(g.amount) from public.gateway_charges g
                  join public.payments prior on prior.id = g.id and prior.order_id = g.order_id
                 where g.order_id = c.order_id and g.status = 'paid'
                   and (g.paid_at, g.id) < (c.paid_at, c.id)), 0)
    ))::bigint end
  from public.gateway_charges c join public.orders o on o.id = c.order_id
  join public.payments p on p.id = c.id and p.order_id = c.order_id
  where c.id = p_charge and c.status = 'paid'
$$;
revoke execute on function app.qris_allocated_return(uuid) from public, anon, authenticated;

-- External returns are confirmed separately. There is no cashier or
-- dashboard RPC that marks money returned. A trusted provider integration
-- must supply a verified unique provider refund reference and amount.
create table app.qris_return_evidence (
  charge_id uuid not null references public.gateway_charges(id),
  provider_ref text primary key check (length(btrim(provider_ref)) between 1 and 128 and provider_ref = btrim(provider_ref)),
  amount bigint not null check (amount > 0),
  verified_at timestamptz not null default now()
);
create index qris_return_evidence_charge_idx on app.qris_return_evidence(charge_id);
revoke all on app.qris_return_evidence from public, anon, authenticated;
alter table app.qris_return_evidence enable row level security;

create function public.gateway_record_return(p_charge uuid, p_provider_ref text, p_amount bigint)
returns boolean language plpgsql security definer set search_path = '' as $$
declare
  c public.gateway_charges%rowtype;
  v_due bigint;
begin
  select * into c from public.gateway_charges where id = p_charge and status = 'paid' for update;
  if not found then perform app.fail('charge_not_found'); end if;
  if exists (select 1 from app.qris_return_evidence where provider_ref = p_provider_ref
             and charge_id = c.id and amount = p_amount) then return false; end if;
  select coalesce(app.qris_allocated_return(c.id), 0) - coalesce(sum(e.amount), 0)
    into v_due from app.qris_return_evidence e where e.charge_id = c.id;
  if p_amount is null or p_amount <= 0 or p_amount > v_due then
    perform app.fail('refund_method_limit', 'return exceeds the outstanding obligation');
  end if;
  insert into app.qris_return_evidence(charge_id, provider_ref, amount)
    values (c.id, p_provider_ref, p_amount);
  insert into public.audit_log(store_id,device_id,action,entity_type,entity_id,details)
    values(c.store_id,c.device_id,'payment.return_verified','gateway_charge',c.id,
      jsonb_build_object('amount',p_amount,'reference',p_provider_ref));
  return true;
end;
$$;
revoke execute on function public.gateway_record_return(uuid,text,bigint) from public, anon, authenticated;
grant execute on function public.gateway_record_return(uuid,text,bigint) to service_role;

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
         greatest(0, coalesce(app.qris_allocated_return(c.id), 0) -
           coalesce((select sum(e.amount) from app.qris_return_evidence e where e.charge_id = c.id), 0))::bigint
  from public.gateway_charges c
  join public.stores s on s.id = c.store_id
  where c.store_id = any (v_allowed)
    and (p_store_id is null or c.store_id = p_store_id)
    and (c.created_at at time zone s.timezone)::date between p_from and p_to
  order by c.created_at desc, c.id
  limit 500;
end;
$$;
