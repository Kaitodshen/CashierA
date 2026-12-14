// Midtrans HTTP notification (Payment Notification URL). No Supabase JWT:
// the request is trusted only through its signature_key (config.toml turns
// verify_jwt off for this function alone).
import { handleNotification } from '../_shared/handlers.ts';
import { gatewayDeps, isPlainObject, webhookReply } from '../_shared/deno.ts';

Deno.serve(async (req) => {
  if (req.method !== 'POST') {
    return webhookReply({ status: 405, body: { error: 'method_not_allowed' } });
  }
  let body: unknown;
  try {
    body = await req.json();
  } catch {
    return webhookReply({ status: 400, body: { error: 'invalid_json' } });
  }
  if (!isPlainObject(body)) {
    return webhookReply({ status: 400, body: { error: 'invalid_input' } });
  }
  return webhookReply(await handleNotification(body, gatewayDeps(null)));
});
