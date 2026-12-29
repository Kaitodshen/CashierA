// The gateway endpoints as plain functions. The database and HTTP are
// injected, so tests run them with fakes; index.ts files wire the real ones.

import {
  authHeader,
  baseUrl,
  chargeRequest,
  GatewayError,
  grossToRupiah,
  mapStatus,
  type ChargeStatus,
  type MidtransNotification,
  parseCharge,
  parseMidtransTime,
  verifyNotification,
} from './midtrans.ts';

export type Charge = {
  id: string;
  status: ChargeStatus;
  amount: number;
  provider_ref?: string | null;
  qr_string?: string | null;
  expires_at?: string | null;
  order_number?: string | null;
  created_at?: string | null;
};

export type OpenInput = {
  id: string;
  store_id: string;
  payment_method_id: string;
  order_id: string;
  order_number?: string | null;
  amount: number;
  order_version: number;
};

export interface GatewayDb {
  /** gateway_charge_open as the calling terminal (checks its store). */
  open(input: OpenInput): Promise<Charge>;
  /** Service-role lookup to short-circuit unknown or already-paid webhooks. */
  lookup?(id: string): Promise<Charge | null>;
  /** Shared cooldown across Edge workers after checking device ownership. */
  claimCheck(id: string): Promise<boolean>;
  /** Dedicated short cooldown for cancellation retries across Edge workers. */
  claimCancel?(id: string): Promise<boolean>;
  dueChecks(): Promise<string[]>;
  /** gateway_charge_cancel_authorize as the calling terminal (device-only). */
  authorizeCancelAsCaller(id: string): Promise<Charge>;
  /** gateway_charge_attach with the service role. */
  attach(id: string, ref: string, qr: string | null, expiresAt: string | null, raw: unknown): Promise<Charge>;
  /** gateway_charge_settle with the service role. */
  settle(
    id: string,
    status: ChargeStatus,
    grossAmount: number | null,
    transactionId: string | null,
    raw: unknown,
  ): Promise<Charge & { changed?: boolean }>;
  /** gateway_charge_log_mismatch with the service role (commits audit row outside failed settle). */
  logMismatch?(id: string, reported: number | null, status: ChargeStatus): Promise<void>;
}

export type Deps = {
  db: GatewayDb;
  fetch: typeof fetch;
  serverKey: string;
  signatureSecret: string;
  merchantId: string;
  isProduction: boolean;
  expiryMinutes?: number;
};

export type Reply = { status: number; body: Record<string, unknown> };

const MIDTRANS_TIMEOUT_MS = 15_000;
const CANCEL_404_GRACE_MINUTES = 2;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const DEFINITIVE_CLIENT_CODES = new Set(['400', '401', '402', '403', '412']);
const DEFINITIVE_HTTP_STATUSES = new Set([400, 401, 402, 403, 412]);
const FORBIDDEN_CODES = new Set([
  'permission_denied',
  'store_mismatch',
  'not_a_member',
  'store_forbidden',
  'device_required',
]);
const BAD_REQUEST_CODES = new Set([
  'invalid_input',
  'invalid_amount',
  'payment_method_invalid',
  'bill_not_ready',
  'balance_exceeded',
]);

function isUnattachedPastGrace(charge: Charge, graceMinutes: number): boolean {
  if (charge.provider_ref || !charge.created_at) return false;
  const createdMs = Date.parse(charge.created_at);
  if (Number.isNaN(createdMs)) return false;
  return Date.now() - createdMs >= graceMinutes * 60_000;
}

function api(deps: Deps, path: string, init: RequestInit = {}): Promise<Response> {
  if (!deps.serverKey) throw new GatewayError('gateway_not_configured', 'payment gateway is not configured');
  const signal = init.signal ?? (typeof AbortSignal !== 'undefined' && typeof AbortSignal.timeout === 'function'
    ? AbortSignal.timeout(MIDTRANS_TIMEOUT_MS)
    : undefined);
  return deps.fetch(baseUrl(deps.isProduction) + path, {
    ...init,
    redirect: 'error',
    ...(signal ? { signal } : {}),
    headers: {
      Accept: 'application/json',
      'Content-Type': 'application/json',
      Authorization: authHeader(deps.serverKey),
    },
  });
}

async function parseJsonResponse(res: Response, context: string): Promise<Record<string, unknown>> {
  let parsed: unknown;
  try {
    parsed = await res.json();
  } catch {
    throw new GatewayError('gateway_upstream', `invalid ${context} response from payment gateway (HTTP ${res.status})`);
  }
  if (parsed == null || typeof parsed !== 'object' || Array.isArray(parsed)) {
    throw new GatewayError('gateway_upstream', `unexpected ${context} payload from payment gateway (HTTP ${res.status})`);
  }
  return parsed as Record<string, unknown>;
}

function configured(deps: Deps) {
  if (!deps.serverKey || !deps.signatureSecret || !deps.merchantId) {
    throw new GatewayError('gateway_not_configured', 'payment gateway is not configured');
  }
}

// Share one verifier between QR creation, recovery, refresh, cancel and webhook.
// A card status or an unverified notification cannot settle a QR bill.
function verifyResult(raw: Record<string, unknown>, id: string, deps: Deps) {
  const trx = raw.transaction_id;
  const code = String(raw.status_code ?? '');
  if (
    raw.order_id !== id || raw.merchant_id !== deps.merchantId ||
    raw.payment_type !== 'qris' || raw.currency !== 'IDR' ||
    typeof trx !== 'string' || !trx.trim() || trx.trim() !== trx ||
    typeof raw.transaction_status !== 'string' ||
    !['pending', 'settlement', 'cancel', 'deny', 'failure', 'expire'].includes(raw.transaction_status) ||
    (raw.transaction_status === 'settlement' && (code !== '200' || raw.fraud_status !== 'accept')) ||
    (raw.transaction_status === 'pending' && (!['200', '201'].includes(code) ||
      (raw.fraud_status != null && raw.fraud_status !== 'accept'))) ||
    (['deny', 'failure'].includes(raw.transaction_status) && code !== '202') ||
    (raw.transaction_status === 'cancel' && code !== '200' && code !== '202') ||
    (raw.transaction_status === 'expire' && code !== '202' && code !== '407')
  ) {
    throw new GatewayError('gateway_unverified', 'unable to verify QRIS response');
  }
  let gross: number;
  try {
    gross = grossToRupiah(raw.gross_amount as string);
  } catch {
    throw new GatewayError('gateway_unverified', 'unable to verify QRIS amount');
  }
  return {
    status: mapStatus(raw.transaction_status, raw.fraud_status as string | undefined),
    gross, transactionId: trx, raw,
  };
}

type Result = ReturnType<typeof verifyResult>;

async function midtransStatus(deps: Deps, id: string): Promise<Result | null> {
  configured(deps);
  const res = await api(deps, `/v2/${encodeURIComponent(id)}/status`);
  const json = await parseJsonResponse(res, 'status');
  const code = String(json.status_code ?? '');
  if ((res.ok || res.status === 404) && code === '404') return null;
  if (!res.ok || !['200', '201', '202', '407'].includes(code)) {
    throw new GatewayError('gateway_upstream', 'payment gateway status error');
  }
  return verifyResult(json, id, deps);
}

function match(charge: Charge, result: Result) {
  if (result.gross !== charge.amount || (charge.provider_ref && charge.provider_ref !== result.transactionId)) {
    throw new GatewayError('gateway_unverified', 'QRIS response does not match the payment');
  }
}

async function applyStatus(deps: Deps, charge: Charge, result: Result): Promise<Reply> {
  match(charge, result);
  if (result.status === 'pending') {
    const qr = typeof result.raw.qr_string === 'string' ? result.raw.qr_string.trim() || null : null;
    const expires = parseMidtransTime(result.raw.expiry_time as string | undefined);
    if (!charge.provider_ref || (!charge.qr_string && qr)) {
      charge = await deps.db.attach(charge.id, result.transactionId, qr, expires, result.raw);
    }
    return { status: 200, body: view(charge) };
  }
  const settled = await deps.db.settle(charge.id, result.status, result.gross, result.transactionId, result.raw);
  return { status: 200, body: view({ ...charge, ...settled }) };
}

function view(c: Charge): Record<string, unknown> {
  return {
    id: c.id,
    status: c.status,
    amount: c.amount,
    provider_ref: c.provider_ref ?? null,
    qr_string: c.status === 'pending' ? c.qr_string ?? null : null,
    expires_at: c.expires_at ?? null,
  };
}

function failure(e: unknown): Reply {
  if (e instanceof GatewayError) {
    const status = BAD_REQUEST_CODES.has(e.code) ? 400 : 502;
    return { status, body: { error: e.code, message: e.message } };
  }
  const rawCode = typeof (e as { code?: unknown })?.code === 'string'
    ? (e as { code: string }).code
    : '';
  if (rawCode === 'rate_limited') {
    return { status: 429, body: { error: 'rate_limited', message: 'too many requests; try again shortly' } };
  }
  if (rawCode === 'charge_in_progress' || rawCode === 'charge_conflict') {
    return { status: 409, body: { error: rawCode, message: 'Resolve the existing payment first' } };
  }
  if (rawCode === '22P02') {
    return { status: 400, body: { error: 'invalid_input', message: 'invalid identifier format' } };
  }
  if (FORBIDDEN_CODES.has(rawCode)) {
    return { status: 403, body: { error: rawCode, message: 'forbidden' } };
  }
  if (rawCode === 'charge_not_found') {
    return { status: 404, body: { error: rawCode, message: 'charge not found' } };
  }
  if (BAD_REQUEST_CODES.has(rawCode)) {
    const message = e instanceof Error && e.message ? e.message : rawCode;
    return { status: 400, body: { error: rawCode, message } };
  }
  return { status: 502, body: { error: 'gateway_error', message: 'payment gateway request failed' } };
}

/** qris-create: open (or reuse) the charge, ask Midtrans for a QR. */
export async function createQris(input: OpenInput, deps: Deps): Promise<Reply> {
  try {
    configured(deps);
    if (
      typeof input.id !== 'string' || !UUID_RE.test(input.id) ||
      typeof input.store_id !== 'string' || !UUID_RE.test(input.store_id) ||
      typeof input.payment_method_id !== 'string' || !UUID_RE.test(input.payment_method_id) ||
      typeof input.order_id !== 'string' || !UUID_RE.test(input.order_id) ||
      !Number.isSafeInteger(input.amount) || input.amount <= 0 ||
      !Number.isSafeInteger(input.order_version) || input.order_version <= 0
    ) {
      throw new GatewayError('invalid_input', 'valid identifiers, positive amount, and saved bill version are required');
    }
    const charge = await deps.db.open(input);
    if (charge.status !== 'pending' || charge.qr_string) return { status: 200, body: view(charge) };
    const res = await api(deps, '/v2/charge', {
      method: 'POST',
      body: JSON.stringify(
        chargeRequest({
          chargeId: charge.id,
          amount: charge.amount,
          orderNumber: input.order_number,
          expiryMinutes: deps.expiryMinutes,
        }),
      ),
    });
    const json = await parseJsonResponse(res, 'charge');
    const code = String(json.status_code ?? '');
    if (code === '406') {
      const truth = await midtransStatus(deps, charge.id);
      if (truth) return await applyStatus(deps, charge, truth);
      throw new GatewayError('gateway_unverified', 'charge is awaiting confirmation');
    }
    if (DEFINITIVE_CLIENT_CODES.has(code) || (!res.ok && DEFINITIVE_HTTP_STATUSES.has(res.status))) {
      await deps.db.settle(charge.id, 'failed', null, null, json).catch(() => {});
      throw new GatewayError('gateway_upstream', 'payment gateway rejected charge');
    }
    if (!res.ok) throw new GatewayError('gateway_upstream', 'payment gateway charge error');
    const result = verifyResult(json, charge.id, deps);
    match(charge, result);
    if (result.status !== 'pending' || code !== '201') {
      throw new GatewayError('gateway_unverified', 'expected a pending QRIS charge');
    }
    const parsed = parseCharge(json);
    const attached = await deps.db.attach(charge.id, parsed.transactionId, parsed.qrString, parsed.expiresAt, json);
    return { status: 200, body: view({ ...charge, ...attached }) };
  } catch (e) {
    return failure(e);
  }
}

/** Recheck the original attempt if a notification never arrives. */
export async function refreshQris(id: string, deps: Deps): Promise<Reply> {
  try {
    const charge = await deps.db.authorizeCancelAsCaller(id);
    if (charge.status !== 'pending') return { status: 200, body: view(charge) };
    configured(deps);
    if (!await deps.db.claimCheck(charge.id)) return { status: 200, body: view(charge) };
    const truth = await midtransStatus(deps, charge.id);
    if (!truth) {
      const expireGraceMinutes = (deps.expiryMinutes ?? 15) + 5;
      if (isUnattachedPastGrace(charge, expireGraceMinutes)) {
        const settled = await deps.db.settle(charge.id, 'expired', null, null, { reason: 'unattached_404_expired' });
        return { status: 200, body: view({ ...charge, ...settled }) };
      }
      throw new GatewayError('gateway_unverified', 'payment status unknown');
    }
    return await applyStatus(deps, charge, truth);
  } catch (e) {
    return failure(e);
  }
}

/** Run from a trusted server process with the service role. No public route
 * accepts a list of IDs or a request to run as a different terminal. */
export async function recheckParked(deps: Deps) {
  configured(deps);
  const ids = await deps.db.dueChecks();
  const totals = { checked: 0, paid: 0, unresolved: 0, errors: 0 };
  for (let i = 0; i < ids.length; i += 4) {
    const replies = await Promise.all(ids.slice(i, i + 4).map(id => refreshQris(id, deps)));
    for (const reply of replies) {
      totals.checked++;
      if (reply.status !== 200) totals.errors++;
      else if (reply.body.status === 'paid') totals.paid++;
      else if (reply.body.status === 'pending') totals.unresolved++;
    }
  }
  return totals;
}

/** qris-cancel: cancel at Midtrans, then book what Midtrans says happened
 * (a customer who paid a second ago makes it "paid", not "cancelled"). */
export async function cancelQris(id: string, deps: Deps): Promise<Reply> {
  try {
    const charge = await deps.db.authorizeCancelAsCaller(id);
    if (charge.status !== 'pending') return { status: 200, body: view(charge) };
    configured(deps);
    if (deps.db.claimCancel && !(await deps.db.claimCancel(charge.id))) {
      return { status: 429, body: { error: 'rate_limited', message: 'please wait before retrying cancellation' } };
    }
    try {
      await api(deps, `/v2/${encodeURIComponent(charge.id)}/cancel`, { method: 'POST' });
    } catch {
      // A timeout can race a successful payment. Always look up the original.
    }
    const truth = await midtransStatus(deps, charge.id);
    if (!truth && isUnattachedPastGrace(charge, CANCEL_404_GRACE_MINUTES)) {
      const settled = await deps.db.settle(charge.id, 'cancelled', null, null, { reason: 'unattached_404_cancelled' });
      return { status: 200, body: view({ ...charge, ...settled }) };
    }
    if (!truth || truth.status === 'pending') {
      throw new GatewayError('cancel_failed', 'cancellation has not been confirmed');
    }
    return await applyStatus(deps, charge, truth);
  } catch (e) {
    return failure(e);
  }
}

/** midtrans-webhook: check the signature, confirm the charge exists and is not
 * already paid, re-read the status from Midtrans, and settle. Unknown charges
 * and amount mismatches answer 200 so Midtrans stops retrying; mismatches are
 * committed via gateway_charge_log_mismatch. */
export async function handleNotification(body: Partial<MidtransNotification> | unknown, deps: Deps): Promise<Reply> {
  if (!(await verifyNotification(body, deps.signatureSecret))) {
    return { status: 401, body: { error: 'invalid_signature' } };
  }
  const orderId = (body as MidtransNotification).order_id;
  if (!UUID_RE.test(orderId)) {
    return { status: 200, body: { ignored: 'unknown_transaction' } };
  }
  try {
    if (deps.db.lookup) {
      const existing = await deps.db.lookup(orderId);
      if (!existing) {
        return { status: 200, body: { ignored: 'charge_not_found' } };
      }
      if (existing.status === 'paid') {
        return { status: 200, body: { id: existing.id, status: 'paid', changed: false } };
      }
    }
    const truth = await midtransStatus(deps, orderId);
    if (!truth) throw new GatewayError('gateway_unverified', 'payment status unknown');
    try {
      const settled = await deps.db.settle(orderId, truth.status, truth.gross, truth.transactionId, truth.raw);
      return { status: 200, body: { id: settled.id, status: settled.status, changed: settled.changed ?? false } };
    } catch (e) {
      const code = (e as { code?: string })?.code;
      if (code === 'charge_not_found') {
        return { status: 200, body: { ignored: code } };
      }
      if (code === 'amount_mismatch') {
        await deps.db.logMismatch?.(orderId, truth.gross, truth.status);
        return { status: 200, body: { ignored: code } };
      }
      throw e;
    }
  } catch (e) {
    return failure(e);
  }
}
