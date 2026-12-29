import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import { mkdtemp, mkdir, writeFile, rm, symlink, realpath } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createPreviewServer } from './serve.mjs';

function requestRaw(port, { method = 'GET', path = '/', headers = {} } = {}) {
  return new Promise((resolvePromise, reject) => {
    const req = http.request(
      { hostname: '127.0.0.1', port, method, path, headers: { Host: `127.0.0.1:${port}`, ...headers } },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => resolvePromise({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks) }));
      },
    );
    req.on('error', reject);
    req.end();
  });
}

test('tools/pos-preview/serve.mjs security controls', async (t) => {
  const base = await mkdtemp(join(tmpdir(), 'cashiera-preview-test-'));
  const webRoot = join(base, 'web');
  const outsideFile = join(base, 'secret.txt');
  await mkdir(join(webRoot, 'assets'), { recursive: true });
  await writeFile(join(webRoot, 'index.html'), '<!doctype html><p>ok</p>');
  await writeFile(join(webRoot, 'assets', 'demo.json'), '{"ok":true}');
  await writeFile(join(webRoot, 'sqlite3.wasm'), Buffer.from([0x00, 0x61, 0x73, 0x6d]));
  await writeFile(join(webRoot, '.last_build_id'), 'secret-build-id');
  await writeFile(join(webRoot, 'flutter.js.map'), '{"mappings":""}');
  await writeFile(join(webRoot, 'canvaskit.js.symbols'), 'sym');
  await writeFile(outsideFile, 'TOP-SECRET');

  let symlinkCreated = false;
  try {
    await symlink(outsideFile, join(webRoot, 'escape.txt'), 'file');
    symlinkCreated = true;
  } catch {
    try {
      const outsideDir = join(base, 'outside-dir');
      await mkdir(outsideDir, { recursive: true });
      await writeFile(join(outsideDir, 'secret.txt'), 'TOP-SECRET');
      await symlink(outsideDir, join(webRoot, 'escape-dir'), 'junction');
      symlinkCreated = 'junction';
    } catch {
      // Restricted Windows sandboxes disallow symlink/junction creation; covered below via injected realpathFn.
    }
  }

  const server = createPreviewServer({ root: webRoot });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const { port } = server.address();

  t.after(async () => {
    await new Promise((r) => server.close(r));
    await rm(base, { recursive: true, force: true });
  });

  await t.test('serves index.html, demo.json, and wasm with strict security headers', async () => {
    const res = await requestRaw(port, { path: '/' });
    assert.equal(res.status, 200);
    assert.equal(res.body.toString('utf8'), '<!doctype html><p>ok</p>');
    assert.equal(res.headers['x-frame-options'], 'DENY');
    assert.equal(res.headers['x-content-type-options'], 'nosniff');
    assert.equal(res.headers['cross-origin-resource-policy'], 'same-origin');
    assert.equal(res.headers['referrer-policy'], 'no-referrer');
    assert.equal(res.headers['cache-control'], 'no-store');
    assert.match(res.headers['content-security-policy'], /frame-ancestors 'none'/);
    assert.match(res.headers['content-security-policy'], /'wasm-unsafe-eval'/);

    const demo = await requestRaw(port, { path: '/assets/demo.json' });
    assert.equal(demo.status, 200);
    assert.equal(demo.body.toString('utf8'), '{"ok":true}');

    const wasm = await requestRaw(port, { path: '/sqlite3.wasm' });
    assert.equal(wasm.status, 200);
    assert.equal(wasm.headers['content-type'], 'application/wasm');
  });

  await t.test('HEAD returns Content-Length with empty body', async () => {
    const res = await requestRaw(port, { method: 'HEAD', path: '/index.html' });
    assert.equal(res.status, 200);
    assert.equal(Number(res.headers['content-length']), '<!doctype html><p>ok</p>'.length);
    assert.equal(res.body.length, 0);
  });

  await t.test('rejects invalid Host, cross-origin Origin, and unsupported methods', async () => {
    assert.equal((await requestRaw(port, { headers: { Host: 'evil.example' } })).status, 403);
    assert.equal((await requestRaw(port, { headers: { Origin: 'https://evil.example' } })).status, 403);
    assert.equal((await requestRaw(port, { method: 'POST', path: '/' })).status, 405);
  });

  await t.test('blocks path traversal, backslash bypass, dotfiles, source maps, and symlink escapes', async () => {
    assert.equal((await requestRaw(port, { path: '/assets/..%2f..%2fsecret.txt' })).status, 403);
    assert.equal((await requestRaw(port, { path: '/%5c..%5csecret.txt' })).status, 403);
    assert.equal((await requestRaw(port, { path: '/.last_build_id' })).status, 403);
    assert.equal((await requestRaw(port, { path: '/flutter.js.map' })).status, 403);
    assert.equal((await requestRaw(port, { path: '/canvaskit.js.symbols' })).status, 403);
    if (symlinkCreated === true) {
      assert.equal((await requestRaw(port, { path: '/escape.txt' })).status, 403);
    } else if (symlinkCreated === 'junction') {
      assert.equal((await requestRaw(port, { path: '/escape-dir/secret.txt' })).status, 403);
    }
  });

  await t.test('blocks symlink escape deterministically via realpath containment', async () => {
    await writeFile(join(webRoot, 'linked.txt'), 'placeholder');
    const symServer = createPreviewServer({
      root: webRoot,
      realpathFn: async (p) => {
        if (p.toLowerCase().endsWith('linked.txt')) return outsideFile;
        return realpath(p);
      },
    });
    await new Promise((r) => symServer.listen(0, '127.0.0.1', r));
    const { port: symPort } = symServer.address();
    try {
      assert.equal((await requestRaw(symPort, { path: '/linked.txt' })).status, 403);
      assert.equal((await requestRaw(symPort, { path: '/' })).status, 200);
    } finally {
      await new Promise((r) => symServer.close(r));
    }
  });

  await t.test('returns 404 on missing files and 400 on malformed encoding without crashing', async () => {
    assert.equal((await requestRaw(port, { path: '/missing-asset.js' })).status, 404);
    assert.equal((await requestRaw(port, { path: '/%E0%A4%A' })).status, 400);
    // Server remains healthy after bad request.
    assert.equal((await requestRaw(port, { path: '/' })).status, 200);
  });
});
