import { strict as assert } from 'node:assert';
import { test } from 'node:test';

import {
  cancelQris,
  type Charge,
  createQris,
  type Deps,
  type GatewayDb,
  handleNotification,
  type OpenInput,
} from '../_shared/handlers.ts';
import { type ChargeStatus, signatureKey } from '../_shared/midtrans.ts';

const key = 'SB-Mid-server-TEST';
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

  async open(input: OpenInput): Promise<Charge> {
    if (this.openError) {
      throw Object.assign(new Error(this.openError.message), { code: this.openError.code });
    }
    const existing = this.charges.get(input.id);
    if (existing) return existing;
    const c: Charge = { id: input.id, status: 'pending', amount: input.amount };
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
          status_code: '201',
          transaction_id: 'trx-1',
          transaction_status: 'pending',
          qr_string: 'QR-DATA',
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
      gross_amount: state.gross ?? '25500.00',
      expiry_time: '2026-11-07 12:15:00',
    };
    if (state.statusQr) json.qr_string = state.statusQr;
    return new Response(JSON.stringify(json), { status: 200 });
  }) as unknown as typeof fetch;
  return { calls, fetchFn };
}

function deps(db: FakeDb, fetchFn: typeof fetch): Deps {
  return { db, fetch: fetchFn, serverKey: key, isProduction: false };
}

const input: OpenInput = {
  id: PAY_ID,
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
    signature_key: await signatureKey(orderId, statusCode, gross, key),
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

test('webhook: an unknown transaction is acknowledged and ignored', async () => {
  const db = new FakeDb();
  const mt = midtrans({ status: 'settlement', known: false });
  const r = await handleNotification(await notification('settlement'), deps(db, mt.fetchFn));
  assert.equal(r.status, 200);
  assert.equal(r.body.ignored, 'unknown_transaction');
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

test('cancel: settles cancelled when Midtrans reports 404 (never reached Midtrans)', async () => {
  const db = new FakeDb();
  await db.open(input);
  const mt = midtrans({ status: 'pending', known: false });
  const r = await cancelQris(PAY_ID, deps(db, mt.fetchFn));
  assert.equal(r.status, 200);
  assert.equal(r.body.status, 'cancelled');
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
  assert.equal(r.body.error, 'gateway_upstream');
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
