// Config tab: PoB configuration options and custom modifier blocks.
// Panels re-render on every state refresh, so DOM nodes here are created once and then patched
// in place (keyed by option idx): a focused input is never replaced, and filter/scroll survive.
import { h, api, act, toast } from './app.js';

const ui = {
  root: null,
  filter: null,
  showAll: null,
  count: null,
  customBox: null,
  sectionsBox: null,
  all: false,
  rev: -1, // state.rev at the last render
  boot: null, // state.bootId ?? '' at the last render; null before the first one
  stateKey: '', // `${boot}:${rev}`: rev alone is reused after a daemon restart
  restarts: 0, // bumped on a daemon restart so replies to requests sent before it are dropped
  data: null, // last configOptions reply
  dataKey: '', // `${stateKey}:${all}` of ui.data
  pendingKey: '', // key of the request in flight
  renderedSig: '',
  cards: new Map(), // section name -> card element
  rows: new Map(), // option idx -> row entry
  blocks: [], // custom modifier block entries
};

export function renderConfig(el, state) {
  if (!ui.root || ui.root.parentNode !== el) buildSkeleton(el);
  const boot = state.bootId ?? '';
  // Daemon restarted (new bootId, or rev went down): forget the reply and any request keyed by the old revisions.
  if (ui.boot !== null && (boot !== ui.boot || state.rev < ui.rev)) { ui.dataKey = ''; ui.pendingKey = ''; ui.restarts++; }
  ui.boot = boot;
  ui.rev = state.rev;
  ui.stateKey = `${boot}:${state.rev}`;
  const key = `${ui.stateKey}:${ui.all}`;
  if (key !== ui.dataKey && key !== ui.pendingKey) load(key);
  renderOptions();
  renderCustomMods(state.config);
}

function buildSkeleton(el) {
  ui.filter = h('input', { type: 'search', placeholder: 'Filter options…', oninput: renderOptions });
  ui.showAll = h('input', {
    type: 'checkbox',
    onchange: () => {
      ui.all = ui.showAll.checked;
      load(`${ui.stateKey}:${ui.all}`);
    },
  });
  ui.count = h('span', { class: 'muted' });
  ui.customBox = h('div', { class: 'cfg-custom' });
  ui.sectionsBox = h('div', { class: 'cfg-sections' });
  ui.root = h('div', { class: 'cfg' },
    h('div', { class: 'cfg-toolbar row' },
      ui.filter,
      h('label', { title: 'Also list options whose conditions are not met by this build' }, ui.showAll, ' Show all'),
      ui.count),
    ui.customBox,
    ui.sectionsBox);
  el.replaceChildren(ui.root);
  ui.renderedSig = '';
}

async function load(key) {
  ui.pendingKey = key;
  const restarts = ui.restarts;
  let data;
  try {
    data = await api('configOptions', { all: ui.all });
  } catch (e) {
    if (ui.pendingKey === key && ui.restarts === restarts) { ui.pendingKey = ''; toast(`configOptions: ${e.message}`, true); }
    return;
  }
  if (ui.pendingKey !== key || ui.restarts !== restarts) return; // a newer request (or a daemon restart) superseded this one
  ui.pendingKey = '';
  ui.data = data;
  ui.dataKey = key;
  renderOptions();
  focusPending();
}

// ---------------------------------------------------------------- focus requests ('pob:focused' {kind:'config', var})
let focusVar = null; // option to reveal once its row is loaded

window.addEventListener('pob:focused', (e) => {
  if (e.detail?.kind !== 'config' || !e.detail.var) return;
  focusVar = String(e.detail.var);
  focusPending();
});

// Make the option visible (filter, Show all), scroll to it, focus its control and flash the row.
// Called again after every load until the option is found.
function focusPending() {
  if (!focusVar || !ui.root || !ui.data) return;
  let row = null;
  for (const sec of ui.data.sections) {
    row = sec.rows.find((r) => r.var === focusVar);
    if (row) break;
  }
  if (!row) {
    if (ui.pendingKey) return; // the list is being reloaded; retry when it arrives
    if (ui.all) { toast(`Unknown config option ${focusVar}`, true); focusVar = null; return; }
    // Hidden because its condition isn't met by the build: list everything.
    ui.all = true;
    ui.showAll.checked = true;
    load(`${ui.stateKey}:true`);
    return;
  }
  focusVar = null;
  const q = ui.filter.value.trim().toLowerCase();
  if (q && !row.label.toLowerCase().includes(q) && !row.var.toLowerCase().includes(q)) {
    ui.filter.value = '';
    renderOptions();
  }
  const entry = ui.rows.get(row.idx);
  if (!entry || !entry.el.isConnected) return;
  entry.el.scrollIntoView({ block: 'center' }); // centred so the sticky toolbar can't cover it // verify this
  entry.control.focus({ preventScroll: true });
  entry.el.classList.remove('cfg-flash');
  void entry.el.offsetWidth; // restart the animation
  entry.el.classList.add('cfg-flash');
  entry.el.addEventListener('animationend', () => entry.el.classList.remove('cfg-flash'), { once: true });
}

// ---------------------------------------------------------------- options
function isNonDefault(r) {
  return r.value !== undefined && r.value !== null && r.value !== r.default;
}

function renderOptions() {
  if (!ui.root) return;
  if (!ui.data) {
    if (!ui.sectionsBox.firstChild) ui.sectionsBox.append(h('div', { class: 'muted', text: 'Loading options…' }));
    return;
  }
  const q = ui.filter.value.trim().toLowerCase();
  const sig = `${ui.dataKey}|${q}`;
  if (sig === ui.renderedSig) return;
  ui.renderedSig = sig;

  const cards = [];
  let inputs = 0;
  let total = 0;
  for (const sec of ui.data.sections) {
    const nodes = [];
    for (const r of sec.rows) {
      if (r.var) total++;
      if (q && !r.label.toLowerCase().includes(q) && !(r.var && r.var.toLowerCase().includes(q))) continue;
      if (r.var) inputs++;
      nodes.push(rowFor(r));
    }
    if (!nodes.some((n) => n.classList.contains('cfg-row'))) continue; // only subheadings left
    let card = ui.cards.get(sec.name);
    if (!card) {
      card = h('section', { class: 'card cfg-section' }, h('h4', { text: sec.name }), h('div', { class: 'cfg-body' }));
      ui.cards.set(sec.name, card);
    }
    setChildren(card.lastChild, nodes);
    cards.push(card);
  }
  setChildren(ui.sectionsBox, cards);
  if (!cards.length) ui.sectionsBox.append(h('div', { class: 'muted', text: q ? 'No options match the filter.' : 'No options.' }));
  ui.count.textContent = q ? `${inputs} of ${total} options` : `${total} options`;
}

// Make parent's element children exactly `nodes` without detaching nodes that stay
// (detaching a focused input would drop its focus).
function setChildren(parent, nodes) {
  const keep = new Set(nodes);
  for (const c of [...parent.children]) if (!keep.has(c)) c.remove();
  nodes.forEach((n, i) => {
    if (parent.children[i] !== n) parent.insertBefore(n, parent.children[i] || null);
  });
}

function rowFor(r) {
  let entry = ui.rows.get(r.idx);
  if (!entry || entry.type !== r.type) {
    entry = r.var ? createInputRow(r) : { el: h('div', { class: 'cfg-sub' }) };
    entry.type = r.type;
    ui.rows.set(r.idx, entry);
  }
  entry.row = r;
  if (r.var) updateInputRow(entry, r);
  else {
    entry.el.textContent = r.label;
    entry.el.classList.toggle('cfg-dim', !r.shown);
  }
  return entry.el;
}

function createInputRow(r) {
  const entry = { pending: null, synced: '' };
  const id = `cfg-opt-${r.idx}`;
  let control;
  if (r.type === 'check') {
    control = h('input', {
      type: 'checkbox', id,
      onchange: () => setOption(entry, control.checked),
    });
  } else if (r.type === 'list') {
    control = h('select', {
      id,
      onchange: () => {
        const item = entry.row.list[control.selectedIndex];
        if (item) setOption(entry, item.val);
      },
    }, r.list.map((item) => h('option', { text: item.label })));
  } else {
    control = h('input', {
      type: 'number', id,
      step: r.type === 'float' ? 'any' : '1',
      min: r.type === 'count' || r.type === 'float' ? '0' : undefined,
      onchange: () => commitNumber(entry),
      // Browsers differ on whether Enter fires 'change' on number inputs; commitNumber dedupes. // verify this
      onkeydown: (e) => { if (e.key === 'Enter') commitNumber(entry); },
    });
  }
  const reset = h('button', {
    class: 'cfg-reset', type: 'button', text: '×', title: 'Reset to default',
    onclick: () => act('resetConfig', { var: entry.row.var }),
  });
  entry.label = h('label', { for: id, class: 'cfg-label' });
  entry.control = control;
  entry.reset = reset;
  entry.el = h('div', { class: 'cfg-row' }, entry.label, h('span', { class: 'cfg-ctl' }, control, reset));
  return entry;
}

async function commitNumber(entry) {
  const input = entry.control;
  if (input.validity.badInput) { toast(`${entry.row.label} needs a number`, true); return; }
  const raw = input.value.trim();
  const current = entry.row.value === undefined || entry.row.value === null ? '' : String(entry.row.value);
  if (raw === current || raw === entry.pending) return; // unchanged, or Enter and change both fired
  entry.pending = raw;
  try {
    await setOption(entry, raw === '' ? null : Number(raw));
  } finally {
    entry.pending = null;
  }
}

// On failure put the control back to the server's value (no state refresh follows an error).
async function setOption(entry, value) {
  try {
    await api('setConfig', { var: entry.row.var, value });
  } catch (e) {
    toast(`setConfig: ${e.message}`, true);
    updateInputRow(entry, entry.row);
  }
}

function updateInputRow(entry, r) {
  entry.label.textContent = r.label;
  const tips = [];
  if (r.tooltip) tips.push(r.tooltip);
  if (r.invalid) tips.push('This option is set, but its condition is not met by the build, so it has no effect.');
  tips.push(`(${r.var})`);
  entry.el.title = tips.join('\n\n');
  entry.el.classList.toggle('cfg-invalid', !!r.invalid);
  entry.el.classList.toggle('cfg-dim', !r.shown && !r.invalid);
  const changed = isNonDefault(r);
  entry.el.classList.toggle('cfg-changed', changed);
  entry.reset.hidden = !changed;

  const c = entry.control;
  if (r.type === 'check') {
    c.checked = !!r.value;
  } else if (r.type === 'list') {
    const want = r.value === undefined || r.value === null ? r.default : r.value;
    let i = r.list.findIndex((item) => item.val === want);
    if (i < 0) i = r.list.findIndex((item) => String(item.val) === String(want));
    c.selectedIndex = Math.max(i, 0);
  } else {
    // Keep an uncommitted edit: the box is focused and differs from what the server last sent.
    const v = r.value === undefined || r.value === null ? '' : String(r.value);
    const editing = document.activeElement === c && c.value !== entry.synced;
    if (!editing) c.value = v;
    entry.synced = v;
    const ph = r.placeholder ?? r.default;
    c.placeholder = ph === undefined || ph === null || ph === 0 ? '' : String(ph);
  }
}

// ---------------------------------------------------------------- custom modifiers
function renderCustomMods(cfg) {
  if (!ui.root) return;
  const blocks = cfg ? cfg.customMods : [];
  blocks.forEach((b, i) => {
    let entry = ui.blocks[i];
    if (!entry) {
      entry = createBlock(i);
      ui.blocks[i] = entry;
    }
    updateBlock(entry, b, blocks.length);
  });
  ui.blocks.length = blocks.length;
  setChildren(ui.customBox, ui.blocks.map((e) => e.el));
}

function createBlock(i) {
  const entry = { serverText: null, dirty: false };
  entry.textarea = h('textarea', {
    rows: 5, spellcheck: 'false',
    placeholder: 'One modifier per line, e.g.\n+500 to maximum Life\n30% increased Lightning Damage',
    onkeydown: (e) => { if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) { e.preventDefault(); apply(); } },
    oninput: () => {
      entry.dirty = entry.textarea.value !== entry.serverText;
      entry.el.classList.toggle('cfg-dirty', entry.dirty);
    },
  });
  const apply = () => act('setCustomMods', { text: entry.textarea.value, block: i + 1 });
  entry.title = h('span');
  entry.problems = h('ul', { class: 'cfg-problems' });
  entry.el = h('section', { class: 'card' },
    h('h4', {}, entry.title, h('button', { type: 'button', text: 'Apply', title: 'Apply (Ctrl+Enter)', onclick: apply })),
    entry.textarea,
    entry.problems);
  return entry;
}

function updateBlock(entry, b, count) {
  entry.title.textContent = `Custom modifiers${count > 1 ? ` · ${b.title}` : ''}${b.enabled ? '' : ' (disabled)'}`;
  const ta = entry.textarea;
  if (!entry.dirty) ta.value = b.text; // never overwrite an unapplied draft
  entry.serverText = b.text;
  entry.dirty = ta.value !== b.text;
  entry.el.classList.toggle('cfg-dirty', entry.dirty);
  entry.problems.replaceChildren(...b.unsupported.map((line) =>
    h('li', { title: 'PoB does not recognise this line, so it is ignored' }, 'Not supported: ', h('code', { text: line }))));
  entry.problems.hidden = b.unsupported.length === 0;
}
