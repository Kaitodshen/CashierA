import { createServer } from 'node:http';
import { readFile, realpath, stat } from 'node:fs/promises';
import { extname, resolve, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const defaultRoot = resolve(fileURLToPath(new URL('../../build/pos-lab/web/', import.meta.url)));
const defaultAddr = '127.0.0.1:5182';
const types = {
  '.js': 'text/javascript',
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css',
  '.json': 'application/json',
  '.wasm': 'application/wasm',
  '.png': 'image/png',
  '.ttf': 'font/ttf',
  '.otf': 'font/otf',
  '.svg': 'image/svg+xml',
  '.ico': 'image/x-icon',
};
const csp = [
  "default-src 'self'",
  "script-src 'self' 'wasm-unsafe-eval'",
  "style-src 'self' 'unsafe-inline'",
  "font-src 'self' data:",
  "img-src 'self' data: blob:",
  "connect-src 'self'",
  "worker-src 'self' blob:",
  "object-src 'none'",
  "base-uri 'self'",
  "form-action 'self'",
  "frame-ancestors 'none'",
].join('; ');
const securityHeaders = {
  'Cache-Control': 'no-store',
  'X-Content-Type-Options': 'nosniff',
  'X-Frame-Options': 'DENY',
  'Cross-Origin-Resource-Policy': 'same-origin',
  'Referrer-Policy': 'no-referrer',
  'Content-Security-Policy': csp,
};

const norm = (p) => (process.platform === 'win32' ? p.toLowerCase() : p);

export function createPreviewServer({ root = defaultRoot, addr = null, realpathFn = realpath } = {}) {
  const resolvedRoot = resolve(root);
  const server = createServer(async (req, res) => {
    try {
      const info = server.address();
      const host = addr ?? (info && typeof info === 'object' ? `127.0.0.1:${info.port}` : defaultAddr);
      if (req.headers.host !== host) return res.writeHead(403, securityHeaders).end();
      if (req.headers.origin && req.headers.origin !== 'http://' + host) {
        return res.writeHead(403, securityHeaders).end();
      }
      if (!['GET', 'HEAD'].includes(req.method)) return res.writeHead(405, securityHeaders).end();

      let route;
      try {
        route = decodeURIComponent(new URL(req.url ?? '/', 'http://' + host).pathname);
      } catch {
        return res.writeHead(400, securityHeaders).end();
      }
      if (route.includes('\0') || route.includes('\\')) {
        return res.writeHead(403, securityHeaders).end();
      }

      const targetRel = route === '/' ? '/index.html' : route;
      const segments = targetRel.split('/').filter(Boolean);
      if (segments.some((s) => s === '.' || s === '..' || s.startsWith('.'))) {
        return res.writeHead(403, securityHeaders).end();
      }
      const lower = targetRel.toLowerCase();
      if (lower.endsWith('.map') || lower.endsWith('.symbols')) {
        return res.writeHead(403, securityHeaders).end();
      }

      const canonicalRoot = await realpathFn(resolvedRoot).catch(() => resolvedRoot);
      const rootPrefix = norm(canonicalRoot.endsWith(sep) ? canonicalRoot : canonicalRoot + sep);
      const candidate = resolve(canonicalRoot, '.' + targetRel);
      if (!norm(candidate).startsWith(rootPrefix)) return res.writeHead(403, securityHeaders).end();

      let realFile;
      try {
        realFile = await realpathFn(candidate);
      } catch (e) {
        if (e?.code === 'ENOENT' || e?.code === 'ENOTDIR') {
          return res.writeHead(404, securityHeaders).end();
        }
        return res.writeHead(403, securityHeaders).end();
      }
      if (!norm(realFile).startsWith(rootPrefix)) return res.writeHead(403, securityHeaders).end();
      const st = await stat(realFile);
      if (!st.isFile()) return res.writeHead(403, securityHeaders).end();

      const data = await readFile(realFile);
      res.writeHead(200, {
        ...securityHeaders,
        'Content-Type': types[extname(realFile).toLowerCase()] || 'application/octet-stream',
        'Content-Length': data.length,
      });
      return req.method === 'HEAD' ? res.end() : res.end(data);
    } catch (e) {
      console.error(req.url, e?.code || 'error');
      return res.writeHead(e?.code === 'ENOENT' ? 404 : 500, securityHeaders).end();
    }
  });
  server.headersTimeout = 5000;
  server.requestTimeout = 10000;
  server.keepAliveTimeout = 5000;
  return server;
}

if (process.argv[1] && norm(resolve(process.argv[1])) === norm(fileURLToPath(import.meta.url))) {
  const server = createPreviewServer({ root: defaultRoot, addr: defaultAddr });
  server.listen(5182, '127.0.0.1', () => console.log('CashierA checkout practice at http://' + defaultAddr));
}
