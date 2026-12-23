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
const { artTarget, resolveArtFile } = require('./artpath.js');
const { createAccount } = require('./poeaccount.js');

const PORT = Number(process.env.POB_WEB_PORT || 49190);
const HOST = '127.0.0.1';
const WEB_DIR = path.resolve(__dirname, '..');
const REPO_DIR = path.resolve(WEB_DIR, '..');
const SRC_DIR = path.join(REPO_DIR, 'src');
const CLIENT_DIR = path.join(WEB_DIR, 'client');
const STATE_DIR = path.join(WEB_DIR, '.state');
const ART_ROOTS = { tree: path.join(WEB_DIR, '.cache', 'art'), pob: path.join(SRC_DIR, 'Assets') };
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
// Written only once this instance owns the port (see server.listen), so a second launch can't replace the tokens of a running one.
function writeTokenFile() {
  fs.writeFileSync(tokenFile, JSON.stringify({ port: PORT, uiToken: tokens.ui, adminToken: tokens.admin }), { mode: 0o600 });
  fs.chmodSync(tokenFile, 0o600);
}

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
// The daemon is single-threaded: one command that never returns (e.g. a hostile build that makes the
// XML parser backtrack for hours) would block every later request. If the oldest outstanding command
// gets no reply in time, fail everything outstanding and kill the daemon; the restart restores the
// last autosaved build (.state/current.xml).
const DAEMON_TIMEOUT_MS = Number(process.env.POB_DAEMON_TIMEOUT_MS || 60000);
let watchdog = null;
let daemonStatus = 'starting'; // starting | ready | restarting | dead (sent to the page as the 'daemon' event)
const DEAD_MSG = 'daemon stopped; restart the server';

function setDaemonStatus(status) {
  daemonStatus = status;
  broadcast('daemon', { status });
}

function failAll(message) {
  for (const [, p] of pending) p.reject(new Error(message));
  pending.clear();
  while (queue.length) queue.shift().reject(new Error(message));
  armWatchdog();
}

// One head-of-line timer: commands run one at a time, so each reply restarts the clock for the next one.
function armWatchdog() {
  clearTimeout(watchdog);
  watchdog = pending.size ? setTimeout(onDaemonTimeout, DAEMON_TIMEOUT_MS) : null;
}

function onDaemonTimeout() {
  const head = pending.values().next().value;
  const what = head ? `'${head.msg.cmd}'` : 'a command';
  console.error(`[server] daemon did not answer ${what} within ${DAEMON_TIMEOUT_MS / 1000} s; killing it`);
  daemonReady = false;
  failAll(`the engine did not answer ${what} within ${DAEMON_TIMEOUT_MS / 1000} s, so it was restarted (the last saved build is restored)`);
  if (daemon) daemon.kill('SIGKILL');
}

function logLine(line) {
  logTail.push(line);
  if (logTail.length > 200) logTail.shift();
  if (process.env.POB_WEB_VERBOSE) process.stderr.write(`[pobd] ${line}\n`);
}

function startDaemon() {
  daemonReady = false;
  const luaPath = '../runtime/lua/?.lua;../runtime/lua/?/init.lua;' + (process.env.LUA_PATH || ';');
  const env = { ...process.env, LUA_PATH: luaPath, POB_WEB_STATE: STATE_DIR };
  // Relative to cwd: luajit.exe gets its argv in the ANSI code page, so an absolute path with non-ASCII folder names would break on Windows.
  const script = path.relative(SRC_DIR, path.join(WEB_DIR, 'daemon', 'pobd.lua'));
  const child = spawn(LUAJIT, [script], { cwd: SRC_DIR, env, stdio: ['pipe', 'pipe', 'pipe'] });
  daemon = child;
  // Writes to a daemon that just died fail with EPIPE; without a listener that would crash the server.
  child.stdin.on('error', (e) => logLine(`daemon stdin: ${e.message}`));
  child.on('error', (e) => {
    console.error(`[server] daemon: ${e.message}`);
    if (!child.pid) { // could not start at all (e.g. luajit not found); 'exit' may never come
      daemonReady = false;
      failAll(DEAD_MSG);
      setDaemonStatus('dead');
    }
  });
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
  child.on('exit', (code, signal) => {
    daemonReady = false;
    console.error(`[server] daemon exited (code=${code} signal=${signal})`);
    for (const [, p] of pending) p.reject(new Error('daemon exited'));
    pending.clear();
    armWatchdog();
    const now = Date.now();
    restarts = restarts.filter((t) => now - t < 60000);
    if (restarts.length >= 3) {
      console.error('[server] daemon crashed 3 times in a minute; not restarting. Last log lines:');
      console.error(logTail.slice(-30).join('\n'));
      failAll(DEAD_MSG);
      setDaemonStatus('dead');
      return;
    }
    restarts.push(now);
    setDaemonStatus('restarting');
    setTimeout(startDaemon, 500);
  });
}

function onDaemonMessage(msg) {
  if (msg.type === 'ready') {
    daemonReady = true;
    console.log(`[server] daemon ready (${msg.bootMs} ms)`);
    setDaemonStatus('ready');
    broadcast('change', { rev: msg.rev, bootId: msg.bootId, actor: 'system', summary: msg.restored ? 'Restored last session' : 'New build', deltas: [] });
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
  armWatchdog();
  p.resolve(msg);
}

function sendToDaemon(item) {
  pending.set(item.msg.id, item);
  if (pending.size === 1) armWatchdog();
  daemon.stdin.write(JSON.stringify(item.msg) + '\n');
}

function callDaemon(cmd, args, actor) {
  return new Promise((resolve, reject) => {
    if (daemonStatus === 'dead') return reject(new Error(DEAD_MSG));
    const item = { msg: { id: nextId++, cmd, args: args || {}, actor }, resolve, reject };
    if (daemonReady) sendToDaemon(item); else queue.push(item);
  });
}

// ---------------------------------------------------------------- build links (begin)
// importCode with a pobb.in / poe.ninja link: the server downloads the code (the daemon has no network).
// SSRF (CWE-918): exact host allowlist, only a strict id taken from a known path shape, and the
// download URL is rebuilt from constants. PoB's BuildSiteTools rewriting is deliberately not reused:
// its patterns are unanchored and pass "../" and query strings through.
const LINK_SITES = new Map([
  ['pobb.in', { label: 'pobb.in', path: /^\/(?:pob\/)?([A-Za-z0-9_-]{1,64})$/, link: 'https://pobb.in/', raw: 'https://pobb.in/pob/' }],
  ['poe.ninja', { label: 'poe.ninja', path: /^\/poe2\/pob\/(?:raw\/)?([A-Za-z0-9_-]{1,64})$/, link: 'https://poe.ninja/poe2/pob/', raw: 'https://poe.ninja/poe2/pob/raw/' }],
]);
const LINK_ONLY = 'only pobb.in and poe.ninja links are supported (https://pobb.in/<id> or https://poe.ninja/poe2/pob/<id>)';
const LINK_TIMEOUT_MS = 10000;
const LINK_MAX_BYTES = 2 * 1024 * 1024;

function looksLikeLink(s) {
  return typeof s === 'string' && /^\s*[A-Za-z][A-Za-z0-9+.-]*:\/\//.test(s);
}

// Returns { label, link, rawUrl } or throws with a message for the user.
function resolveBuildLink(text) {
  const s = String(text).trim();
  // new URL() silently resolves "..", "%2e%2e" and "\", so check the raw text first.
  if (s.length > 200 || !/^[A-Za-z0-9:/._-]+$/.test(s) || s.includes('..')) {
    throw new Error(/[?#]/.test(s) ? `links with ?query or #fragment parts aren't supported; ${LINK_ONLY}` : LINK_ONLY);
  }
  let url;
  try { url = new URL(s); } catch { throw new Error(LINK_ONLY); }
  const site = LINK_SITES.get(url.hostname);
  if (!site || url.username || url.password || url.port || url.search || url.hash) throw new Error(LINK_ONLY);
  if (url.protocol !== 'https:') throw new Error(`only https:// links are supported`);
  const m = site.path.exec(url.pathname);
  if (!m) throw new Error(`not a ${site.label} build link; ${LINK_ONLY}`);
  return { label: site.label, link: site.link + m[1], rawUrl: site.raw + m[1] };
}

// Downloads and returns the build code at rawUrl (built by resolveBuildLink). Throws with a user message.
async function fetchBuildCode(rawUrl, label, { timeoutMs = LINK_TIMEOUT_MS, maxBytes = LINK_MAX_BYTES } = {}) {
  let res;
  try {
    // Node's fetch sends no cookies; redirect:'error' so a redirect can't lead anywhere else.
    res = await fetch(rawUrl, { redirect: 'error', signal: AbortSignal.timeout(timeoutMs), headers: { 'User-Agent': 'PoBrowser2', Accept: 'text/plain' } });
  } catch (e) {
    throw new Error(linkFetchError(e, label, timeoutMs));
  }
  if (res.status !== 200) {
    res.body?.cancel().catch(() => {});
    throw new Error(`${label} returned ${res.status}${res.status === 404 ? ' (no build with that id)' : ''}`);
  }
  if (Number(res.headers.get('content-length')) > maxBytes) {
    res.body?.cancel().catch(() => {});
    throw new Error(`${label} sent more than ${maxBytes} bytes`);
  }
  const chunks = [];
  let size = 0;
  try {
    for await (const chunk of res.body) {
      size += chunk.length;
      if (size > maxBytes) break; // leaving the loop cancels the download
      chunks.push(chunk);
    }
  } catch (e) {
    throw new Error(linkFetchError(e, label, timeoutMs));
  }
  if (size > maxBytes) throw new Error(`${label} sent more than ${maxBytes} bytes`);
  const code = Buffer.concat(chunks).toString('utf8').trim();
  if (!/^[A-Za-z0-9_-]+={0,2}$/.test(code)) throw new Error(`${label} did not return a PoB build code`);
  return code;
}

function linkFetchError(e, label, timeoutMs) {
  if (e && e.name === 'TimeoutError') return `${label} did not answer within ${timeoutMs / 1000} s`;
  const cause = e && e.cause && e.cause.message;
  // verify this: undici's cause text ('unexpected redirect') was only checked on Node 22; other wording falls through safely.
  if (cause && /redirect/i.test(cause)) return `${label} answered with a redirect, which is not followed`;
  return `could not reach ${label}: ${cause || (e && e.message) || e}`;
}
// ---------------------------------------------------------------- build links (end)

// ---------------------------------------------------------------- events
const clients = new Set();
function broadcast(event, data) {
  const payload = `event: ${event}\ndata: ${JSON.stringify(data)}\n\n`;
  for (const res of clients) res.write(payload);
}

// ---------------------------------------------------------------- Path of Exile account (character import)
// Commands the server answers itself; importCharacter downloads the character, then the daemon imports it.
const pobVersion = (fs.readFileSync(path.join(REPO_DIR, 'manifest.xml'), 'utf8').match(/<Version number="([\d.]+)"/) || [])[1] || '0';
const account = createAccount({ stateDir: STATE_DIR, pobVersion, onChange: (s) => broadcast('account', s) });
const IMPORT_FLAGS = ['tree', 'items', 'newBuild', 'clearJewels', 'clearItems', 'clearSkills', 'ignoreWeaponSwap'];
const ACCOUNT_CMDS = {
  accountStatus: async () => account.status(),
  accountLogin: async () => account.startLogin(),
  accountLogout: async () => account.logout(),
  accountCharacters: async () => account.characters(),
};
setInterval(() => { for (const res of clients) res.write(': ping\n\n'); }, 15000).unref();

// ---------------------------------------------------------------- http
const MIME = { '.html': 'text/html; charset=utf-8', '.js': 'text/javascript; charset=utf-8', '.css': 'text/css; charset=utf-8', '.json': 'application/json', '.png': 'image/png', '.svg': 'image/svg+xml' };
const SECURITY_HEADERS = {
  'X-Content-Type-Options': 'nosniff',
  'Referrer-Policy': 'no-referrer',
  'X-Frame-Options': 'DENY',
  // Other sites can't embed our responses (e.g. <img src="http://127.0.0.1:49190/art/..."> to detect a running
  // PoBrowser2). Same-origin use by the client is unaffected.
  'Cross-Origin-Resource-Policy': 'same-origin',
  'Content-Security-Policy': "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'",
};

function send(res, status, body, headers = {}) {
  const isObj = typeof body !== 'string' && !Buffer.isBuffer(body);
  res.writeHead(status, { ...SECURITY_HEADERS, 'Cache-Control': 'no-store', 'Content-Type': isObj ? 'application/json' : 'text/plain; charset=utf-8', ...headers });
  res.end(isObj ? JSON.stringify(body) : body);
}

function serveStatic(req, res) {
  let rel;
  try { rel = decodeURIComponent(new URL(req.url, 'http://x').pathname); } catch { return send(res, 400, 'bad path'); }
  if (rel.includes('\0')) return send(res, 400, 'bad path'); // fs throws synchronously on NUL bytes
  if (rel === '/') rel = '/index.html';
  const file = path.resolve(CLIENT_DIR, '.' + rel);
  if (!file.startsWith(CLIENT_DIR + path.sep)) return send(res, 404, 'not found');
  fs.readFile(file, (err, data) => {
    if (err) return send(res, 404, 'not found');
    send(res, 200, data, { 'Content-Type': MIME[path.extname(file)] || 'application/octet-stream' });
  });
}

// Game art (see artpath.js). 404 when the cache was not built (web/bin/build-art); the client then falls back.
async function serveArt(res, target) {
  const file = await resolveArtFile(target);
  if (!file) return send(res, 404, 'not found');
  let data;
  try { data = await fs.promises.readFile(file); } catch { return send(res, 404, 'not found'); }
  send(res, 200, data, { 'Content-Type': target.type, 'Cache-Control': target.cache });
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

// Any exception while handling a request (e.g. a request target new URL() rejects) answers 400
// instead of becoming an unhandled rejection that would stop the server.
const server = http.createServer((req, res) => {
  handleRequest(req, res).catch((e) => {
    console.error(`[server] ${req.method} request failed: ${e && e.message}`);
    if (res.headersSent) res.destroy();
    else send(res, 400, { ok: false, error: 'bad request' });
  });
});
server.on('clientError', (err, socket) => {
  if (socket.writable && !socket.writableEnded) socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
  else socket.destroy();
});
process.on('unhandledRejection', (e) => console.error('[server] unhandled rejection:', e));

async function handleRequest(req, res) {
  if (!allowedHosts.has(req.headers.host || '')) return send(res, 421, 'bad host');
  const origin = req.headers.origin;
  if (origin && !allowedOrigins.has(origin)) return send(res, 403, 'bad origin');
  const url = new URL(req.url, `http://${req.headers.host}`);

  if (!url.pathname.startsWith('/api/')) {
    if (req.method !== 'GET') return send(res, 405, 'method not allowed');
    if (url.pathname.startsWith('/art/')) {
      const target = artTarget(url.pathname, ART_ROOTS); // WHATWG-normalised but not percent-decoded
      return target ? serveArt(res, target) : send(res, 404, 'not found');
    }
    return serveStatic(req, res);
  }

  if (url.pathname === '/api/claim' && req.method === 'POST') return claimLaunchCode(req, res);

  const role = roleFor(req);
  if (!role) return send(res, 401, { ok: false, error: 'missing or bad X-PoB-Token' });

  if (url.pathname === '/api/events' && req.method === 'GET') {
    res.writeHead(200, { ...SECURITY_HEADERS, 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-store', Connection: 'keep-alive' });
    res.write(': hello\n\n');
    res.write(`event: daemon\ndata: ${JSON.stringify({ status: daemonStatus })}\n\n`);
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
    if (Object.hasOwn(ACCOUNT_CMDS, cmd)) {
      try { return send(res, 200, { ok: true, result: await ACCOUNT_CMDS[cmd](args) }); } catch (e) { return send(res, 400, { ok: false, error: e.message }); }
    }
    let cmdArgs = args;
    if (cmd === 'importCharacter') {
      // The character data only ever comes from pathofexile.com through this server.
      const a = args && typeof args === 'object' ? args : {};
      cmdArgs = {};
      for (const k of IMPORT_FLAGS) if (k in a) cmdArgs[k] = a[k];
      try { cmdArgs.character = await account.character(a.name); } catch (e) { return send(res, 400, { ok: false, error: e.message }); }
    }
    if (cmd === 'importCode' && args && typeof args === 'object') {
      // The importLink argument only ever comes from a link this server resolved and fetched itself.
      const { importLink, ...rest } = args;
      cmdArgs = rest;
      if (looksLikeLink(rest.code)) {
        try {
          const target = resolveBuildLink(rest.code);
          cmdArgs = { ...rest, code: await fetchBuildCode(target.rawUrl, target.label), importLink: target.link };
        } catch (e) { return send(res, 400, { ok: false, error: e.message }); }
      }
    }
    let msg;
    try { msg = await callDaemon(cmd, cmdArgs, actor); } catch (e) { return send(res, 503, { ok: false, error: e.message }); }
    if (msg.change) broadcast('change', { ...msg.change, actor });
    return send(res, msg.ok ? 200 : 400, { ok: msg.ok, result: msg.result, error: msg.error, change: msg.change });
  }

  if (url.pathname === '/api/log' && req.method === 'GET') return send(res, 200, { ok: true, result: logTail });
  return send(res, 404, { ok: false, error: 'unknown endpoint' });
}

// The browser is opened with a single-use launch code instead of the UI token: a command line is readable by
// other local users (Linux /proc/<pid>/cmdline), and the browser keeps that URL for its whole life. The page
// trades the code for the token once (POST /api/claim); the code then stops working, and expires after 60 s anyway.
let launchCode = null;
const LAUNCH_CODE_MS = 60 * 1000;

async function claimLaunchCode(req, res) {
  if (!String(req.headers['content-type'] || '').startsWith('application/json')) return send(res, 415, { ok: false, error: 'content-type must be application/json' });
  let body;
  try { body = JSON.parse(await readBody(req)); } catch (e) { return send(res, 400, { ok: false, error: `bad json: ${e.message}` }); }
  const code = body && body.code;
  if (!launchCode || typeof code !== 'string' || !safeEqual(code, launchCode)) {
    return send(res, 403, { ok: false, error: 'launch code already used or expired: open the URL the server printed' });
  }
  launchCode = null;
  return send(res, 200, { ok: true, result: { token: tokens.ui } });
}

// POB_WEB_OPEN=1 (set by the portable launchers) opens the page in the default browser once the server listens.
function openBrowser(url) {
  const opts = { detached: true, stdio: 'ignore' };
  // url is built from constants and a hex launch code only, so quoting it for cmd.exe is safe.
  const child = process.platform === 'win32'
    ? spawn(path.join(process.env.SystemRoot || 'C:\\Windows', 'System32', 'cmd.exe'), ['/d', '/c', 'start', '""', `"${url}"`], { ...opts, windowsVerbatimArguments: true, windowsHide: true }) // verify this: fragment kept on Windows 10/11
    : spawn('xdg-open', [url], opts);
  child.on('error', (e) => console.error(`[server] could not open a browser (${e.message}); open the URL above by hand`));
  child.unref();
}

server.on('error', (e) => {
  const hint = e.code === 'EADDRINUSE' ? `port ${PORT} is already in use (is PoBrowser2 already running?)`
    : e.code === 'EACCES' ? `port ${PORT} is reserved by Windows or another program`
    : e.message;
  console.error(`[server] cannot listen on ${HOST}:${PORT}: ${hint}. Set POB_WEB_PORT to use another port.`);
  process.exit(1);
});

server.listen(PORT, HOST, () => {
  writeTokenFile();
  startDaemon();
  const url = `http://${HOST}:${PORT}/#t=${tokens.ui}`;
  console.log(`[PoBrowser2] open: ${url}`);
  console.log(`[server] tokens in ${tokenFile}`);
  if (process.env.POB_WEB_OPEN === '1') {
    launchCode = crypto.randomBytes(32).toString('hex');
    setTimeout(() => { launchCode = null; }, LAUNCH_CODE_MS).unref();
    openBrowser(`http://${HOST}:${PORT}/#c=${launchCode}`);
  }
});

function shutdown() {
  if (daemon) daemon.kill();
  process.exit(0);
}
process.on('SIGINT', shutdown);
process.on('SIGTERM', shutdown);
