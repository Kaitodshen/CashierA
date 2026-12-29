-- Disposable database fixture only. Model the automatic public-schema grants
-- of older hosted projects before running any CashierA migrations.
-- https://supabase.com/docs/guides/api/securing-your-api
alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
alter default privileges in schema public grant all on sequences to anon, authenticated, service_role;
alter default privileges in schema public grant execute on functions to anon, authenticated, service_role;
