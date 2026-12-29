// Staff invitations. The logic lives here (tested under Node); deno.ts wires
// the Supabase clients. The caller's own token checks who may invite whom
// (prepare_staff_invite); the service role creates the login and links it.

import type { Reply } from './handlers.ts';
import { isPlainObject, isValidSiteUrl } from './http.ts';

export type InviteInput = { employee_id: string; email: string; full_name?: string };

export interface StaffDb {
  /** As the caller: may they invite this employee with this email? */
  prepareAsCaller(id: string, email: string): Promise<{ resend: boolean }>;
  /** Service role: create the login and send the invitation email. */
  invite(email: string, redirectTo: string, fullName?: string): Promise<{ userId: string }>;
  /** Service role: attach the login to the employee. */
  link(id: string, userId: string, email: string): Promise<void>;
  /** Service role: delete a newly created auth user if linking fails. */
  deleteUser?(userId: string): Promise<void>;
  /** Service role: audit a resent invitation for rate limiting & trail. */
  auditResend?(id: string, email: string): Promise<void>;
}

export type StaffDeps = { db: StaffDb; siteUrl: string };

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const CONTROL_CHARS_RE = /[\x00-\x1f\x7f]/g;
const MAX_FULL_NAME_LEN = 120;
const MAX_EMAIL_LEN = 254;
const fail = (status: number, error: string): Reply => ({ status, body: { error } });

export async function inviteStaff(input: InviteInput | unknown, deps: StaffDeps): Promise<Reply> {
  if (!isPlainObject(input)) return fail(400, 'invalid_input');
  if (typeof input.employee_id !== 'string' || typeof input.email !== 'string') {
    return fail(400, 'invalid_input');
  }
  const id = input.employee_id.trim();
  const email = input.email.trim().toLowerCase();
  if (!UUID_RE.test(id) || !email || email.length > MAX_EMAIL_LEN) {
    return fail(400, 'invalid_input');
  }

  let fullName: string | undefined;
  if (input.full_name !== undefined && input.full_name !== null) {
    if (typeof input.full_name !== 'string') return fail(400, 'invalid_input');
    const cleaned = input.full_name.replace(CONTROL_CHARS_RE, '').trim();
    if (cleaned.length > MAX_FULL_NAME_LEN) return fail(400, 'invalid_input');
    if (cleaned.length > 0) fullName = cleaned;
  }

  let resend: boolean;
  try {
    ({ resend } = await deps.db.prepareAsCaller(id, email));
  } catch (e) {
    const code = typeof (e as { code?: unknown })?.code === 'string'
      ? (e as { code: string }).code
      : '';
    if (code === 'permission_denied') return fail(403, code);
    if (code === 'rate_limited') return fail(429, code);
    if (code === 'invalid_email') return fail(400, code);
    if (code === '22P02') return fail(400, 'invalid_input');
    if (code === 'not_found') return fail(404, code);
    if (code === 'already_linked' || code === 'email_taken' || code === 'employee_inactive') {
      return fail(409, code);
    }
    return fail(500, 'invite_prepare_failed');
  }

  const baseSiteUrl = isValidSiteUrl(deps.siteUrl);
  if (!baseSiteUrl) return fail(503, 'invite_not_configured');

  const redirectTo = `${baseSiteUrl}/#/admin/set-password`;
  let userId: string;
  try {
    ({ userId } = await deps.db.invite(email, redirectTo, fullName));
  } catch (e) {
    const message = (e as Error).message ?? '';
    if (/already (been )?registered/i.test(message)) return fail(409, 'email_taken');
    return fail(502, 'invite_failed');
  }

  if (!resend) {
    try {
      await deps.db.link(id, userId, email);
    } catch (e) {
      await deps.db.deleteUser?.(userId).catch(() => {});
      const code = typeof (e as { code?: unknown })?.code === 'string'
        ? (e as { code: string }).code
        : '';
      if (code === 'already_linked') return fail(409, code);
      if (code === 'not_found') return fail(404, code);
      return fail(502, 'link_failed');
    }
  } else {
    await deps.db.auditResend?.(id, email).catch(() => {});
  }
  return { status: 200, body: { ok: true } };
}
