// Ctrl+K command palette: jump to anything in the build (passives, gems, items, uniques, config options, stats).
// Selecting a result dispatches window 'pob:focus' {kind, ...}; app.js switches tab and the panel highlights it.
// Result text comes from the build and game data, so it is only inserted as text.
import { h, api, act, refresh, showTab } from './app.js';

const KINDS = {
  node: { label: 'Passives', badge: 'P' },
  gem: { label: 'Gems in build', badge: 'G' },
  gemdb: { label: 'Add gem', badge: '+' },
  item: { label: 'Equipped items', badge: 'I' },
  unique: { label: 'Uniques', badge: 'U' },
  config: { label: 'Config', badge: 'C' },
  stat: { label: 'Stats', badge: 'S' },
};

const ui = {
  el: null, // overlay; built on first open
  input: null,
  list: null,
  results: [], // flat, in display order (grouped by kind)
  sel: 0,
  seq: 0, // request counter: replies for older requests are dropped
  shownQuery: null, // query the listed results belong to
  timer: null,
  busy: false, // an action (alloc, add gem) is running
  prevFocus: null,
};

function isOpen() { return !!ui.el && !ui.el.hidden; }

function isTyping(el) {
  return !!el && (el.isContentEditable || ['INPUT', 'TEXTAREA', 'SELECT'].includes(el.tagName));
}

document.addEventListener('keydown', (e) => {
  if (document.querySelector('dialog[open]')) return; // a modal dialog owns the keyboard
  if ((e.ctrlKey || e.metaKey) && !e.altKey && !e.shiftKey && e.key.toLowerCase() === 'k') {
    e.preventDefault(); // Ctrl+K is the web-search shortcut in Firefox/Chrome; assumed overridable by pages. // verify this
    if (isOpen()) close(); else open();
  } else if (e.key === '/' && !e.ctrlKey && !e.metaKey && !e.altKey && !isOpen() && !isTyping(document.activeElement)) {
    e.preventDefault();
    open();
  }
});

function buildOverlay() {
  ui.input = h('input', {
    type: 'text', class: 'pal-input', spellcheck: 'false', autocomplete: 'off', 'aria-label': 'Search the build',
    placeholder: 'Jump to a passive, gem, item, unique, config option or stat…',
    oninput: () => { clearTimeout(ui.timer); ui.timer = setTimeout(search, 80); },
  });
  ui.list = h('div', { class: 'pal-list', role: 'listbox' });
  const box = h('div', {
    class: 'pal-box', role: 'dialog', 'aria-label': 'Command palette', onkeydown: onKey,
    onmousedown: (e) => { if (e.target !== ui.input) e.preventDefault(); }, // clicks keep focus in the input
  },
    ui.input,
    ui.list,
    h('div', { class: 'pal-hint' },
      h('span', { text: '↑↓ select' }), h('span', { text: 'Enter open' }),
      h('span', { text: 'Shift+Enter allocate/refund passive' }), h('span', { text: 'Esc close' })));
  ui.el = h('div', { class: 'pal-overlay', hidden: true, onmousedown: (e) => { if (e.target === ui.el) close(); } }, box);
  document.body.append(ui.el);
}

function open() {
  if (!ui.el) buildOverlay();
  ui.prevFocus = document.activeElement;
  ui.el.hidden = false;
  ui.input.focus();
  ui.input.select(); // keep the last query, ready to be typed over
  search();
}

function close(restoreFocus = true) {
  if (!isOpen()) return;
  ui.el.hidden = true;
  clearTimeout(ui.timer);
  ui.seq++; // drop replies still in flight
  ui.shownQuery = null;
  if (restoreFocus && ui.prevFocus && ui.prevFocus.isConnected && ui.prevFocus.focus) ui.prevFocus.focus();
  ui.prevFocus = null;
}

// keepKey: re-select this result after the refresh (used after allocating from the palette).
async function search(keepKey) {
  clearTimeout(ui.timer);
  const seq = ++ui.seq;
  const q = ui.input.value;
  let res;
  try {
    res = await api('search', { q, limit: 40 });
  } catch (e) {
    if (seq === ui.seq) { ui.results = []; ui.shownQuery = q; renderList(e.message); }
    return;
  }
  if (seq !== ui.seq) return; // superseded by a newer query, or the palette was closed
  ui.results = groupByKind(res.results);
  ui.shownQuery = q;
  const kept = keepKey ? ui.results.findIndex((r) => resultKey(r) === keepKey) : -1;
  ui.sel = kept >= 0 ? kept : 0;
  renderList();
}

// Results arrive ranked; show them grouped by kind, groups ordered by their best result.
function groupByKind(results) {
  const groups = new Map();
  for (const r of results) {
    if (!groups.has(r.kind)) groups.set(r.kind, []);
    groups.get(r.kind).push(r);
  }
  return [...groups.values()].flat();
}

function resultKey(r) {
  return `${r.kind}:${r.id ?? r.var ?? r.key ?? r.gemId ?? r.name ?? `${r.group}/${r.gem}`}`;
}

// ---------------------------------------------------------------- rendering
function renderList(error) {
  const rows = [];
  if (error) rows.push(h('div', { class: 'pal-empty error', text: error }));
  else if (!ui.results.length) rows.push(h('div', { class: 'pal-empty muted', text: ui.shownQuery.trim() ? 'No matches' : 'Type to search' }));
  let kind = null;
  ui.results.forEach((r, i) => {
    if (r.kind !== kind) {
      kind = r.kind;
      rows.push(h('div', { class: 'pal-group', text: KINDS[kind]?.label || kind }));
    }
    rows.push(resultRow(r, i));
  });
  ui.list.replaceChildren(...rows);
  ui.list.scrollTop = 0;
  highlight();
}

function resultRow(r, i) {
  const rarity = r.kind === 'unique' ? 'UNIQUE' : r.rarity;
  return h('div', {
    class: `pal-row pal-${r.kind}${r.alloc ? ' pal-alloc' : ''}`, role: 'option',
    onmousemove: () => { if (ui.sel !== i) { ui.sel = i; highlight(); } },
    onclick: (e) => choose(r, e.shiftKey),
  },
  h('span', { class: 'pal-badge', text: KINDS[r.kind]?.badge || '?' }),
  h('span', { class: 'pal-main' },
    h('span', { class: `pal-label${rarity ? ` rarity-${rarity}` : ''}`, text: r.label }),
    r.detail ? h('span', { class: 'pal-detail', text: r.detail }) : null),
  h('span', { class: 'pal-meta', text: metaText(r) }));
}

function metaText(r) {
  const parts = [];
  if (r.kind === 'node') {
    if (r.type !== 'Passive') parts.push(r.type);
    if (r.otherAsc) parts.push(r.asc);
    if (r.alloc) parts.push('allocated');
    else if (r.unreachable) parts.push('unreachable');
    else if (r.pathDist != null) parts.push(`${r.pathDist} pt${r.pathDist === 1 ? '' : 's'}`);
    if (r.more) parts.push(`+${r.more} similar`);
  } else if (r.kind === 'gem') {
    if (r.main) parts.push('main skill');
    else if (r.support) parts.push('support');
  } else if (r.kind === 'gemdb') {
    parts.push('add as new group');
  } else if (r.kind === 'unique') {
    if (r.slot) parts.push(r.slot);
  } else if (r.kind === 'config') {
    if (r.changed) parts.push('changed');
  } else if (r.kind === 'stat') {
    if (r.minion) parts.push('minion');
  }
  return parts.join(' · ');
}

function highlight() {
  const rows = ui.list.querySelectorAll('.pal-row');
  rows.forEach((el, i) => el.classList.toggle('sel', i === ui.sel));
  rows[ui.sel]?.scrollIntoView({ block: 'nearest' });
}

// ---------------------------------------------------------------- keys and actions
async function onKey(e) {
  if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
    e.preventDefault();
    const n = ui.results.length;
    if (n) { ui.sel = (ui.sel + (e.key === 'ArrowDown' ? 1 : -1) + n) % n; highlight(); }
  } else if (e.key === 'Enter') {
    e.preventDefault();
    const shift = e.shiftKey;
    if (ui.input.value !== ui.shownQuery) await search(); // Enter before the debounced search ran
    if (!isOpen() || ui.input.value !== ui.shownQuery) return; // closed, or typed on while it ran
    const r = ui.results[ui.sel];
    if (r) choose(r, shift);
  } else if (e.key === 'Escape') {
    e.preventDefault();
    e.stopPropagation();
    close();
  } else if (e.key === 'Tab') {
    e.preventDefault(); // keep focus in the palette
  }
}

function jump(detail) {
  close(false); // the target panel takes focus
  window.dispatchEvent(new CustomEvent('pob:focus', { detail }));
}

async function choose(r, shift) {
  if (ui.busy) return;
  switch (r.kind) {
    case 'node':
      if (!shift) return jump({ kind: 'node', id: r.id });
      ui.busy = true;
      try {
        await act(r.alloc ? 'deallocNode' : 'allocNode', { id: r.id });
      } finally {
        ui.busy = false;
      }
      if (isOpen()) search(resultKey(r)); // stay open with fresh allocation state
      return undefined;
    case 'gem':
      return jump({ kind: 'gem', group: r.group, gem: r.gem });
    case 'gemdb': {
      if (!confirm(`Add ${r.name} as a new skill group?`)) { ui.input.focus(); return undefined; }
      ui.busy = true;
      let res;
      try {
        res = await act('addGroup', { gems: [r.gemId] });
      } finally {
        ui.busy = false;
      }
      if (!res) { ui.input.focus(); return undefined; }
      await refresh(); // the reply can beat the change event; the skills tab must have the new group to focus it
      jump({ kind: 'group', group: res.group });
      return undefined;
    }
    case 'item':
      return jump({ kind: 'item', id: r.id, slot: r.slot });
    case 'unique':
      // No item panel target for a unique itself: open the slot it would go in (unique: name for the panel's use).
      if (r.slot) return jump({ kind: 'slot', slot: r.slot, unique: r.name });
      close(false);
      showTab('items');
      return undefined;
    case 'config':
      return jump({ kind: 'config', var: r.var });
    case 'stat':
      close();
      flashStat(r.key);
      return undefined;
    default:
      return undefined;
  }
}

// The sidebar (rendered by app.js) puts each stat row's key in its title.
function flashStat(key) {
  const el = [...document.querySelectorAll('#stats .line')].find((line) => line.title === key);
  if (!el) return;
  el.scrollIntoView({ block: 'nearest' });
  el.classList.remove('pal-flash');
  void el.offsetWidth; // restart the animation
  el.classList.add('pal-flash');
  el.addEventListener('animationend', () => el.classList.remove('pal-flash'), { once: true });
}
