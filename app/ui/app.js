// Popup UI. All data comes from the Rust side; nothing here talks to the network.
// Text is always set with textContent (server error messages are untrusted).

const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;

const $providers = document.getElementById('providers');
const $status = document.getElementById('status');
const $refresh = document.getElementById('refresh');
const $root = document.getElementById('root');

let snap = null;
let lastHeight = 0;

function el(tag, className, text) {
  const e = document.createElement(tag);
  if (className) e.className = className;
  if (text != null) e.textContent = text;
  return e;
}

function level(remaining) {
  if (remaining > 50) return 'green';
  if (remaining > 20) return 'amber';
  return 'red';
}

const time = new Intl.DateTimeFormat(undefined, { hour: '2-digit', minute: '2-digit' });
const dayTime = new Intl.DateTimeFormat(undefined, { weekday: 'short', hour: '2-digit', minute: '2-digit' });

function formatReset(limit) {
  if (limit.resetsAt == null) return limit.remaining >= 99.95 ? 'not used yet' : '';
  const ms = limit.resetsAt - Date.now();
  if (ms <= 0) return 'resetting...';
  const mins = Math.ceil(ms / 60000);
  const d = Math.floor(mins / 1440);
  const h = Math.floor((mins % 1440) / 60);
  const m = mins % 60;
  const inText = d > 0 ? `${d}d ${h}h` : h > 0 ? `${h}h ${m}m` : `${m}m`;
  const at = new Date(limit.resetsAt);
  const sameDay = at.toDateString() === new Date().toDateString();
  return `resets in ${inText}  (${(sameDay ? time : dayTime).format(at)})`;
}

function renderLimit(limit) {
  const box = el('div', 'limit');
  const row = el('div', 'row');
  const title = limit.group ? `${limit.group} · ${limit.label}` : limit.label;
  const cls = level(limit.remaining);
  row.append(el('span', 'label', title), el('span', `value ${cls}`, `${Math.floor(limit.remaining)}% left`));

  const bar = el('div', 'bar');
  const fill = el('div', cls);
  fill.style.width = `${limit.remaining}%`;
  bar.append(fill);

  box.append(row, bar, el('div', 'reset', formatReset(limit)));
  return box;
}

function render() {
  const busy = !snap || snap.refreshing;
  $refresh.classList.toggle('busy', busy);
  $status.textContent = busy
    ? (snap && snap.updatedAt ? 'refreshing...' : 'loading...')
    : snap.updatedAt ? `updated ${time.format(new Date(snap.updatedAt))}` : '';

  $providers.replaceChildren();
  if (snap && snap.updatedAt && snap.providers.length === 0) {
    $providers.append(el('p', 'empty', 'No supported tool found (Claude Code, Codex, agy).'));
  }
  for (const p of snap ? snap.providers : []) {
    const sec = el('section');
    const head = el('div', 'provider-head');
    head.append(el('h2', null, p.name));
    if (p.plan) head.append(el('span', 'plan', p.plan));
    sec.append(head);
    if (p.note) sec.append(el('div', 'note', p.note));
    if (p.error) sec.append(el('div', 'error', p.error));
    for (const l of p.limits) sec.append(renderLimit(l));
    $providers.append(sec);
  }

  requestAnimationFrame(() => {
    const h = Math.ceil($root.offsetHeight);
    if (h !== lastHeight) {
      lastHeight = h;
      invoke('fit_popup', { height: h });
    }
  });
}

listen('quota', (e) => { snap = e.payload; render(); });
invoke('get_snapshot').then((s) => { snap = s; render(); });

$refresh.addEventListener('click', () => invoke('refresh'));
document.addEventListener('keydown', (e) => { if (e.key === 'Escape') invoke('hide_popup'); });
document.addEventListener('contextmenu', (e) => e.preventDefault());
setInterval(render, 30000); // keep countdowns current
