import { strict as assert } from 'node:assert';
import { test } from 'node:test';

import {
  cancelQris,
  type Charge,
  createQris,
  type Deps,
  type GatewayDb,
  handleNotification,
  refreshQris,
  type OpenInput,
} from '../_shared/handlers.ts';
import { corsHeadersFor, isValidSiteUrl, parseAllowedOrigins, readJsonBody } from '../_shared/http.ts';
import { type ChargeStatus, signatureKey } from '../_shared/midtrans.ts';

const key = 'SB-Mid-server-TEST';
const secret = 'test-notification-secret';
const merchantId = 'TEST-MERCHANT';
const PAY_ID = '00000000-0000-4000-8000-000000000001';
const UNKNOWN_ID = '00000000-0000-4000-8000-000000000099';

/** An in-memory gateway_charges with the database's rules (paid is final,
 * amounts must match). */
class FakeDb implements GatewayDb {
  charges = new Map<string, Charge>();
  settles: Array<[string, ChargeStatus]> = [];
  mismatches: Array<{ id: string; reported: number | null; status: ChargeStatus }> = [];
  cancelAuthError: { code: string; message: string } | null = null;
  openError: { code: string; message: string } | null = null;

  allowCheck = true;
  allowCancel = true;
  async dueChecks() { return [...this.charges.keys()]; }
  async claimCheck() { return this.allowCheck; }
  async claimCancel() { return this.allowCancel; }
  async lookup(id: string): Promise<Charge | null> { return this.charges.get(id) ?? null; }

  async open(input: OpenInput): Promise<Charge> {
    if (this.openError) {
      throw Object.assign(new Error(this.openError.message), { code: this.openError.code });
    }
    const existing = this.charges.get(input.id);
    if (existing) return existing;
    const c: Charge = { id: input.id, status: 'pending', amount: input.amount, created_at: new Date().toISOString() };
    this.charges.set(c.id, c);
    return c;
  }

  async statusAsCaller(id: string): Promise<Charge> {
    const c = this.charges.get(id);
    if (!c) throw Object.assign(new Error('charge_not_found'), { code: 'charge_not_found' });
    return c;
  }

  async authorizeCancelAsCaller(id: string): Promise<Charge> {
    if (this.cancelAuthError) {
      throw Object.assign(new Error(this.cancelAuthError.message), { code: this.cancelAuthError.code });
    }
    return this.statusAsCaller(id);
  }

  async attach(id: string, ref: string, qr: string | null, expiresAt: string | null): Promise<Charge> {
    const existing = await this.statusAsCaller(id);
    const c: Charge = {
      ...existing,
      provider_ref: ref,
      qr_string: qr ?? existing.qr_string ?? null,
      expires_at: expiresAt ?? existing.expires_at ?? null,
    };
    this.charges.set(id, c);
    return c;
  }

  async settle(id: string, status: ChargeStatus, gross: number | null) {
    const c = await this.statusAsCaller(id);
    if (gross != null && gross !== c.amount) {
      throw Object.assign(new Error('amount_mismatch'), { code: 'amount_mismatch' });
    }
    this.settles.push([id, status]);
    const changed = c.status !== 'paid' && status !== 'pending' && status !== c.status;
    const next = changed ? { ...c, status } : c;
    this.charges.set(id, next);
    return { ...next, changed };
  }

  async logMismatch(id: string, reported: number | null, status: ChargeStatus): Promise<void> {
    this.mismatches.push({ id, reported, status });
  }
}

type FakeMidtransState = {
  status: string;
  gross?: string;
  known?: boolean;
  statusCode?: string;
  statusHttp?: number;
  statusHtml?: boolean;
  chargeStatusCode?: string;
  chargeHttp?: number;
  chargeHtml?: boolean;
  cancelStatusCode?: string;
  cancelHttp?: number;
  cancelKeepsPending?: boolean;
  statusQr?: string;
  result?: Record<string, unknown>;
  chargeResult?: Record<string, unknown>;
};

/** Fake Midtrans: records calls, answers from [state]. */
function midtrans(state: FakeMidtransState) {
  const calls: Array<{ url: string; method: string; body?: unknown; auth?: string; hasSignal: boolean }> = [];
  const fetchFn = (async (url: string, init: RequestInit = {}) => {
    const headers = init.headers as Record<string, string>;
    calls.push({
      url,
      method: init.method ?? 'GET',
      body: init.body ? JSON.parse(init.body as string) : undefined,
      auth: headers?.Authorization,
      hasSignal: init.signal != null,
    });
    if (url.endsWith('/v2/charge')) {
      if (state.chargeHtml) {
        return new Response('<html>502 Bad Gateway</html>', { status: 502 });
      }
      const code = state.chargeStatusCode ?? '201';
      const json = code === '201'
        ? {
          status_code: '201', order_id: PAY_ID, merchant_id: merchantId, gross_amount: '25500.00',
          currency: 'IDR', payment_type: 'qris', fraud_status: 'accept',
          transaction_id: 'trx-1',
          transaction_status: 'pending',
          qr_string: 'QR-DATA', ...state.chargeResult,
          expiry_time: '2026-11-07 12:15:00',
        }
        : { status_code: code, status_message: 'Duplicate order_id' };
      return new Response(JSON.stringify(json), { status: state.chargeHttp ?? 200 });
    }
    if (url.endsWith('/cancel')) {
      if (state.cancelStatusCode) {
        return new Response(
          JSON.stringify({ status_code: state.cancelStatusCode, status_message: 'cancel error' }),
          { status: state.cancelHttp ?? 200 },
        );
      }
      if (state.known === false) {
        return new Response(
          JSON.stringify({ status_code: '404', status_message: "Transaction doesn't exist." }),
          { status: 200 },
        );
      }
      const json = { status_code: state.status === 'settlement' ? '412' : '200', transaction_status: 'cancel' };
      if (state.status !== 'settlement' && !state.cancelKeepsPending) state.status = 'cancel';
      return new Response(JSON.stringify(json), { status: 200 });
    }
    if (state.statusHtml) {
      return new Response('<html>503 Service Unavailable</html>', { status: 503 });
    }
    if (state.statusHttp && state.statusHttp >= 400) {
      return new Response(
        JSON.stringify({ status_code: String(state.statusHttp), status_message: 'upstream error' }),
        { status: state.statusHttp },
      );
    }
    if (state.statusCode && state.statusCode !== '200' && state.statusCode !== '201' && state.statusCode !== '407') {
      return new Response(
        JSON.stringify({ status_code: state.statusCode, status_message: 'midtrans error' }),
        { status: 200 },
      );
    }
    if (state.known === false) {
      return new Response(
        JSON.stringify({ status_code: '404', status_message: "Transaction doesn't exist." }),
        { status: 200 },
      );
    }
    const json: Record<string, unknown> = {
      status_code: state.statusCode ?? (state.status === 'expire' ? '407' : '200'),
      transaction_id: 'trx-1',
      transaction_status: state.status,
      order_id: PAY_ID, merchant_id: merchantId, currency: 'IDR', payment_type: 'qris', fraud_status: 'accept',
      gross_amount: state.gross ?? '25500.00',
      ...state.result,
      expiry_time: '2026-11-07 12:15:00',
    };
    if (state.statusQr) json.qr_string = state.statusQr;
    return new Response(JSON.stringify(json), { status: 200 });
  }) as unknown as typeof fetch;
  return { calls, fetchFn };
}

function deps(db: FakeDb, fetchFn: typeof fetch): Deps {
  return { db, fetch: fetchFn, serverKey: key, signatureSecret: secret, merchantId, isProduction: false };
}

const input: OpenInput = {
  id: PAY_ID,
  order_version: 1,
  store_id: '00000000-0000-4000-8000-000000000010',
  payment_method_id: '00000000-0000-4000-8000-000000000020',
  order_id: '00000000-0000-4000-8000-000000000030',
  order_number: 'PST-T1-261107-0001',
  amount: 25500,
};

async function notification(status: string, gross = '25500.00', statusCode = '200', orderId = PAY_ID) {
  return {
    order_id: orderId,
    status_code: statusCode,
    gross_amount: gross,
    transaction_status: status,
    transaction_id: 'trx-1',
    signature_key: await signatureKey(orderId, statusCode, gross, secret),
  };
}

test('create: one Midtrans charge, retried calls reuse the QR', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'pending' });
  const first = await createQris(input, deps(db, mt.fetchFn));
  assert.equal(first.status, 200);
  assert.equal(first.body.qr_string, 'QR-DATA');
  assert.equal(first.body.expires_at, '2026-11-07T12:15:00+07:00');
  assert.equal(mt.calls.length, 1);
  assert.equal(mt.calls[0].url, 'https://api.sandbox.midtrans.com/v2/charge');
  assert.equal(mt.calls[0].auth, 'Basic ' + btoa(key + ':'));
  assert.equal(mt.calls[0].hasSignal, true);
  assert.deepEqual((mt.calls[0].body as { transaction_details: unknown }).transaction_details, {
    order_id: PAY_ID,
    gross_amount: 25500,
  });

  const again = await createQris(input, deps(db, mt.fetchFn));
  assert.equal(again.body.qr_string, 'QR-DATA');
  assert.equal(mt.calls.length, 1, 'no second charge at Midtrans');
});

test('create: recovers from 406 duplicate order_id when prior call crashed before attach (pending)', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'pending', chargeStatusCode: '406', statusQr: 'QR-RECOVERED' });
  const r = await createQris(input, deps(db, mt.fetchFn));
  assert.equal(r.status, 200);
  assert.equal(r.body.status, 'pending');
  assert.equal(r.body.provider_ref, 'trx-1');
  assert.equal(r.body.qr_string, 'QR-RECOVERED');
  assert.ok(mt.calls.some((c) => c.url.endsWith(`/v2/${PAY_ID}/status`)));
});

test('create: recovers from 406 duplicate order_id when customer already paid', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'settlement', chargeStatusCode: '406' });
  const r = await createQris(input, deps(db, mt.fetchFn));
  assert.equal(r.status, 200);
  assert.equal(r.body.status, 'paid');
  assert.equal(db.charges.get(PAY_ID)!.status, 'paid');
});

test('create: non-JSON HTML error page from Midtrans returns 502 gateway_upstream', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'pending', chargeHtml: true });
  const r = await createQris(input, deps(db, mt.fetchFn));
  assert.equal(r.status, 502);
  assert.equal(r.body.error, 'gateway_upstream');
});

test('create without a server key says so without leaking env var name', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'pending' });
  const r = await createQris(input, { ...deps(db, mt.fetchFn), serverKey: '' });
  assert.equal(r.status, 502);
  assert.equal(r.body.error, 'gateway_not_configured');
  assert.ok(!String(r.body.message).includes('MIDTRANS_SERVER_KEY'));
});

test('webhook: a bad signature or malformed body is refused and changes nothing', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'settlement' });
  await createQris(input, deps(db, mt.fetchFn));
  const forged = { ...(await notification('settlement')), signature_key: 'f'.repeat(128) };
  const r = await handleNotification(forged, deps(db, mt.fetchFn));
  assert.equal(r.status, 401);
  assert.equal(db.charges.get(PAY_ID)!.status, 'pending');

  const rNull = await handleNotification(null, deps(db, mt.fetchFn));
  assert.equal(rNull.status, 401);
  const rBadSig = await handleNotification({ ...(await notification('settlement')), signature_key: 123 as unknown as string }, deps(db, mt.fetchFn));
  assert.equal(rBadSig.status, 401);
});

test('webhook: signed notification with non-UUID order_id is ignored with 200', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'settlement' });
  const r = await handleNotification(await notification('settlement', '25500.00', '200', 'not-a-uuid'), deps(db, mt.fetchFn));
  assert.equal(r.status, 200);
  assert.equal(r.body.ignored, 'unknown_transaction');
  assert.equal(mt.calls.length, 0, 'should not query Midtrans for non-UUID');
});

test('webhook: settlement marks it paid, using the status Midtrans reports', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'settlement' });
  await createQris(input, deps(db, mt.fetchFn));
  const r = await handleNotification(await notification('settlement'), deps(db, mt.fetchFn));
  assert.equal(r.status, 200);
  assert.equal(r.body.status, 'paid');
  assert.equal(mt.calls.at(-1)!.url, `https://api.sandbox.midtrans.com/v2/${PAY_ID}/status`);

  // A repeat, then a late expire: still paid.
  assert.equal((await handleNotification(await notification('settlement'), deps(db, mt.fetchFn))).body.changed, false);
  const late = midtrans({ status: 'expire' });
  await handleNotification(await notification('expire', '25500.00', '407'), deps(db, late.fetchFn));
  assert.equal(db.charges.get(PAY_ID)!.status, 'paid');
});

test('webhook: Midtrans /status API errors return 502 so Midtrans retries instead of dropping', async () => {
  const db = new FakeDb();
  const setupMt = midtrans({ status: 'pending' });
  await createQris(input, deps(db, setupMt.fetchFn));

  const errJsonMt = midtrans({ status: 'settlement', statusCode: '500' });
  const r1 = await handleNotification(await notification('settlement'), deps(db, errJsonMt.fetchFn));
  assert.equal(r1.status, 502);
  assert.equal(r1.body.error, 'gateway_upstream');

  const errHttpMt = midtrans({ status: 'settlement', statusHttp: 503 });
  const r2 = await handleNotification(await notification('settlement'), deps(db, errHttpMt.fetchFn));
  assert.equal(r2.status, 502);
  assert.equal(r2.body.error, 'gateway_upstream');

  const errHtmlMt = midtrans({ status: 'settlement', statusHtml: true });
  const r3 = await handleNotification(await notification('settlement'), deps(db, errHtmlMt.fetchFn));
  assert.equal(r3.status, 502);
  assert.equal(r3.body.error, 'gateway_upstream');

  assert.equal(db.charges.get(PAY_ID)!.status, 'pending');
});

test('webhook: a signed notification for another amount logs mismatch and returns 200', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'settlement', gross: '1.00' });
  await createQris(input, deps(db, mt.fetchFn));
  const r = await handleNotification(await notification('settlement', '1.00'), deps(db, mt.fetchFn));
  assert.equal(r.status, 200, 'Midtrans should stop retrying');
  assert.equal(r.body.ignored, 'amount_mismatch');
  assert.equal(db.charges.get(PAY_ID)!.status, 'pending');
  assert.deepEqual(db.mismatches, [{ id: PAY_ID, reported: 1, status: 'paid' }]);
});

test('webhook: a missing upstream status remains retryable for a known charge', async () => {
  const db = new FakeDb();
  await db.open(input);
  const mt = midtrans({ status: 'settlement', known: false });
  const r = await handleNotification(await notification('settlement'), deps(db, mt.fetchFn));
  assert.equal(r.status, 502);
  assert.equal(r.body.error, 'gateway_unverified');
});

test('cancel: cancelled at Midtrans when nobody paid', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'pending' });
  await createQris(input, deps(db, mt.fetchFn));
  const r = await cancelQris(PAY_ID, deps(db, mt.fetchFn));
  assert.equal(r.status, 200);
  assert.equal(r.body.status, 'cancelled');
  assert.ok(mt.calls.some((c) => c.url.endsWith(`/v2/${PAY_ID}/cancel`) && c.method === 'POST'));
});

test('cancel: still cancels/checks Midtrans when provider_ref is null (crash before attach)', async () => {
  const db = new FakeDb();
  await db.open(input); // provider_ref is null
  const mt = midtrans({ status: 'settlement' });
  const r = await cancelQris(PAY_ID, deps(db, mt.fetchFn));
  assert.equal(r.status, 200);
  assert.equal(r.body.status, 'paid');
  assert.ok(mt.calls.some((c) => c.url.endsWith(`/v2/${PAY_ID}/cancel`)));
  assert.ok(mt.calls.some((c) => c.url.endsWith(`/v2/${PAY_ID}/status`)));
});

test('cancel: 404 cannot prove a payment was cancelled', async () => {
  const db = new FakeDb();
  await db.open(input);
  const mt = midtrans({ status: 'pending', known: false });
  const r = await cancelQris(PAY_ID, deps(db, mt.fetchFn));
  assert.equal(r.status, 502);
  assert.equal(r.body.error, 'cancel_failed');
  assert.equal(db.charges.get(PAY_ID)?.status, 'pending');
});

test('cancel: fails with 502 cancel_failed if QR is still pending at Midtrans', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'pending', cancelKeepsPending: true });
  await createQris(input, deps(db, mt.fetchFn));
  const r = await cancelQris(PAY_ID, deps(db, mt.fetchFn));
  assert.equal(r.status, 502);
  assert.equal(r.body.error, 'cancel_failed');
  assert.equal(db.charges.get(PAY_ID)!.status, 'pending');
});

test('cancel: fails with 502 gateway_upstream if Midtrans /cancel errors', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'pending', cancelStatusCode: '500', cancelHttp: 500 });
  await createQris(input, deps(db, mt.fetchFn));
  const r = await cancelQris(PAY_ID, deps(db, mt.fetchFn));
  assert.equal(r.status, 502);
  assert.equal(r.body.error, 'cancel_failed');
  assert.equal(db.charges.get(PAY_ID)!.status, 'pending');
});

test('cancel: the customer paid a second before, so it is paid', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'settlement' });
  await createQris(input, deps(db, mt.fetchFn));
  const r = await cancelQris(PAY_ID, deps(db, mt.fetchFn));
  assert.equal(r.status, 200);
  assert.equal(r.body.status, 'paid');
});

test('cancel: rejects unauthorized / non-device callers with 403', async () => {
  const db = new FakeDb();
  await db.open(input);
  for (const code of ['device_required', 'not_a_member', 'store_forbidden']) {
    db.cancelAuthError = { code, message: 'denied' };
    const mt = midtrans({ status: 'pending' });
    const r = await cancelQris(PAY_ID, deps(db, mt.fetchFn));
    assert.equal(r.status, 403, `expected 403 for ${code}`);
    assert.equal(r.body.error, code);
    assert.equal(mt.calls.length, 0);
  }
});

test('cancel: a charge of another store is not found', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'pending' });
  const r = await cancelQris(UNKNOWN_ID, deps(db, mt.fetchFn));
  assert.equal(r.status, 404);
  assert.equal(mt.calls.length, 0);
});

test('errors: maps 22P02 to 400 and sanitizes unexpected DB errors', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'pending' });

  db.openError = { code: '22P02', message: 'invalid input syntax for type uuid: "bad"' };
  const rBad = await createQris(input, deps(db, mt.fetchFn));
  assert.equal(rBad.status, 400);
  assert.equal(rBad.body.error, 'invalid_input');
  assert.ok(!String(rBad.body.message).includes('syntax for type uuid'));

  db.openError = { code: '42P01', message: 'relation "secret_table" does not exist' };
  const rInternal = await createQris(input, deps(db, mt.fetchFn));
  assert.equal(rInternal.status, 502);
  assert.equal(rInternal.body.error, 'gateway_error');
  assert.ok(!String(rInternal.body.message).includes('secret_table'));
});

test('webhook: API credentials alone cannot sign a notification', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'settlement' });
  const payload = await notification('settlement');
  const forged = { ...payload, signature_key: await signatureKey(PAY_ID, '200', '25500.00', key) };
  assert.equal((await handleNotification(forged, deps(db, mt.fetchFn))).status, 401);
  assert.equal(mt.calls.length, 0);
  for (const setting of ['signatureSecret','merchantId','serverKey']) {
    const r = await createQris(input, { ...deps(db, mt.fetchFn), [setting]: '' });
    assert.equal(r.body.error, 'gateway_not_configured');
  }
  assert.equal(db.charges.size, 0);
});

test('a signed success is only a prompt to check the provider', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'pending' });
  await db.open(input);
  await handleNotification(await notification('settlement'), deps(db, mt.fetchFn));
  assert.equal(db.charges.get(PAY_ID)?.status, 'pending');
});

test('unverified provider responses cannot pay, cancel, or replace a QR', async () => {
  const db = new FakeDb();
  await db.open(input);
  for (const result of [
    { merchant_id: 'OTHER' }, { order_id: UNKNOWN_ID }, { transaction_id: '' },
    { payment_type: 'credit_card' }, { currency: 'USD' }, { fraud_status: 'challenge' },
    { fraud_status: undefined }, { gross_amount: null }, { gross_amount: '2.55e4' },
    { status_code: '201' }, { transaction_status: 'capture' }, { transaction_status: 'refund' },
  ]) {
    const mt = midtrans({ status: 'settlement', result });
    const r = await handleNotification(await notification('settlement'), deps(db, mt.fetchFn));
    assert.equal(r.status, 502, JSON.stringify(result));
    assert.equal((await cancelQris(PAY_ID, deps(db, mt.fetchFn))).status, 502);
    assert.equal((await refreshQris(PAY_ID, deps(db, mt.fetchFn))).status, 502);
  }
  assert.equal(db.settles.length, 0);
  for (const chargeResult of [{ merchant_id: 'OTHER' }, { gross_amount: '1.00' }, { order_id: UNKNOWN_ID }]) {
    const mt = midtrans({ status: 'pending', chargeResult });
    assert.equal((await createQris(input, deps(db, mt.fetchFn))).status, 502);
    assert.ok(!db.charges.get(PAY_ID)?.qr_string);
  }
});

test('refresh: only the owner may trigger a check, limited across workers; paid is cached', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'settlement' });
  const d = deps(db, mt.fetchFn);
  await db.open(input);
  db.cancelAuthError = { code: 'permission_denied', message: 'denied' };
  assert.equal((await refreshQris(PAY_ID, d)).status, 403);
  db.cancelAuthError = null;
  db.allowCheck = false;
  assert.equal((await refreshQris(PAY_ID, d)).body.status, 'pending');
  assert.equal(mt.calls.length, 0);
  db.allowCheck = true;
  assert.equal((await refreshQris(PAY_ID, d)).body.status, 'paid');
  assert.equal((await refreshQris(PAY_ID, d)).body.status, 'paid');
  assert.equal(mt.calls.length, 1);
});

test('cancel: still recovers payment if the cancel endpoint fails', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'settlement', cancelStatusCode: '500', cancelHttp: 500 });
  await db.open(input);
  assert.equal((await cancelQris(PAY_ID, deps(db, mt.fetchFn))).body.status, 'paid');
});

test('webhook: unknown UUID and already-paid charge short-circuit without calling Midtrans', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'settlement' });
  const unknown = await handleNotification(await notification('settlement', '25500.00', '200', UNKNOWN_ID), deps(db, mt.fetchFn));
  assert.equal(unknown.status, 200);
  assert.equal(unknown.body.ignored, 'charge_not_found');
  assert.equal(mt.calls.length, 0);

  await db.open(input);
  await db.settle(PAY_ID, 'paid', 25500);
  const replay = await handleNotification(await notification('settlement'), deps(db, mt.fetchFn));
  assert.equal(replay.status, 200);
  assert.equal(replay.body.status, 'paid');
  assert.equal(replay.body.changed, false);
  assert.equal(mt.calls.length, 0);
});

test('create: definitive Midtrans 400 rejection settles unattached charge to failed', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'pending', chargeStatusCode: '400', chargeHttp: 400 });
  const r = await createQris(input, deps(db, mt.fetchFn));
  assert.equal(r.status, 502);
  assert.equal(r.body.error, 'gateway_upstream');
  assert.equal(db.charges.get(PAY_ID)?.status, 'failed');
});

test('create: rate_limited maps to 429 and non-UUID identifiers are rejected with 400', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'pending' });
  const bad = await createQris({ ...input, id: 'not-a-uuid' }, deps(db, mt.fetchFn));
  assert.equal(bad.status, 400);
  assert.equal(bad.body.error, 'invalid_input');
  assert.equal(db.charges.size, 0);

  db.openError = { code: 'rate_limited', message: 'too many pending QRIS charges' };
  const limited = await createQris(input, deps(db, mt.fetchFn));
  assert.equal(limited.status, 429);
  assert.equal(limited.body.error, 'rate_limited');
  assert.equal(mt.calls.length, 0);
});

test('cancel: claimCancel rate-limits rapid retries with 429 without calling Midtrans', async () => {
  const db = new FakeDb();
  await db.open(input);
  db.allowCancel = false;
  const mt = midtrans({ status: 'pending' });
  const r = await cancelQris(PAY_ID, deps(db, mt.fetchFn));
  assert.equal(r.status, 429);
  assert.equal(r.body.error, 'rate_limited');
  assert.equal(mt.calls.length, 0);
});

test('cancel and refresh: aged unattached charge with Midtrans 404 self-heals cleanly', async () => {
  const db = new FakeDb();
  await db.open(input);
  db.charges.get(PAY_ID)!.created_at = new Date(Date.now() - 5 * 60_000).toISOString();
  const mt = midtrans({ status: 'pending', known: false });
  const cancelled = await cancelQris(PAY_ID, deps(db, mt.fetchFn));
  assert.equal(cancelled.status, 200);
  assert.equal(cancelled.body.status, 'cancelled');

  const db2 = new FakeDb();
  await db2.open(input);
  db2.charges.get(PAY_ID)!.created_at = new Date(Date.now() - 25 * 60_000).toISOString();
  const expired = await refreshQris(PAY_ID, deps(db2, mt.fetchFn));
  assert.equal(expired.status, 200);
  assert.equal(expired.body.status, 'expired');
});

test('http helpers: CORS allowlist and bounded JSON body reader', async () => {
  const allowed = parseAllowedOrigins('*, https://pos.example.com/path, javascript:alert(1)', 'https://bo.example.com');
  assert.deepEqual([...allowed].sort(), ['https://bo.example.com', 'https://pos.example.com']);
  assert.equal(corsHeadersFor('https://bo.example.com', allowed)['Access-Control-Allow-Origin'], 'https://bo.example.com');
  assert.equal(corsHeadersFor('https://evil.example.com', allowed)['Access-Control-Allow-Origin'], undefined);
  assert.equal(corsHeadersFor(null, allowed)['Access-Control-Allow-Origin'], undefined);
  assert.equal(corsHeadersFor('https://evil.example.com', allowed).Vary, 'Origin');

  assert.equal(isValidSiteUrl('https://bo.example.com/'), 'https://bo.example.com');
  assert.equal(isValidSiteUrl('http://127.0.0.1:3000'), 'http://127.0.0.1:3000');
  assert.equal(isValidSiteUrl('http://bo.example.com'), null);
  assert.equal(isValidSiteUrl('https://user:pass@bo.example.com'), null);
  assert.equal(isValidSiteUrl('https://bo.example.com?x=1'), null);

  const ok = await readJsonBody(new Request('https://fn.test', { method: 'POST', body: JSON.stringify({ ok: 1 }) }), 64);
  assert.equal(ok.ok, true);
  const tooBig = await readJsonBody(new Request('https://fn.test', { method: 'POST', body: JSON.stringify({ s: 'a'.repeat(100) }) }), 64);
  assert.equal(tooBig.ok, false);
  if (!tooBig.ok) assert.equal(tooBig.reply.status, 413);
  const badJson = await readJsonBody(new Request('https://fn.test', { method: 'POST', body: '{bad' }), 64);
  assert.equal(badJson.ok, false);
  if (!badJson.ok) assert.equal(badJson.reply.status, 400);
  const arrayBody = await readJsonBody(new Request('https://fn.test', { method: 'POST', body: '[1,2]' }), 64);
  assert.equal(arrayBody.ok, false);
  if (!arrayBody.ok) assert.equal(arrayBody.reply.body.error, 'invalid_input');
});
