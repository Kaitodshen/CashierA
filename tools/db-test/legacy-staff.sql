-- Fixture for the in-memory runner only. Emulate a prior installation with
-- a fourth output column. The test requires the upgrade to replace the stub.
drop function public.staff_overview();
create function public.staff_overview()
returns table (employee_id uuid, has_pin boolean, login_confirmed boolean, can_manage boolean)
language plpgsql stable security invoker set search_path = '' as $$
begin
  raise exception 'legacy staff fixture was never upgraded';
end;
$$;
revoke execute on function public.staff_overview() from public, anon;
grant execute on function public.staff_overview() to authenticated, service_role;
