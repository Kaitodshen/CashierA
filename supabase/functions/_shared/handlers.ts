// The three gateway endpoints as plain functions. The database and HTTP are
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
};

export type OpenInput = {
  id: string;
  store_id: string;
  payment_method_id: string;
  order_id: string;
  order_number?: string | null;
  amount: number;
};

export interface GatewayDb {
  /** gateway_charge_open as the calling terminal (checks its store). */
  open(input: OpenInput): Promise<Charge>;
  /** gateway_charge_status as the caller (checks the store). */
  statusAsCaller?(id: string): Promise<Charge>;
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
  isProduction: boolean;
  expiryMinutes?: number;
};

export type Reply = { status: number; body: Record<string, unknown> };

const MIDTRANS_TIMEOUT_MS = 15_000;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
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
]);

function api(deps: Deps, path: string, init: RequestInit = {}): Promise<Response> {
  if (!deps.serverKey) throw new GatewayError('gateway_not_configured', 'payment gateway is not configured');
  const signal = init.signal ?? (typeof AbortSignal !== 'undefined' && typeof AbortSignal.timeout === 'function'
    ? AbortSignal.timeout(MIDTRANS_TIMEOUT_MS)
    : undefined);
  return deps.fetch(baseUrl(deps.isProduction) + path, {
    ...init,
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

async function midtransStatus(
  deps: Deps,
  id: string,
): Promise<{ status: ChargeStatus; gross: number | null; transactionId: string | null; raw: Record<string, unknown> } | null> {
  const res = await api(deps, `/v2/${encodeURIComponent(id)}/status`);
  const json = await parseJsonResponse(res, 'status');
  const code = String(json.status_code ?? '');
  if (code === '404') return null;
  const validStatusCode = code === '' || code === '200' || code === '201' || code === '202' || code === '407';
  if (
    !res.ok ||
    !validStatusCode ||
    typeof json.transaction_status !== 'string' ||
    json.transaction_status.trim() === ''
  ) {
    throw new GatewayError(
      'gateway_upstream',
      `payment gateway status error (HTTP ${res.status}, code ${code || 'unknown'})`,
    );
  }
  const trx = typeof json.transaction_id === 'string' && json.transaction_id.trim()
    ? json.transaction_id.trim()
    : null;
  return {
    status: mapStatus(json.transaction_status, typeof json.fraud_status === 'string' ? json.fraud_status : undefined),
    gross: json.gross_amount == null ? null : grossToRupiah(json.gross_amount as string),
    transactionId: trx,
    raw: json,
  };
}

function view(c: Charge): Record<string, unknown> {
  return {
    id: c.id,
    status: c.status,
    amount: c.amount,
    provider_ref: c.provider_ref ?? null,
    qr_string: c.qr_string ?? null,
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
    if (String(json.status_code ?? '') === '406') {
      const truth = await midtransStatus(deps, charge.id);
      if (truth != null) {
        if (truth.status !== 'pending') {
          const settled = await deps.db.settle(
            charge.id,
            truth.status,
            truth.gross,
            truth.transactionId,
            truth.raw,
          );
          return { status: 200, body: view({ ...charge, ...settled }) };
        }
        const qr = typeof truth.raw.qr_string === 'string' && truth.raw.qr_string.trim()
          ? truth.raw.qr_string.trim()
          : null;
        const expiresAt = parseMidtransTime(truth.raw.expiry_time as string | undefined);
        if (truth.transactionId) {
          const attached = await deps.db.attach(charge.id, truth.transactionId, qr, expiresAt, truth.raw);
          return { status: 200, body: view({ ...charge, ...attached }) };
        }
        return { status: 200, body: view({ ...charge, expires_at: expiresAt ?? charge.expires_at }) };
      }
    }
    if (!res.ok) {
      const code = String(json.status_code ?? res.status);
      throw new GatewayError(
        `midtrans_${code}`,
        String(json.status_message ?? `payment gateway charge error (HTTP ${res.status})`),
      );
    }
    const parsed = parseCharge(json);
    const attached = await deps.db.attach(charge.id, parsed.transactionId, parsed.qrString, parsed.expiresAt, json);
    return { status: 200, body: view({ ...charge, ...attached }) };
  } catch (e) {
    return failure(e);
  }
}

/** qris-cancel: cancel at Midtrans, then book what Midtrans says happened
 * (a customer who paid a second ago makes it "paid", not "cancelled"). */
export async function cancelQris(id: string, deps: Deps): Promise<Reply> {
  try {
    const charge = await deps.db.authorizeCancelAsCaller(id);
    if (charge.status !== 'pending') return { status: 200, body: view(charge) };
    const cancelRes = await api(deps, `/v2/${encodeURIComponent(id)}/cancel`, { method: 'POST' });
    const cancelJson = await parseJsonResponse(cancelRes, 'cancel');
    const cancelCode = String(cancelJson.status_code ?? '');
    if (cancelCode !== '200' && cancelCode !== '404' && cancelCode !== '412') {
      throw new GatewayError(
        'gateway_upstream',
        `payment gateway cancel error (HTTP ${cancelRes.status}, code ${cancelCode || 'unknown'})`,
      );
    }
    const truth = await midtransStatus(deps, id);
    if (truth != null && truth.status === 'pending') {
      throw new GatewayError('cancel_failed', 'charge is still pending at payment gateway');
    }
    const status: ChargeStatus = truth == null ? 'cancelled' : truth.status;
    const settled = await deps.db.settle(id, status, truth?.gross ?? null, truth?.transactionId ?? null, truth?.raw ?? {});
    return { status: 200, body: view({ ...charge, ...settled }) };
  } catch (e) {
    return failure(e);
  }
}

/** midtrans-webhook: check the signature, re-read the status from Midtrans,
 * settle. Unknown charges and amount mismatches answer 200 so Midtrans stops
 * retrying; mismatches are committed via gateway_charge_log_mismatch. */
export async function handleNotification(body: Partial<MidtransNotification> | unknown, deps: Deps): Promise<Reply> {
  if (!(await verifyNotification(body, deps.serverKey))) {
    return { status: 401, body: { error: 'invalid_signature' } };
  }
  const orderId = (body as MidtransNotification).order_id;
  if (!UUID_RE.test(orderId)) {
    return { status: 200, body: { ignored: 'unknown_transaction' } };
  }
  try {
    const truth = await midtransStatus(deps, orderId);
    if (truth == null) return { status: 200, body: { ignored: 'unknown_transaction' } };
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
