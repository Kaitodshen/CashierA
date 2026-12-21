// POST {id} from a paired terminal → the charge as Midtrans settled it
// (cancelled, or paid when the customer paid just before).
import { cancelQris } from '../_shared/handlers.ts';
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
  if (!isPlainObject(body) || typeof body.id !== 'string' || !body.id.trim()) {
    return reply({ status: 400, body: { error: 'invalid_input', message: 'id must be a non-empty string' } });
  }
  return reply(await cancelQris(body.id, gatewayDeps(req)));
});
