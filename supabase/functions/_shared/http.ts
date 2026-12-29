// Shared runtime-neutral HTTP helpers (CORS allowlist, bounded JSON body
// reader, and URL validation). Tested under Node and imported by Deno wiring.

import type { Reply } from './handlers.ts';

const DEFAULT_MAX_BODY_BYTES = 65_536;
const BASE_CORS_HEADERS = {
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
  Vary: 'Origin',
} as const;

export function isPlainObject(v: unknown): v is Record<string, unknown> {
  return v != null && typeof v === 'object' && !Array.isArray(v);
}

/** Parse comma-separated ALLOWED_ORIGINS plus optional SITE_URL into exact
 * normalized `scheme://host[:port]` origins. Wildcards and non-HTTP(S) schemes
 * are ignored. */
export function parseAllowedOrigins(raw?: string | null, siteUrl?: string | null): Set<string> {
  const allowed = new Set<string>();
  const candidates = [
    ...(raw ? raw.split(',') : []),
    ...(siteUrl ? [siteUrl] : []),
  ];
  for (const entry of candidates) {
    const trimmed = entry.trim();
    if (!trimmed || trimmed === '*') continue;
    try {
      const parsed = new URL(trimmed);
      if (parsed.protocol !== 'https:' && parsed.protocol !== 'http:') continue;
      if (parsed.username || parsed.password) continue;
      allowed.add(parsed.origin);
    } catch {
      // Ignore malformed origin entries.
    }
  }
  return allowed;
}

/** Build CORS headers for a single request. Never emits wildcard `*`. */
export function corsHeadersFor(
  origin: string | null | undefined,
  allowedOrigins: ReadonlySet<string>,
): Record<string, string> {
  const headers: Record<string, string> = { ...BASE_CORS_HEADERS };
  if (!origin) return headers;
  const trimmed = origin.trim();
  if (!trimmed) return headers;
  try {
    const parsed = new URL(trimmed);
    if ((parsed.protocol === 'https:' || parsed.protocol === 'http:') && allowedOrigins.has(parsed.origin)) {
      headers['Access-Control-Allow-Origin'] = parsed.origin;
    }
  } catch {
    // Malformed Origin header is never reflected.
  }
  return headers;
}

/** Validate SITE_URL for staff invitation redirects: must be https (or
 * loopback http for local dev) without credentials, query, or hash. */
export function isValidSiteUrl(raw: string | null | undefined): string | null {
  const trimmed = (raw ?? '').trim();
  if (!trimmed) return null;
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return null;
  }
  if (parsed.username || parsed.password || parsed.search || parsed.hash) return null;
  const isLoopback = parsed.hostname === '127.0.0.1' || parsed.hostname === 'localhost';
  if (parsed.protocol !== 'https:' && !(parsed.protocol === 'http:' && isLoopback)) {
    return null;
  }
  const cleanPath = parsed.pathname.replace(/\/+$/, '');
  return `${parsed.origin}${cleanPath}`;
}

export type JsonBodyResult =
  | { ok: true; value: Record<string, unknown> }
  | { ok: false; reply: Reply };

/** Read and parse a JSON object body while enforcing a hard byte limit. */
export async function readJsonBody(
  req: Request,
  maxBytes = DEFAULT_MAX_BODY_BYTES,
): Promise<JsonBodyResult> {
  const contentLength = req.headers.get('content-length');
  if (contentLength !== null) {
    const declared = Number(contentLength.trim());
    if (Number.isFinite(declared) && declared > maxBytes) {
      return { ok: false, reply: { status: 413, body: { error: 'payload_too_large' } } };
    }
  }

  if (!req.body) {
    return { ok: false, reply: { status: 400, body: { error: 'invalid_json' } } };
  }

  const reader = req.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value) continue;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel().catch(() => {});
        return { ok: false, reply: { status: 413, body: { error: 'payload_too_large' } } };
      }
      chunks.push(value);
    }
  } catch {
    return { ok: false, reply: { status: 400, body: { error: 'invalid_json' } } };
  }

  const combined = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) {
    combined.set(chunk, offset);
    offset += chunk.byteLength;
  }

  let parsed: unknown;
  try {
    parsed = JSON.parse(new TextDecoder().decode(combined));
  } catch {
    return { ok: false, reply: { status: 400, body: { error: 'invalid_json' } } };
  }
  if (!isPlainObject(parsed)) {
    return { ok: false, reply: { status: 400, body: { error: 'invalid_input' } } };
  }
  return { ok: true, value: parsed };
}
