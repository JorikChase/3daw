// First-run tour for the web build: 4 short steps, skippable, remembered in localStorage.
//
// - Shows once per browser (key `3daw:tour`, "done" or "skipped"); `?tour` shows it again,
//   the Tour button in the bar replays it, and `?notour` never shows it. Automated browsers and
//   `?report` skip the first-visit tour (but `?tour` still shows it, for screenshots).
// - Non-modal (D26 overlays): a small card next to the thing it explains and a ring round that
//   thing. No scrim, so the app stays usable while the card is up.
// - D36: no animation at all, so "reduce motion" needs nothing extra; the card just appears.
// - "Skip tour" (or Esc while the card has focus) closes it and remembers that; Enter / → go on, ← back.

const KEY = '3daw:tour';
const isMac = /Mac|iPhone|iPad/.test(navigator.platform || navigator.userAgent);
const cmd = isMac ? '⌘' : 'Ctrl+';

const steps = [
  {
    target: '#audio',
    title: 'Welcome to 3DAW',
    body: 'Browsers start sound only after a click: if this button says <b>Audio off</b>, click it (green = sound on). ' +
      'Space plays and stops.',
  },
  {
    target: '#open',
    title: 'Bring something in',
    body: '<b>Open…</b> takes a 3DAW project, an Ableton <b>.als</b> set (use <b>Open folder…</b> so its samples come too), ' +
      'audio or MIDI files. You can also drag files onto the window. Everything autosaves in this browser; <b>Recent</b> lists it.',
  },
  {
    target: '#c',
    title: 'Find anything',
    body: '<b>Shift+Space</b> opens the command palette: every action, device and track. ' +
      '<b>Right-click</b> an empty part of any panel for its menu and its <i>Customize</i> options.',
  },
  {
    target: '#help',
    title: 'Shortcuts and limits',
    body: `<b>${cmd}?</b> (or this button) shows the shortcuts for the panel under the pointer. ` +
      'Plugins, Claude control and collaboration need the desktop app. ' +
      'Replay this tour with the <b>Tour</b> button.',
  },
];

function remembered() {
  try { return localStorage.getItem(KEY); } catch (_) { return null; }
}
function remember(v) {
  try { localStorage.setItem(KEY, v); } catch (_) { /* private mode: show again next time */ }
}

let card = null, ring = null, at = 0, keyHandler = null, onResize = null;

function place() {
  const s = steps[at];
  const el = document.querySelector(s.target);
  const r = el ? el.getBoundingClientRect() : { left: innerWidth / 2 - 1, top: innerHeight / 2 - 1, width: 2, height: 2, bottom: innerHeight / 2 + 1, right: innerWidth / 2 + 1 };
  const big = r.width > innerWidth * 0.6; // the canvas: ring inset, card centred
  if (big) {
    Object.assign(ring.style, { left: r.left + 8 + 'px', top: r.top + 8 + 'px', width: r.width - 16 + 'px', height: r.height - 16 + 'px' });
  } else {
    Object.assign(ring.style, { left: r.left - 3 + 'px', top: r.top - 3 + 'px', width: r.width + 6 + 'px', height: r.height + 6 + 'px' });
  }
  const cw = card.offsetWidth, ch = card.offsetHeight;
  let x = big ? (innerWidth - cw) / 2 : r.left + r.width / 2 - cw / 2;
  let y = big ? r.top + Math.min(120, r.height / 3) : r.bottom + 12;
  x = Math.max(10, Math.min(innerWidth - cw - 10, x));
  y = Math.max(10, Math.min(innerHeight - ch - 10, y));
  Object.assign(card.style, { left: x + 'px', top: y + 'px' });
}

function render() {
  const s = steps[at];
  const last = at === steps.length - 1;
  card.innerHTML =
    `<div class="t-step">${at + 1} / ${steps.length}</div>` +
    `<h2 id="tour-title">${s.title}</h2><p>${s.body}</p>` +
    '<div class="t-row">' +
    '<button class="t-skip" data-a="skip">Skip tour</button><span class="t-sp"></span>' +
    (at > 0 ? '<button data-a="back">Back</button>' : '') +
    `<button class="t-next" data-a="next">${last ? 'Done' : 'Next'}</button></div>`;
  place();
  card.querySelector('.t-next').focus({ preventScroll: true });
}

export function closeTour(how) {
  if (!card) return;
  remember(how);
  card.remove(); ring.remove();
  card = ring = null;
  removeEventListener('keydown', keyHandler, true);
  removeEventListener('resize', onResize);
  document.getElementById('c')?.focus();
}

export function startTour() {
  if (card) return;
  at = 0;
  ring = document.createElement('div');
  ring.className = 'tour-ring';
  card = document.createElement('div');
  card.className = 'tour';
  card.setAttribute('role', 'dialog');
  card.setAttribute('aria-labelledby', 'tour-title');
  document.body.append(ring, card);
  card.addEventListener('click', (e) => {
    const a = e.target.closest('button')?.dataset.a;
    if (a === 'skip') closeTour('skipped');
    else if (a === 'back') { at = Math.max(0, at - 1); render(); }
    else if (a === 'next') { if (at === steps.length - 1) closeTour('done'); else { at++; render(); } }
  });
  // Keys go to the tour only while focus is inside the card, so the app keeps its shortcuts.
  keyHandler = (e) => {
    if (!card) return;
    if (!card.contains(document.activeElement)) return;
    if (e.key === 'Escape') { e.preventDefault(); e.stopPropagation(); closeTour('skipped'); return; }
    if (e.key === 'ArrowRight') { e.preventDefault(); e.stopPropagation(); card.querySelector('.t-next').click(); }
    if (e.key === 'ArrowLeft' && at > 0) { e.preventDefault(); e.stopPropagation(); at--; render(); }
  };
  addEventListener('keydown', keyHandler, true);
  onResize = () => card && place();
  addEventListener('resize', onResize);
  render();
}

/** Called once the app is up: shows the tour on a first visit. */
export function maybeStartTour() {
  const q = new URLSearchParams(location.search);
  if (q.has('notour')) return;
  if (q.has('tour')) return startTour(); // asked for explicitly: always, even in an automated browser
  if (q.has('report') || navigator.webdriver || remembered()) return;
  startTour();
}
