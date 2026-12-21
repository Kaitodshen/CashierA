// POST {id, store_id, payment_method_id, order_id, order_number, amount}
// from a paired terminal → the charge with its QR string.
import { createQris, type OpenInput } from '../_shared/handlers.ts';
import { gatewayDeps, isPlainObject, preflight, reply } from '../_shared/deno.ts';

Deno.serve(async (req) => {
  const early = preflight(req);
  if (early) return early;
  if (req.method !== 'POST') {
    return reply({ status: 405, body: { error: 'method_not_allowed' } });
  }
  let body: unknown;
  try {
    body = await req.json();
  } catch {
    return reply({ status: 400, body: { error: 'invalid_json' } });
  }
  if (!isPlainObject(body)) {
    return reply({ status: 400, body: { error: 'invalid_input' } });
  }
  return reply(await createQris(body as OpenInput, gatewayDeps(req)));
});
