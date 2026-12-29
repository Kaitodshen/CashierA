// Bounded, synthetic traffic on the runner's in-memory PGlite database.
// Requests queue on one connection. Latency includes time waiting in the queue.
import assert from 'node:assert/strict';
import { performance } from 'node:perf_hooks';

export async function verifyOfflineBurst(db) {
  const count = 300;
  const batch = 12;
  const opening = 100000;
  const total = count * 4000;
  const terminal = fn => db.transaction(async tx => {
    await tx.query("select tests.act_as(tests.id('user.device_pst'))");
    return fn(tx);
  });
  const stock = async () => Number((await db.query(`
    select quantity from public.stock_levels
    where store_id = tests.id('store.pst') and variant_id = tests.variant('MNM-AIR-600')
  `)).rows[0].quantity);
  const before = await stock();
  await terminal(tx => tx.query(`select tests.open_shift('stress:shift',
    tests.id('store.pst'), tests.id('emp.eko'), $1)`, [opening]));
  const { rows } = await db.query(`
    select tests.uuid('stress:queue:' || i) as request, tests.uuid('stress:new:' || i) as requeue,
      tests.order_payload(tests.uuid('stress:order:' || i), tests.id('store.pst'),
        tests.uuid('stress:shift'), tests.id('emp.eko'), 'PST-T1-LOAD-' || lpad(i::text, 4, '0'),
        '[{"sku":"MNM-AIR-600","qty":"1"}]', 'completed', 1,
        '{"payments":[{"method":"cash","tendered":5000}]}') as bill
    from generate_series(1, $1::int) i`, [count]);

  const timings = [];
  async function send(row, mode) {
    const start = performance.now();
    const response = await terminal(tx => tx.query(
      "select public.sync_push($1, 'order', 'upsert', $2::jsonb) as receipt",
      [mode === 'requeue' ? row.requeue : row.request, JSON.stringify(row.bill)]));
    timings.push(performance.now() - start);
    const result = response.rows[0].receipt;
    assert.equal(result.status, mode === 'retry' ? 'duplicate' : 'applied', JSON.stringify(result));
    if (mode === 'requeue') assert.equal(result.result.noop, true);
  }
  const start = performance.now();
  for (let i = 0; i < count; i += batch) {
    const sales = rows.slice(i, i + batch);
    await Promise.all(sales.map(row => send(row, 'sale')));
    await Promise.all(sales.reverse().flatMap(row => [send(row, 'retry'), send(row, 'requeue')]));
  }
  const elapsed = (performance.now() - start) / 1000;
  assert.equal(timings.length, count * 3);
  const { rows: [summary] } = await db.query(`
    with sales as (select * from public.orders where shift_id = tests.uuid('stress:shift'))
    select count(*)::int as orders, count(distinct order_number)::int as receipts,
      sum(grand_total)::int as revenue, sum(change_total)::int as change,
      (select count(*)::int from public.payments where order_id in (select id from sales)) as payments,
      (select sum(amount)::int from public.payments where order_id in (select id from sales)) as collected,
      (select count(*)::int from public.stock_movements where movement_type = 'sale'
        and reference_id in (select id from sales)) as deductions
    from sales`);
  assert.deepEqual(summary, { orders: count, receipts: count, revenue: total, change: count * 1000,
    payments: count, collected: total, deductions: count });
  assert.equal(await stock(), before - count);
  const close = await terminal(tx => tx.query(`
    select public.sync_push(tests.uuid('stress:close'), 'shift', 'close', jsonb_build_object(
      'id', tests.uuid('stress:shift'), 'closed_by', tests.id('emp.eko'), 'counted_cash', $1::bigint
    )) as receipt`, [opening + total]));
  const result = close.rows[0].receipt;
  assert.equal(result.status, 'applied', JSON.stringify(result));
  assert.equal(Number(result.result.expected_cash), opening + total);
  timings.sort((a, b) => a - b);
  const percentile = p => timings[Math.ceil(p * timings.length) - 1].toFixed(1);
  console.log(`✓ ${count} sales + ${count} retries + ${count} requeues, cash/stock/shift verified`);
  console.log(`  PGlite, one connection: ${elapsed.toFixed(2)}s, ${(timings.length / elapsed).toFixed(1)} calls/s, ` +
    `p50 ${percentile(0.5)}ms, p95 ${percentile(0.95)}ms, max ${percentile(1)}ms`);
}
