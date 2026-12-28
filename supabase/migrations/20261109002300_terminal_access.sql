-- Flutter uses iOS / macOS. Preserve the lowercase database contract for
-- existing clients as well as newer clients that normalize before pairing.
create function app.normalize_device_platform()
returns trigger language plpgsql set search_path = '' as $$
begin
  new.platform := lower(new.platform);
  return new;
end;
$$;
revoke all on function app.normalize_device_platform() from public, anon, authenticated;
create trigger normalize_device_platform before insert or update of platform
on public.devices for each row execute function app.normalize_device_platform();

-- When an employee has opted in to MFA, restrict the employee principal
-- until the signed token confirms the second factor. Terminal identities
-- are still separate and never inherit a linked employee's permissions.
create or replace function app.current_employee_id()
returns uuid language sql stable security definer set search_path = '' as $$
  select e.id from public.employees e
   where not app.is_device() and e.auth_user_id = auth.uid() and e.is_active
     and (auth.jwt()->>'aal' = 'aal2' or not exists (
       select 1 from auth.mfa_factors f
        where f.user_id = e.auth_user_id and f.status = 'verified'
     ))
$$;

create or replace function app.is_owner()
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.employees e join public.roles r on r.id=e.role_id
     where e.id=app.current_employee_id() and r.code='owner'
  )
$$;

-- Reading one’s own staff profile also requires an active employee session.
create or replace function app.can_see_employee(p_employee_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select
    p_employee_id = app.current_employee_id()
    or app.is_owner()
    or exists (
      select 1 from public.employee_stores es
      where es.employee_id = p_employee_id and es.store_id = any (app.store_ids_with()))
    or (app.has_permission('employee.manage')
        and not exists (select 1 from public.employee_stores es where es.employee_id = p_employee_id))
    or (app.is_member() and exists (
      select 1 from public.employees e join public.roles r on r.id = e.role_id
      where e.id = p_employee_id and r.scope = 'all_stores'))
$$;
