// POST {id} from a paired terminal → the charge as Midtrans settled it
// (cancelled, or paid when the customer paid just before).
import { cancelQris } from '../_shared/handlers.ts';
import { gatewayDeps, preflight, readJsonBody, reply } from '../_shared/deno.ts';

Deno.serve(async (req) => {
  const early = preflight(req);
  if (early) return early;
  if (req.method !== 'POST') {
    return reply({ status: 405, body: { error: 'method_not_allowed' } }, req);
  }
  const parsed = await readJsonBody(req);
  if (!parsed.ok) return reply(parsed.reply, req);
  const id = parsed.value.id;
  if (typeof id !== 'string' || !id.trim()) {
    return reply({ status: 400, body: { error: 'invalid_input', message: 'id must be a non-empty string' } }, req);
  }
  return reply(await cancelQris(id, gatewayDeps(req)), req);
});
