// Deno-only wiring for the gateway functions: Supabase clients, secrets and
// HTTP helpers. The logic lives in handlers.ts (tested under Node).

import { createClient, type SupabaseClient } from 'jsr:@supabase/supabase-js@2';
import type { Deps, Reply } from './handlers.ts';
import { gatewayDb } from './gateway-db.ts';
import { corsHeadersFor, isPlainObject, parseAllowedOrigins, readJsonBody } from './http.ts';
import type { StaffDb, StaffDeps } from './staff.ts';

export { isPlainObject, readJsonBody };

function allowedOrigins(): Set<string> {
  return parseAllowedOrigins(Deno.env.get('ALLOWED_ORIGINS'), Deno.env.get('SITE_URL'));
}

export function preflight(req: Request): Response | null {
  if (req.method !== 'OPTIONS') return null;
  const origin = req.headers.get('Origin');
  const allowed = allowedOrigins();
  const headers = corsHeadersFor(origin, allowed);
  if (origin && !headers['Access-Control-Allow-Origin']) {
    return new Response(null, { status: 403, headers: { Vary: 'Origin' } });
  }
  return new Response(null, { status: 204, headers });
}

export function reply(r: Reply, req?: Request): Response {
  const headers = corsHeadersFor(req?.headers.get('Origin'), allowedOrigins());
  return new Response(JSON.stringify(r.body), {
    status: r.status,
    headers: { ...headers, 'Content-Type': 'application/json' },
  });
}

/** Server-to-server webhook reply (no CORS headers). */
export function webhookReply(r: Reply): Response {
  return new Response(JSON.stringify(r.body), {
    status: r.status,
    headers: { 'Content-Type': 'application/json' },
  });
}

function parseExpiryMinutes(raw: string | undefined): number {
  const trimmed = raw?.trim() ?? '';
  if (!trimmed) return 15;
  const parsed = Number(trimmed);
  return Number.isInteger(parsed) && parsed > 0 ? parsed : 15;
}

type RpcError = { message: string; hint?: string; code?: string };

async function call<T>(client: SupabaseClient, fn: string, args: Record<string, unknown>): Promise<T> {
  const { data, error } = await client.rpc(fn, args);
  if (error) {
    const e = error as RpcError;
    // app.fail puts the CashierA error code in the hint.
    throw Object.assign(new Error(e.message), { code: e.hint ?? e.code ?? 'rpc_error' });
  }
  return data as T;
}

/** [req]'s caller (a paired terminal) for scoped calls, the service role for
 * the rest. */
export function gatewayDeps(req: Request | null): Deps {
  const url = Deno.env.get('SUPABASE_URL')!;
  const service = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
    auth: { persistSession: false },
  });
  const caller = req == null ? service : createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, {
    auth: { persistSession: false },
    global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } },
  });
  const db = gatewayDb(caller, service, call);
  return {
    db,
    fetch,
    serverKey: Deno.env.get('MIDTRANS_SERVER_KEY') ?? '',
    signatureSecret: Deno.env.get('MIDTRANS_SIGNATURE_SECRET_KEY')?.trim() ?? '',
    merchantId: Deno.env.get('MIDTRANS_MERCHANT_ID')?.trim() ?? '',
    isProduction: Deno.env.get('MIDTRANS_IS_PRODUCTION') === 'true',
    expiryMinutes: parseExpiryMinutes(Deno.env.get('QRIS_EXPIRY_MINUTES')),
  };
}

/** [req]'s caller (an owner or manager) for the permission check, the service
 * role to create and link the login. */
export function staffDeps(req: Request): StaffDeps {
  const url = Deno.env.get('SUPABASE_URL')!;
  const service = createClient(url, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, {
    auth: { persistSession: false },
  });
  const caller = createClient(url, Deno.env.get('SUPABASE_ANON_KEY')!, {
    auth: { persistSession: false },
    global: { headers: { Authorization: req.headers.get('Authorization') ?? '' } },
  });
  let actorEmployeeId: string | null | undefined;
  const resolveActor = async (): Promise<string | null> => {
    if (actorEmployeeId !== undefined) return actorEmployeeId;
    try {
      const principal = await call<{ kind?: string; employee_id?: string | null }>(
        caller,
        'current_principal',
        {},
      );
      actorEmployeeId = principal?.kind === 'employee' && typeof principal.employee_id === 'string'
        ? principal.employee_id
        : null;
    } catch {
      actorEmployeeId = null;
    }
    return actorEmployeeId;
  };
  const db: StaffDb = {
    prepareAsCaller: async (id, email) => ({
      resend: await call<boolean>(caller, 'prepare_staff_invite', { p_employee_id: id, p_email: email }),
    }),
    invite: async (email, redirectTo, fullName) => {
      const { data, error } = await service.auth.admin.inviteUserByEmail(email, {
        redirectTo,
        data: fullName ? { full_name: fullName } : undefined,
      });
      if (error) throw new Error(error.message);
      return { userId: data.user.id };
    },
    link: async (id, userId, email) => {
      await call(service, 'link_staff_login', {
        p_employee_id: id,
        p_auth_user_id: userId,
        p_email: email,
        p_actor_employee_id: await resolveActor(),
      });
    },
    deleteUser: async (userId) => {
      const { error } = await service.auth.admin.deleteUser(userId);
      if (error) throw new Error(error.message);
    },
    auditResend: async (id, email) => {
      await call(service, 'audit_staff_invite_resend', {
        p_employee_id: id,
        p_email: email,
        p_actor_employee_id: await resolveActor(),
      });
    },
  };
  return { db, siteUrl: Deno.env.get('SITE_URL') ?? '' };
}
