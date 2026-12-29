-- The legacy list is capped at 500. Compute totals over the full authorized
-- period and return only one detail page, all from the same statement snapshot.
create function public.gateway_charge_report(
  p_store_id uuid, p_from date, p_to date, p_only_unmatched boolean default false,
  p_before uuid default null
) returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  v_allowed uuid[] := app.report_stores(p_store_id);
  v_before timestamptz;
  v_size constant integer := 50;
begin
  perform app.report_period(p_from, p_to);
  if p_before is not null then
    select c.created_at into v_before
    from public.gateway_charges c join public.stores s on s.id = c.store_id
    where c.id = p_before and c.store_id = any(v_allowed)
      and (c.created_at at time zone s.timezone)::date between p_from and p_to;
    if not found then perform app.fail('invalid_cursor'); end if;
  end if;
  return (
    with charges as materialized (
      select c.id as charge_id, s.code as store_code, c.order_number, c.amount, c.status,
             c.provider_ref, c.created_at, c.paid_at, pay.id is not null as matched,
             case when pay.id is null then 0 else greatest(0,
               coalesce(app.qris_allocated_return(c.id), 0) -
               coalesce((select sum(e.amount) from app.qris_return_evidence e where e.charge_id = c.id), 0)
             )::bigint end as return_due
      from public.gateway_charges c
      join public.stores s on s.id = c.store_id
      left join public.payments pay on pay.id = c.id and pay.order_id = c.order_id
      where c.store_id = any(v_allowed)
        and (c.created_at at time zone s.timezone)::date between p_from and p_to
    ), candidates as (
      select * from charges
      where (not coalesce(p_only_unmatched, false) or (status = 'paid' and not matched))
        and (p_before is null or (created_at, charge_id) < (v_before, p_before))
      order by created_at desc, charge_id desc limit v_size + 1
    ), page as (
      select * from candidates order by created_at desc, charge_id desc limit v_size
    )
    select jsonb_build_object(
      'paid_count', count(*) filter (where status = 'paid'),
      'paid_total', coalesce(sum(amount) filter (where status = 'paid'), 0),
      'unmatched_count', count(*) filter (where status = 'paid' and not matched),
      'unmatched_total', coalesce(sum(amount) filter (where status = 'paid' and not matched), 0),
      'return_count', count(*) filter (where return_due > 0),
      'return_total', coalesce(sum(return_due), 0),
      'has_more', (select count(*) > v_size from candidates),
      'rows', coalesce((select jsonb_agg(p order by p.created_at desc, p.charge_id desc) from page p), '[]'::jsonb)
    ) from charges
  );
end;
$$;

revoke execute on function public.gateway_charge_report(uuid,date,date,boolean,uuid) from public, anon;
grant execute on function public.gateway_charge_report(uuid,date,date,boolean,uuid) to authenticated, service_role;
