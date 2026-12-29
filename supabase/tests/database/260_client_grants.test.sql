-- Check effective permissions, including rights a role inherits via PUBLIC.
begin;
create extension if not exists pgtap with schema extensions;
select plan(7);

select ok(not exists (
  select from pg_class c cross join (values ('anon'), ('authenticated')) roles(actor)
  where c.relnamespace = 'public'::regnamespace and c.relkind in ('r','p')
    and (has_table_privilege(actor, c.oid, 'TRUNCATE, TRIGGER, REFERENCES')
      or has_any_column_privilege(actor, c.oid, 'REFERENCES')
      or case when current_setting('server_version_num')::int >= 170000
              then has_table_privilege(actor, c.oid, 'MAINTAIN') else false end)
), 'client roles have no administrative table privileges');

select ok(not exists (
  select from pg_class c
  where c.relnamespace = 'public'::regnamespace and c.relkind = 'S'
    and (has_sequence_privilege('anon', c.oid, 'USAGE, SELECT, UPDATE')
      or has_sequence_privilege('authenticated', c.oid, 'UPDATE'))
), 'anonymous users have no sequence access and terminals cannot reset counters');
select ok(not has_sequence_privilege('authenticated', 'public.goods_receipt_seq', 'USAGE, SELECT, UPDATE'),
  'clients cannot consume goods receipt numbers directly');
select ok(has_sequence_privilege('service_role', 'public.goods_receipt_seq', 'USAGE'),
  'the service can allocate goods receipt numbers');

select ok(not has_any_column_privilege('anon', 'public.gateway_charges', 'SELECT'),
  'anonymous users cannot read QRIS columns');
select is((
  select array_agg(attname::text order by attname) from pg_attribute
  where attrelid = 'public.gateway_charges'::regclass and attnum > 0 and not attisdropped
    and has_column_privilege('authenticated', attrelid, attnum, 'SELECT')
), array['amount','device_id','id','order_id','status','store_id','updated_at'],
  'the terminal can read exactly the seven QRIS tracking columns');
select ok(has_table_privilege('service_role', 'public.gateway_charges', 'SELECT'),
  'the service retains full QRIS read access');
select * from finish();
rollback;
