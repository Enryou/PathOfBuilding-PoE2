// Draggable dividers between the main panels (stats | tabs | changes). Wide windows: columns, drag sideways.
// Narrow windows (the 1000px breakpoint in style.css): the panels stack, drag up/down. Sizes are kept per layout
// in localStorage; double-click a divider to reset it. The tree canvas follows through its ResizeObserver.

const KEY = 'pob.layout';
const NARROW = window.matchMedia('(max-width: 1000px)');
const LIMITS = {
  sideW: [180, 0.5], changesW: [120, 0.45], // px min, max as a share of the layout size
  sideH: [60, 0.7], changesH: [0, 0.5],
};
const CENTER_MIN = { W: 420, H: 200 }; // the tabs area never gets smaller than this
const AXES = { W: ['sideW', 'changesW', '--side-w', '--changes-w'], H: ['sideH', 'changesH', '--side-h', '--changes-h'] };
const DEFAULTS = { sideW: () => 300, changesW: () => 300, sideH: (t) => t * 0.32, changesH: (t) => t * 0.12 }; // as in style.css

let sizes = {};
try { sizes = JSON.parse(localStorage.getItem(KEY)) || {}; } catch { sizes = {}; }

function own(key, px, total) {
  const [min, maxShare] = LIMITS[key];
  return Math.max(min, Math.min(px, total * maxShare));
}

// On-screen sizes for both panels of an axis: each saved (or default) size kept inside its own limits, then both
// shrunk together, down to their minimums, if the centre would get less than CENTER_MIN. Recomputed on every
// apply, so sizes saved on a bigger window still fit a smaller one.
function effective(axis, total) {
  const [a, b] = AXES[axis];
  const pa = own(a, typeof sizes[a] === 'number' ? sizes[a] : DEFAULTS[a](total), total);
  const pb = own(b, typeof sizes[b] === 'number' ? sizes[b] : DEFAULTS[b](total), total);
  const excess = pa + pb + 10 + CENTER_MIN[axis] - total;
  if (excess <= 0) return { [a]: Math.round(pa), [b]: Math.round(pb) };
  const sa = pa - LIMITS[a][0], sb = pb - LIMITS[b][0];
  const k = sa + sb > 0 ? Math.min(1, excess / (sa + sb)) : 0;
  return { [a]: Math.round(pa - sa * k), [b]: Math.round(pb - sb * k) };
}

function axisNow() { return NARROW.matches ? 'H' : 'W'; }

function apply(layout) {
  const axis = axisNow();
  const r = layout.getBoundingClientRect();
  const total = axis === 'H' ? r.height : r.width;
  const [a, b, ca, cb] = AXES[axis];
  if (total <= 0 || (typeof sizes[a] !== 'number' && typeof sizes[b] !== 'number')) {
    for (const css of [ca, cb]) layout.style.removeProperty(css);
    return;
  }
  const eff = effective(axis, total);
  layout.style.setProperty(ca, `${eff[a]}px`);
  layout.style.setProperty(cb, `${eff[b]}px`);
}

function bind(layout, gutter, side) {
  const keyFor = () => (axisNow() === 'H' ? (side === 'left' ? 'sideH' : 'changesH') : (side === 'left' ? 'sideW' : 'changesW'));
  gutter.addEventListener('pointerdown', (e) => {
    if (e.button !== 0) return;
    e.preventDefault();
    gutter.setPointerCapture(e.pointerId);
    gutter.classList.add('dragging');
    document.body.classList.add('resizing');
    const key = keyFor();
    const axis = key.endsWith('H') ? 'H' : 'W';
    const otherKey = AXES[axis][0] === key ? AXES[axis][1] : AXES[axis][0];
    const move = (ev) => {
      const r = layout.getBoundingClientRect();
      const total = axis === 'H' ? r.height : r.width;
      let px;
      if (axis === 'H') px = side === 'left' ? ev.clientY - r.top : r.bottom - ev.clientY;
      else px = side === 'left' ? ev.clientX - r.left : r.right - ev.clientX;
      // Room left next to the other panel as it is on screen now; that panel keeps its size.
      const other = effective(axis, total)[otherKey];
      sizes[key] = Math.round(Math.min(own(key, px, total), total - 10 - CENTER_MIN[axis] - other));
      if (typeof sizes[otherKey] === 'number') sizes[otherKey] = other; // drop a stale size saved on a bigger window
      apply(layout);
    };
    const up = () => {
      gutter.releasePointerCapture(e.pointerId);
      gutter.classList.remove('dragging');
      document.body.classList.remove('resizing');
      gutter.removeEventListener('pointermove', move);
      gutter.removeEventListener('pointerup', up);
      gutter.removeEventListener('pointercancel', up);
      localStorage.setItem(KEY, JSON.stringify(sizes));
    };
    gutter.addEventListener('pointermove', move);
    gutter.addEventListener('pointerup', up);
    gutter.addEventListener('pointercancel', up);
  });
  gutter.addEventListener('dblclick', () => {
    delete sizes[keyFor()];
    apply(layout);
    localStorage.setItem(KEY, JSON.stringify(sizes));
  });
}

export function initLayout() {
  const layout = document.getElementById('layout');
  apply(layout);
  window.addEventListener('resize', () => apply(layout));
  NARROW.addEventListener('change', () => apply(layout));
  bind(layout, document.getElementById('gutterLeft'), 'left');
  bind(layout, document.getElementById('gutterRight'), 'right');
}
