begin;
create extension if not exists pgtap with schema extensions;
select plan(13);

-- One old paid charge behind 550 newer attempts with identical timestamps.
-- Include an out-of-scope store and another day to check both filters.
insert into public.gateway_charges
  (id, store_id, payment_method_id, order_id, amount, provider, status, created_at, paid_at)
select tests.uuid('240:charge:' || i),
       tests.id(case when i = 552 then 'store.bks' else 'store.pst' end),
       (select id from public.payment_methods where code = 'qris_dynamic'),
       tests.uuid('240:order:' || i), 4000, 'midtrans',
       case when i between 2 and 551 then 'expired' else 'paid' end,
       case when i = 1 then '2026-10-01 09:00+07'::timestamptz
            when i = 553 then '2026-10-02 00:00+07'::timestamptz
            else '2026-10-01 11:00+07'::timestamptz end,
       case when i not between 2 and 551 then '2026-10-01 17:01+00'::timestamptz end
from generate_series(1, 553) i;

select ok(not has_function_privilege('anon',
  'public.gateway_charge_report(uuid,date,date,boolean,uuid)', 'execute'), 'no anonymous report access');
select tests.act_as(tests.id('user.manager_pst'));
create temporary table report_pages as
with recursive pages(n, doc) as (
  select 1, public.gateway_charge_report(null, '2026-10-01', '2026-10-01')
  union all
  select n + 1, public.gateway_charge_report(null, '2026-10-01', '2026-10-01', false,
    (doc -> 'rows' -> -1 ->> 'charge_id')::uuid)
  from pages where (doc ->> 'has_more')::boolean and n < 14
)
select * from pages;
select is((select count(*)::int from report_pages), 12, 'stops after the final page');
select ok((select bool_and(jsonb_array_length(doc -> 'rows') = case when n = 12 then 1 else 50 end)
  from report_pages), 'bounded pages');
select is((select count(distinct row_data ->> 'charge_id')::int from report_pages,
  lateral jsonb_array_elements(doc -> 'rows') row_data), 551, 'ties skip and repeat no charges');
select ok((select bool_and(doc @> '{"paid_count":1,"paid_total":4000,"unmatched_count":1,
  "unmatched_total":4000,"return_count":0,"return_total":0}') from report_pages),
  'totals include the oldest payment on every page and exclude the other store and day');
select is((select doc -> 'rows' -> 0 ->> 'charge_id' from report_pages where n = 12),
  tests.uuid('240:charge:1')::text, 'last payment is reachable');
select ok((select doc @> '{"has_more":false,"paid_total":4000}'
  and jsonb_array_length(doc -> 'rows') = 1 and doc -> 'rows' -> 0 ->> 'charge_id' = tests.uuid('240:charge:1')::text
  from (select public.gateway_charge_report(tests.id('store.pst'), '2026-10-01', '2026-10-01', true) doc) r),
  'unmatched filter applies before paging');
select ok(public.gateway_charge_report(null, '2026-10-03', '2026-10-03') @>
  '{"rows":[],"has_more":false,"paid_total":0,"return_total":0,"unmatched_total":0}', 'empty period');
select throws_ok($$ select public.gateway_charge_report(tests.id('store.bks'), '2026-10-01', '2026-10-01') $$,
  'P0001', null, 'manager cannot query another store');
select throws_ok($$ select public.gateway_charge_report(null, '2026-10-01', '2026-10-01', false, tests.uuid('240:charge:552')) $$,
  'P0001', null, 'out-of-scope cursor refused');
select throws_ok($$ select public.gateway_charge_report(null, '2026-10-01', '2026-10-01', false, tests.uuid('240:charge:553')) $$,
  'P0001', null, 'cursor outside period refused');
select throws_ok($$ select public.gateway_charge_report(null, '2026-10-02', '2026-10-01') $$,
  'P0001', null, 'invalid reporting period refused');
select tests.act_as(tests.id('user.cashier_pst'));
select throws_ok($$ select public.gateway_charge_report(null, '2026-10-01', '2026-10-01') $$,
  'P0001', null, 'cashier cannot open payment reports');
select * from finish();
rollback;
