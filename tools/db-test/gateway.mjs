// Node 24+. A fresh, in-memory Postgres is supplied by run.mjs. Nothing
// contacts Midtrans, the store terminal, Supabase or any other network service.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { gatewayDb } from '../../supabase/functions/_shared/gateway-db.ts';
import { createQris, refreshQris, cancelQris, handleNotification, recheckParked } from '../../supabase/functions/_shared/handlers.ts';
import { signatureKey } from '../../supabase/functions/_shared/midtrans.ts';

export async function verifyGateway(db, { stress = false } = {}) {
  const terminal = 'b1000000-0000-4000-8000-000000000001';
  const second = randomUUID();
  const merchantId = 'DEMO-MERCHANT';
  const signatureSecret = randomUUID();
  const serverKey = randomUUID();
  const store = 'a0000000-0000-4000-8000-000000000001';
  const shift = randomUUID();

  await db.query('insert into auth.users (id) values ($1)', [second]);
  await db.query(`insert into public.devices (id, store_id, auth_user_id, code, name, platform, app_version, paired_by)
    values ($1, $2, $3, 'T2', 'Second register', 'android', '0.1.0', tests.id('emp.budi'))`,
    [randomUUID(), store, second]);

  // Run each RPC in a separate transaction to catch accidental reliance on
  // uncommitted state and test the same named arguments PostgREST receives.
  async function call(actor, fn, args) {
    try {
      return await db.transaction(async (tx) => {
        if (actor === 'service') {
          await tx.exec(`set local role service_role; set local "request.jwt.claims" = '{"role":"service_role"}'`);
        } else {
          await tx.query('select tests.act_as($1)', [actor]);
        }
        const names = Object.keys(args).map((k, i) => k + ' => $' + (i + 1));
        const result = await tx.query('select public.' + fn + '(' + names.join(',') + ') as value',
          Object.values(args).map(v => v != null && typeof v === 'object' ? JSON.stringify(v) : v));
        return result.rows[0].value;
      });
    } catch (e) {
      e.code = e.hint ?? e.code;
      throw e;
    }
  }
  const sync = (entity, action, payload, id = randomUUID()) =>
    call(terminal, 'sync_push', { p_client_uuid: id, p_entity: entity, p_action: action, p_payload: payload });
  const cashier = 'e0000000-0000-4000-8000-000000000021';
  const opened = await sync('shift', 'open', {
    id: shift, store_id: store, opened_by: cashier,
    opened_at: new Date().toISOString(), opening_cash: 0,
  });
  assert.equal(opened.status, 'applied', JSON.stringify(opened));
  const bills = new Map();
  async function hold(number) {
    const id = randomUUID();
    const order = (await db.query(`select tests.order_payload($1,$2,$3,tests.id('emp.eko'),$4,
      '[{"sku":"MNM-AIR-600","qty":"2"}]', 'completed', 2, '{"payments":[{"method":"qris_dynamic"}]}') as bill`,
      [id, store, shift, number])).rows[0].bill;
    bills.set(id, order);
    const held = await sync('order', 'upsert', {
      ...order, version: 1, status: 'held', payments: [], paid_total: 0, completed_at: null,
    });
    assert.equal(held.status, 'applied', JSON.stringify(held));
    const payment = order.payments[0];
    return { id: payment.id, store_id: store, order_id: id, order_number: number, order_version: 1,
      payment_method_id: payment.payment_method_id, amount: payment.amount };
  }

  const provider = new Map();
  let loseFirstResponse = true;
  let upstreamCalls = 0;
  const fakeFetch = async (url, init) => {
    upstreamCalls++;
    const { origin, pathname } = new URL(url);
    assert.equal(origin, 'https://api.sandbox.midtrans.com');
    assert.equal(init.headers.Authorization, 'Basic ' + btoa(serverKey + ':'));
    if (pathname === '/v2/charge') {
      const { order_id, gross_amount } = JSON.parse(init.body).transaction_details;
      if (provider.has(order_id)) return Response.json({ status_code: '406' });
      const row = { order_id, gross_amount: gross_amount + '.00', transaction_id: randomUUID(),
        merchant_id: merchantId, payment_type: 'qris', currency: 'IDR', status_code: '201',
        transaction_status: 'pending', fraud_status: 'accept', qr_string: 'NOT A PAYMENT QR' };
      provider.set(order_id, row);
      if (loseFirstResponse) {
        loseFirstResponse = false;
        throw Error('connection lost after provider accepted the request');
      }
      return Response.json(row);
    }
    const [, , id, action] = pathname.split('/');
    if (action === 'cancel') return Response.json({status_code: '412'});
    assert.equal(action, 'status');
    return Response.json(provider.get(id) ?? { status_code: '404' });
  };
  const deps = (device = terminal) => ({
    db: gatewayDb(device, 'service', call), merchantId, signatureSecret, serverKey,
    isProduction: false, fetch: fakeFetch,
  });
  function settle(id) {
    Object.assign(provider.get(id), { transaction_status: 'settlement', status_code: '200' });
  }
  async function notify(id) {
    const row = provider.get(id);
    return handleNotification({ ...row,
      signature_key: await signatureKey(id, row.status_code, row.gross_amount, signatureSecret) }, deps());
  }

  const input = await hold('PST-T1-TEST-0001');
  const otherAttempt = { ...input, id: randomUUID() };
  assert.equal((await createQris({ ...input, order_version: 2 }, deps())).body.error, 'bill_not_ready');
  assert.equal((await createQris({ ...input, amount: input.amount + 1 }, deps())).body.error, 'balance_exceeded');
  assert.equal((await createQris(otherAttempt, deps(second))).body.error, 'bill_not_ready');
  assert.equal(upstreamCalls, 0);
  assert.equal((await createQris(input, deps())).status, 502);
  assert.equal((await createQris(otherAttempt, deps())).status, 409);
  assert.equal((await createQris(input, deps(second))).status, 409);
  assert.equal((await refreshQris(input.id, deps(second))).status, 404);
  assert.equal((await cancelQris(input.id, deps(second))).status, 404);
  assert.equal(upstreamCalls, 1);
  assert.equal((await createQris(input, deps())).body.qr_string, 'NOT A PAYMENT QR');
  assert.equal(provider.size, 1);
  const order = bills.get(input.order_id);
  const cash = (await db.query(`select tests.order_payload($1,$2,$3,tests.id('emp.eko'),$4,
      '[{"sku":"MNM-AIR-600","qty":"2"}]', 'completed', 2, '{}') as bill`,
      [order.id, store, shift, order.order_number])).rows[0].bill;
  assert.equal((await sync('order', 'upsert', cash)).code, 'gateway_unconfirmed');
  const event = await notify(input.id);
  assert.equal(event.body.status, 'pending', JSON.stringify(event));
  const original = provider.get(input.id).transaction_id;
  settle(input.id);
  provider.get(input.id).transaction_id = randomUUID();
  assert.equal((await notify(input.id)).status, 409);
  provider.get(input.id).transaction_id = original;
  if (stress) {
    const deliveries = await Promise.all(Array.from({ length: 32 }, () => notify(input.id)));
    for (const { status, body } of deliveries) {
      assert.equal(status, 200);
      assert.equal(body.status, 'paid');
      assert.equal(typeof body.changed, 'boolean');
    }
    assert.equal(deliveries.filter(r => r.body.changed).length, 1);
    console.log('✓ 32 simulated QRIS settlement deliveries, exactly one transition');
  } else {
    assert.equal((await notify(input.id)).body.changed, true);
  }
  assert.equal((await notify(input.id)).body.changed, false);
  assert.equal((await sync('order', 'upsert', cash)).code, 'gateway_unconfirmed');
  assert.equal((await createQris(otherAttempt, deps())).body.error, 'balance_exceeded');
  const sale = randomUUID();
  const booked = await sync('order', 'upsert', order, sale);
  assert.equal(booked.status, 'applied', JSON.stringify(booked));
  assert.equal((await sync('order', 'upsert', order, sale)).status, 'duplicate');
  assert.equal((await db.query('select id from public.payments where order_id = $1', [order.id])).rows.length, 1);

  const delayed = await hold('PST-T1-TEST-0002');
  assert.equal((await createQris(delayed, deps())).status, 200);
  settle(delayed.id); // Notification dropped. The terminal can still recover.
  assert.equal((await refreshQris(delayed.id, deps())).body.status, 'paid');
  const racing = await hold('PST-T1-TEST-0003');
  assert.equal((await createQris(racing, deps())).status, 200);
  const calls = upstreamCalls;
  await refreshQris(racing.id, deps());
  await refreshQris(racing.id, deps());
  assert.equal(upstreamCalls, calls + 1);
  settle(racing.id);
  assert.equal((await cancelQris(racing.id, deps())).body.status, 'paid');
  const parked = await hold('PST-T1-TEST-0004');
  assert.equal((await createQris(parked, deps())).status, 200);
  settle(parked.id);
  await db.query("update public.gateway_charges set created_at = now() - interval '1 minute' where id = $1", [parked.id]);
  await assert.rejects(call(terminal, 'gateway_charges_due', {}), { code: '42501' });
  await assert.rejects(call(terminal, 'gateway_charge_claim_check', {p_id: parked.id}), { code: '42501' });
  const result = await recheckParked(deps('service'));
  assert.deepEqual(result, { checked: 1, paid: 1, unresolved: 0, errors: 0 });
  assert.equal((await recheckParked(deps('service'))).checked, 0);

  // On a verification-only store, even an older offline client cannot
  // submit the static QR method instead of supplying a provider charge.
  await db.query(`update public.store_payment_methods set is_enabled = false
    where store_id = $1 and payment_method_id in (select id from public.payment_methods
      where method_type in ('qris', 'card', 'transfer', 'ewallet') and gateway is null)`, [store]);
  const manual = (await db.query(`select tests.order_payload($1,$2,$3,tests.id('emp.eko'),$4,
      '[{"sku":"MNM-AIR-600","qty":"2"}]', 'completed', 1, '{"payments":[{"method":"qris"}]}') as bill`,
      [randomUUID(), store, shift, 'PST-T1-TEST-0005'])).rows[0].bill;
  assert.equal((await sync('order', 'upsert', manual)).code, 'payment_method_invalid');
  assert.equal((await sync('order', 'upsert', bills.get(parked.order_id))).status, 'applied');

  const close = {id: shift, closed_by: cashier, counted_cash: 0};
  assert.equal((await sync('shift', 'close', close)).code, 'split_pending');
  for (const paid of [delayed, racing]) {
    assert.equal((await sync('order', 'upsert', bills.get(paid.order_id))).status, 'applied');
  }

  // Two QRIS charges on one receipt. One returned bottle must only be
  // allocated once, even if the provider confirms the return in pieces.
  const split = await hold('PST-T1-TEST-0006');
  const bill = bills.get(split.order_id);
  const parts = [{...split, amount: 3000}, {...split, id: randomUUID(), amount: 5000}];
  for (const part of parts) {
    assert.equal((await createQris(part, deps())).status, 200);
    settle(part.id);
    assert.equal((await notify(part.id)).body.status, 'paid');
  }
  bill.payments = parts.map(({id, amount}) => ({...bill.payments[0], id, amount}));
  const sold = await sync('order', 'upsert', bill);
  assert.equal(sold.status, 'applied', JSON.stringify(sold));
  const refund = {id: randomUUID(), order_id: bill.id, shift_id: shift,
    refund_number: 'R-PST-TEST-0006', method_type: 'qris', amount: 4000,
    employee_id: cashier, approved_by: 'e0000000-0000-4000-8000-000000000011',
    reason: 'Returned one bottle', restock: true,
    items: [{id: randomUUID(), order_item_id: bill.items[0].id, quantity: '1', amount: 4000}]};
  assert.equal((await sync('refund', 'create', {...refund, method_type: 'cash'})).code, 'refund_method_limit');
  assert.equal((await sync('refund', 'create', {...refund, shift_id: null})).code, 'shift_required');
  const returned = await sync('refund', 'create', refund);
  assert.equal(returned.status, 'applied', JSON.stringify(returned));
  const due = () => db.transaction(async tx => {
    await tx.query("select tests.act_as(tests.id('user.manager_pst'))");
    const detail = (await tx.query(`select charge_id, return_due::int as due from
      public.gateway_charge_list($1, current_date-1, current_date+1)
      where order_number=$2 order by paid_at,charge_id`, [store, bill.order_number])).rows;
    const { report } = (await tx.query(`select public.gateway_charge_report(
      $1, current_date-1, current_date+1) as report`, [store])).rows[0];
    assert.equal(report.return_total, detail.reduce((sum, r) => sum + r.due, 0));
    assert.equal(report.return_count, detail.filter(r => r.due > 0).length);
    for (const row of detail) {
      assert.equal(report.rows.find(r => r.charge_id === row.charge_id).return_due, row.due);
    }
    return detail;
  });
  const rows = await due();
  assert.equal(rows.length, 2);
  assert.equal(rows[0].due + rows[1].due, 4000);
  assert.equal(rows[0].due, Math.min(4000, parts.find(p => p.id === rows[0].charge_id).amount));
  const evidence = {p_charge: rows[0].charge_id, p_provider_ref: 'DEMO-RETURN-01', p_amount: 2000};
  await assert.rejects(call(terminal, 'gateway_record_return', evidence), {code: '42501'});
  assert.equal(await call('service', 'gateway_record_return', evidence), true);
  assert.equal(await call('service', 'gateway_record_return', evidence), false);
  await assert.rejects(call('service', 'gateway_record_return',
    {...evidence, p_provider_ref: 'DEMO-EXCESS', p_amount: 2001}), {code: 'refund_method_limit'});
  assert.equal((await due()).reduce((sum, r) => sum + r.due, 0), 2000);
  for (const row of await due()) {
    if (row.due) assert.equal(await call('service', 'gateway_record_return',
      {p_charge: row.charge_id, p_provider_ref: 'DEMO-' + row.charge_id, p_amount: row.due}), true);
  }
  assert.deepEqual((await due()).map(r => r.due), [0, 0]);
  assert.equal((await sync('shift', 'close', {...close, counted_cash: 1})).code, 'shift_note_required');
  assert.equal((await sync('shift', 'close', close)).status, 'applied');
}
