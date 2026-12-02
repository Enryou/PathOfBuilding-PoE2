#!/usr/bin/env node
// PoBrowser2: local web server for theorycrafting PoE2 builds in the browser on top of PoB's calc engine.
// - Spawns one long-lived LuaJIT daemon (web/daemon/pobd.lua) that owns the PoB build.
// - Serves the browser client from web/client.
// - Exposes POST /api/cmd (JSON) and GET /api/events (server-sent events over fetch).
// Security: binds 127.0.0.1 only, every /api request needs a token header,
// Host and Origin must be this server (blocks CSRF and DNS rebinding).
'use strict';

const http = require('node:http');
const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const { spawn } = require('node:child_process');

const PORT = Number(process.env.POB_WEB_PORT || 49190);
const HOST = '127.0.0.1';
const WEB_DIR = path.resolve(__dirname, '..');
const REPO_DIR = path.resolve(WEB_DIR, '..');
const SRC_DIR = path.join(REPO_DIR, 'src');
const CLIENT_DIR = path.join(WEB_DIR, 'client');
const STATE_DIR = path.join(WEB_DIR, '.state');
const LUAJIT = process.env.POB_LUAJIT || 'luajit';
const MAX_BODY = 5 * 1024 * 1024;
const RPC_PREFIX = '\x01RPC ';

// Commands the browser token may not run. The admin token (file only, never sent to the page) may.
const ADMIN_ONLY = new Set(['eval', 'evalMut']);

fs.mkdirSync(STATE_DIR, { recursive: true, mode: 0o700 });
const tokens = {
  ui: crypto.randomBytes(32).toString('hex'),
  admin: crypto.randomBytes(32).toString('hex'),
};
const tokenFile = path.join(STATE_DIR, 'token.json');
fs.writeFileSync(tokenFile, JSON.stringify({ port: PORT, uiToken: tokens.ui, adminToken: tokens.admin }), { mode: 0o600 });
fs.chmodSync(tokenFile, 0o600);

function safeEqual(a, b) {
  const ab = Buffer.from(String(a || ''));
  const bb = Buffer.from(b);
  return ab.length === bb.length && crypto.timingSafeEqual(ab, bb);
}
function roleFor(req) {
  const t = req.headers['x-pob-token'];
  if (safeEqual(t, tokens.admin)) return 'admin';
  if (safeEqual(t, tokens.ui)) return 'ui';
  return null;
}
const allowedHosts = new Set([`127.0.0.1:${PORT}`, `localhost:${PORT}`]);
const allowedOrigins = new Set([`http://127.0.0.1:${PORT}`, `http://localhost:${PORT}`]);

// ---------------------------------------------------------------- daemon
let daemon = null;
let daemonReady = false;
let nextId = 1;
const pending = new Map(); // id -> {resolve, reject}
const queue = []; // commands waiting for the daemon to be ready
let restarts = [];
const logTail = [];

function logLine(line) {
  logTail.push(line);
  if (logTail.length > 200) logTail.shift();
  if (process.env.POB_WEB_VERBOSE) process.stderr.write(`[pobd] ${line}\n`);
}

function startDaemon() {
  daemonReady = false;
  const luaPath = '../runtime/lua/?.lua;../runtime/lua/?/init.lua;' + (process.env.LUA_PATH || ';');
  const env = { ...process.env, LUA_PATH: luaPath, POB_WEB_STATE: STATE_DIR };
  daemon = spawn(LUAJIT, [path.join(WEB_DIR, 'daemon', 'pobd.lua')], { cwd: SRC_DIR, env, stdio: ['pipe', 'pipe', 'pipe'] });
  let buf = '';
  daemon.stdout.on('data', (chunk) => {
    buf += chunk.toString('utf8');
    let nl;
    while ((nl = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, nl);
      buf = buf.slice(nl + 1);
      if (!line.startsWith(RPC_PREFIX)) { logLine(line); continue; }
      let msg;
      try { msg = JSON.parse(line.slice(RPC_PREFIX.length)); } catch (e) { logLine(`bad rpc line: ${e.message}`); continue; }
      onDaemonMessage(msg);
    }
  });
  let ebuf = '';
  daemon.stderr.on('data', (chunk) => {
    ebuf += chunk.toString('utf8');
    let nl;
    while ((nl = ebuf.indexOf('\n')) >= 0) { logLine(ebuf.slice(0, nl)); ebuf = ebuf.slice(nl + 1); }
  });
  daemon.on('exit', (code, signal) => {
    daemonReady = false;
    console.error(`[server] daemon exited (code=${code} signal=${signal})`);
    for (const [, p] of pending) p.reject(new Error('daemon exited'));
    pending.clear();
    const now = Date.now();
    restarts = restarts.filter((t) => now - t < 60000);
    if (restarts.length >= 3) {
      console.error('[server] daemon crashed 3 times in a minute; not restarting. Last log lines:');
      console.error(logTail.slice(-30).join('\n'));
      return;
    }
    restarts.push(now);
    setTimeout(startDaemon, 500);
  });
}

function onDaemonMessage(msg) {
  if (msg.type === 'ready') {
    daemonReady = true;
    console.log(`[server] daemon ready (${msg.bootMs} ms)`);
    broadcast('change', { rev: msg.rev, actor: 'system', summary: msg.restored ? 'Restored last session' : 'New build', deltas: [] });
    while (queue.length) sendToDaemon(queue.shift());
    return;
  }
  if (msg.type === 'fatal') {
    console.error(`[server] daemon fatal: ${msg.error}`);
    return;
  }
  const p = pending.get(msg.id);
  if (!p) return;
  pending.delete(msg.id);
  p.resolve(msg);
}

function sendToDaemon(item) {
  pending.set(item.msg.id, item);
  daemon.stdin.write(JSON.stringify(item.msg) + '\n');
}

function callDaemon(cmd, args, actor) {
  return new Promise((resolve, reject) => {
    const item = { msg: { id: nextId++, cmd, args: args || {}, actor }, resolve, reject };
    if (daemonReady) sendToDaemon(item); else queue.push(item);
  });
}

// ---------------------------------------------------------------- events
const clients = new Set();
function broadcast(event, data) {
  const payload = `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`;
  for (const res of clients) res.write(payload);
}
setInterval(() => { for (const res of clients) res.write(': ping\n\n'); }, 15000).unref();

// ---------------------------------------------------------------- http
const MIME = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8', '.json': 'application/json', '.png': 'image/png', '.svg': 'image/svg+xml' };
const SECURITY_HEADERS = {
  'X-Content-Type-Options': 'nosniff',
  'Referrer-Policy': 'no-referrer',
  'X-Frame-Options': 'DENY',
  'Content-Security-Policy': "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
};

function send(res, status, body, headers = {}) {
  const isObj = typeof body !== 'string' && !Buffer.isBuffer(body);
  res.writeHead(status, { ...SECURITY_HEADERS, 'Cache-Control': 'no-store', 'Content-Type': isObj ? 'application/json' : 'text/plain; charset=utf-8', ...headers });
  res.end(isObj ? JSON.stringify(body) : body);
}

function serveStatic(req, res) {
  let rel = decodeURIComponent(new URL(req.url, 'http://x').pathname);
  if (rel === '/') rel = '/index.html';
  const file = path.resolve(CLIENT_DIR, '.' + rel);
  if (!file.startsWith(CLIENT_DIR + path.sep)) return send(res, 404, 'not found');
  fs.readFile(file, (err, data) => {
    if (err) return send(res, 404, 'not found');
    send(res, 200, data, { 'Content-Type': MIME[path.extname(file)] || 'application/octet-stream' });
  });
}

function readBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on('data', (c) => {
      size += c.length;
      if (size > MAX_BODY) { reject(new Error('body too large')); req.destroy(); return; }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });
}

const server = http.createServer(async (req, res) => {
  if (!allowedHosts.has(req.headers.host || '')) return send(res, 421, 'bad host');
  const origin = req.headers.origin;
  if (origin && !allowedOrigins.has(origin)) return send(res, 403, 'bad origin');
  const url = new URL(req.url, `http://${req.headers.host}`);

  if (!url.pathname.startsWith('/api/')) {
    if (req.method !== 'GET') return send(res, 405, 'method not allowed');
    return serveStatic(req, res);
  }

  const role = roleFor(req);
  if (!role) return send(res, 401, { ok: false, error: 'missing or bad X-PoB-Token' });

  if (url.pathname === '/api/events' && req.method === 'GET') {
    res.writeHead(200, { ...SECURITY_HEADERS, 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-store', Connection: 'keep-alive' });
    res.write(': hello\n\n');
    clients.add(res);
    req.on('close', () => clients.delete(res));
    return;
  }

  if (url.pathname === '/api/cmd' && req.method === 'POST') {
    if (!String(req.headers['content-type'] || '').startsWith('application/json')) return send(res, 415, { ok: false, error: 'content-type must be application/json' });
    let body;
    try { body = JSON.parse(await readBody(req)); } catch (e) { return send(res, 400, { ok: false, error: `bad json: ${e.message}` }); }
    const { cmd, args } = body || {};
    if (typeof cmd !== 'string' || !/^[A-Za-z][A-Za-z0-9_]*$/.test(cmd)) return send(res, 400, { ok: false, error: 'bad cmd' });
    if (ADMIN_ONLY.has(cmd) && role !== 'admin') return send(res, 403, { ok: false, error: `${cmd} needs the admin token` });
    const actor = role === 'admin' ? 'claude' : 'you';
    let msg;
    try { msg = await callDaemon(cmd, args, actor); } catch (e) { return send(res, 503, { ok: false, error: e.message }); }
    if (msg.change) broadcast('change', { ...msg.change, actor });
    return send(res, msg.ok ? 200 : 400, { ok: msg.ok, result: msg.result, error: msg.error, change: msg.change });
  }

  if (url.pathname === '/api/log' && req.method === 'GET') return send(res, 200, { ok: true, result: logTail });
  return send(res, 404, { ok: false, error: 'unknown endpoint' });
});

server.listen(PORT, HOST, () => {
  console.log(`[PoBrowser2] open: http://${HOST}:${PORT}/#t=${tokens.ui}`);
  console.log(`[server] tokens in ${tokenFile}`);
});
startDaemon();

function shutdown() {
  if (daemon) daemon.kill();
  process.exit(0);
}
process.on('SIGINT', shutdown);
process.on('SIGTERM', shutdown);
