#!/usr/bin/env node
// PoBrowser2 smoke test: starts a server, drives /api/cmd like the page and the CLI do, restarts it and
// checks the autosaved build comes back. Exits non-zero on any failure.
//
// Usage: node web/test/smoke.js <root> [--launcher] [--port N]
//   <root>      a checkout or an unpacked portable archive (has web/ and src/)
//   --launcher  start through <root>/start.sh or start.cmd instead of node web/server/server.js
//               (portable archives: tests the bundled node, luajit and lua-utf8 as a user gets them)
// Writes <root>/web/.state (the server's own state dir), so run it on a disposable copy.
'use strict';
const { spawn, spawnSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');
const http = require('node:http');

const argv = process.argv.slice(2);
const portAt = argv.indexOf('--port');
const rootArg = argv.find((a, i) => !a.startsWith('--') && (portAt < 0 || i !== portAt + 1));
if (!rootArg) {
  console.error('usage: node web/test/smoke.js <root> [--launcher] [--port N]');
  process.exit(2);
}
const root = path.resolve(rootArg);
const useLauncher = argv.includes('--launcher');
// Below 49152: Windows reserves ranges inside its dynamic port range (Hyper-V, WSL, Docker), where bind() fails.
const port = portAt >= 0 ? Number(argv[portAt + 1]) : 40000 + Math.floor(Math.random() * 1000);
const isWin = process.platform === 'win32';
const stateDir = path.join(root, 'web', '.state');

const deadline = setTimeout(() => fail('timed out after 300 s'), 300000);
let srv = null;
let finished = false;

function fail(msg) {
  console.error(`SMOKE FAIL: ${msg}`);
  finished = true;
  stop(srv);
  process.exit(1);
}

// cmd.exe (start.cmd) does not pass a kill on to node, so kill the whole tree on Windows.
function stop(child) {
  if (!child || child.exitCode !== null) return;
  if (isWin) spawnSync('taskkill', ['/pid', String(child.pid), '/T', '/F'], { stdio: 'ignore' });
  else child.kill('SIGTERM');
}

function start() {
  const env = { ...process.env, POB_WEB_PORT: String(port), POB_WEB_OPEN: '0', POB_WEB_VERBOSE: '1' };
  let child;
  if (useLauncher && isWin) child = spawn('cmd.exe', ['/d', '/c', path.join(root, 'start.cmd')], { env, stdio: ['ignore', 'pipe', 'pipe'] });
  else if (useLauncher) child = spawn(path.join(root, 'start.sh'), [], { env, stdio: ['ignore', 'pipe', 'pipe'] });
  else child = spawn(process.execPath, [path.join(root, 'web', 'server', 'server.js')], { env, stdio: ['ignore', 'pipe', 'pipe'] });
  return new Promise((resolve) => {
    let out = '';
    child.stdout.on('data', (c) => {
      process.stdout.write(c);
      out += c;
      if (/open: http:\/\/127\.0\.0\.1:\d+\/#t=[0-9a-f]+/.test(out)) { out = ''; resolve(child); }
    });
    child.stderr.on('data', (c) => process.stderr.write(c));
    child.on('exit', (code) => { if (!finished && child === srv) fail(`server exited early (code ${code})`); });
    srv = child;
  });
}

function stopAndWait(child) {
  return new Promise((resolve) => {
    if (child.exitCode !== null) return resolve();
    srv = null; // an exit from here on is expected
    child.on('exit', () => resolve());
    stop(child);
  });
}

function api(token, cmd, args, { host = `127.0.0.1:${port}`, origin } = {}) {
  const body = JSON.stringify({ cmd, args: args || {} });
  return new Promise((resolve, reject) => {
    const headers = { Host: host, 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body) };
    if (token) headers['X-PoB-Token'] = token;
    if (origin) headers.Origin = origin;
    const req = http.request({ host: '127.0.0.1', port, method: 'POST', path: '/api/cmd', headers }, (res) => {
      let data = '';
      res.on('data', (c) => { data += c; });
      res.on('end', () => { let json = null; try { json = JSON.parse(data); } catch { /* not JSON */ } resolve({ status: res.statusCode, json, data }); });
    });
    req.on('error', reject);
    req.setTimeout(120000, () => req.destroy(new Error(`${cmd} timed out`)));
    req.end(body);
  });
}

function check(cond, msg) {
  if (!cond) throw new Error(msg);
  console.log(`ok - ${msg}`);
}
const errOf = (r) => (r.json && r.json.error) || r.data.slice(0, 200);

async function level(tok) {
  const r = await api(tok.adminToken, 'eval', { code: 'return build.characterLevel' });
  check(r.json && r.json.ok, `eval ok ${r.json && r.json.ok ? '' : errOf(r)}`);
  return Number(r.json.result);
}

async function run() {
  // A working checkout's web/.state holds the user's build and pathofexile.com sign-in: never wipe it outside CI.
  if (fs.existsSync(path.join(root, '.git')) && !process.env.CI) fail(`${root} is a git checkout; run this on a copy (it deletes web/.state)`);
  // A leftover state from an earlier run would make the restore check meaningless.
  fs.rmSync(stateDir, { recursive: true, force: true });

  let child = await start();
  let tok = JSON.parse(fs.readFileSync(path.join(stateDir, 'token.json'), 'utf8'));
  check(tok.port === port, 'token.json port matches');

  // Security checks the README promises.
  check((await api(null, 'state')).status === 401, 'no token -> 401');
  check((await api(tok.uiToken, 'state', {}, { host: `evil.example:${port}` })).status === 421, 'foreign Host -> 421');
  check((await api(tok.uiToken, 'state', {}, { origin: 'http://evil.example' })).status === 403, 'foreign Origin -> 403');
  check((await api(tok.uiToken, 'eval', { code: 'return 1' })).status === 403, 'eval with ui token -> 403');

  // The first call waits until the daemon is ready.
  let r = await api(tok.uiToken, 'state');
  check(r.status === 200 && r.json.ok && r.json.result.stats, `state with ui token ok ${r.json && r.json.ok ? '' : errOf(r)}`);

  r = await api(tok.adminToken, 'setLevel', { level: 90 });
  check(r.json && r.json.ok, `setLevel 90 ok ${r.json && r.json.ok ? '' : errOf(r)}`);
  r = await api(tok.adminToken, 'exportCode');
  check(r.json && r.json.ok && /^[A-Za-z0-9_-]+=*$/.test(r.json.result.code), 'exportCode returns a build code (zlib compress)');
  const code = r.json.result.code;
  r = await api(tok.adminToken, 'newBuild');
  check(r.json && r.json.ok, 'newBuild ok');
  r = await api(tok.adminToken, 'importCode', { code, name: 'smoke' });
  check(r.json && r.json.ok, `importCode round trip ok (zlib inflate) ${r.json && r.json.ok ? '' : errOf(r)}`);
  check(await level(tok) === 90, 'level 90 survived export/import');
  r = await api(tok.adminToken, 'exportBuildPlanner', { loadout: '*' });
  check(r.json && r.json.ok, `exportBuildPlanner ok ${r.json && r.json.ok ? '' : errOf(r)}`);
  r = await api(tok.adminToken, 'importBuildPlanner', { json: r.json.result.files[0].json });
  check(r.json && r.json.ok, `importBuildPlanner ok (.build round trip) ${r.json && r.json.ok ? '' : errOf(r)}`);
  // Attribute choices written in words ("Allocate Dexterity") used to be read as Strength.
  r = await api(tok.adminToken, 'eval', { mutates: true, code: `local best
    for _, n in pairs(build.spec.nodes) do if n.isAttribute and n.path and not n.alloc and (not best or n.pathDist < best.pathDist) then best = n end end
    build.spec:AllocNode(best) return best.stringId` });
  check(r.json && r.json.ok && r.json.result, `attribute node allocated ${r.json && r.json.ok ? '' : errOf(r)}`);
  const attrId = r.json.result;
  r = await api(tok.adminToken, 'exportBuildPlanner', { loadout: '*' });
  const plan = JSON.parse(r.json.result.files[0].json);
  plan.passives = plan.passives.map((p) => ((p.id || p) === attrId ? { id: attrId, additional_text: 'Allocate Dexterity' } : p));
  r = await api(tok.adminToken, 'importBuildPlanner', { json: JSON.stringify(plan) });
  check(r.json && r.json.ok, `.build with an attribute choice in words imports ${r.json && r.json.ok ? '' : errOf(r)}`);
  r = await api(tok.adminToken, 'eval', { code: `for _, n in pairs(build.spec.allocNodes) do if n.stringId == "${attrId}" then return n.dn end end` });
  check(r.json && r.json.result === 'Dexterity', `attribute choice kept (${r.json && r.json.result})`);
  const manyGems = { ...plan, skills: [{ id: 'x', support_skills: Array(401).fill('y') }] };
  check(/too many gems/.test(errOf(await api(tok.adminToken, 'importBuildPlanner', { json: JSON.stringify(manyGems) }))), '.build with too many gems refused');
  // Loadouts: copy one, switch back, and refuse an unknown name.
  r = await api(tok.adminToken, 'eval', { mutates: true, code: 'build:SyncLoadouts() local n = build.treeTab.specList[build.treeTab.activeSpec].title or "Default" build:CopyLoadout(n, "Second") return n' });
  check(r.json && r.json.ok, `loadout copied ${r.json && r.json.ok ? '' : errOf(r)}`);
  const firstLoadout = r.json.result;
  r = await api(tok.uiToken, 'state');
  check(r.json.result.loadouts && r.json.result.loadouts.active === 'Second' && r.json.result.loadouts.names.length === 2, `state lists 2 loadouts ${JSON.stringify(r.json.result.loadouts)}`);
  r = await api(tok.uiToken, 'setLoadout', { name: firstLoadout });
  check(r.json && r.json.ok, `setLoadout ok ${r.json && r.json.ok ? '' : errOf(r)}`);
  r = await api(tok.uiToken, 'state');
  check(r.json.result.loadouts.active === firstLoadout, 'setLoadout switched the active loadout');
  check(!(await api(tok.uiToken, 'setLoadout', { name: 'nope' })).json.ok, 'unknown loadout refused');
  r = await api(tok.uiToken, 'search', { q: 'life' });
  check(r.json && r.json.ok, 'search ok (lua-utf8)');

  // Two more saves: on Windows the second rename over an existing file is the one that used to fail.
  r = await api(tok.adminToken, 'setLevel', { level: 77 });
  check(r.json && r.json.ok, 'setLevel 77 ok');
  r = await api(tok.adminToken, 'setLevel', { level: 78 });
  check(r.json && r.json.ok, 'setLevel 78 ok');
  check(!fs.existsSync(path.join(stateDir, 'current.xml.tmp')), 'no leftover current.xml.tmp after autosave');

  await stopAndWait(child);
  console.log('--- restarting');
  child = await start();
  tok = JSON.parse(fs.readFileSync(path.join(stateDir, 'token.json'), 'utf8'));
  check(await level(tok) === 78, 'restart restores the last autosaved build (level 78)');

  finished = true;
  clearTimeout(deadline);
  await stopAndWait(child);
  console.log('SMOKE PASS');
  process.exit(0);
}

run().catch((e) => fail(e.stack || String(e)));
