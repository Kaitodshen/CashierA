begin;
create extension if not exists pgtap with schema extensions;
select plan(6);
create temporary table tablet_pair (code text);
grant select, insert on tablet_pair to authenticated;
insert into auth.users (id,aud,role,is_anonymous,created_at,updated_at)
values(tests.uuid('ipad-test'),'authenticated','authenticated',true,now(),now());

select tests.act_as(tests.id('user.manager_pst'));
insert into tablet_pair select public.create_device_pairing_code(tests.id('store.pst'),'iPad Air')->>'code';
select tests.act_as(tests.uuid('ipad-test'));
select is(public.pair_device((select code from tablet_pair),'iOS','0.2.0')->>'device_code','T2','pair iPad');
select is((select platform from public.devices where auth_user_id=auth.uid()),'ios','normalized platform');
select tests.act_as_postgres();

insert into auth.mfa_factors(id,user_id,factor_type,status,created_at,updated_at)
values(tests.uuid('owner-factor'),tests.id('user.owner'),'totp','verified',now(),now());
select tests.act_as(tests.id('user.owner'));
select is(public.current_principal()->>'kind','none','enrolled owner must complete MFA');
select is((select count(*)::integer from public.stores),0,'no store data while waiting for MFA');
select is((select count(*)::integer from public.employees),0,'no employee data while waiting for MFA');
select set_config('request.jwt.claims',json_build_object('sub',tests.id('user.owner'),'role','authenticated','aal','aal2')::text,true);
select is(public.current_principal()->>'kind','employee','AAL2 restores owner access');
select * from finish();
rollback;
