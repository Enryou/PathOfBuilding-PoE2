// Items tab: equipped slot grid, add/compare panel, unique search, unequipped items, item text editor.
// The right-hand panel is built once and never replaced, so its textareas keep text, focus and caret
// across the re-render that follows every build change. Only the slot grid and lists are rebuilt.
import { h, api, act, toast, fmtNum } from './app.js';

let ui = null; // persistent DOM + UI state, created on first render
let lastState = null;

// ---------------------------------------------------------------- helpers

// Format a PoB display-stat value using its printf-style fmt ('d', '.1f', '.2f%%', '+d%%').
export function fmtStat(v, fmt, signed) {
  if (typeof v !== 'number' || !isFinite(v)) return String(v);
  const m = /\.(\d)f/.exec(fmt || '');
  const dec = m ? Number(m[1]) : (fmt && fmt.includes('d') ? 0 : null);
  let s = dec === null ? fmtNum(v) : v.toLocaleString(undefined, { minimumFractionDigits: dec, maximumFractionDigits: dec });
  if (fmt && fmt.includes('%%')) s += '%';
  return signed && v > 0 ? `+${s}` : s;
}

function slotLabel(s) {
  if (s.nodeId) return `${s.label} · node ${s.nodeId}`;
  if (s.parent) return `${s.parent} · ${s.label}`;
  if (s.weaponSet === 2) return `${s.label} (swap)`;
  return s.label;
}

function modLineEl(line) {
  const cls = ['modline', line.section];
  for (const f of ['crafted', 'fractured', 'desecrated', 'mutated', 'unsupported']) if (line[f]) cls.push(f);
  return h('div', { class: cls.join(' '), text: line.text });
}

// ---------------------------------------------------------------- "if removed" impact (also used by skills.js)

const IMPACT_ROWS = 6; // rows shown before "+N more"

// A box showing what the build loses without something. `cache` maps key -> { rev, asked, res?, err?, promise? }.
// Renders a cached result at least as new as `rev`, else calls fetch() (once per key at a time) and fills the
// box when the reply lands, if it is still on screen: panels rebuild on every refresh, and a rebuilt box
// waits on the same promise. A reply asked for at an older rev (sent before a change) is fetched again;
// one asked for at this rev is accepted even if its rev is lower (the daemon restarted and rev reset).
export function impactBox(cache, key, rev, fetch, expanded, onExpand) {
  const box = h('div', { class: 'impact' });
  const show = () => {
    let e = cache.get(key);
    if (e && !e.promise && (e.rev >= rev || e.asked === rev)) { box.replaceChildren(...impactContent(e, expanded, onExpand)); return; }
    if (!e || !e.promise) {
      e = { rev, asked: rev };
      e.promise = fetch().then((res) => { e.res = res; e.rev = res.rev; }, (err) => { e.err = err.message; })
        .finally(() => { e.promise = null; });
      cache.set(key, e);
    }
    if (!box.firstChild) box.append(h('span', { class: 'muted', text: 'Calculating…' }));
    e.promise.then(() => { if (box.isConnected) show(); });
  };
  show();
  return box;
}

// Keep only results for `rev` and in-flight requests. `!==` rather than `<`: rev restarts at 0 if the daemon restarts.
export function pruneImpactCache(cache, rev) {
  for (const [k, e] of cache) if (e.rev !== rev && e.asked !== rev && !e.promise) cache.delete(k);
}

function impactContent(e, expanded, onExpand) {
  if (e.err) return [h('span', { class: 'error', text: e.err })];
  const res = e.res;
  if (res.reason) return [h('span', { class: 'muted', text: `If removed: n/a (${res.reason})` })];
  const rows = [...(res.minion || []).map((d) => ({ ...d, label: `Minion ${d.label}` })), ...res.diffs];
  if (!rows.length) return [h('span', { class: 'muted', text: 'If removed: no stat changes' })];
  const shown = expanded ? rows : rows.slice(0, IMPACT_ROWS);
  const out = [h('div', { class: 'impact-head', text: 'If removed:' }),
    ...shown.map((d) => h('div', { class: `impact-row ${d.better ? 'up' : 'down'}`, title: `${fmtStat(d.before, d.fmt)} → ${fmtStat(d.after, d.fmt)}` },
      h('span', { class: 'impact-num', text: fmtStat(d.diff, d.fmt, true) + (typeof d.pct === 'number' ? ` (${d.pct > 0 ? '+' : ''}${d.pct.toFixed(1)}%)` : '') }),
      h('span', { text: ` ${d.label}` })))];
  if (rows.length > shown.length) {
    out.push(h('button', { class: 'impact-more', text: `+${rows.length - shown.length} more`, onclick: onExpand }));
  }
  return out;
}

// Scroll an element into view and flash it (restarting the animation if it is already running).
export function flashEl(el, cls) {
  el.scrollIntoView({ block: 'center', behavior: 'smooth' });
  el.classList.remove(cls);
  void el.offsetWidth; // reflow so re-adding the class restarts the animation
  el.classList.add(cls);
  setTimeout(() => el.classList.remove(cls), 1600);
}

// ---------------------------------------------------------------- persistent skeleton

function buildSkeleton(el) {
  ui = {
    root: h('div', { class: 'items-layout' }),
    left: h('div', { class: 'items-left' }),
    setBar: h('div', { class: 'row items-setbar' }),
    grid: h('div', { class: 'items-grid' }),
    unequipped: h('div', { class: 'items-unequipped' }),
    right: h('div', { class: 'items-right' }),
    // add / compare
    paste: h('textarea', { rows: 10, spellcheck: 'false', placeholder: 'Paste item text (Ctrl+C on an item in game), or e.g.\nRarity: RARE\nMy Ring\nGold Ring\n+80 to maximum Life' }),
    slotSelect: h('select', { title: 'Slot to compare / equip into' }),
    slotKey: '',
    compareOut: h('div', { class: 'items-compare' }),
    lastCompare: null, // { args, rev, equip: () => Promise }
    // unique search
    search: h('input', { type: 'search', placeholder: 'Search uniques…' }),
    results: h('div', { class: 'items-results' }),
    searchSeq: 0,
    searchTimer: null,
    // editor
    editor: h('div', { class: 'card items-editor', hidden: true }),
    editTitle: h('h4'),
    editText: h('textarea', { rows: 14, spellcheck: 'false' }),
    editWarn: h('div', { class: 'error' }),
    editSave: null,
    editing: null, // { id, name }
    // removal impact, per slot name
    impactOpen: new Set(),
    impactMore: new Set(),
    impactCache: new Map(),
  };

  ui.left.append(ui.setBar, ui.grid, h('h4', { class: 'items-subhead', text: 'Unequipped items' }), ui.unequipped);

  const compareBtn = h('button', { text: 'Compare', onclick: () => compareRaw() });
  const equipBtn = h('button', { text: 'Equip', onclick: () => equipRaw() });
  const addCard = h('div', { class: 'card' },
    h('h4', { text: 'Add / compare item' }),
    ui.paste,
    h('div', { class: 'row items-actions' }, h('span', { class: 'muted', text: 'Slot' }), ui.slotSelect, compareBtn, equipBtn));

  ui.search.addEventListener('input', () => {
    clearTimeout(ui.searchTimer);
    ui.searchTimer = setTimeout(runSearch, 200);
  });
  const searchCard = h('div', { class: 'card' }, h('h4', { text: 'Uniques' }), ui.search, ui.results);

  ui.editSave = h('button', { text: 'Save', onclick: saveEdit });
  ui.editor.append(ui.editTitle, ui.editText, ui.editWarn,
    h('div', { class: 'row items-actions' }, ui.editSave, h('button', { text: 'Cancel', onclick: closeEditor })));

  ui.right.append(ui.editor, addCard, ui.compareOut, searchCard);
  ui.root.append(ui.left, ui.right);
  el.replaceChildren(ui.root);
}

// ---------------------------------------------------------------- compare / equip

function selectedSlot() {
  return ui.slotSelect.value || undefined; // '' = auto
}

async function compareRaw() {
  const raw = ui.paste.value;
  if (!raw.trim()) { toast('Paste item text first', true); return; }
  const args = { raw, slot: selectedSlot() };
  await runCompare(args, () => act('equipItem', args));
}

async function equipRaw() {
  const raw = ui.paste.value;
  if (!raw.trim()) { toast('Paste item text first', true); return; }
  if (await act('equipItem', { raw, slot: selectedSlot() }) !== undefined) clearCompare();
}

async function compareUnique(u, variant) {
  const args = { name: u.name, slot: selectedSlot(), variant };
  await runCompare(args, () => act('equipUnique', args), u);
}

async function runCompare(args, equip, unique) {
  let res;
  try {
    res = await api('compareItem', args);
  } catch (e) {
    ui.compareOut.replaceChildren(h('div', { class: 'card error', text: e.message }));
    ui.lastCompare = null;
    return;
  }
  ui.lastCompare = { args, rev: lastState?.rev, equip, unique, res };
  renderCompare();
}

function clearCompare() {
  ui.lastCompare = null;
  ui.compareOut.replaceChildren();
}

function renderCompare() {
  const c = ui.lastCompare;
  if (!c) return;
  c.renderedRev = lastState?.rev;
  const { res, unique } = c;
  const head = h('h4', {}, h('span', { class: `rarity-${res.item.rarity}`, text: res.item.name }));
  const tools = h('div', { class: 'row items-actions' });
  if (unique && unique.variants && unique.variants.length) {
    const sel = h('select', { title: 'Variant', onchange: (e) => compareUnique(unique, Number(e.target.value)) },
      unique.variants.map((v, i) => h('option', { value: i + 1, text: v })));
    sel.value = String(c.args.variant || unique.variants.length); // PoB defaults to the last (current) variant
    tools.append(sel);
  }
  tools.append(h('button', {
    text: c.args.slot ? `Equip in ${c.args.slot}` : 'Equip',
    onclick: async () => { if (await c.equip() !== undefined) clearCompare(); },
  }));
  if (lastState && c.rev !== lastState.rev) {
    tools.append(h('span', { class: 'muted', text: 'Build changed since this comparison' }),
      h('button', { text: 'Recompare', onclick: () => runCompare(c.args, c.equip, c.unique) }));
  }
  const blocks = res.compares.map((cmp) => {
    const title = `${cmp.slot}${cmp.replacing ? ` (replacing ${cmp.replacing})` : ' (empty)'}`;
    const rows = [];
    const addRows = (list, prefix) => {
      for (const d of list) {
        rows.push(h('tr', { class: d.better ? 'up' : 'down' },
          h('td', { text: prefix + d.label }),
          h('td', { class: 'num', text: `${fmtStat(d.before, d.fmt)} → ${fmtStat(d.after, d.fmt)}` }),
          h('td', { class: 'num', text: fmtStat(d.diff, d.fmt, true) + (typeof d.pct === 'number' ? ` (${d.pct > 0 ? '+' : ''}${d.pct.toFixed(1)}%)` : '') })));
      }
    };
    if (cmp.minion) addRows(cmp.minion, 'Minion ');
    addRows(cmp.diffs, '');
    return h('div', { class: 'items-cmp-slot' },
      h('div', { class: 'muted', text: title }),
      rows.length ? h('table', {}, h('tbody', {}, rows)) : h('div', { class: 'muted', text: 'No stat changes' }));
  });
  ui.compareOut.replaceChildren(h('div', { class: 'card' }, head, tools, blocks));
}

// ---------------------------------------------------------------- unique search

async function runSearch() {
  const q = ui.search.value.trim();
  const seq = ++ui.searchSeq;
  if (!q) { ui.results.replaceChildren(); return; }
  let list;
  try { list = await api('searchUniques', { q, limit: 25 }); } catch (e) { toast(`searchUniques: ${e.message}`, true); return; }
  if (seq !== ui.searchSeq) return; // a newer search is in flight
  if (!list.length) { ui.results.replaceChildren(h('div', { class: 'muted', text: 'No matches' })); return; }
  ui.results.replaceChildren(...list.map((u) => h('div', {
    class: 'items-result', title: 'Compare against equipped items',
    onclick: () => compareUnique(u, undefined),
  },
  h('span', { class: 'rarity-UNIQUE', text: u.title || u.name }),
  h('span', { class: 'muted', text: ` ${u.base} · ${u.slots.length ? u.slots.join(', ') : 'no usable slot'}` }))));
}

// ---------------------------------------------------------------- editor

async function openEditor(item) {
  let r;
  try { r = await api('itemRaw', { id: item.id }); } catch (e) { toast(`itemRaw: ${e.message}`, true); return; }
  ui.editing = { id: item.id, name: item.name };
  ui.editTitle.textContent = `Edit ${item.name}`;
  ui.editText.value = r.raw;
  ui.editWarn.textContent = '';
  ui.editSave.disabled = false;
  ui.editor.hidden = false;
  ui.right.scrollTop = 0;
  ui.editText.focus();
}

function closeEditor() {
  ui.editing = null;
  ui.editor.hidden = true;
}

async function saveEdit() {
  if (!ui.editing) return;
  try {
    await api('replaceItem', { id: ui.editing.id, raw: ui.editText.value }); // no result when nothing changed
    closeEditor();
  } catch (e) {
    toast(`replaceItem: ${e.message}`, true);
  }
}

// Ids are reused after a delete, so a late Save could hit a different item: block it.
function checkEditor(itemsById) {
  if (!ui.editing) return;
  const cur = itemsById.get(ui.editing.id);
  if (!cur || cur.name !== ui.editing.name) {
    ui.editWarn.textContent = 'This item was changed or removed since you started editing. Cancel and reopen to edit it.';
    ui.editSave.disabled = true;
  }
}

// ---------------------------------------------------------------- per-render parts

function renderSetBar(st) {
  const set2 = st.useSecondWeaponSet;
  const kids = [
    h('span', { class: 'muted', text: 'Weapon set' }),
    h('button', { class: set2 ? '' : 'active', text: 'I', onclick: () => act('setWeaponSwap', { useSecond: false }) }),
    h('button', { class: set2 ? 'active' : '', text: 'II', onclick: () => act('setWeaponSwap', { useSecond: true }) }),
  ];
  if (st.weaponSet !== (set2 ? 2 : 1)) {
    kids.push(h('span', { class: 'muted', text: `(main skill uses set ${st.weaponSet === 2 ? 'II' : 'I'})` }));
  }
  ui.setBar.replaceChildren(...kids);
}

function slotCard(s) {
  const it = s.item;
  const head = h('div', { class: 'items-slot-head' }, h('span', { class: 'items-slot-label', text: slotLabel(s) }));
  const card = h('div', { class: `items-slot${s.inactive ? ' disabled' : ''}`, title: s.inactive ? 'Slot is not active (item has no effect)' : null,
    'data-slot': s.slot, 'data-item-id': it ? it.id : null }, head);
  if (!it) {
    card.append(h('div', { class: 'muted', text: 'Empty' }));
    return card;
  }
  const open = ui.impactOpen.has(s.slot);
  const toggle = (set) => { if (set.has(s.slot)) set.delete(s.slot); else set.add(s.slot); card.replaceWith(slotCard(s)); };
  head.append(h('span', { class: 'items-slot-btns' },
    h('button', { text: 'Impact', class: open ? 'active' : null, title: 'What the build loses if this item is removed',
      onclick: () => toggle(ui.impactOpen) }),
    h('button', { text: 'Edit', title: 'Edit item text', onclick: () => openEditor(it) }),
    h('button', { text: 'Unequip', onclick: () => act('unequip', { slot: s.slot }) }),
    h('button', { text: 'Delete', title: 'Remove the item from the build', onclick: () => act('deleteItem', { id: it.id }) })));
  // Header and separator art per rarity come from PoB's src/Assets (items.css).
  card.append(h('div', { class: `items-header hdr-${it.rarity}` },
    h('div', { class: `items-name rarity-${it.rarity}`, text: it.title || it.name }),
    it.title ? h('div', { class: 'muted items-base', text: it.baseName }) : null));
  if (open) {
    card.append(impactBox(ui.impactCache, `${s.slot}|${it.id}|${it.name}`, lastState.rev, () => api('removalImpact', { slot: s.slot }),
      ui.impactMore.has(s.slot), () => toggle(ui.impactMore)));
  }
  if (it.lines.length) card.append(h('div', { class: `items-sep sep-${it.rarity}` }), h('div', { class: 'items-mods' }, it.lines.map(modLineEl)));
  return card;
}

function renderUnequipped(st) {
  if (!st.unequipped.length) {
    ui.unequipped.replaceChildren(h('div', { class: 'muted', text: 'None' }));
    return;
  }
  ui.unequipped.replaceChildren(...st.unequipped.map((it) => {
    const sel = h('select', {
      title: 'Equip into slot',
      onchange: (e) => {
        const slot = e.target.value;
        e.target.value = '';
        if (slot) act('equipExisting', { id: it.id, slot });
      },
    }, h('option', { value: '', text: 'Equip to…' }), st.slots.map((s) => h('option', { value: s.slot, text: slotLabel(s) })));
    return h('div', { class: 'items-unequipped-row', 'data-item-id': it.id },
      h('span', { class: `rarity-${it.rarity} grow`, text: it.name }),
      h('span', { class: 'muted', text: it.type }),
      sel,
      h('button', { text: 'Edit', onclick: () => openEditor(it) }),
      h('button', { text: 'Delete', onclick: () => act('deleteItem', { id: it.id }) }));
  }));
}

// Rebuild the slot dropdown only when the slot list changes, so an open dropdown isn't closed by a refresh.
function renderSlotSelect(st) {
  const key = st.slots.map((s) => s.slot).join('|');
  if (key === ui.slotKey) return;
  const prev = ui.slotSelect.value;
  ui.slotSelect.replaceChildren(h('option', { value: '', text: 'Auto' }),
    ...st.slots.map((s) => h('option', { value: s.slot, text: slotLabel(s) })));
  ui.slotSelect.value = st.slots.some((s) => s.slot === prev) ? prev : '';
  ui.slotKey = key;
}

// ---------------------------------------------------------------- entry

export function renderItems(el, state) {
  const st = state.items;
  if (!st) {
    el.replaceChildren(h('div', { class: 'error', text: state.itemsError || 'Items state unavailable' }));
    ui = null;
    return;
  }
  if (!ui || !el.contains(ui.root)) buildSkeleton(el);
  lastState = state;

  pruneImpactCache(ui.impactCache, state.rev);
  const scroll = [el.scrollTop, ui.left.scrollTop];
  renderSetBar(st);
  ui.grid.replaceChildren(...st.slots.map(slotCard));
  renderUnequipped(st);
  renderSlotSelect(st);
  [el.scrollTop, ui.left.scrollTop] = scroll;

  const byId = new Map();
  for (const s of st.slots) if (s.item) byId.set(s.item.id, s.item);
  for (const it of st.unequipped) byId.set(it.id, it);
  checkEditor(byId);
  if (ui.lastCompare && ui.lastCompare.renderedRev !== state.rev) renderCompare();
}

// Focus contract (app.js): {kind:'item', id} or {kind:'slot', slot} -> scroll to the card / unequipped row and flash it.
window.addEventListener('pob:focused', (e) => {
  const d = e.detail || {};
  if (!ui || (d.kind !== 'item' && d.kind !== 'slot')) return;
  const els = [...ui.left.querySelectorAll(d.kind === 'item' ? '[data-item-id]' : '[data-slot]')];
  const want = String(d.kind === 'item' ? d.id : d.slot).toLowerCase();
  const el = els.find((n) => (d.kind === 'item' ? n.dataset.itemId : n.dataset.slot).toLowerCase() === want);
  if (el) flashEl(el, 'items-flash');
});
