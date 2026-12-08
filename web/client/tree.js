// Passive tree panel: canvas renderer, pan/zoom, hover previews, allocate/refund on click, search, change pulses,
// node power heat map, and 'pob:focused' {kind:'node'} focus requests.
import { h, api, toast, colorText, fmtNum } from './app.js';

const GOLD = '#c8a45a';
const WS_COLOR = { 1: '#dd4444', 2: '#44dd77' };
const EDGE_DIM = '#3a3a42';
const EDGE_OTHER_ASC = '#24242a';
const FILL_UNALLOC = '#1b1b21';
const STROKE_UNALLOC = '#6a6670';
const FILL_OTHER_ASC = '#121216';
const STROKE_OTHER_ASC = '#303036';
const SEARCH_COLOR = '#4fc3f7';
const PATH_COLOR = '#f2f2f2';
const REFUND_COLOR = '#e06464';
const ADD_PULSE = '#5fbf6a';
const DEL_PULSE = '#e06464';
const RADIUS = { Normal: 22, Notable: 34, Keystone: 50, Socket: 32, ClassStart: 130, AscendClassStart: 34 }; // world units; chosen by eye, not rendered on a real canvas yet -- verify this
const CELL = 512; // spatial grid cell size in world units
const PULSE_MS = 3000;
const PREVIEW_DELAY = 120;
const MAX_SCALE = 2;
const ATTRS = [[1, 'Str'], [2, 'Dex'], [3, 'Int']];
const WEAPON_SETS = [[0, 'Main'], [1, 'WS1'], [2, 'WS2']];
const POWER_STATS = [['off', 'Off'], ['dps', 'DPS'], ['life', 'Life'], ['es', 'ES'], ['ehp', 'EHP']];
const POWER_BUDGET_MS = 150;
const HEAT_LEVELS = 8;
const TOP_COLOR = '#ffcf4a';
const TOP_COUNT = 10;
const FOCUS_COLOR = '#ffffff';
const FOCUS_MS = 2000;

let canvas, g, wrap, tip, searchInput, searchCount;
let W = 0, H = 0, dpr = 1;
let data = null; // prepared treeData
let loadingVersion = null;
let nodes = [], byId = new Map(), edges = [], edgeByPair = new Map(), grid = new Map(), lockedNodes = [];
let maxHit = 60;

let tree = null; // state.tree
let rev = -1; // state.rev (daemon revision; resets to 0 when the daemon restarts)
let boot = null; // state.bootId ?? '' of the last state; null before the first one
function stateKey() { return `${boot}:${rev}`; } // identifies one build state across daemon restarts
let allocSet = new Set();
let modeOf = new Map();
let overrides = {};

const view = { x: 0, y: 0, scale: 0.05, minScale: 0.005, fitted: false };
let rafId = 0;

let hover = null;
let pointer = { x: 0, y: 0, down: false, startX: 0, startY: 0, dragging: false };
let busy = false;
let preview = null; // previewNode result for the hovered node, or null
let previewTimer = 0;
let previewCache = new Map(); // replaced (not cleared) on restart so in-flight replies land in the old Map
let pathNodes = new Set();
let pathEdges = [];
let pathRefund = false;

let searchMatches = new Set();
const pulses = new Map(); // id -> { color, until }

let attrChoice = 1;
let weaponSet = 0;
const attrButtons = [];
const wsButtons = [];

// Node power: results of the chunked nodePower command, accumulated for one (stat, attr) key and daemon revision.
let powerStat = 'off';
const powerButtons = [];
let powerProgress;
const power = { gen: 0, running: false, key: null, rev: null, startRev: null, cursor: 0, done: false, error: null,
  computed: 0, total: 0, label: '', max: 0, min: 0, results: new Map(), top: new Set() };
let focusPulse = null; // { id, until }
let pendingFocus = null; // node id requested before treeData loaded

// ---------------------------------------------------------------- init
export function initTree() {
  canvas = document.getElementById('treeCanvas');
  wrap = document.getElementById('treeWrap');
  tip = document.getElementById('treeTip');
  searchInput = document.getElementById('treeSearch');
  searchCount = document.getElementById('treeSearchCount');
  g = canvas.getContext('2d');

  addToolbarControls();
  document.getElementById('treeFit').addEventListener('click', () => { if (data) { fitBounds(data.bounds, 200); requestDraw(); } });
  searchInput.addEventListener('input', () => { updateSearch(); requestDraw(); });

  canvas.addEventListener('pointerdown', onPointerDown);
  canvas.addEventListener('pointermove', onPointerMove);
  canvas.addEventListener('pointerup', onPointerUp);
  canvas.addEventListener('pointercancel', () => { pointer.down = false; pointer.dragging = false; canvas.classList.remove('dragging'); });
  canvas.addEventListener('pointerleave', () => { if (!pointer.down) setHover(null); });
  canvas.addEventListener('wheel', onWheel, { passive: false });

  new ResizeObserver(resize).observe(wrap);
  document.addEventListener('visibilitychange', kickPower);
  window.addEventListener('pob:focused', onFocused);
  resize();
}

function addToolbarControls() {
  const seg = (label, items, buttons, onPick) => h('span', { class: 'tree-seg', title: label },
    h('span', { class: 'muted', text: label }),
    items.map(([value, text]) => {
      const b = h('button', { text, onclick: () => { onPick(value); syncToolbar(); } });
      b.dataset.value = value;
      buttons.push(b);
      return b;
    }));
  const attrSeg = seg('Attr', ATTRS, attrButtons, (v) => { attrChoice = v; invalidateHoverPreview(); kickPower(); });
  attrSeg.title = 'Attribute chosen for attribute nodes you allocate (including ones on the path)';
  const wsSeg = seg('Set', WEAPON_SETS, wsButtons, (v) => { weaponSet = v; });
  wsSeg.title = 'Allocate into the main tree or a weapon set';
  const powerSeg = seg('Power', POWER_STATS, powerButtons, (v) => {
    powerStat = v;
    if (v === 'off') resetPower();
    kickPower();
    if (hover) showTip();
    requestDraw();
  });
  powerSeg.title = 'Heat map: change in the stat from allocating each node (refund cost for allocated nodes, in the tooltip)';
  powerProgress = h('span', { class: 'muted tree-power-progress' });
  powerSeg.append(powerProgress);
  document.getElementById('treeFit').after(attrSeg, wsSeg, powerSeg);
  syncToolbar();
}

function syncToolbar() {
  for (const b of attrButtons) b.classList.toggle('active', Number(b.dataset.value) === attrChoice);
  for (const b of wsButtons) b.classList.toggle('active', Number(b.dataset.value) === weaponSet);
  for (const b of powerButtons) b.classList.toggle('active', b.dataset.value === powerStat);
}

function resize() {
  dpr = window.devicePixelRatio || 1;
  W = wrap.clientWidth;
  H = wrap.clientHeight;
  if (!W || !H) return; // tab hidden
  canvas.width = Math.round(W * dpr);
  canvas.height = Math.round(H * dpr);
  maybeInitialFit();
  draw();
  kickPower(); // resumes the power chain when the tab is shown again
}

// ---------------------------------------------------------------- state
export function renderTree(state) {
  if (!canvas || !state || !state.tree) return;
  const t = state.tree;
  if (!data || data.version !== t.version) loadData(t.version);

  const nextBoot = state.bootId ?? '';
  const nextKey = `${nextBoot}:${state.rev}`;
  // Daemon restarted (new bootId, or rev went down): rev numbers are reused, so drop everything keyed by them.
  if (boot !== null && (nextBoot !== boot || state.rev < rev)) {
    previewCache = new Map();
    resetPower();
  }

  const next = new Set(t.alloc);
  // Pulse what changed, so edits made by Claude (or undo) are visible. Skip the first state and tree-version changes.
  if (tree && tree.version === t.version && nextKey !== stateKey()) {
    const until = performance.now() + PULSE_MS;
    for (const id of next) if (!allocSet.has(id)) pulses.set(id, { color: ADD_PULSE, until });
    for (const id of allocSet) if (!next.has(id)) pulses.set(id, { color: DEL_PULSE, until });
  }
  tree = t;
  rev = state.rev;
  boot = nextBoot;
  allocSet = next;
  modeOf = new Map(Object.entries(t.allocMode || {}).map(([id, m]) => [Number(id), m]));
  overrides = t.overrides || {};
  if (data) {
    updateLocks();
    updateSearch();
    maybeInitialFit();
    if (hover && (hover.hidden || !byId.has(hover.id))) setHover(null);
    else if (hover) invalidateHoverPreview();
  }
  kickPower();
  requestDraw();
}

async function loadData(version) {
  if (loadingVersion === version) return;
  loadingVersion = version;
  try {
    prepare(await api('treeData'));
  } catch (e) {
    loadingVersion = null;
    toast(`treeData: ${e.message}`, true);
    return;
  }
  if (tree) {
    updateLocks();
    updateSearch();
  }
  view.fitted = false;
  maybeInitialFit();
  if (pendingFocus !== null) {
    focusNode(pendingFocus);
    pendingFocus = null;
  }
  requestDraw();
}

function prepare(d) {
  nodes = d.nodes;
  byId = new Map();
  grid = new Map();
  lockedNodes = [];
  maxHit = 60;
  for (const n of nodes) {
    byId.set(n.id, n);
    n.r = RADIUS[n.type] || 22;
    n.hay = `${n.dn}\n${(n.sd || []).join('\n')}`.toLowerCase();
    n.big = n.type === 'Notable' || n.type === 'Keystone';
    n.clickable = n.type !== 'ClassStart' && n.type !== 'AscendClassStart';
    n.hidden = false;
    if (n.unlockConstraint) lockedNodes.push(n);
    if (n.clickable) {
      const key = cellKey(Math.floor(n.x / CELL), Math.floor(n.y / CELL));
      if (!grid.has(key)) grid.set(key, []);
      grid.get(key).push(n);
      maxHit = Math.max(maxHit, n.hit || 0);
    }
  }
  edges = [];
  edgeByPair = new Map();
  for (const e of d.edges) {
    const na = byId.get(e.a), nb = byId.get(e.b);
    if (!na || !nb) continue;
    const edge = { a: na, b: nb, asc: e.asc, arc: e.kind === 'arc' };
    let pad = 0;
    if (edge.arc) {
      // Minor arc from a to b (map_3: PoB always draws the minor arc). Not yet checked on a real canvas. -- verify this
      edge.cx = e.cx; edge.cy = e.cy; edge.r = e.r;
      edge.a1 = Math.atan2(na.y - e.cy, na.x - e.cx);
      const a2 = Math.atan2(nb.y - e.cy, nb.x - e.cx);
      edge.sweep = ((a2 - edge.a1 + 3 * Math.PI) % (2 * Math.PI)) - Math.PI;
      pad = e.r * (1 - Math.cos(edge.sweep / 2)); // sagitta
    }
    edge.minX = Math.min(na.x, nb.x) - pad; edge.maxX = Math.max(na.x, nb.x) + pad;
    edge.minY = Math.min(na.y, nb.y) - pad; edge.maxY = Math.max(na.y, nb.y) + pad;
    edges.push(edge);
    edgeByPair.set(pairKey(na.id, nb.id), edge);
  }
  data = { version: d.version, bounds: d.bounds, classes: d.classes };
  const b = d.bounds;
  view.minScale = Math.min(0.02, 0.5 * Math.min((W || 800) / (b.maxX - b.minX), (H || 600) / (b.maxY - b.minY)));
  previewCache.clear();
}

function cellKey(cx, cy) { return cx * 100003 + cy; }
function pairKey(a, b) { return a < b ? `${a}-${b}` : `${b}-${a}`; }

// unlockConstraint nodes (e.g. behind Oracle's The Unseen Path) stay hidden until every listed node is allocated.
function updateLocks() {
  for (const n of lockedNodes) n.hidden = !n.unlockConstraint.every((id) => allocSet.has(id));
}

function nodeText(n) {
  const o = overrides[n.id];
  return o ? { dn: o.dn, sd: o.sd || [] } : { dn: n.dn, sd: n.sd || [] };
}

// ---------------------------------------------------------------- view
function maybeInitialFit() {
  if (view.fitted || !data || !tree || !W || !H) return;
  view.fitted = true;
  const cls = data.classes.find((c) => c.id === tree.classId);
  const start = cls && byId.get(cls.startNodeId);
  let minX = Infinity, minY = Infinity, maxX = -Infinity, maxY = -Infinity, count = 0;
  for (const id of allocSet) {
    const n = byId.get(id);
    if (!n || n.asc || !n.clickable) continue; // ascendancy nodes sit on a far ring
    minX = Math.min(minX, n.x); minY = Math.min(minY, n.y); maxX = Math.max(maxX, n.x); maxY = Math.max(maxY, n.y);
    count++;
  }
  if (count > 0) fitBounds({ minX, minY, maxX, maxY }, 800);
  else if (start) fitBounds({ minX: start.x - 2500, minY: start.y - 2500, maxX: start.x + 2500, maxY: start.y + 2500 }, 0);
  else fitBounds(data.bounds, 200);
}

function fitBounds(b, pad) {
  if (!W || !H) return;
  const w = b.maxX - b.minX + 2 * pad, hgt = b.maxY - b.minY + 2 * pad;
  view.x = (b.minX + b.maxX) / 2;
  view.y = (b.minY + b.maxY) / 2;
  view.scale = clampScale(Math.min(W / w, H / hgt));
}

function clampScale(s) { return Math.min(MAX_SCALE, Math.max(view.minScale, s)); }
function toWorld(sx, sy) { return [view.x + (sx - W / 2) / view.scale, view.y + (sy - H / 2) / view.scale]; }

function requestDraw() {
  if (!rafId) rafId = requestAnimationFrame(draw);
}

// ---------------------------------------------------------------- drawing
function draw() {
  rafId = 0;
  if (!W || !H) return;
  g.setTransform(1, 0, 0, 1, 0, 0);
  g.clearRect(0, 0, canvas.width, canvas.height);
  if (!data) {
    g.setTransform(dpr, 0, 0, dpr, 0, 0);
    g.fillStyle = '#8a867e';
    g.font = '13px system-ui, sans-serif';
    g.fillText('Loading passive tree…', 16, 24);
    return;
  }
  const s = view.scale * dpr;
  g.setTransform(s, 0, 0, s, canvas.width / 2 - view.x * s, canvas.height / 2 - view.y * s);
  const px = 1 / view.scale; // one CSS pixel in world units
  const hw = W / 2 * px + 200, hh = H / 2 * px + 200;
  const x0 = view.x - hw, x1 = view.x + hw, y0 = view.y - hh, y1 = view.y + hh;
  const curAsc = tree ? tree.ascendancyName : null;

  // Edges, batched into one path per colour.
  const buckets = { dim: [], other: [], gold: [], ws1: [], ws2: [] };
  for (const e of edges) {
    if (e.maxX < x0 || e.minX > x1 || e.maxY < y0 || e.minY > y1 || e.a.hidden || e.b.hidden) continue;
    if (allocSet.has(e.a.id) && allocSet.has(e.b.id)) {
      const m = modeOf.get(e.a.id) || modeOf.get(e.b.id);
      buckets[m === 1 ? 'ws1' : m === 2 ? 'ws2' : 'gold'].push(e);
    } else {
      buckets[e.asc && e.asc !== curAsc ? 'other' : 'dim'].push(e);
    }
  }
  const lw = Math.max(5, 1.2 * px);
  strokeEdges(buckets.other, EDGE_OTHER_ASC, lw);
  strokeEdges(buckets.dim, EDGE_DIM, lw);
  strokeEdges(buckets.gold, GOLD, lw * 1.6);
  strokeEdges(buckets.ws1, WS_COLOR[1], lw * 1.6);
  strokeEdges(buckets.ws2, WS_COLOR[2], lw * 1.6);
  if (pathEdges.length) strokeEdges(pathEdges, pathRefund ? REFUND_COLOR : PATH_COLOR, Math.max(lw * 1.6, 2.5 * px));

  // Nodes, batched by style.
  const minR = 1.3 * px;
  const styles = { other: [], unalloc: [], alloc: [], ws1: [], ws2: [], ring: [] };
  const heat = new Map(); // heat level (-HEAT_LEVELS..HEAT_LEVELS, never 0) -> nodes
  const powerOn = powerStat !== 'off' && power.results.size > 0;
  const visible = [];
  for (const n of nodes) {
    if (n.hidden || n.x < x0 || n.x > x1 || n.y < y0 || n.y > y1) continue;
    visible.push(n);
    if (n.type === 'ClassStart' || n.type === 'AscendClassStart') { styles.ring.push(n); continue; }
    let st;
    if (allocSet.has(n.id)) { const m = modeOf.get(n.id); st = m === 1 ? 'ws1' : m === 2 ? 'ws2' : 'alloc'; }
    else if (n.asc && n.asc !== curAsc) st = 'other';
    else {
      const level = powerOn ? heatLevel(power.results.get(n.id)) : 0;
      if (level) {
        if (!heat.has(level)) heat.set(level, []);
        heat.get(level).push(n);
        continue;
      }
      st = 'unalloc';
    }
    styles[st].push(n);
  }
  const nlw = Math.max(3, 1 * px);
  fillNodes(styles.other, FILL_OTHER_ASC, STROKE_OTHER_ASC, nlw, minR);
  fillNodes(styles.unalloc, FILL_UNALLOC, STROKE_UNALLOC, nlw, minR);
  for (const [level, list] of heat) fillNodes(list, heatColor(level, 0), heatColor(level, 1), nlw, minR);
  fillNodes(styles.alloc, GOLD, '#f3dfa8', nlw, minR);
  fillNodes(styles.ws1, WS_COLOR[1], '#ffb0b0', nlw, minR);
  fillNodes(styles.ws2, WS_COLOR[2], '#b0ffc8', nlw, minR);
  // Class / ascendancy start nodes: hollow rings, gold when they are the current start.
  for (const alloc of [false, true]) {
    g.beginPath();
    for (const n of styles.ring) {
      if (allocSet.has(n.id) !== alloc) continue;
      const r = Math.max(n.r, 3 * px);
      g.moveTo(n.x + r, n.y);
      g.arc(n.x, n.y, r, 0, Math.PI * 2);
    }
    g.lineWidth = Math.max(8, 2 * px);
    g.strokeStyle = alloc ? GOLD : '#4a4650';
    g.stroke();
  }

  // Overlays: search matches, hover path, hovered node, change pulses.
  if (searchMatches.size) {
    const list = visible.filter((n) => searchMatches.has(n.id));
    ringNodes(list, SEARCH_COLOR, 4 * px, 2.5 * px);
  }
  // Top-N ring and focus pulse sizes chosen without rendering. -- verify this
  if (powerOn && power.top.size) ringNodes(visible.filter((n) => power.top.has(n.id) && !allocSet.has(n.id)), TOP_COLOR, 5 * px, 2.5 * px);
  if (pathNodes.size) ringNodes(visible.filter((n) => pathNodes.has(n.id)), pathRefund ? REFUND_COLOR : PATH_COLOR, 3 * px, 1.5 * px);
  if (hover) ringNodes([hover], '#ffffff', 5 * px, 2 * px);
  if (focusPulse) {
    const left = focusPulse.until - performance.now();
    const n = byId.get(focusPulse.id);
    if (left <= 0 || !n) focusPulse = null;
    else {
      const phase = (left % 500) / 500; // four expanding rings over FOCUS_MS
      g.globalAlpha = 0.3 + 0.7 * phase;
      ringNodes([n], FOCUS_COLOR, (4 + (1 - phase) * 20) * px, 3 * px);
      g.globalAlpha = 1;
      requestDraw();
    }
  }
  if (pulses.size) {
    const now = performance.now();
    for (const [id, p] of pulses) {
      const n = byId.get(id);
      const left = (p.until - now) / PULSE_MS;
      if (left <= 0 || !n) { pulses.delete(id); continue; }
      g.globalAlpha = Math.min(1, left * 1.5);
      ringNodes([n], p.color, (6 + (1 - left) * 18) * px, 3 * px);
    }
    g.globalAlpha = 1;
    if (pulses.size) requestDraw();
  }

  drawLabels(visible);
}

function edgePath(list) {
  g.beginPath();
  for (const e of list) {
    g.moveTo(e.a.x, e.a.y);
    if (e.arc) g.arc(e.cx, e.cy, e.r, e.a1, e.a1 + e.sweep, e.sweep < 0);
    else g.lineTo(e.b.x, e.b.y);
  }
}

function strokeEdges(list, color, width) {
  if (!list.length) return;
  edgePath(list);
  g.lineWidth = width;
  g.strokeStyle = color;
  g.stroke();
}

function nodeShape(n, r) {
  if (n.type === 'Socket') { // diamond
    g.moveTo(n.x, n.y - r * 1.2);
    g.lineTo(n.x + r * 1.2, n.y);
    g.lineTo(n.x, n.y + r * 1.2);
    g.lineTo(n.x - r * 1.2, n.y);
    g.closePath();
  } else {
    g.moveTo(n.x + r, n.y);
    g.arc(n.x, n.y, r, 0, Math.PI * 2);
  }
}

function fillNodes(list, fill, stroke, width, minR) {
  if (!list.length) return;
  g.beginPath();
  for (const n of list) nodeShape(n, Math.max(n.r, minR));
  g.fillStyle = fill;
  g.fill();
  g.lineWidth = width;
  g.strokeStyle = stroke;
  g.stroke();
}

function ringNodes(list, color, gap, width) {
  if (!list.length) return;
  g.beginPath();
  for (const n of list) {
    const r = Math.max(n.r, 1.3 / view.scale) + gap;
    g.moveTo(n.x + r, n.y);
    g.arc(n.x, n.y, r, 0, Math.PI * 2);
  }
  g.lineWidth = width;
  g.strokeStyle = color;
  g.stroke();
}

function drawLabels(visible) {
  const showKeystones = view.scale >= 0.07;
  const showNotables = view.scale >= 0.16;
  if (!showKeystones) return;
  g.setTransform(dpr, 0, 0, dpr, 0, 0);
  g.font = '11px system-ui, sans-serif';
  g.textAlign = 'center';
  g.textBaseline = 'top';
  g.lineWidth = 3;
  g.strokeStyle = 'rgba(8,8,10,.85)';
  let count = 0;
  for (const n of visible) {
    if (!(n.type === 'Keystone' || (showNotables && n.type === 'Notable'))) continue;
    if (++count > 400) break;
    const sx = (n.x - view.x) * view.scale + W / 2;
    const sy = (n.y - view.y) * view.scale + H / 2 + n.r * view.scale + 3;
    const text = nodeText(n).dn;
    g.strokeText(text, sx, sy);
    g.fillStyle = allocSet.has(n.id) ? '#f0d898' : n.type === 'Keystone' ? '#c9c2b4' : '#9a958c';
    g.fillText(text, sx, sy);
  }
}

// ---------------------------------------------------------------- input
function canvasPos(ev) {
  const rect = canvas.getBoundingClientRect();
  return [ev.clientX - rect.left, ev.clientY - rect.top];
}

function nodeAt(sx, sy) {
  if (!data) return null;
  const [wx, wy] = toWorld(sx, sy);
  const minR = 7 / view.scale; // at least 7 CSS px so tiny nodes stay hoverable when zoomed out
  const reach = Math.max(maxHit, minR);
  const cx0 = Math.floor((wx - reach) / CELL), cx1 = Math.floor((wx + reach) / CELL);
  const cy0 = Math.floor((wy - reach) / CELL), cy1 = Math.floor((wy + reach) / CELL);
  let best = null, bestD = Infinity;
  for (let cx = cx0; cx <= cx1; cx++) {
    for (let cy = cy0; cy <= cy1; cy++) {
      const cell = grid.get(cellKey(cx, cy));
      if (!cell) continue;
      for (const n of cell) {
        if (n.hidden) continue;
        const dx = n.x - wx, dy = n.y - wy;
        const d2 = dx * dx + dy * dy;
        const r = Math.max(n.hit || 40, minR);
        // PoB's hit radius (node.size) overlaps neighbours, so pick the nearest node in range.
        if (d2 <= r * r && d2 < bestD) { best = n; bestD = d2; }
      }
    }
  }
  return best;
}

function onPointerDown(ev) {
  if (ev.button !== 0) return;
  const [sx, sy] = canvasPos(ev);
  pointer = { x: sx, y: sy, down: true, startX: sx, startY: sy, dragging: false };
  canvas.setPointerCapture(ev.pointerId);
}

function onPointerMove(ev) {
  const [sx, sy] = canvasPos(ev);
  if (pointer.down) {
    if (!pointer.dragging && Math.hypot(sx - pointer.startX, sy - pointer.startY) > 4) {
      pointer.dragging = true;
      canvas.classList.add('dragging');
      setHover(null);
    }
    if (pointer.dragging) {
      view.x -= (sx - pointer.x) / view.scale;
      view.y -= (sy - pointer.y) / view.scale;
      requestDraw();
    }
  } else {
    setHover(nodeAt(sx, sy));
  }
  pointer.x = sx;
  pointer.y = sy;
  if (hover) placeTip();
}

function onPointerUp(ev) {
  if (!pointer.down) return;
  const wasDrag = pointer.dragging;
  pointer.down = false;
  pointer.dragging = false;
  canvas.classList.remove('dragging');
  if (canvas.hasPointerCapture(ev.pointerId)) canvas.releasePointerCapture(ev.pointerId);
  const [sx, sy] = canvasPos(ev);
  if (!wasDrag) {
    const n = nodeAt(sx, sy);
    if (n) clickNode(n);
  } else {
    setHover(nodeAt(sx, sy));
  }
}

function onWheel(ev) {
  ev.preventDefault();
  const [sx, sy] = canvasPos(ev);
  const [wx, wy] = toWorld(sx, sy);
  const delta = ev.deltaMode === 1 ? ev.deltaY * 33 : ev.deltaY;
  view.scale = clampScale(view.scale * Math.exp(-delta * 0.0015));
  // Keep the world point under the cursor fixed.
  view.x = wx - (sx - W / 2) / view.scale;
  view.y = wy - (sy - H / 2) / view.scale;
  if (hover) placeTip();
  requestDraw();
}

async function run(fn, label) {
  if (busy) return;
  busy = true;
  try { await fn(); } catch (e) { toast(`${label}: ${e.message}`, true); } finally { busy = false; }
}

function clickNode(n) {
  if (!n.clickable || n.hidden) return;
  if (allocSet.has(n.id)) {
    run(() => api('deallocNode', { id: n.id, weaponSet }), 'deallocNode');
    return;
  }
  run(async () => {
    const args = { id: n.id, attr: attrChoice, weaponSet };
    try {
      await api('allocNode', args);
    } catch (e) {
      // The daemon refuses a class change that would reset the tree unless force:true is passed.
      if (!/force:true/.test(e.message)) throw e;
      if (!confirm(`${e.message}\n\nReset the tree and switch class?`)) return;
      await api('allocNode', { ...args, force: true });
    }
  }, 'allocNode');
}

// ---------------------------------------------------------------- hover, tooltip, preview
function setHover(n) {
  if (n === hover) return;
  hover = n;
  canvas.style.cursor = n ? 'pointer' : '';
  clearTimeout(previewTimer);
  preview = null;
  setPathHighlight(null);
  if (!n) {
    tip.hidden = true;
    requestDraw();
    return;
  }
  showTip();
  requestPreview();
  requestDraw();
}

function previewKey(n) { return `${stateKey()}:${n.id}:${n.isAttribute || !allocSet.has(n.id) ? attrChoice : 0}`; }

function invalidateHoverPreview() {
  if (!hover) return;
  preview = null;
  setPathHighlight(null);
  showTip();
  requestPreview();
}

function requestPreview() {
  clearTimeout(previewTimer);
  const n = hover;
  if (!n || pointer.dragging) return;
  const key = previewKey(n);
  const cache = previewCache;
  const cached = cache.get(key);
  if (cached) { applyPreview(n, cached); return; }
  previewTimer = setTimeout(async () => {
    let res;
    try {
      res = await api('previewNode', { id: n.id, attr: attrChoice });
    } catch {
      return; // e.g. the build changed under us; the next hover retries
    }
    if (cache.size > 300) cache.clear();
    cache.set(key, res);
    if (hover === n && previewKey(n) === key) applyPreview(n, res);
  }, PREVIEW_DELAY);
}

function applyPreview(n, res) {
  preview = res;
  setPathHighlight(res);
  showTip();
  requestDraw();
}

function setPathHighlight(res) {
  pathNodes = new Set();
  pathEdges = [];
  pathRefund = false;
  if (!res || !res.pathIds || !res.pathIds.length) return;
  pathRefund = res.alloc;
  for (const id of res.pathIds) pathNodes.add(id);
  if (res.alloc) {
    // Refund: every allocated edge touching a node that would be removed.
    for (const e of edges) {
      if ((pathNodes.has(e.a.id) || pathNodes.has(e.b.id)) && allocSet.has(e.a.id) && allocSet.has(e.b.id)) pathEdges.push(e);
    }
  } else {
    const chain = res.pathRoot ? [res.pathRoot, ...res.pathIds] : res.pathIds;
    for (let i = 1; i < chain.length; i++) {
      const e = edgeByPair.get(pairKey(chain[i - 1], chain[i]));
      if (e) pathEdges.push(e);
    }
  }
}

function showTip() {
  const n = hover;
  if (!n) return;
  const { dn, sd } = nodeText(n);
  const alloc = allocSet.has(n.id);
  const mode = modeOf.get(n.id);
  const meta = [n.type === 'Normal' ? 'Passive' : n.type];
  if (n.asc) meta.push(n.asc);
  if (alloc) meta.push(mode ? `Allocated (weapon set ${mode})` : 'Allocated');
  meta.push(`#${n.id}`);

  const kids = [
    h('h4', { text: dn }),
    h('div', { class: 'tree-meta muted', text: meta.join(' · ') }),
    h('ul', { class: 'sd' }, sd.map((line) => h('li', null, colorText(line)))),
  ];
  if (n.isAttribute && !alloc) kids.push(h('div', { class: 'muted', text: `Will be allocated as ${ATTRS[attrChoice - 1][1]}` }));
  const pr = powerStat !== 'off' ? power.results.get(n.id) : null;
  if (pr && !!pr.alloc === alloc) kids.push(powerLine(pr)); // skip results from before this node was (de)allocated

  if (preview) {
    if (preview.unreachable) kids.push(h('div', { class: 'tree-hint down', text: 'Not reachable from your tree' }));
    kids.push(deltaBlock(alloc ? 'Refunding this node' : 'This node', preview.node));
    if (preview.pathIds.length > 1) {
      kids.push(deltaBlock(alloc ? `Refunding ${preview.pathIds.length} nodes (with dependents)` : `With path (${preview.pathIds.length} nodes)`, preview.path));
    }
  } else {
    kids.push(h('div', { class: 'muted delta', text: '…' }));
  }
  const hint = alloc ? 'Click to refund' : `Click to allocate${weaponSet ? ` in weapon set ${weaponSet}` : ''}`;
  kids.push(h('div', { class: 'tree-hint muted', text: hint }));
  tip.replaceChildren(...kids);
  tip.hidden = false;
  placeTip();
}

function signed(v) { return `${v > 0 ? '+' : ''}${fmtNum(v)}`; }

function powerLine(r) {
  const value = r.path ?? r.node;
  let text;
  if (r.alloc) {
    text = `Refund ${power.label}: ${signed(r.node)}`;
    if (r.path != null) text += ` · with ${r.dist - 1} dependent${r.dist === 2 ? '' : 's'}: ${signed(r.path)}`;
  } else {
    text = `Power (${power.label}): ${signed(r.node)}`;
    if (r.path != null) text += ` · with path: ${signed(r.path)} (${signed(r.perPoint)}/point over ${r.dist})`;
  }
  return h('div', { class: `tree-power ${value > 0 ? 'up' : value < 0 ? 'down' : 'muted'}`, text });
}

function deltaBlock(title, rows) {
  if (!rows || !rows.length) return h('div', { class: 'delta muted', text: `${title}: no stat changes` });
  return h('div', { class: 'delta' },
    h('div', { class: 'muted', text: `${title}:` }),
    h('ul', { class: 'tree-rows' }, rows.slice(0, 12).map((r) => {
      const pct = r.fmt && r.fmt.includes('%') ? '%' : '';
      return h('li', { class: r.better ? 'up' : 'down', text: `${r.diff > 0 ? '+' : ''}${fmtNum(r.diff)}${pct} ${r.label}` });
    })),
    rows.length > 12 ? h('div', { class: 'muted', text: `…and ${rows.length - 12} more` }) : null);
}

function placeTip() {
  if (tip.hidden) return;
  const tw = tip.offsetWidth, th = tip.offsetHeight;
  let x = pointer.x + 18, y = pointer.y + 18;
  if (x + tw > W - 4) x = Math.max(4, pointer.x - tw - 18);
  if (y + th > H - 4) y = Math.max(4, H - th - 4);
  tip.style.left = `${x}px`;
  tip.style.top = `${y}px`;
}

// ---------------------------------------------------------------- search
function updateSearch() {
  const q = searchInput.value.trim().toLowerCase();
  searchMatches = new Set();
  if (q.length < 2 || !data) {
    searchCount.textContent = '';
    return;
  }
  for (const n of nodes) {
    if (n.hidden || !n.clickable) continue;
    const o = overrides[n.id];
    const hay = o ? `${o.dn}\n${(o.sd || []).join('\n')}`.toLowerCase() : n.hay;
    if (hay.includes(q)) searchMatches.add(n.id);
  }
  searchCount.textContent = `${searchMatches.size} match${searchMatches.size === 1 ? '' : 'es'}`;
}

// ---------------------------------------------------------------- node power heat map
// One nodePower call at a time; each computes ~POWER_BUDGET_MS of nodes on the daemon (nearest first) and returns them.
function powerKey() { return `${powerStat}:${attrChoice}`; }
function powerVisible() { return wrap.clientWidth > 0 && !document.hidden; } // clientWidth is 0 while the tab is display:none

function resetPower() {
  power.gen++; // makes an in-flight chain drop its reply and stop
  Object.assign(power, { key: null, rev: null, startRev: null, cursor: 0, done: false, error: null, computed: 0, total: 0, label: '', max: 0, min: 0 });
  power.results = new Map();
  power.top = new Set();
}

// Start (or resume) the chain if power is on, the tree is visible and the results are not current.
function kickPower() {
  if (powerStat !== 'off' && power.key !== powerKey()) {
    resetPower();
    power.key = powerKey();
  }
  syncPowerProgress();
  if (powerStat === 'off' || power.running || !powerVisible()) return;
  // startRev: don't run another chain for the same state when the daemon's rev differs from the state's.
  // power.rev is the daemon's own number; renderTree resets power on a daemon restart, so it is never from another boot.
  if (power.done && (power.rev === rev || power.startRev === stateKey())) return;
  power.done = false;
  power.startRev = stateKey();
  powerLoop();
}

async function powerLoop() {
  const gen = power.gen;
  power.running = true;
  try {
    while (gen === power.gen && powerStat !== 'off' && powerVisible()) {
      // rev = the revision our cursor belongs to; the daemon restarts us from 0 if the build has changed since.
      const args = { stat: powerStat, attr: attrChoice, refund: true, budgetMs: POWER_BUDGET_MS, cursor: power.cursor };
      if (power.rev !== null) args.rev = power.rev;
      let res;
      try {
        res = await api('nodePower', args);
      } catch (e) {
        if (gen === power.gen) power.error = e.message; // retried on the next state refresh / tab show
        break;
      }
      if (gen !== power.gen) break;
      applyPower(res);
      if (res.done) { power.done = true; break; }
    }
  } finally {
    power.running = false;
  }
  syncPowerProgress();
  // The key or the build changed while a request was in flight (renderTree's kick was ignored while running).
  if (gen !== power.gen || stateKey() !== power.startRev) kickPower();
}

function applyPower(res) {
  if (res.rev !== power.rev) {
    power.results = new Map();
    power.rev = res.rev;
  }
  for (const r of res.results) power.results.set(r.id, r);
  power.cursor = res.from + res.results.length;
  Object.assign(power, { error: null, computed: res.computed, total: res.total, label: res.label, max: res.max, min: res.min });
  const top = [];
  for (const r of power.results.values()) if (!r.alloc && !r.asc && r.node > 0) top.push(r);
  top.sort((a, b) => b.node - a.node);
  power.top = new Set(top.slice(0, TOP_COUNT).map((r) => r.id));
  syncPowerProgress();
  if (hover && res.results.some((r) => r.id === hover.id)) showTip();
  requestDraw();
}

function syncPowerProgress() {
  if (!powerProgress) return;
  let text = '';
  if (powerStat !== 'off') {
    if (power.error) text = 'error';
    else if (!power.total) text = '…';
    else text = power.done && power.computed >= power.total ? `${power.total} nodes` : `${power.computed}/${power.total}`;
  }
  powerProgress.textContent = text;
  powerProgress.title = power.error || '';
}

// Bucketed so nodes can still be filled in batches. Curve from PoB's heat map: sqrt(value / max * 1.5), capped at 1
// (Classes/PassiveTreeView.lua:1007-1008); negative values are scaled against the most negative one.
function heatLevel(r) {
  if (!r || r.alloc) return 0;
  const v = r.node;
  if (v > 0 && power.max > 0) return Math.max(1, Math.ceil(Math.min(1, Math.sqrt(v / power.max * 1.5)) * HEAT_LEVELS));
  if (v < 0 && power.min < 0) return -Math.max(1, Math.ceil(Math.min(1, Math.sqrt(v / power.min * 1.5)) * HEAT_LEVELS));
  return 0;
}

// Dim to bright red for gains, dim to bright blue for losses; stroke = 1 is the lighter outline. Not seen on a real canvas yet. -- verify this
function heatColor(level, stroke) {
  const t = Math.abs(level) / HEAT_LEVELS;
  const lift = stroke ? 60 : 0;
  const c = level > 0
    ? [70 + 185 * t, 18 + 40 * t, 18 + 20 * t]
    : [25 + 35 * t, 45 + 95 * t, 90 + 165 * t];
  return `rgb(${c.map((x) => Math.min(255, Math.round(x + lift))).join(',')})`;
}

// ---------------------------------------------------------------- focus requests
function onFocused(e) {
  const d = e.detail;
  if (!d || d.kind !== 'node') return;
  const id = Number(d.id);
  if (!data) { pendingFocus = id; return; }
  focusNode(id);
}

function focusNode(id) {
  const n = byId.get(id);
  if (!n || n.hidden) return;
  // The tab may have just been shown and the ResizeObserver not have run yet.
  if (!W || !H) resize();
  view.x = n.x;
  view.y = n.y;
  view.scale = clampScale(Math.min(Math.max(view.scale, 0.15), 0.6)); // zoom range picked by eye -- verify this
  view.fitted = true; // don't let a pending initial fit move the view away
  focusPulse = { id, until: performance.now() + FOCUS_MS };
  if (hover) placeTip();
  requestDraw();
}
