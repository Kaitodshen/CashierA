// Midtrans Core API (QRIS): request building, response parsing, webhook
// signatures and status mapping. Plain TypeScript with no Deno or Node APIs
// beyond Web Crypto, so the Edge Functions and the Node tests share it.

export type ChargeStatus = 'pending' | 'paid' | 'failed' | 'expired' | 'cancelled';

export type MidtransNotification = {
  order_id: string;
  status_code: string;
  gross_amount: string;
  signature_key: string;
  transaction_status: string;
  transaction_id?: string;
  fraud_status?: string;
};

export type ParsedCharge = {
  transactionId: string;
  qrString: string;
  expiresAt: string | null;
  status: ChargeStatus;
};

export class GatewayError extends Error {
  code: string;
  constructor(code: string, message: string) {
    super(message);
    this.code = code;
  }
}

export function baseUrl(isProduction: boolean): string {
  return isProduction ? 'https://api.midtrans.com' : 'https://api.sandbox.midtrans.com';
}

export function authHeader(serverKey: string): string {
  return 'Basic ' + btoa(serverKey + ':');
}

export async function sha512Hex(text: string): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-512', new TextEncoder().encode(text));
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

/** sha512(order_id + status_code + gross_amount + server_key), lowercase hex. */
export function signatureKey(
  orderId: string,
  statusCode: string,
  grossAmount: string,
  serverKey: string,
): Promise<string> {
  return sha512Hex(orderId + statusCode + grossAmount + serverKey);
}

function sameText(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

export async function verifyNotification(
  n: unknown,
  serverKey: string,
): Promise<boolean> {
  if (!serverKey || n == null || typeof n !== 'object' || Array.isArray(n)) return false;
  const rec = n as Record<string, unknown>;
  if (
    typeof rec.order_id !== 'string' || !rec.order_id ||
    typeof rec.status_code !== 'string' || !rec.status_code ||
    typeof rec.gross_amount !== 'string' || !rec.gross_amount ||
    typeof rec.signature_key !== 'string' || !rec.signature_key
  ) {
    return false;
  }
  const expected = await signatureKey(rec.order_id, rec.status_code, rec.gross_amount, serverKey);
  return sameText(expected, rec.signature_key.toLowerCase());
}

/** Midtrans transaction_status (and fraud_status for capture) → our status. */
export function mapStatus(transactionStatus: string, fraudStatus?: string): ChargeStatus {
  switch (transactionStatus) {
    case 'settlement':
      return 'paid';
    case 'capture':
      return fraudStatus === 'challenge' ? 'pending' : fraudStatus === 'deny' ? 'failed' : 'paid';
    case 'pending':
    case 'authorize':
      return 'pending';
    case 'expire':
      return 'expired';
    case 'cancel':
      return 'cancelled';
    case 'deny':
    case 'failure':
      return 'failed';
    default:
      return 'pending';
  }
}

/** "10000.00" → 10000; blank, non-positive, or fractional values are refused (rupiah are whole). */
export function grossToRupiah(gross: string | number): number {
  if (typeof gross === 'string' && gross.trim() === '') {
    throw new GatewayError('invalid_amount', `not a positive whole rupiah amount: ${gross}`);
  }
  const value = typeof gross === 'number'
    ? gross
    : typeof gross === 'string'
    ? Number(gross.trim())
    : Number.NaN;
  if (!Number.isFinite(value) || !Number.isInteger(value) || value <= 0) {
    throw new GatewayError('invalid_amount', `not a positive whole rupiah amount: ${gross}`);
  }
  return value;
}

/** "2026-11-07 12:15:00" (Midtrans, WIB) → ISO 8601 with +07:00; explicit offsets are preserved. */
export function parseMidtransTime(text: string | undefined | null): string | null {
  if (typeof text !== 'string' || !text.trim()) return null;
  const m = /^(\d{4}-\d{2}-\d{2})[ T](\d{2}:\d{2}:\d{2})(?:\.\d+)?\s*(Z|[+-]\d{2}:?\d{2})?$/i.exec(text.trim());
  if (!m) return null;
  const rawTz = m[3];
  let tz = '+07:00';
  if (rawTz) {
    if (rawTz.toUpperCase() === 'Z') {
      tz = 'Z';
    } else if (rawTz.includes(':')) {
      tz = rawTz;
    } else {
      tz = `${rawTz.slice(0, 3)}:${rawTz.slice(3)}`;
    }
  }
  return `${m[1]}T${m[2]}${tz}`;
}

export type ChargeInput = {
  chargeId: string;
  amount: number;
  orderNumber?: string | null;
  expiryMinutes?: number;
};

/** POST /v2/charge body. The charge id is Midtrans's order_id. */
export function chargeRequest(input: ChargeInput): Record<string, unknown> {
  if (!Number.isInteger(input.amount) || input.amount <= 0) {
    throw new GatewayError('invalid_amount', `amount must be a positive whole number: ${input.amount}`);
  }
  const expiry = typeof input.expiryMinutes === 'number' && Number.isInteger(input.expiryMinutes) && input.expiryMinutes > 0
    ? input.expiryMinutes
    : 15;
  return {
    payment_type: 'qris',
    transaction_details: { order_id: input.chargeId, gross_amount: input.amount },
    qris: { acquirer: 'gopay' },
    custom_expiry: { expiry_duration: expiry, unit: 'minute' },
    custom_field1: input.orderNumber ?? undefined,
  };
}

/** The charge response, or a GatewayError with Midtrans's status code. */
export function parseCharge(json: Record<string, unknown>): ParsedCharge {
  const code = String(json.status_code ?? '');
  if (code !== '201' && code !== '200') {
    throw new GatewayError(
      `midtrans_${code || 'error'}`,
      String(json.status_message ?? 'charge refused'),
    );
  }
  const qr = typeof json.qr_string === 'string' ? json.qr_string.trim() : '';
  if (!qr) throw new GatewayError('midtrans_no_qr', 'the charge has no QR string');
  const trx = typeof json.transaction_id === 'string' ? json.transaction_id.trim() : '';
  if (!trx) throw new GatewayError('midtrans_no_transaction_id', 'the charge has no transaction_id');
  return {
    transactionId: trx,
    qrString: qr,
    expiresAt: parseMidtransTime(json.expiry_time as string | undefined),
    status: mapStatus(String(json.transaction_status ?? 'pending'), json.fraud_status as string | undefined),
  };
}
