// Skills tab: socket groups, gems, gem autocomplete and paste-a-group.
// The whole tab is rebuilt on every state refresh, so UI state that must survive a rebuild
// (focus/caret, uncommitted text, open autocomplete, paste box) lives in `ui` or is carried over in renderSkills.
import { h, api, act, refresh } from './app.js';

const WEAPON_SETS = ['Both', 'Set 1', 'Set 2'];

const ui = {
  pasteOpen: false,
  pasteText: '',
  pasteError: '',
  // Autocomplete: only one picker can be open; `key` is its input's data-key.
  ac: { key: null, results: [], sel: -1, seq: 0, timer: null, els: null },
};
let rendering = false;

export function renderSkills(el, state) {
  const focused = captureFocus(el);
  const scroll = el.scrollTop;
  rendering = true;
  el.replaceChildren(...build(state));
  rendering = false;
  restoreFocus(el, focused);
  el.scrollTop = scroll;
  drawAcList();
}

function build(state) {
  const sk = state.skills;
  if (!sk) return [h('p', { class: 'error', text: state.skillsError || 'Skills unavailable' })];
  const out = [];
  if (sk.warnings.length) out.push(h('div', { class: 'sk-warnings' }, sk.warnings.map((w) => h('div', { text: w }))));
  if (!sk.groups.length) out.push(h('p', { class: 'muted', text: 'No skill groups yet. Add one below.' }));
  for (const g of sk.groups) out.push(groupCard(g));
  out.push(newGroupCard());
  return out;
}

// ---------------------------------------------------------------- group card
function groupCard(g) {
  const k = `g${g.index}`;
  const label = editInput(`${k}.label`, g.label, { class: 'sk-label', placeholder: g.displayLabel, title: 'Group label (blank = gem names)' },
    (text) => resyncOnNoChange(act('setGroup', { group: g.index, label: text })));

  const weaponSet = h('select', {
    title: g.weaponSetLocked ? 'Fixed by the item or Spirit reservation' : 'Weapon set',
    disabled: g.weaponSetLocked,
    onchange: (e) => resyncOnNoChange(act('setGroup', { group: g.index, weaponSet: e.target.value })),
  }, WEAPON_SETS.map((s) => h('option', { value: s, text: s, selected: s === g.weaponSet })));

  const header = h('div', { class: 'row sk-head' },
    label,
    checkbox('Enabled', g.enabled, (v) => act('setGroup', { group: g.index, enabled: v })),
    checkbox('Full DPS', g.includeInFullDPS, (v) => act('setGroup', { group: g.index, includeInFullDPS: v })),
    weaponSet,
    g.isMain
      ? h('span', { class: 'sk-main', text: 'Main', title: 'Main skill group' })
      : h('button', { text: 'Set main', onclick: () => act('setMainSkill', { group: g.index }) }),
    h('button', {
      class: 'sk-del', text: 'Delete', disabled: g.generated,
      title: g.generated ? `Granted by ${g.source}; cannot be deleted` : 'Delete this group',
      onclick: () => act('removeGroup', { group: g.index }),
    }));

  const info = [];
  if (g.generated) info.push(h('span', { class: 'sk-badge', text: `Granted by ${g.source}` }));
  const skills = g.activeSkills.join(', ');
  if (skills && skills !== g.displayLabel) info.push(h('span', { class: 'muted', text: `Skills: ${skills}` }));

  return h('div', { class: `card sk-group${g.enabled ? '' : ' sk-off'}${g.isMain ? ' sk-is-main' : ''}` },
    header,
    info.length ? h('div', { class: 'row sk-info' }, info) : null,
    gemTable(g),
    h('div', { class: 'sk-add' },
      gemPicker(`${k}.add`, 'Add gem…', undefined, (gem) => act('addGem', { group: g.index, ...gemRef(gem) }))));
}

function gemTable(g) {
  if (!g.gems.length) return h('p', { class: 'muted', text: 'No gems' });
  return h('table', { class: 'sk-gems' },
    h('thead', null, h('tr', null,
      h('th'), h('th', { text: 'Gem' }), h('th', { text: 'Level' }), h('th', { text: 'Quality' }),
      h('th', { text: 'On' }), h('th', { text: 'Count' }), h('th'))),
    h('tbody', null, g.gems.map((gem) => gemRow(g, gem))));
}

function gemRow(g, gem) {
  const k = `g${g.index}.gem${gem.index}`;
  const ref = { group: g.index, gem: gem.index };
  const extra = [];
  if (gem.support) extra.push(h('span', { class: 'sk-tag', text: 'support' }));
  if (gem.spirit) extra.push(h('span', { class: 'sk-tag', text: `${gem.spirit} spirit` }));
  if (gem.corrupted) extra.push(h('span', { class: 'sk-tag sk-corrupt', text: gem.corruptLevel ? `corrupted ${gem.corruptLevel > 0 ? '+' : ''}${gem.corruptLevel}` : 'corrupted' }));
  return h('tr', { class: `${gem.enabled ? '' : 'sk-gem-off'}${gem.support ? ' sk-support' : ''}` },
    h('td', null, h('span', { class: 'sk-dot', style: { backgroundColor: gem.color } })),
    h('td', { class: 'sk-name' },
      h('span', { text: gem.name, style: { color: gem.color } }), ...extra,
      gem.errMsg ? h('div', { class: 'error sk-err', text: gem.errMsg }) : null),
    h('td', null, numInput(`${k}.level`, gem.level, gem.locked, (v) => act('setGem', { ...ref, level: v }))),
    h('td', null, numInput(`${k}.quality`, gem.quality, gem.locked, (v) => act('setGem', { ...ref, quality: v }))),
    h('td', null, h('input', {
      type: 'checkbox', checked: gem.enabled, disabled: gem.locked, title: 'Enabled',
      onchange: (e) => resyncOnNoChange(act('setGem', { ...ref, enabled: e.target.checked })),
    })),
    h('td', null, gem.count > 1 ? numInput(`${k}.count`, gem.count, gem.locked, (v) => act('setGem', { ...ref, count: v })) : null),
    h('td', null, h('button', {
      class: 'sk-x', text: '×', disabled: gem.locked,
      title: gem.locked ? `Granted by ${g.source}` : 'Remove gem',
      onclick: () => act('removeGem', ref),
    })));
}

// ---------------------------------------------------------------- new group
function newGroupCard() {
  const ta = h('textarea', {
    rows: 5, 'data-key': 'paste', placeholder: 'Label: My Group\nWeapon Set: Both\nFireball 20/0  1\nFire Mastery 1/0  1',
    oninput: (e) => { ui.pasteText = e.target.value; },
  });
  ta.spellcheck = false;
  ta.value = ui.pasteText;
  const details = h('details', { open: ui.pasteOpen, ontoggle: (e) => { ui.pasteOpen = e.target.open; } },
    h('summary', { text: 'Paste skill group text (PoB copy format)' }),
    ta,
    ui.pasteError ? h('p', { class: 'error', text: ui.pasteError }) : null,
    h('button', { text: 'Add group', onclick: addPastedGroup }));
  return h('div', { class: 'card sk-new' },
    h('h4', { text: 'New skill group' }),
    gemPicker('new.gem', 'Active gem name…', false, (gem) => act('addGroup', { gems: [gemRef(gem)] })),
    details);
}

async function addPastedGroup() {
  const text = ui.pasteText.trim();
  if (!text) return;
  try {
    await api('addGroup', { text });
    ui.pasteText = '';
    ui.pasteError = '';
  } catch (e) {
    ui.pasteError = e.message;
  }
  refresh(); // the change event may already have re-rendered with the old text
}

// ---------------------------------------------------------------- inputs
function checkbox(text, checked, onToggle) {
  return h('label', { class: 'sk-check' },
    h('input', { type: 'checkbox', checked, onchange: (e) => resyncOnNoChange(onToggle(e.target.checked)) }),
    text);
}

// act() returns undefined both on error and when the daemon reports "nothing changed" (no change event follows),
// so re-render from the real state in either case.
async function resyncOnNoChange(promise) {
  if ((await promise) === undefined) refresh();
}

// Text input that commits on change, Enter or blur, and only if the user edited it. After a re-render the
// carried-over text is set by script, and browsers fire no `change` for that, so `change` alone would drop it.
function editInput(key, value, attrs, onCommit) {
  const input = h('input', {
    type: 'text', 'data-key': key, ...attrs,
    oninput: () => { input.dataset.dirty = '1'; },
    onchange: () => commitIfDirty(input, onCommit),
    onkeydown: (e) => { if (e.key === 'Enter') commitIfDirty(input, onCommit); },
    onblur: () => { if (!rendering && input.isConnected) commitIfDirty(input, onCommit); },
  });
  input.value = String(value);
  return input;
}

function commitIfDirty(input, onCommit) {
  if (input.dataset.dirty !== '1') return;
  delete input.dataset.dirty;
  onCommit(input.value);
}

// Not type=number: setSelectionRange throws on those, which would break caret restore.
function numInput(key, value, disabled, onCommit) {
  const input = editInput(key, value, { inputmode: 'numeric', class: 'sk-num', disabled }, (text) => {
    const v = Number(text.trim());
    if (text.trim() === '' || !Number.isFinite(v)) { input.value = String(value); return; }
    if (v !== value) resyncOnNoChange(onCommit(v));
  });
  return input;
}

function captureFocus(el) {
  const a = document.activeElement;
  if (!a || !el.contains(a) || !a.dataset.key) return null;
  let start = null, end = null;
  try { start = a.selectionStart; end = a.selectionEnd; } catch { /* not a text control */ }
  return { key: a.dataset.key, value: a.value, dirty: a.dataset.dirty === '1', start, end };
}

function restoreFocus(el, f) {
  if (!f) return;
  const n = el.querySelector(`[data-key="${CSS.escape(f.key)}"]`);
  if (!n || n.disabled) return;
  if (f.dirty) { n.value = f.value; n.dataset.dirty = '1'; } // keep what the user is typing
  n.focus({ preventScroll: true });
  if (f.start !== null) { try { n.setSelectionRange(f.start, f.end); } catch { /* ignore */ } }
}

// ---------------------------------------------------------------- gem autocomplete
function gemRef(gem) { return gem.id ? { id: gem.id } : { name: gem.name }; }

// `support`: undefined = all gems, false = active gems only.
function gemPicker(key, placeholder, support, onPick) {
  const input = h('input', { type: 'text', class: 'sk-ac-input', 'data-key': key, placeholder, autocomplete: 'off' });
  input.spellcheck = false;
  const list = h('ul', { class: 'sk-ac-list', role: 'listbox', hidden: true });
  const els = { key, input, list, support, onPick };
  if (ui.ac.key === key) ui.ac.els = els;

  input.addEventListener('input', () => {
    input.dataset.dirty = '1';
    ui.ac.els = els;
    search(key, input.value, support);
  });
  input.addEventListener('focus', () => {
    if (ui.ac.key !== key) closeAc();
    ui.ac.els = els;
  });
  input.addEventListener('blur', () => {
    if (rendering || !input.isConnected) return; // the element is being replaced by a re-render
    if (ui.ac.key === key) closeAc();
  });
  input.addEventListener('keydown', (e) => {
    const ac = ui.ac;
    const open = ac.key === key && ac.results.length > 0;
    if (e.key === 'ArrowDown' && open) { e.preventDefault(); ac.sel = (ac.sel + 1) % ac.results.length; drawAcList(); }
    else if (e.key === 'ArrowUp' && open) { e.preventDefault(); ac.sel = (ac.sel - 1 + ac.results.length) % ac.results.length; drawAcList(); }
    else if (e.key === 'Escape' && open) { e.preventDefault(); closeAc(); }
    else if (e.key === 'Enter') {
      e.preventDefault();
      if (open && ac.sel >= 0) pick(els, ac.results[ac.sel]);
      else if (input.value.trim()) pick(els, { name: input.value.trim() }); // let the daemon resolve/explain
    }
  });
  return h('div', { class: 'sk-ac' }, input, list);
}

function search(key, q, support) {
  const ac = ui.ac;
  clearTimeout(ac.timer);
  ac.key = key;
  const seq = ++ac.seq;
  if (!q.trim()) { ac.results = []; ac.sel = -1; drawAcList(); return; }
  ac.timer = setTimeout(async () => {
    let res;
    try { res = await api('searchGems', support === undefined ? { q, limit: 30 } : { q, support, limit: 30 }); } catch { return; }
    if (seq !== ac.seq || ac.key !== key) return; // a newer query or another picker took over
    ac.results = res;
    ac.sel = res.length ? 0 : -1;
    drawAcList();
  }, 150);
}

function closeAc() {
  clearTimeout(ui.ac.timer);
  ui.ac.seq++;
  ui.ac.key = null;
  ui.ac.results = [];
  ui.ac.sel = -1;
  drawAcList();
}

function pick(els, gem) {
  els.input.value = '';
  delete els.input.dataset.dirty;
  closeAc();
  els.onPick(gem);
}

function drawAcList() {
  const ac = ui.ac;
  const els = ac.els;
  if (!els || !els.input.isConnected) return;
  const show = ac.key === els.key && ac.results.length > 0;
  els.list.hidden = !show;
  if (!show) { els.list.replaceChildren(); return; }
  els.list.replaceChildren(...ac.results.map((gem, i) => {
    const li = h('li', {
      role: 'option', class: `${gem.support ? 'sk-ac-support' : 'sk-ac-active'}${i === ac.sel ? ' sel' : ''}`,
      onmousedown: (e) => { e.preventDefault(); pick(els, gem); }, // mousedown + preventDefault keeps focus in the input
    },
    h('span', { class: 'sk-ac-name', text: gem.name }),
    h('span', { class: 'sk-ac-meta', text: [gem.support ? 'Support' : gem.gemType, gem.lineage ? 'Lineage' : '', gem.spirit ? `${gem.spirit} spirit` : '', gem.tagString].filter(Boolean).join(' · ') }));
    return li;
  }));
  const sel = els.list.children[ac.sel];
  if (sel) sel.scrollIntoView({ block: 'nearest' });
}
