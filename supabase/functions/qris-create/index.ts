// POST {id, store_id, payment_method_id, order_id, order_number, amount}
// from a paired terminal → the charge with its QR string.
import { createQris, type OpenInput } from '../_shared/handlers.ts';
import { gatewayDeps, preflight, readJsonBody, reply } from '../_shared/deno.ts';

Deno.serve(async (req) => {
  const early = preflight(req);
  if (early) return early;
  if (req.method !== 'POST') {
    return reply({ status: 405, body: { error: 'method_not_allowed' } }, req);
  }
  const parsed = await readJsonBody(req);
  if (!parsed.ok) return reply(parsed.reply, req);
  return reply(await createQris(parsed.value as OpenInput, gatewayDeps(req)), req);
});
