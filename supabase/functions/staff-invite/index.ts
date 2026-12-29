// POST {employee_id, email, full_name?} from a signed-in owner or manager →
// an invitation email to the back office, the login linked to the employee.
import { inviteStaff } from '../_shared/staff.ts';
import { preflight, readJsonBody, reply, staffDeps } from '../_shared/deno.ts';

Deno.serve(async (req) => {
  const early = preflight(req);
  if (early) return early;
  if (req.method !== 'POST') {
    return reply({ status: 405, body: { error: 'method_not_allowed' } }, req);
  }
  const parsed = await readJsonBody(req);
  if (!parsed.ok) return reply(parsed.reply, req);
  return reply(await inviteStaff(parsed.value, staffDeps(req)), req);
});
