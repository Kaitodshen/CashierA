// One bounded pass from a trusted scheduler. No listener or public endpoint.
import { gatewayDeps } from '../../supabase/functions/_shared/deno.ts';
import { recheckParked } from '../../supabase/functions/_shared/handlers.ts';

const RUN_TIMEOUT_MS = 45_000;
const REQUEST_TIMEOUT_MS = 15_000;
const REQUIRED_ENV = [
  'SUPABASE_URL',
  'SUPABASE_SERVICE_ROLE_KEY',
  'MIDTRANS_SERVER_KEY',
  'MIDTRANS_SIGNATURE_SECRET_KEY',
  'MIDTRANS_MERCHANT_ID',
] as const;

function validateEnv(): void {
  for (const name of REQUIRED_ENV) {
    if (!Deno.env.get(name)?.trim()) {
      throw new Error('missing_config');
    }
  }
  const parsed = new URL(Deno.env.get('SUPABASE_URL')!.trim());
  if (parsed.protocol !== 'https:' || !parsed.hostname) {
    throw new Error('invalid_supabase_url');
  }
}

function boundedFetch(baseFetch: typeof fetch, runSignal: AbortSignal): typeof fetch {
  return (input, init) => {
    const signals: AbortSignal[] = [runSignal, AbortSignal.timeout(REQUEST_TIMEOUT_MS)];
    if (init?.signal) signals.push(init.signal);
    return baseFetch(input, { ...init, signal: AbortSignal.any(signals) });
  };
}

if (import.meta.main) {
  const controller = new AbortController();
  let timer: ReturnType<typeof setTimeout> | undefined;
  try {
    validateEnv();
    const deps = gatewayDeps(null);
    const boundedDeps = { ...deps, fetch: boundedFetch(deps.fetch, controller.signal) };
    const timeout = new Promise<never>((_, reject) => {
      timer = setTimeout(() => {
        controller.abort();
        reject(new Error('recheck_timeout'));
      }, RUN_TIMEOUT_MS);
    });
    const totals = await Promise.race([recheckParked(boundedDeps), timeout]);
    console.log(JSON.stringify(totals));
    if (totals.errors) Deno.exitCode = 1;
  } catch {
    console.error('QRIS recheck unavailable. Check server configuration, HTTPS URL, and database access.');
    Deno.exitCode = 1;
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
}
