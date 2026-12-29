// PostgREST and the local Postgres integration tests share these exact
// RPC names, parameters and privilege boundaries.
import type { Charge, GatewayDb } from './handlers.ts';
import type { ChargeStatus } from './midtrans.ts';

export function gatewayDb<Client>(
  caller: Client,
  service: Client,
  call: <T>(client: Client, fn: string, args: Record<string, unknown>) => Promise<T>,
): GatewayDb {
  return {
    open: (input) => call<Charge>(caller, 'gateway_charge_open', { p: input }),
    lookup: async (id) => {
      try {
        return await call<Charge>(service, 'gateway_charge_status', { p_id: id });
      } catch (e) {
        if ((e as { code?: string })?.code === 'charge_not_found') return null;
        throw e;
      }
    },
    claimCheck: (id) => call<boolean>(service, 'gateway_charge_claim_check', { p_id: id }),
    claimCancel: (id) => call<boolean>(service, 'gateway_charge_claim_cancel', { p_id: id }),
    dueChecks: () => call<string[]>(service, 'gateway_charges_due', {}),
    authorizeCancelAsCaller: (id) => call<Charge>(caller, 'gateway_charge_cancel_authorize', { p_id: id }),
    attach: (id, ref, qr, expiresAt, raw) =>
      call<Charge>(service, 'gateway_charge_attach', {
        p_id: id,
        p_provider_ref: ref,
        p_qr_string: qr,
        p_expires_at: expiresAt,
        p_raw: raw,
      }),
    settle: (id, status, gross, trx, raw) =>
      call(service, 'gateway_charge_settle', {
        p_id: id,
        p_status: status,
        p_gross_amount: gross,
        p_transaction_id: trx,
        p_raw: raw,
      }),
    logMismatch: async (id: string, reported: number | null, status: ChargeStatus) => {
      await call<unknown>(service, 'gateway_charge_log_mismatch', {
        p_id: id,
        p_reported: reported,
        p_status: status,
      });
    },
  };
}
