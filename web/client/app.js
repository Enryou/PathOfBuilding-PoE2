// Core: token, API, live events, shared state, top bar, sidebar, change log.
// All untrusted text (item names, mods, build names) is inserted with textContent, never innerHTML.
import { initTree, renderTree } from './tree.js';
import { renderSkills } from './skills.js';
import { renderItems } from './items.js';
import { renderConfig } from './config.js';
import './palette.js';
import { initLayout } from './layout.js';

// ---------------------------------------------------------------- token
// #t=<token> is the URL the server prints; #c=<code> is the single-use launch code the launchers open the
// browser with (so the token never appears on a command line), traded once for the token.
async function readToken() {
  const m = location.hash.match(/(?:^#|&)([tc])=([0-9a-f]+)/);
  if (m) history.replaceState(null, '', location.pathname); // drop the token or code from the address bar
  let token = m && m[1] === 't' ? m[2] : null;
  if (m && m[1] === 'c') {
    try {
      const res = await fetch('/api/claim', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ code: m[2] }) });
      const j = await res.json();
      if (j.ok) token = j.result.token;
      else console.warn(j.error);
    } catch (e) { console.warn(`launch code: ${e.message}`); }
  }
  if (token) {
    try { sessionStorage.setItem('pobToken', token); } catch { /* storage blocked */ }
    return token;
  }
  try { return sessionStorage.getItem('pobToken'); } catch { return null; }
}
const TOKEN = await readToken();

// ---------------------------------------------------------------- dom helper
export function h(tag, attrs, ...children) {
  const el = document.createElement(tag);
  if (attrs) {
    for (const [k, v] of Object.entries(attrs)) {
      if (v === undefined || v === null || v === false) continue;
      if (k === 'class') el.className = v;
      else if (k === 'text') el.textContent = v;
      else if (k.startsWith('on') && typeof v === 'function') el.addEventListener(k.slice(2), v);
      else if (k === 'style' && typeof v === 'object') Object.assign(el.style, v);
      else if (k in el && typeof v !== 'string') el[k] = v;
      else el.setAttribute(k, v === true ? '' : String(v));
    }
  }
  for (const c of children.flat()) {
    if (c === null || c === undefined || c === false) continue;
    el.append(c instanceof Node ? c : document.createTextNode(String(c)));
  }
  return el;
}

// PoB colour escapes: ^0-^9 and ^xRRGGBB. Returns a DocumentFragment of coloured spans.
const CODE_COLORS = ['#000000', '#ff4040', '#40ff40', '#6060ff', '#ffff40', '#ff40ff', '#40ffff', '#ffffff', '#b3b3b3', '#666666'];
export function colorText(str) {
  const frag = document.createDocumentFragment();
  const re = /\^(x[0-9A-Fa-f]{6}|[0-9])/g;
  let last = 0, color = null, m;
  const push = (text) => {
    if (!text) return;
    const span = document.createElement('span');
    if (color) span.style.color = color;
    span.textContent = text;
    frag.append(span);
  };
  while ((m = re.exec(str))) {
    push(str.slice(last, m.index));
    color = m[1][0] === 'x' ? `#${m[1].slice(1)}` : CODE_COLORS[Number(m[1])];
    last = re.lastIndex;
  }
  push(str.slice(last));
  return frag;
}
export function stripColors(str) { return String(str ?? '').replace(/\^(x[0-9A-Fa-f]{6}|[0-9])/g, ''); }

export function fmtNum(v) {
  if (typeof v !== 'number' || !isFinite(v)) return String(v);
  const a = Math.abs(v);
  if (a >= 1e6) return (v / 1e6).toFixed(2) + 'M';
  if (a >= 1e4) return Math.round(v).toLocaleString();
  if (Number.isInteger(v)) return String(v);
  return v.toFixed(a < 10 ? 2 : 1);
}
export function fmtDelta(d) {
  const diff = d.after - d.before;
  const pct = d.before !== 0 ? ` (${diff > 0 ? '+' : ''}${(diff / Math.abs(d.before) * 100).toFixed(1)}%)` : '';
  return `${diff > 0 ? '+' : ''}${fmtNum(diff)}${pct}`;
}

// ---------------------------------------------------------------- api
const API_TIMEOUT_MS = 90000; // the server gives up on a stuck engine after 60 s
export async function api(cmd, args = {}) {
  let res;
  try {
    res = await fetch('/api/cmd', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', 'X-PoB-Token': TOKEN || '' },
      body: JSON.stringify({ cmd, args }),
      signal: AbortSignal.timeout(API_TIMEOUT_MS),
    });
  } catch (e) {
    if (e.name === 'TimeoutError') throw new Error(`no answer from the server within ${API_TIMEOUT_MS / 1000} s`);
    throw new Error(`server unreachable (${e.message})`);
  }
  let body;
  try { body = await res.json(); } catch { throw new Error(`HTTP ${res.status}`); }
  if (!body.ok) throw new Error(body.error || `HTTP ${res.status}`);
  return body.result;
}

// Run a command and report errors as a toast instead of throwing.
export async function act(cmd, args) {
  try { return await api(cmd, args); } catch (e) { toast(`${cmd}: ${e.message}`, true); return undefined; }
}

let toastTimer;
export function toast(msg, isError) {
  const el = document.getElementById('toast');
  el.textContent = msg;
  el.style.borderColor = isError ? 'var(--bad)' : 'var(--claude)';
  el.hidden = false;
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => { el.hidden = true; }, isError ? 6000 : 3500);
}

// ---------------------------------------------------------------- state
export const store = { state: null, prevStats: null, lastChange: null };
let refreshing = null;
let refreshAgain = false;
export async function refresh() {
  if (refreshing) { refreshAgain = true; return refreshing; }
  refreshing = (async () => {
    do {
      refreshAgain = false;
      try {
        const s = await api('state');
        store.prevStats = store.state ? store.state.stats : null;
        store.state = s;
        renderAll();
      } catch (e) {
        toast(`state: ${e.message}`, true);
      }
    } while (refreshAgain);
    refreshing = null;
  })();
  return refreshing;
}

function renderAll() {
  const s = store.state;
  renderTopbar(s);
  renderMainSkill(s);
  renderStats(s);
  renderTree(s, store.lastChange);
  renderActiveTab();
}

let activeTab = 'tree';
function renderActiveTab() {
  const s = store.state;
  if (!s) return;
  const el = document.getElementById(`tab-${activeTab}`);
  if (activeTab === 'skills') renderSkills(el, s);
  else if (activeTab === 'items') renderItems(el, s);
  else if (activeTab === 'config') renderConfig(el, s);
}
export function showTab(name) {
  activeTab = name;
  for (const b of document.querySelectorAll('#tabs button')) b.classList.toggle('active', b.dataset.tab === name);
  for (const t of document.querySelectorAll('.tab')) t.classList.toggle('active', t.id === `tab-${activeTab}`);
  if (activeTab === 'tree') renderTree(store.state, null);
  renderActiveTab();
}
for (const btn of document.querySelectorAll('#tabs button')) {
  btn.addEventListener('click', () => showTab(btn.dataset.tab));
}

// Focus requests (e.g. from the Ctrl+K palette): window 'pob:focus' {kind, ...}.
// We switch to the owning tab and render it, then re-dispatch as 'pob:focused' for the panel to scroll/highlight.
const FOCUS_TAB = { node: 'tree', gem: 'skills', group: 'skills', item: 'items', slot: 'items', config: 'config' };
window.addEventListener('pob:focus', (e) => {
  const tab = FOCUS_TAB[e.detail?.kind];
  if (tab) showTab(tab);
  requestAnimationFrame(() => window.dispatchEvent(new CustomEvent('pob:focused', { detail: e.detail })));
});

// ---------------------------------------------------------------- top bar
function renderTopbar(s) {
  const m = s.meta;
  document.getElementById('buildName').textContent = m.buildName || 'Build';
  const cls = document.getElementById('classSelect');
  cls.replaceChildren(...m.classes.map((c) => h('option', { value: c.id, text: c.name, selected: c.name === m.className })));
  const asc = document.getElementById('ascendSelect');
  const cur = m.classes.find((c) => c.name === m.className);
  asc.replaceChildren(h('option', { value: 0, text: 'No ascendancy', selected: !m.ascendClassName || m.ascendClassId === 0 }),
    ...(cur ? cur.ascendancies : []).map((a) => h('option', { value: a.id, text: a.name, selected: a.name === m.ascendClassName })));
  const { names = [], active } = s.loadouts || {};
  document.getElementById('loadoutBox').hidden = names.length < 2;
  document.getElementById('loadoutSelect').replaceChildren(
    ...(active ? [] : [h('option', { value: '', text: 'Mixed sets', selected: true, disabled: true })]),
    ...names.map((n) => h('option', { value: n, text: stripColors(n), selected: n === active })));
  const lvl = document.getElementById('levelInput');
  if (document.activeElement !== lvl) lvl.value = m.level;
  document.getElementById('levelAuto').checked = !!m.levelAuto;
  const pts = [`Points ${m.pointsUsed}/${m.pointsMax}`];
  if (m.ascPointsMax !== undefined) pts.push(`Asc ${m.ascPointsUsed}/${m.ascPointsMax}`);
  document.getElementById('points').textContent = pts.join(' · ');
  document.getElementById('undoBtn').disabled = !s.canUndo;
}
// Class changes on an unconnected tree need confirmation; the daemon says so with "force:true" in the error.
async function actConfirmForce(cmd, args) {
  try {
    return await api(cmd, args);
  } catch (e) {
    if (/force:true/.test(e.message) && confirm(`${e.message}\n\nReset the tree and continue?`)) return act(cmd, { ...args, force: true });
    toast(`${cmd}: ${e.message}`, true);
    renderTopbar(store.state); // put the dropdowns back
    return undefined;
  }
}
document.getElementById('classSelect').addEventListener('change', (e) => actConfirmForce('setClass', { id: Number(e.target.value) }));
document.getElementById('ascendSelect').addEventListener('change', (e) => actConfirmForce('setAscendancy', { id: Number(e.target.value) }));
document.getElementById('loadoutSelect').addEventListener('change', async (e) => {
  if (!await act('setLoadout', { name: e.target.value })) renderTopbar(store.state); // failed: put the dropdown back
});
document.getElementById('levelInput').addEventListener('change', (e) => act('setLevel', { level: Number(e.target.value) }));
document.getElementById('levelAuto').addEventListener('change', (e) => {
  if (e.target.checked) act('setLevel', { auto: true });
  else act('setLevel', { level: Number(document.getElementById('levelInput').value) });
});
document.getElementById('buildName').addEventListener('click', () => {
  const name = prompt('Build name', store.state?.meta?.buildName || '');
  if (name && name.trim()) act('setBuildName', { name: name.trim() });
});
document.getElementById('undoBtn').addEventListener('click', () => act('undo'));
document.addEventListener('keydown', (e) => {
  if ((e.ctrlKey || e.metaKey) && e.key === 'z' && !['INPUT', 'TEXTAREA'].includes(document.activeElement?.tagName)) {
    e.preventDefault();
    act('undo');
  }
});

// ---------------------------------------------------------------- import / export
const dlg = document.getElementById('ioDialog');
document.getElementById('importBtn').addEventListener('click', () => {
  dlg.dataset.mode = 'import';
  document.getElementById('ioTitle').textContent = 'Import build (PoB code, XML, .build file, or a pobb.in / poe.ninja link)';
  document.getElementById('ioText').value = '';
  document.getElementById('ioFile').value = '';
  document.getElementById('ioFileBox').hidden = false;
  document.getElementById('ioError').textContent = '';
  document.getElementById('ioOk').hidden = false;
  document.getElementById('plannerBox').hidden = true;
  document.getElementById('accountBox').hidden = false;
  document.getElementById('accountMsg').textContent = '';
  dlg.showModal();
  refreshAccount();
});
document.getElementById('exportBtn').addEventListener('click', async () => {
  const r = await act('exportCode');
  if (!r) return;
  dlg.dataset.mode = 'export';
  document.getElementById('ioTitle').textContent = 'Export build code';
  document.getElementById('ioText').value = r.code;
  document.getElementById('ioError').textContent = '';
  document.getElementById('ioOk').hidden = true;
  document.getElementById('ioFileBox').hidden = true;
  document.getElementById('accountBox').hidden = true;
  await fillPlannerLoadouts();
  dlg.showModal();
  document.getElementById('ioText').select();
});

// In-game build planner export: the daemon returns PoB's .build JSON, the browser saves it as a download.
async function fillPlannerLoadouts() {
  const box = document.getElementById('plannerBox');
  const r = await act('buildPlannerLoadouts');
  const list = (r && r.loadouts) || [];
  box.hidden = list.length === 0;
  document.getElementById('plannerStatus').textContent = '';
  const opts = list.map((l) => h('option', { value: l.index, text: l.label }));
  if (list.length > 1) opts.push(h('option', { value: '*', text: 'All loadouts (one file each)' }));
  document.getElementById('plannerLoadout').replaceChildren(...opts);
}

function saveFile(fileName, text) {
  const url = URL.createObjectURL(new Blob([text], { type: 'application/json' }));
  const a = h('a', { href: url, download: fileName });
  document.body.append(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 10000);
}

document.getElementById('plannerDownload').addEventListener('click', async () => {
  // Report inside the dialog: a modal dialog covers the toast.
  const status = document.getElementById('plannerStatus');
  const sel = document.getElementById('plannerLoadout').value;
  const author = document.getElementById('plannerAuthor').value.trim();
  status.classList.remove('error');
  status.textContent = 'Exporting…';
  let r;
  try {
    r = await api('exportBuildPlanner', {
      loadout: sel === '*' ? '*' : Number(sel),
      author: author || undefined,
      generatedItemText: document.getElementById('plannerGenText').checked,
    });
  } catch (err) {
    status.classList.add('error');
    status.textContent = err.message;
    return;
  }
  // Browsers may ask once before allowing several downloads from one click.
  r.files.forEach((f, i) => setTimeout(() => saveFile(f.fileName, f.json), i * 300));
  status.textContent = `Downloading ${r.files.length} .build file${r.files.length > 1 ? 's' : ''}: ${r.files.map((f) => f.fileName).join(', ')}`;
});
document.getElementById('plannerAuthor').addEventListener('keydown', (e) => {
  // Enter would submit the dialog form through its first button (Close).
  if (e.key === 'Enter') { e.preventDefault(); document.getElementById('plannerDownload').click(); }
});
document.getElementById('ioOk').addEventListener('click', async (e) => {
  if (dlg.dataset.mode !== 'import') return;
  e.preventDefault();
  await importText(document.getElementById('ioText').value);
});

// Import pasted or file text: JSON is an in-game build planner file, anything else a PoB code, XML or link.
async function importText(text, name) {
  text = text.replace(/^\uFEFF/, '').trim();
  if (/^(pobb\.in|poe\.ninja)\//i.test(text)) text = `https://${text}`; // pasted without the scheme
  const error = document.getElementById('ioError');
  error.textContent = '';
  try {
    if (text.startsWith('{')) {
      const r = await api('importBuildPlanner', { json: text, name });
      toast(`Imported ${r.buildName}: passive tree and skills. .build files hold no items or character level. ${r.messages.join(' ')}`, r.messages.length > 0);
    } else {
      await api('importCode', { code: text, name });
    }
    dlg.close();
  } catch (err) {
    error.textContent = err.message;
  }
}
document.getElementById('ioFile').addEventListener('change', async (e) => {
  const file = e.target.files[0];
  if (!file) return;
  if (file.size > 2 * 1024 * 1024) {
    document.getElementById('ioError').textContent = 'The file is too large for a build (max 2 MB).';
  } else {
    // The daemon caps names at 100 bytes.
    const name = file.name.replace(/\.(build|xml|txt)$/i, '');
    await importText(await file.text(), new TextEncoder().encode(name).length <= 100 ? name : undefined);
  }
  e.target.value = ''; // so the same file can be picked again
});

// Character import from a Path of Exile account: the server signs in the way PoB does (OAuth with PoB's
// client) and downloads the character; the engine imports it with PoB's own importer.
const accEl = (id) => document.getElementById(id);
let accCharsLoaded = false;
let accChars = []; // { name, level, league, baseClass, label }
let ascNames = null; // internal id ("Duelist2") -> { class, ascendancy }
let accGen = 0; // bumped on sign-out so a character list that arrives late is dropped
// Disable a button while its request runs (no double imports or double sign-ins).
async function busy(id, fn) {
  const b = accEl(id);
  if (b.disabled) return;
  b.disabled = true;
  try { await fn(); } finally { b.disabled = false; }
}
function showAccount(s) {
  accEl('accountStatus').textContent = s.signedIn
    ? `Signed in${s.username ? ` as ${s.username}` : ''}.`
    : s.loginPending ? 'Waiting for the sign-in in the browser tab that opened (2 minutes)…' : 'Not signed in.';
  if (s.error) { accEl('accountMsg').classList.add('error'); accEl('accountMsg').textContent = s.error; }
  accEl('accountLogin').hidden = s.signedIn || s.loginPending;
  accEl('accountLogout').hidden = !s.signedIn;
  accEl('accountReload').hidden = !s.signedIn;
  if (!s.signedIn) { accGen++; accCharsLoaded = false; accChars = []; showCharList(); }
  else if (!accCharsLoaded && !dlg.hidden && dlg.open && !accEl('accountBox').hidden) loadCharacters();
}
async function refreshAccount() {
  try { showAccount(await api('accountStatus')); } catch (e) { accEl('accountStatus').textContent = e.message; }
}
function accountMessage(text, isError) {
  accEl('accountMsg').classList.toggle('error', !!isError);
  accEl('accountMsg').replaceChildren(text);
}
function fillFilter(id, values) {
  const sel = accEl(id);
  const keep = sel.value;
  sel.replaceChildren(h('option', { value: '', text: 'All' }), ...values.map((v) => h('option', { value: v, text: v })));
  sel.value = values.includes(keep) ? keep : '';
}
function showCharList() {
  const any = accChars.length > 0;
  for (const id of ['accLeagueBox', 'accClassBox', 'accountChars', 'accountOpts']) accEl(id).hidden = !any;
  const league = accEl('accLeague').value, cls = accEl('accClass').value;
  const shown = accChars.filter((c) => (!league || c.league === league) && (!cls || c.baseClass === cls));
  accEl('accountChars').replaceChildren(...shown.map((c) => h('option', { value: c.name, text: c.label })));
  accEl('accountImport').disabled = shown.length === 0;
}
async function loadCharacters() {
  accCharsLoaded = true;
  const gen = accGen;
  accountMessage('Loading characters…');
  try {
    const r = await api('accountCharacters');
    if (!ascNames) ascNames = (await api('ascendancyNames')).names;
    if (gen !== accGen) return;
    accChars = r.characters.map((c) => {
      const m = ascNames[c.class];
      const baseClass = m ? m.class : c.class.replace(/\d+$/, '');
      const shownClass = m && m.ascendancy !== 'None' ? `${m.class} · ${m.ascendancy}` : baseClass;
      return { ...c, baseClass, label: `${c.name} (${shownClass} ${c.level}, ${c.league})` };
    }).sort((a, b) => a.name.localeCompare(b.name));
    const uniq = (key) => [...new Set(accChars.map((c) => c[key]))].sort((a, b) => a.localeCompare(b));
    fillFilter('accLeague', uniq('league'));
    fillFilter('accClass', uniq('baseClass'));
    showCharList();
    accountMessage(accChars.length ? '' : 'This account has no Path of Exile 2 characters.');
  } catch (e) {
    if (gen !== accGen) return;
    accCharsLoaded = false;
    accountMessage(e.message, true);
  }
}
accEl('accLeague').addEventListener('change', showCharList);
accEl('accClass').addEventListener('change', showCharList);
accEl('accountLogin').addEventListener('click', () => busy('accountLogin', async () => {
  accountMessage('');
  let r;
  try { r = await api('accountLogin'); } catch (e) { accountMessage(e.message, true); return; }
  window.open(r.authUrl, '_blank', 'noopener');
  // In case the browser blocked the new tab.
  accountMessage(h('span', {}, ['If no tab opened: ', h('a', { href: r.authUrl, target: '_blank', rel: 'noopener noreferrer', text: 'open the pathofexile.com sign-in' }), '.']));
  await refreshAccount();
}));
accEl('accountLogout').addEventListener('click', async () => {
  try { showAccount(await api('accountLogout')); accountMessage('Signed out; the saved sign-in was deleted.'); } catch (e) { accountMessage(e.message, true); }
});
accEl('accountReload').addEventListener('click', () => busy('accountReload', loadCharacters));
accEl('accountImport').addEventListener('click', () => busy('accountImport', async () => {
  const name = accEl('accountChars').value;
  if (!name) return;
  accountMessage(`Importing ${name}…`);
  try {
    const r = await api('importCharacter', {
      name,
      tree: accEl('accTree').checked, items: accEl('accItems').checked, newBuild: accEl('accNewBuild').checked,
      clearJewels: accEl('accClearJewels').checked, clearItems: accEl('accClearItems').checked,
      clearSkills: accEl('accClearSkills').checked, ignoreWeaponSwap: accEl('accIgnoreSwap').checked,
    });
    dlg.close();
    toast(`Imported ${r.name}. ${r.messages.join(' ')}`, r.messages.some((m) => /unrecognised|not recognised/i.test(m)));
  } catch (e) {
    accountMessage(e.message, true);
  }
}));

// ---------------------------------------------------------------- sidebar
// Estimated thorns DPS (daemon state.thorns): sub-selections of the Thorns main skill, kept in localStorage.
// Thorns on hit is the steady baseline; retaliation and Barbs need the enemy to hit you first.
const THORNS_SOURCES = [
  ['onhit', 'Thorns on hit (item lines, baseline)'],
  ['total', 'Total (all sources)'],
  ['retaliation', 'Retaliation (enemy hits on you)'],
  ['barbs', 'Barbs (your hits after a retaliation)'],
  ['burst', 'Burst (one skill use, Barbs primed)'],
];
let thornsView = {};
try { thornsView = JSON.parse(localStorage.getItem('pob.thornsView')) || {}; } catch { thornsView = {}; }
function setThornsView(patch) {
  thornsView = { ...thornsView, ...patch };
  localStorage.setItem('pob.thornsView', JSON.stringify(thornsView));
  renderMainSkill(store.state);
  renderStats(store.state, false); // a view switch: don't replay the last change's flashes
}
// The selected thorns source and attack, or null when the main skill is not the Thorns group.
function thornsSelection(s) {
  const t = s.thorns;
  if (!t || !s.mainSkill || s.mainSkill.group !== t.group) return null;
  const source = THORNS_SOURCES.some(([k]) => k === thornsView.source) ? thornsView.source : 'onhit';
  // Saved by group index and name: indices shift when groups are added or removed.
  const attack = t.attacks.find((a) => a.id === thornsView.attack && a.name === thornsView.attackName)
    || t.attacks.find((a) => a.name === thornsView.attackName && a.variant === thornsView.attackVariant)
    || t.attacks[(t.default || 1) - 1] || null;
  const bursts = t.bursts || [];
  const burst = bursts.find((b) => b.id === thornsView.burst && b.name === thornsView.burstName)
    || bursts.find((b) => b.name === thornsView.burstName && b.variant === thornsView.burstVariant)
    || bursts.reduce((best, b) => (!best || b.dps > best.dps ? b : best), null);
  return { t, source, attack, burst };
}
// Burst view: all thorns from one use of a skill (Barbs primed by a retaliation just before), and that x uses/s.
function burstRows(sel) {
  const { t, burst: b } = sel;
  if (!b) return [{ label: '^xE0C070Thorns burst (est.)', value: 'no melee attack', key: 'Est:Burst:none' }];
  const f = (v) => fmtNum(v);
  const pct = Math.round(t.chance * 100);
  const tip = [
    'Estimate, not a PoB number: every thorns hit one use of the skill can deal, assuming a retaliation primed Barbs just before.',
    `Skill: ${b.label}, ${b.hitsUse.toFixed(2)} hits per use (× hit chance)${b.meleeUse !== b.hitsUse ? `, ${b.meleeUse.toFixed(2)} of them melee` : ''}`,
    `Thorns hit${b.weaponSet ? ` (weapon set ${b.weaponSet})` : ''}: ${f(b.hit)}`,
    b.barbsN
      ? `Barbs: ${f(b.hit)} × ${b.barbsMult > 1 ? `${b.barbsMult} × ` : ''}min(${b.hitsUse.toFixed(2)} hits, ${b.barbsN}) = ${f(b.barbs)}`
      : `Barbs: 0 (Barbs does not support ${b.name})`,
    `Thorns on hit (items, ${pct}%): ${f(b.hit)} × ${pct}% × ${b.meleeUse.toFixed(2)} melee hits = ${f(b.onHit)}`,
    `Per use: ${f(b.perUse)}; uses per second: ${b.usesPerSec.toFixed(2)}; burst DPS = ${f(b.perUse)} × ${b.usesPerSec.toFixed(2)} = ${f(b.dps)}`,
  ].join('\n');
  return [
    { label: '^xE0C070Thorns burst DPS (est.)', value: fmtNum(b.dps), num: b.dps, key: `Est:BurstDPS:${b.id}`, tip },
    { label: '^xE0C070Thorns per skill use (est.)', value: fmtNum(b.perUse), num: b.perUse, key: `Est:BurstUse:${b.id}`, tip },
  ];
}
function thornsRow(sel) {
  const { t, source, attack } = sel;
  const f = (v) => fmtNum(v);
  const hits = attack ? attack.hits : 0;
  const barbs = attack ? attack.barbs : 0;
  const aHit = attack ? attack.hit : t.hit;
  const onHit = attack ? attack.onHit : 0;
  const value = { total: t.retaliation + barbs + onHit, retaliation: t.retaliation, barbs, onhit: onHit }[source];
  const tip = [
    `Estimate, not a PoB number. Assumes enemies hit you ${t.R} time per second.`,
    `Thorns hit (Average Hit of the Thorns skill, active weapon set): ${f(t.hit)}`,
    `Retaliation: ${f(t.hit)} × ${t.R}/s = ${f(t.retaliation)}`,
  ];
  if (attack) {
    tip.push(`Your hits: ${hits.toFixed(2)}/s from ${attack.label} (attack rate × hit chance${attack.hitsPerUse > 1 ? ` × ${attack.hitsPerUse} hits per use (gem text, not PoB data)` : ', 1 hit per use'})`);
    if (aHit !== t.hit) tip.push(`Thorns hit in ${attack.label}'s weapon set ${attack.weaponSet}: ${f(aHit)}`);
    tip.push(attack.barbsN
      ? `Barbs: ${f(aHit)} × min(${hits.toFixed(2)}, ${attack.barbsN} per retaliation × ${t.R})${attack.barbsMult > 1 ? ` × ${attack.barbsMult}` : ''} = ${f(barbs)}`
      : `Barbs: 0 (Barbs does not support ${attack.label})`);
    tip.push(attack.melee
      ? `Thorns on hit (items, ${Math.round(t.chance * 100)}%): ${f(aHit)} × ${Math.round(t.chance * 100)}% × ${hits.toFixed(2)} = ${f(onHit)}`
      : `Thorns on hit: 0 (${attack.label} is not a melee hit)`);
  } else {
    tip.push('Barbs and thorns on hit: 0 (no melee attack group)');
  }
  const label = THORNS_SOURCES.find(([k]) => k === source)[1].replace(/ \(.*\)$/, '');
  return { label: `^xE0C070Thorns DPS, ${label.toLowerCase()} (est.)`, value: fmtNum(value), num: value, key: `Est:Thorns:${source}:${attack ? attack.id : 0}`, tip: tip.join('\n') };
}

function renderMainSkill(s) {
  const box = document.getElementById('mainSkill');
  const ms = s.mainSkill;
  if (!ms || !ms.groups.length) { box.replaceChildren(h('div', { class: 'muted', text: 'No skills yet' })); return; }
  const kids = [h('select', { title: 'Main skill group', onchange: (e) => act('setMainSkill', { group: Number(e.target.value) }) },
    ms.groups.map((g) => h('option', { value: g.index, text: g.label, selected: g.index === ms.group })))];
  if (ms.skills && ms.skills.length > 1) {
    kids.push(h('select', { title: 'Active skill in group', onchange: (e) => act('setMainSkill', { group: ms.group, skill: Number(e.target.value) }) },
      ms.skills.map((sk) => h('option', { value: sk.index, text: sk.label, selected: sk.index === ms.skill }))));
  }
  if (ms.parts && ms.parts.length > 1) {
    kids.push(h('select', { title: 'Skill part', onchange: (e) => act('setMainSkill', { group: ms.group, skill: ms.skill, part: Number(e.target.value) }) },
      ms.parts.map((p) => h('option', { value: p.index, text: p.label, selected: p.index === ms.part }))));
  }
  if (ms.minionSkills && ms.minionSkills.length > 1) {
    kids.push(h('select', { title: 'Minion skill', onchange: (e) => act('setMainSkill', { group: ms.group, skill: ms.skill, minionSkill: Number(e.target.value) }) },
      ms.minionSkills.map((p) => h('option', { value: p.index, text: p.label, selected: p.index === ms.minionSkill }))));
  }
  const sel = thornsSelection(s);
  if (sel) {
    kids.push(h('select', { title: 'Thorns damage source (estimate)', onchange: (e) => setThornsView({ source: e.target.value }) },
      THORNS_SOURCES.map(([k, label]) => h('option', { value: k, text: label, selected: k === sel.source }))));
    if (sel.source === 'burst' && (sel.t.bursts || []).length) {
      kids.push(h('select', { title: 'Skill whose single use is counted', onchange: (e) => {
        const b = sel.t.bursts.find((x) => x.id === e.target.value);
        setThornsView({ burst: b.id, burstName: b.name, burstVariant: b.variant });
      } },
        sel.t.bursts.map((b) => h('option', { value: b.id, text: `One use of: ${b.label}${b.barbsN ? ' (Barbs)' : ''}`, selected: b === sel.burst }))));
    } else if (sel.t.attacks.length && sel.source !== 'retaliation' && sel.source !== 'burst') {
      kids.push(h('select', { title: 'Attack whose hits trigger Barbs and thorns on hit', onchange: (e) => {
        const a = sel.t.attacks.find((x) => x.id === e.target.value);
        setThornsView({ attack: a.id, attackName: a.name, attackVariant: a.variant });
      } },
        sel.t.attacks.map((a) => h('option', { value: a.id, text: `Hits from: ${a.label}${a.barbsN ? ' (Barbs)' : ''}`, selected: a === sel.attack }))));
    }
  }
  box.replaceChildren(...kids);
}

let lastThornsLines = []; // the client-built thorns rows have no server previous values; keep the last ones here
function renderStats(s, flash = true) {
  const prev = new Map();
  if (flash) {
    for (const line of store.prevStats || []) if (line.key) prev.set(line.key, line.num);
    for (const l of lastThornsLines) prev.set(l.key, l.num);
  }
  const box = document.getElementById('stats');
  const sel = thornsSelection(s);
  const tRows = !sel ? [] : sel.source === 'burst' ? burstRows(sel) : [thornsRow(sel)];
  const lines = tRows.length ? [...tRows, { gap: true }, ...s.stats] : s.stats;
  lastThornsLines = tRows;
  box.replaceChildren(...lines.map((line) => {
    if (line.gap) return h('div', { class: 'gap' });
    if (line.warn) return h('div', { class: 'warn', text: stripColors(line.warn) });
    if (line.text !== undefined) return h('div', { class: 'line', style: { justifyContent: line.align === 'CENTER_X' ? 'center' : 'flex-start' } }, colorText(line.text));
    const el = h('div', { class: line.tip ? 'line has-tip' : 'line', title: line.tip || line.key || '' },
      h('span', { class: 'label' }, colorText(line.label)),
      h('span', { class: 'value' }, colorText(line.value)));
    if (line.key && prev.has(line.key) && typeof line.num === 'number' && prev.get(line.key) !== line.num) {
      const better = line.lowerIsBetter ? line.num < prev.get(line.key) : line.num > prev.get(line.key);
      el.classList.add(better ? 'flash-up' : 'flash-down');
    }
    return el;
  }));
}

// ---------------------------------------------------------------- change log
function addChange(ch) {
  const ol = document.getElementById('changeLog');
  const actor = ch.actor || 'system';
  const li = h('li', { class: actor },
    h('div', { class: 'who' }, h('b', { text: actor === 'claude' ? 'Claude' : actor === 'you' ? 'You' : 'System' }), ` · #${ch.rev} · ${new Date().toLocaleTimeString()}`),
    h('div', { text: ch.summary }),
    ch.deltas && ch.deltas.length ? h('ul', { class: 'deltas' }, ch.deltas.slice(0, 8).map((d) =>
      h('li', { class: (d.lowerIsBetter ? d.after < d.before : d.after > d.before) ? 'up' : 'down', text: `${d.label}: ${fmtNum(d.before)} → ${fmtNum(d.after)} (${fmtDelta(d)})` }))) : null);
  ol.prepend(li);
  while (ol.children.length > 200) ol.lastChild.remove();
  if (actor === 'claude') toast(`Claude: ${ch.summary}`);
}

// ---------------------------------------------------------------- events
const conn = document.getElementById('conn');
// Engine (daemon) status from the server's 'daemon' event. Servers that never send it leave the pill at 'live'.
const DAEMON_PILL = {
  ready: ['live', 'pill ok'],
  starting: ['engine starting…', 'pill bad'],
  restarting: ['engine restarting…', 'pill bad'],
  dead: ['engine stopped: restart the server', 'pill bad'],
};
function showDaemonStatus(status) {
  const p = DAEMON_PILL[status];
  if (!p) return;
  conn.textContent = p[0]; conn.className = p[1];
  if (status === 'dead') toast('The build engine stopped and was not restarted; restart the server.', true);
}
async function listen() {
  for (;;) {
    try {
      const res = await fetch('/api/events', { headers: { 'X-PoB-Token': TOKEN || '' } });
      if (res.status === 401) { conn.textContent = 'bad token: reopen the URL the server printed'; conn.className = 'pill bad'; return; }
      if (!res.ok || !res.body) throw new Error(`HTTP ${res.status}`);
      conn.textContent = 'live'; conn.className = 'pill ok';
      refresh();
      const reader = res.body.pipeThrough(new TextDecoderStream()).getReader();
      let buf = '';
      for (;;) {
        const { value, done } = await reader.read();
        if (done) break;
        buf += value;
        let idx;
        while ((idx = buf.indexOf('\n\n')) >= 0) {
          const block = buf.slice(0, idx);
          buf = buf.slice(idx + 2);
          let ev = 'message', data = '';
          for (const line of block.split('\n')) {
            if (line.startsWith('event: ')) ev = line.slice(7);
            else if (line.startsWith('data: ')) data += line.slice(6);
          }
          if (ev === 'change' && data) {
            const ch = JSON.parse(data);
            store.lastChange = ch;
            addChange(ch);
            refresh();
          } else if (ev === 'account' && data) {
            showAccount(JSON.parse(data));
          } else if (ev === 'daemon' && data) {
            showDaemonStatus(JSON.parse(data).status);
          }
        }
      }
    } catch { /* fall through to reconnect */ }
    conn.textContent = 'reconnecting…'; conn.className = 'pill bad';
    await new Promise((r) => setTimeout(r, 1500));
  }
}

initLayout();
if (!TOKEN) {
  conn.textContent = 'no token: open the URL the server printed'; conn.className = 'pill bad';
} else {
  initTree();
  listen();
}
