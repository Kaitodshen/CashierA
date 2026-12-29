// Midtrans HTTP notification (Payment Notification URL). No Supabase JWT:
// the request is trusted only through its signature_key (config.toml turns
// verify_jwt off for this function alone).
import { handleNotification } from '../_shared/handlers.ts';
import { gatewayDeps, readJsonBody, webhookReply } from '../_shared/deno.ts';

Deno.serve(async (req) => {
  if (req.method !== 'POST') {
    return webhookReply({ status: 405, body: { error: 'method_not_allowed' } });
  }
  const parsed = await readJsonBody(req);
  if (!parsed.ok) return webhookReply(parsed.reply);
  return webhookReply(await handleNotification(parsed.value, gatewayDeps(null)));
});
