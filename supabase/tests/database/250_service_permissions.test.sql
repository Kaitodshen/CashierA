-- Verify effective permissions (including PUBLIC and inherited grants) after
-- all migrations. Check every overload of the service-only operations.
begin;
create extension if not exists pgtap with schema extensions;
select plan(8);

create temporary table server_functions as
select p.oid, p.proname from pg_proc p join pg_namespace n on n.oid = p.pronamespace
where n.nspname = 'public' and p.proname in (
  'gateway_charge_attach', 'gateway_charge_settle', 'gateway_charge_claim_check',
  'gateway_charge_claim_cancel', 'gateway_charges_due', 'gateway_record_return', 'gateway_charge_log_mismatch',
  'link_staff_login', 'audit_staff_invite_resend'
);
select is((select count(distinct proname)::int from server_functions), 9,
  'all payment and staff service operations exist');
select ok((select bool_and(has_function_privilege('service_role', oid, 'EXECUTE')) from server_functions),
  'the service can perform its work');
select ok(not exists (select from server_functions where has_function_privilege('anon', oid, 'EXECUTE')),
  'no anonymous execution of service operations');
select ok(not exists (select from server_functions where has_function_privilege('authenticated', oid, 'EXECUTE')),
  'no end-user execution of service operations');

create temporary table protected_records as
select unnest(array['public.gateway_charges'::regclass, 'app.qris_return_evidence'::regclass,
  'public.payments'::regclass, 'public.refunds'::regclass, 'public.refund_items'::regclass,
  'public.receivable_payments'::regclass, 'public.sync_inbox'::regclass,
  'public.audit_log'::regclass]) as relation;
select ok(not exists (
  select from protected_records cross join (values ('anon'), ('authenticated')) roles(actor)
  where has_table_privilege(actor, relation, 'INSERT, UPDATE, DELETE, TRUNCATE, TRIGGER, REFERENCES')
     or has_any_column_privilege(actor, relation, 'INSERT, UPDATE, REFERENCES')
), 'clients cannot directly write payment, evidence, sync or audit records');
select ok(not exists (
  select from protected_records r join pg_class c on r.relation = c.oid where not c.relrowsecurity
), 'row security is enabled on protected records, including private return evidence');
select ok(not exists (
  select from (values ('anon'), ('authenticated')) roles(actor)
  where has_any_column_privilege(actor, 'app.qris_return_evidence', 'SELECT')
), 'raw refund verification records stay private');
select ok(not exists (
  select from (values ('anon'), ('authenticated')) roles(actor)
  where has_any_column_privilege(actor, 'public.sync_inbox', 'SELECT')
), 'clients receive sync results through the RPC only');
select * from finish();
rollback;
