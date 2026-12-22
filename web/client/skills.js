// Skills tab: socket groups, gems, gem autocomplete and paste-a-group.
// The whole tab is rebuilt on every state refresh, so UI state that must survive a rebuild
// (focus/caret, uncommitted text, open autocomplete, paste box) lives in `ui` or is carried over in renderSkills.
import { h, api, act, refresh, colorText } from './app.js';
import { impactBox, pruneImpactCache, flashEl } from './items.js';

// Support gem tier from the game data (PoB shows it in its gem tooltip). The tier is not the I/II/III in the name:
// Barbs I is tier 3, Barbs II tier 5. Uncut Support Gems have levels 1-5 (poe2wiki: Uncut Support Gem).
// verify this: tier N = engraved from an Uncut Support Gem of level N or higher (not stated by the wiki or PoB).
// Tier 0 = drop-disabled gem (PoB's exporter: "gems that never drop"): not obtainable, neither dropped nor engraved
// (e.g. Frantic Rapid Attacks, formerly Rapid Attacks III, removed in 1.0).
function tierText(tier) {
  if (tier === undefined || tier === null) return '';
  return tier > 0 ? `Tier ${tier}` : 'Tier 0 (not obtainable)';
}
// Vaal Orb outcomes on a skill gem: gain or lose a level, a socket or quality (poe2wiki "Gem" > Corruption), quality
// by 1 to 3 either way. The quality change is stored by PoBrowser2 (daemon: qualityBase / qualityCorrupt) and applied on
// top of the quality typed in the Quality box. Sockets aren't modelled; double corruption isn't offered.
const CORRUPT_OPTIONS = [
  ['none', 'Not corrupted'], ['plain', 'Corrupted'], ['lvl+', '+1 level'], ['lvl-', '-1 level'],
  ['q+1', '+1 quality'], ['q+2', '+2 quality'], ['q+3', '+3 quality'],
  ['q-1', '-1 quality'], ['q-2', '-2 quality'], ['q-3', '-3 quality'],
];
function corruptState(gem) {
  if (!gem.corrupted) return 'none';
  if (gem.corruptLevel > 0) return 'lvl+';
  if (gem.corruptLevel < 0) return 'lvl-';
  if (gem.qualityCorrupt) return `q${gem.qualityCorrupt > 0 ? '+' : ''}${gem.qualityCorrupt}`;
  return 'plain';
}
function corruptSelect(gem, disabled, set) {
  const cur = corruptState(gem);
  return h('select', {
    class: `sk-corrupt-sel${cur === 'none' ? '' : ' sk-corrupt'}`, disabled,
    title: 'Vaal Orb outcome: +/-1 level, or quality +/-1 to 3 on top of the quality you typed',
    onchange: (e) => {
      const v = e.target.value;
      set({
        corrupted: v !== 'none',
        corruptLevel: v === 'lvl+' ? 1 : v === 'lvl-' ? -1 : 0,
        qualityCorrupt: v.startsWith('q') ? Number(v.slice(1)) : 0,
      });
    },
  }, CORRUPT_OPTIONS.map(([v, label]) => h('option', { value: v, text: label, selected: v === cur })));
}
// Level the calcs use: typed level + corruption + "+X to Level of ... Skills" (gear, tree) + levels from supports,
// split the way PoB's gem tooltip does.
function levelResult(gem) {
  if (gem.support || !gem.levelTotal || gem.levelTotal === gem.level) return null;
  const corrupt = gem.corrupted ? gem.corruptLevel || 0 : 0;
  const supports = gem.levelTotal - gem.level - corrupt - gem.levelGlobal;
  const parts = [`typed ${gem.level}`];
  if (corrupt) parts.push(`corruption ${corrupt > 0 ? '+' : ''}${corrupt}`);
  if (gem.levelGlobal) parts.push(`gear and other modifiers ${gem.levelGlobal > 0 ? '+' : ''}${gem.levelGlobal}`);
  if (supports) parts.push(`supports ${supports > 0 ? '+' : ''}${supports}`);
  return h('span', { class: 'sk-qual-result', text: `→ ${gem.levelTotal}`, title: parts.join(', ') });
}
// Quality as shown in game: typed quality + corruption + quality from outside the gem (global modifiers such as
// Gemling's, supports). It can go past 23 or below 0; PoB's calcs count negative quality as 0.
function qualityResult(gem) {
  const shown = gem.qualityBase + gem.qualityCorrupt + gem.qualityExternal;
  if (shown === gem.qualityBase) return null;
  const parts = [`typed ${gem.qualityBase}`];
  if (gem.qualityCorrupt) parts.push(`corruption ${gem.qualityCorrupt > 0 ? '+' : ''}${gem.qualityCorrupt}`);
  if (gem.qualityExternal) parts.push(`from outside the gem ${gem.qualityExternal > 0 ? '+' : ''}${gem.qualityExternal}`);
  return h('span', {
    class: `sk-qual-result${shown < 0 ? ' sk-tier0' : ''}`, text: `→ ${shown}`,
    title: `${parts.join(', ')}${shown < 0 ? ' (calculated as 0)' : ''}`,
  });
}

function tierCell(tier) {
  return h('span', {
    class: `sk-tier${tier > 0 ? '' : ' sk-tier0'}`, text: String(tier),
    title: tier > 0
      ? `Support gem tier ${tier} (game data): engraved from an Uncut Support Gem of level ${tier} or higher`
      : 'Tier 0 in the game data: drop disabled, so the gem cannot be obtained (not dropped and not engraved from an Uncut Support Gem)',
  });
}

const WEAPON_SETS = ['Both', 'Set 1', 'Set 2'];

const ui = {
  pasteOpen: false,
  pasteText: '',
  pasteError: '',
  // Autocomplete: only one picker can be open; `key` is its input's data-key.
  ac: { key: null, results: [], sel: -1, seq: 0, timer: null, els: null },
  // Search filters per picker key: { open, mode: 'skill'|'support', weapon, maxTier, tag, keyword, color }
  gemFilters: {},
  // "if removed" impact boxes, keyed by impactKey()
  impactOpen: new Set(),
  impactMore: new Set(),
  impactCache: new Map(),
  // Gem cards (keyed by impactKey(g, gem)) and per-group calc panels (impactKey(g)) that are open,
  // calc subsections the user collapsed or expanded (`${groupKey}|${label}` -> open), and their fetched data.
  cardOpen: new Set(),
  statsOpen: new Set(),
  subOpen: new Map(),
  detailCache: new Map(),
  detailLast: new Map(), // last rendered result per key, shown while a newer rev loads
  boot: null,
  lastRev: 0,
};
let rendering = false;
let lastEl = null, lastState = null; // to re-render after an impact toggle
// Groups (by impactKey) with a mutation in flight. Commands address groups/gems by index, so their buttons,
// checkboxes and select stay disabled until a state newer than the click lands (a second quick click would
// otherwise hit whatever shifted into that index); the daemon also rejects a stale target via expectLabel/expectName.
const busy = new Map(); // key -> { rev, done }

export function renderSkills(el, state) {
  lastEl = el;
  lastState = state;
  // rev restarts at 0 when the engine restarts: drop results from the old engine.
  const boot = state.bootId ?? '';
  if (ui.boot !== null && (boot !== ui.boot || state.rev < ui.lastRev)) { ui.impactCache.clear(); ui.detailCache.clear(); ui.detailLast.clear(); }
  ui.boot = boot;
  ui.lastRev = state.rev;
  pruneImpactCache(ui.impactCache, state.rev);
  pruneImpactCache(ui.detailCache, state.rev);
  for (const k of ui.detailLast.keys()) {
    const [kind, key] = [k.slice(0, k.indexOf('|')), k.slice(k.indexOf('|') + 1)];
    if (!(kind === 'card' ? ui.cardOpen : ui.statsOpen).has(key)) ui.detailLast.delete(k);
  }
  for (const [key, b] of busy) if (b.done && state.rev > b.rev) busy.delete(key);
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

// ---------------------------------------------------------------- removal impact
// Keys include the name so an index shift (gem/group removed) doesn't carry the open box to another gem.
function impactKey(g, gem) {
  return gem ? `gem:${g.index}:${gem.index}:${gem.name}` : `group:${g.index}:${g.displayLabel}`;
}

function toggleSet(set, key) {
  if (set.has(key)) set.delete(key); else set.add(key);
  renderSkills(lastEl, lastState);
}

function impactButton(key, text, attrs) {
  return h('button', { class: `sk-impact-btn${ui.impactOpen.has(key) ? ' active' : ''}`, text, onclick: () => toggleSet(ui.impactOpen, key), ...attrs });
}

function impactFor(key, cmd, args) {
  return impactBox(ui.impactCache, key, lastState.rev, () => api(cmd, args), ui.impactMore.has(key), () => toggleSet(ui.impactMore, key));
}

// ---------------------------------------------------------------- gem card and skill stats
// Read-only results fetched per state rev, kept in ui.detailCache (same entry shape as the impact cache).
function detailBox(key, fetch, render) {
  const box = h('div', { class: 'sk-detail' });
  const rev = lastState.rev;
  const show = () => {
    let e = ui.detailCache.get(key);
    if (e && !e.promise && (e.rev >= rev || e.asked === rev)) {
      ui.detailLast.set(key, e);
      box.classList.remove('sk-stale');
      box.replaceChildren(...(e.err ? [h('span', { class: 'error', text: e.err })] : render(e.res)));
      return;
    }
    if (!e || !e.promise) {
      e = { rev, asked: rev };
      e.promise = fetch().then((res) => { e.res = res; e.rev = res.rev; }, (err) => { e.err = err.message; })
        .finally(() => { e.promise = null; });
      ui.detailCache.set(key, e);
    }
    if (!box.firstChild) {
      // Keep the previous result on screen (dimmed) so the layout and scroll position don't jump.
      const last = ui.detailLast.get(key);
      if (last && !last.err) { box.classList.add('sk-stale'); box.append(...render(last.res)); }
      else box.append(h('span', { class: 'muted', text: 'Loading…' }));
    }
    e.promise.then(() => { if (box.isConnected) show(); });
  };
  show();
  return box;
}

// PoB's gem tooltip lines; sizes 20+ are the title.
function cardContent(res) {
  return [h('div', { class: 'sk-card' }, res.lines.map((l) => (l.sep
    ? h('hr')
    : h('div', { class: l.size >= 20 ? 'sk-card-title' : 'sk-card-line' }, colorText(l.text)))))];
}

function statsContent(gk, res) {
  const head = h('div', { class: 'sk-stats-head' },
    h('b', { text: res.skill ? `Stats: ${res.skill}` : 'Stats' }),
    res.note ? h('span', { class: 'muted', text: ` (${res.note})` }) : null);
  if (res.reason) return [head, h('span', { class: 'muted', text: res.reason })];
  if (!res.sections.length) return [head, h('span', { class: 'muted', text: 'No stats for this skill' })];
  const subs = res.sections.flatMap((s) => s.subs.map((sub) => {
    const key = `${gk}|${sub.label}`;
    const open = ui.subOpen.has(key) ? ui.subOpen.get(key) : !sub.collapsed;
    const ncols = Math.max(...sub.rows.map((r) => r.cells.length));
    return h('details', { class: 'sk-calc', open, ontoggle: (e) => ui.subOpen.set(key, e.target.open) },
      h('summary', null, h('span', { class: 'sk-calc-label', text: sub.label }), sub.extra ? h('span', { class: 'sk-calc-extra' }, colorText(sub.extra)) : null),
      h('table', { class: 'sk-calc-table' }, h('tbody', null, sub.rows.map((r) => h('tr', null,
        h('th', null, r.label ? colorText(`${r.color || ''}${r.label}`) : null),
        ...Array.from({ length: ncols }, (_, i) => h('td', null, colorText(r.cells[i] || ''))))))));
  }));
  return [head, ...subs];
}

// ---------------------------------------------------------------- mutations
// Runs an index-addressed command for group g, sending the label shown so the daemon can refuse a shifted target.
// Removing a group shifts every later group's index, so that locks the whole tab.
async function mutate(g, cmd, args) {
  const all = cmd === 'removeGroup';
  const keys = all ? lastState.skills.groups.map((x) => impactKey(x)) : [impactKey(g)];
  const entry = { rev: lastState.rev, done: false };
  for (const key of keys) busy.set(key, entry);
  const scope = all ? lastEl : lastEl.querySelector(`.sk-group[data-group="${g.index}"]`);
  scope?.querySelectorAll('.sk-mut').forEach((n) => { n.disabled = true; });
  const res = await act(cmd, { ...args, expectLabel: g.displayLabel });
  entry.done = true;
  // act() returns undefined on error and on "nothing changed" (no change event follows): re-render from the real state.
  // Otherwise the refresh may already have landed (its render kept these entries because the call wasn't done yet).
  if (res === undefined || lastState.rev > entry.rev) {
    let mine = false;
    for (const key of keys) if (busy.get(key) === entry) { busy.delete(key); mine = true; }
    if (res === undefined) refresh();
    else if (mine) renderSkills(lastEl, lastState);
  }
  return res;
}

// ---------------------------------------------------------------- group card
function groupCard(g) {
  const k = `g${g.index}`;
  const off = busy.has(impactKey(g));
  const label = editInput(`${k}.label`, g.label, { class: 'sk-label', placeholder: g.displayLabel, title: 'Group label (blank = gem names)', 'data-ident': g.displayLabel },
    (text) => mutate(g, 'setGroup', { group: g.index, label: text }));

  const weaponSet = h('select', {
    class: 'sk-mut',
    title: g.weaponSetLocked ? 'Fixed by the item or Spirit reservation' : 'Weapon set',
    disabled: g.weaponSetLocked || off,
    onchange: (e) => mutate(g, 'setGroup', { group: g.index, weaponSet: e.target.value }),
  }, WEAPON_SETS.map((s) => h('option', { value: s, text: s, selected: s === g.weaponSet })));

  const header = h('div', { class: 'row sk-head' },
    label,
    checkbox('Enabled', g.enabled, off, (v) => mutate(g, 'setGroup', { group: g.index, enabled: v })),
    checkbox('Full DPS', g.includeInFullDPS, off, (v) => mutate(g, 'setGroup', { group: g.index, includeInFullDPS: v })),
    weaponSet,
    h('button', {
      class: `sk-stats-btn${ui.statsOpen.has(impactKey(g)) ? ' active' : ''}`, text: 'Stats', 'data-key': `stats|${impactKey(g)}`,
      title: "This skill's calculated stats (PoB's Calcs tab offence sections)",
      onclick: () => toggleSet(ui.statsOpen, impactKey(g)),
    }),
    impactButton(impactKey(g), 'Impact', g.isMain
      ? { disabled: true, title: 'The main skill group is always calculated, even when disabled: use the per-gem Δ buttons' }
      : { title: 'What the build loses if this group is disabled' }),
    g.isMain
      ? h('span', { class: 'sk-main', text: 'Main', title: 'Main skill group' })
      : h('button', { class: 'sk-mut', text: 'Set main', disabled: off, onclick: () => mutate(g, 'setMainSkill', { group: g.index }) }),
    h('button', {
      class: 'sk-del sk-mut', text: 'Delete', disabled: g.generated || off,
      title: g.generated ? `Granted by ${g.source}; cannot be deleted` : 'Delete this group',
      onclick: () => mutate(g, 'removeGroup', { group: g.index }),
    }));

  const info = [];
  if (g.generated) info.push(h('span', { class: 'sk-badge', text: `Granted by ${g.source}` }));
  const skills = g.activeSkills.join(', ');
  if (skills && skills !== g.displayLabel) info.push(h('span', { class: 'muted', text: `Skills: ${skills}` }));

  const gk = impactKey(g);
  return h('div', { class: `card sk-group${g.enabled ? '' : ' sk-off'}${g.isMain ? ' sk-is-main' : ''}`, 'data-group': g.index },
    header,
    info.length ? h('div', { class: 'row sk-info' }, info) : null,
    ui.impactOpen.has(gk) && !g.isMain ? impactFor(gk, 'groupImpact', { group: g.index }) : null,
    ui.statsOpen.has(gk) ? detailBox(`stats|${gk}`, () => api('skillCalcs', { group: g.index, expectLabel: g.displayLabel }), (res) => statsContent(gk, res)) : null,
    gemTable(g),
    h('div', { class: 'sk-add' },
      gemPicker(`${k}.add`, 'Add gem…', undefined, (gem) => mutate(g, 'addGem', { group: g.index, ...gemRef(gem) }), g.displayLabel)));
}

function gemTable(g) {
  if (!g.gems.length) return h('p', { class: 'muted', text: 'No gems' });
  return h('table', { class: 'sk-gems' },
    h('thead', null, h('tr', null,
      h('th'), h('th', { text: 'Gem' }), h('th', { text: 'Level' }), h('th', { text: 'Quality' }), h('th', { text: 'Corrupt' }),
      h('th', { text: 'On' }), h('th', { text: 'Count' }), h('th'), h('th'))),
    h('tbody', null, g.gems.flatMap((gem) => {
      const key = impactKey(g, gem);
      const rows = [gemRow(g, gem, key)];
      if (ui.cardOpen.has(key)) {
        rows.push(h('tr', { class: 'sk-card-row' }, h('td'), h('td', { colspan: 7 },
          detailBox(`card|${key}`, () => api('gemTooltip', { group: g.index, gem: gem.index, expectLabel: g.displayLabel, expectName: gem.name }), cardContent))));
      }
      if (ui.impactOpen.has(key)) {
        rows.push(h('tr', { class: 'sk-impact-row' }, h('td'), h('td', { colspan: 7 }, impactFor(key, 'gemImpact', { group: g.index, gem: gem.index }))));
      }
      return rows;
    })));
}

function gemRow(g, gem, impactKeyStr) {
  const k = `g${g.index}.gem${gem.index}`;
  const ref = { group: g.index, gem: gem.index, expectName: gem.name };
  const ident = `${g.displayLabel}\n${gem.name}`; // see restoreFocus
  const off = busy.has(impactKey(g));
  const set = (args) => mutate(g, 'setGem', { ...ref, ...args });
  const extra = [];
  if (gem.support) extra.push(h('span', { class: 'sk-tag', text: 'support' }));
  if (gem.spirit) extra.push(h('span', { class: 'sk-tag', text: `${gem.spirit} spirit` }));
  return h('tr', { class: `${gem.enabled ? '' : 'sk-gem-off'}${gem.support ? ' sk-support' : ''}`, 'data-group': g.index, 'data-gem': gem.index },
    h('td', null, h('span', { class: 'sk-dot', style: { backgroundColor: gem.color } })),
    h('td', { class: 'sk-name' },
      h('button', {
        class: `sk-gem-name${ui.cardOpen.has(impactKeyStr) ? ' active' : ''}`, text: gem.name, style: { color: gem.color },
        title: 'Show the gem card', 'data-key': `card|${impactKeyStr}`, onclick: () => toggleSet(ui.cardOpen, impactKeyStr),
      }), ...extra,
      gem.errMsg ? h('div', { class: 'error sk-err', text: gem.errMsg }) : null),
    // Support gems don't level in PoE2: their Level cell shows the support tier instead (read-only).
    h('td', null, gem.support && gem.lineage
      ? h('span', { class: 'sk-tier sk-fixed', text: 'L', title: 'Lineage support gem: no level and no tier (only dropped, never engraved)' })
      : gem.support && gem.tier !== undefined && gem.tier !== null
      ? tierCell(gem.tier)
      : h('span', { class: 'sk-qual' }, numInput(`${k}.level`, ident, gem.level, gem.locked, (v) => set({ level: Math.max(1, v) }), { min: 1 }), levelResult(gem))),
    // Support gems can't have quality in PoE2: show it read-only.
    h('td', null, gem.support
      ? h('span', { class: 'sk-tier sk-fixed', text: String(gem.quality), title: 'Support gems have no quality in PoE2' })
      // The box holds the typed quality (Gemcutter's Prism: up to 20); corruption and outside quality show after it.
      : h('span', { class: 'sk-qual' }, numInput(`${k}.quality`, ident, gem.qualityBase, gem.locked, (v) => set({ quality: Math.max(0, Math.min(v, 20)) }), { min: 0, max: 20 }), qualityResult(gem))),
    // Skills granted by items, passives or Thorns aren't gems you can corrupt.
    h('td', null, gem.support || gem.locked ? null : corruptSelect(gem, off, set)),
    h('td', null, h('input', {
      type: 'checkbox', class: 'sk-mut', checked: gem.enabled, disabled: gem.locked || off, title: 'Enabled',
      onchange: (e) => set({ enabled: e.target.checked }),
    })),
    h('td', null, gem.count > 1 ? numInput(`${k}.count`, ident, gem.count, gem.locked, (v) => set({ count: Math.max(1, v) }), { min: 1 }) : null),
    h('td', null, impactButton(impactKeyStr, 'Δ', { title: 'What the build loses if this gem is disabled' })),
    h('td', null, h('button', {
      class: 'sk-x sk-mut', text: '×', disabled: gem.locked || off,
      title: gem.locked ? `Granted by ${g.source}` : 'Remove gem',
      onclick: () => mutate(g, 'removeGem', ref),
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
function checkbox(text, checked, disabled, onToggle) {
  return h('label', { class: 'sk-check' },
    h('input', { type: 'checkbox', class: 'sk-mut', checked, disabled, onchange: (e) => onToggle(e.target.checked) }),
    text);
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

// A native number input like the character level box (the browser draws the up/down arrows). setSelectionRange
// throws on number inputs; captureFocus/restoreFocus already catch that.
function numInput(key, ident, value, disabled, onCommit, limits = {}) {
  const input = editInput(key, value, {
    type: 'number', step: '1', min: limits.min, max: limits.max,
    inputmode: 'numeric', class: 'sk-num', disabled, 'data-ident': ident,
  }, (text) => {
    const v = Number(text.trim());
    if (text.trim() === '' || !Number.isFinite(v)) { input.value = String(value); return; }
    if (v !== value) onCommit(v);
  });
  return input;
}

function captureFocus(el) {
  const a = document.activeElement;
  if (!a || !el.contains(a) || !a.dataset.key) return null;
  let start = null, end = null;
  try { start = a.selectionStart; end = a.selectionEnd; } catch { /* not a text control */ }
  return { key: a.dataset.key, ident: a.dataset.ident, value: a.value, dirty: a.dataset.dirty === '1', start, end };
}

// data-key is index-based (so focus survives a rename); data-ident names the group/gem it edits. If another gem
// or group moved into that index, its input keeps focus but not the text typed for the old one.
function restoreFocus(el, f) {
  if (!f) return;
  const n = el.querySelector(`[data-key="${CSS.escape(f.key)}"]`);
  const same = n && n.dataset.ident === f.ident;
  if (!same && ui.ac.key === f.key) closeAc(); // its results would add to whichever group now has that index
  if (!n || n.disabled) return;
  if (f.dirty && same) { n.value = f.value; n.dataset.dirty = '1'; } // keep what the user is typing
  n.focus({ preventScroll: true });
  if (f.start !== null) { try { n.setSelectionRange(f.start, f.end); } catch { /* ignore */ } }
}

// ---------------------------------------------------------------- gem autocomplete
function gemRef(gem) { return gem.id ? { id: gem.id } : { name: gem.name }; }

// `support`: undefined = all gems, false = active gems only.
// ---------------------------------------------------------------- mouse-only search filters
// An expandable panel above each gem search box. Skills: weapon, min gem level (game-data tier = Uncut Skill Gem
// level that unlocks the gem), tag, keyword. Supports: colour, level (tier 1-5), tag, keyword. Picking a filter lists
// the matches straight away; typed text narrows them further.
let filterOptions = null; // gemFilterOptions, loaded once
let filterOptionsLoading = null;
function loadFilterOptions(rerender) {
  if (filterOptions || filterOptionsLoading) return;
  filterOptionsLoading = api('gemFilterOptions').then((o) => { filterOptions = o; rerender(); }, () => {}).finally(() => { filterOptionsLoading = null; });
}
function filterState(key, support) {
  ui.gemFilters[key] = ui.gemFilters[key] || { open: false, mode: support ? 'support' : 'skill' };
  return ui.gemFilters[key];
}
// Which kind a picker searches: fixed by the picker, or the panel's Skill/Support switch while filters are active.
function pickerSupport(key, support) {
  const f = ui.gemFilters[key];
  if (support !== undefined || !f || !activeFilters(key)) return support;
  return f.mode === 'support';
}
function activeFilters(key) {
  const f = ui.gemFilters[key];
  if (!f || !f.open) return null;
  const out = {};
  for (const k of f.mode === 'support' ? ['color', 'maxTier', 'tag', 'keyword'] : ['weapon', 'maxTier', 'tag', 'keyword']) {
    if (f[k] !== undefined && f[k] !== '') out[k] = f[k];
  }
  return Object.keys(out).length ? out : null;
}
function filterPanel(key, support, els) {
  const f = filterState(key, support);
  const box = h('div', { class: 'sk-filters' });
  const run = () => {
    ui.ac.els = els;
    const filters = activeFilters(key);
    if (filters || els.input.value.trim()) search(key, els.input.value, pickerSupport(key, support), filters);
    else closeAc();
  };
  const draw = () => {
    const toggle = h('button', {
      type: 'button', class: 'sk-filter-toggle', text: f.open ? 'Filters ▾' : 'Filters ▸',
      onclick: () => { f.open = !f.open; draw(); run(); },
    });
    if (!f.open) { box.replaceChildren(toggle); return; }
    if (!filterOptions) { loadFilterOptions(draw); box.replaceChildren(toggle, h('span', { class: 'muted', text: ' loading…' })); return; }
    const opts = filterOptions[f.mode];
    const select = (field, label, choices, toValue = (v) => v) => h('label', { class: 'sk-filter' }, label + ' ',
      h('select', {
        onchange: (e) => { const v = e.target.value; f[field] = v === '' ? undefined : toValue(v); run(); },
      }, h('option', { value: '', text: 'Any' }),
      choices.map(([v, text]) => h('option', { value: String(v), text, selected: String(f[field] ?? '') === String(v) }))));
    const parts = [toggle];
    if (support === undefined) {
      parts.push(h('span', { class: 'sk-filter-mode' }, ['skill', 'support'].map((m) => h('button', {
        type: 'button', class: f.mode === m ? 'active' : '', text: m === 'skill' ? 'Skill' : 'Support',
        onclick: () => { if (f.mode !== m) { f.mode = m; f.tag = undefined; f.keyword = undefined; f.maxTier = undefined; draw(); run(); } },
      }))));
    }
    if (f.mode === 'skill') {
      parts.push(select('weapon', 'Weapon', opts.weapons.map((w) => [w, w === 'None' ? 'Unarmed' : w])));
      parts.push(select('maxTier', 'Min gem level', opts.tiers.map((n) => [n, `≤ ${n}`]), Number));
    } else {
      parts.push(select('color', 'Colour', [[1, 'Red (Str)'], [2, 'Green (Dex)'], [3, 'Blue (Int)']], Number));
      parts.push(select('maxTier', 'Level', opts.tiers.map((n) => [n, `≤ ${n}`]), Number));
    }
    parts.push(select('tag', 'Tag', opts.tags.map((tg) => [tg.key, tg.label])));
    parts.push(select('keyword', 'Keyword', opts.keywords.map((w) => [w, w])));
    parts.push(h('button', {
      type: 'button', class: 'sk-filter-clear', text: 'Clear',
      onclick: () => { for (const k of ['weapon', 'maxTier', 'tag', 'keyword', 'color']) f[k] = undefined; draw(); run(); },
    }));
    box.replaceChildren(...parts);
  };
  draw();
  return box;
}

function gemPicker(key, placeholder, support, onPick, ident) {
  const input = h('input', { type: 'text', class: 'sk-ac-input', 'data-key': key, 'data-ident': ident, placeholder, autocomplete: 'off' });
  input.spellcheck = false;
  const list = h('ul', { class: 'sk-ac-list', role: 'listbox', hidden: true });
  const els = { key, input, list, support, onPick };
  if (ui.ac.key === key) ui.ac.els = els;

  input.addEventListener('input', () => {
    input.dataset.dirty = '1';
    ui.ac.els = els;
    search(key, input.value, pickerSupport(key, support), activeFilters(key));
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
  return h('div', { class: 'sk-ac' }, filterPanel(key, support, els), input, list);
}

function search(key, q, support, filters) {
  const ac = ui.ac;
  clearTimeout(ac.timer);
  ac.key = key;
  const seq = ++ac.seq;
  if (!q.trim() && !filters) { ac.results = []; ac.sel = -1; drawAcList(); return; }
  ac.timer = setTimeout(async () => {
    let res;
    const args = { q, limit: filters ? 80 : 30, ...(filters || {}) };
    if (support !== undefined) args.support = support;
    try { res = await api('searchGems', args); } catch { return; }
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
    // Name in the gem's attribute colour (red Str, green Dex, blue Int), as in the gem rows.
    h('span', { class: 'sk-ac-name', style: { color: gem.color }, text: gem.name }),
    h('span', { class: 'sk-ac-meta', text: [gem.support ? 'Support' : gem.gemType, gem.lineage ? 'Lineage' : '', tierText(gem.tier), gem.spirit ? `${gem.spirit} spirit` : '', gem.tagString].filter(Boolean).join(' · ') }));
    return li;
  }));
  const sel = els.list.children[ac.sel];
  if (sel) sel.scrollIntoView({ block: 'nearest' });
}

// ---------------------------------------------------------------- focus contract (app.js)
// {kind:'group', group} / {kind:'gem', group, gem}: scroll to the group card / gem row and flash it.
// group and gem are indexes; a name or label is matched too.
function matches(want, index, name) {
  return String(want) === String(index) || (typeof want === 'string' && want.toLowerCase() === String(name).toLowerCase());
}
window.addEventListener('pob:focused', (e) => {
  const d = e.detail || {};
  if ((d.kind !== 'gem' && d.kind !== 'group') || !lastEl || !lastState?.skills) return;
  const g = lastState.skills.groups.find((x) => matches(d.group, x.index, x.displayLabel));
  if (!g) return;
  let sel = `.sk-group[data-group="${g.index}"]`;
  if (d.kind === 'gem') {
    const gem = g.gems.find((x) => matches(d.gem, x.index, x.name));
    if (!gem) return;
    sel = `tr[data-group="${g.index}"][data-gem="${gem.index}"]`;
  }
  const el = lastEl.querySelector(sel);
  if (el) flashEl(el, 'sk-flash');
});
