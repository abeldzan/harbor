const still = matchMedia('(prefers-reduced-motion: reduce)');
const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v));

// Where the camera stands: the frame scaled by s, moved so (x, y) is in the middle without showing past its edges.
function aim(x, y, s) {
  return [clamp((0.5 - s * x) * 100, (1 - s) * 100, 0), clamp((0.5 - s * y) * 100, (1 - s) * 100, 0)];
}

// Films: a clip whose camera follows the action, with chapters to jump to. They play while their frame is in view
// (the frame, since a zoomed video is far bigger than what shows of it).
const held = new WeakSet();
const seen = new IntersectionObserver((all) => {
  for (const { target, isIntersecting } of all) {
    const v = target.querySelector('video');
    if (!isIntersecting) v.pause();
    else if (!still.matches && !held.has(v)) v.play().catch(() => {});
  }
}, { threshold: 0.25 });

for (const el of document.querySelectorAll('.film')) {
  const v = el.querySelector('video');
  const cam = JSON.parse(el.dataset.cam || '[]');
  const steps = [...el.querySelectorAll('.steps li')];
  const starts = steps.map((li) => +li.querySelector('button').dataset.at);
  const zoom = el.querySelector('.zoom');
  const play = el.querySelector('.play');
  let shown = '';

  const look = (t) => {
    let k = [0, 0.5, 0.5, 1];
    if (zoom.getAttribute('aria-pressed') === 'true') for (const c of cam) if (c[0] <= t) k = c;
    const [tx, ty] = aim(k[1], k[2], k[3]);
    const key = `${tx}/${ty}/${k[3]}`;
    if (key === shown) return;
    shown = key;
    el.style.setProperty('--tx', `${tx}%`);
    el.style.setProperty('--ty', `${ty}%`);
    el.style.setProperty('--s', k[3]);
  };
  const draw = () => {
    const t = v.currentTime, d = v.duration || 0;
    look(t);
    steps.forEach((li, i) => {
      const end = starts[i + 1] ?? d;
      li.classList.toggle('now', t >= starts[i] && t < end);
    });
    el.dispatchEvent(new CustomEvent('tick', { detail: { t, d } }));
  };
  const loop = () => { draw(); if (!v.paused) requestAnimationFrame(loop); };
  const label = () => {
    el.classList.toggle('paused', v.paused);
    play.setAttribute('aria-label', v.paused ? 'Play' : 'Pause');
  };

  v.addEventListener('play', () => { label(); requestAnimationFrame(loop); });
  v.addEventListener('pause', label);
  v.addEventListener('seeked', draw);
  play.addEventListener('click', () => {
    if (v.paused) { held.delete(v); v.play(); } else { held.add(v); v.pause(); }
  });
  zoom.addEventListener('click', () => {
    zoom.setAttribute('aria-pressed', zoom.getAttribute('aria-pressed') === 'true' ? 'false' : 'true');
    draw();
  });
  el.seek = (t) => {
    const go = () => { v.currentTime = t + 0.01; held.delete(v); v.play().catch(() => {}); };
    if (v.readyState) go(); else v.addEventListener('loadedmetadata', go, { once: true });
  };
  steps.forEach((li, i) => li.querySelector('button').addEventListener('click', () => el.seek(starts[i])));
  if (still.matches) zoom.setAttribute('aria-pressed', 'false');
  label();
  draw();
  seen.observe(el.querySelector('.lens'));
}
still.addEventListener('change', () => { if (still.matches) document.querySelectorAll('.film video').forEach((v) => v.pause()); });

// Tab lists: arrows move between tabs, and choosing one shows its panel.
function tabs(list, chose) {
  const all = [...list.querySelectorAll('[role="tab"]')];
  const pick = (i, focus) => {
    all.forEach((t, j) => {
      t.setAttribute('aria-selected', i === j);
      t.tabIndex = i === j ? 0 : -1;
      document.getElementById(t.getAttribute('aria-controls')).hidden = i !== j;
    });
    if (focus) all[i].focus();
    chose?.(i);
  };
  all.forEach((t, i) => t.addEventListener('click', () => pick(i)));
  list.addEventListener('keydown', (e) => {
    const i = all.indexOf(document.activeElement), step = { ArrowRight: 1, ArrowLeft: -1 }[e.key];
    if (i >= 0 && step) { e.preventDefault(); pick((i + step + all.length) % all.length, true); }
  });
  return pick;
}

// The tour: each clip plays through, then the next tab takes over. The boat sails along the quay as they play.
for (const stage of document.querySelectorAll('[data-tour]')) {
  const sail = stage.querySelector('.sail');
  const films = [...stage.querySelectorAll('[role="tabpanel"] .film')];
  let on = 0; // a clip just left still draws a frame, so only the chosen one moves the boat
  const at = (p) => sail.style.setProperty('--at', (on + p) / films.length);
  let turn;
  const pick = tabs(stage.querySelector('[role="tablist"]'), (i) => {
    // Going back to an earlier one, the boat turns round for the way there
    sail.classList.toggle('back', i < on);
    clearTimeout(turn);
    turn = setTimeout(() => sail.classList.remove('back'), 2200);
    stage.classList.remove('calm');
    on = i;
    films.forEach((f, j) => { if (j !== i) f.querySelector('video').pause(); });
    at(0);
    const v = films[i].querySelector('video');
    v.currentTime = 0;
    if (!still.matches) { held.delete(v); v.play().catch(() => {}); }
  });
  films.forEach((f, i) => {
    f.addEventListener('tick', (e) => { if (i === on) at(e.detail.d ? e.detail.t / e.detail.d : 0); });
    // The clip's Pause stills the whole harbour
    f.querySelector('.play').addEventListener('click', () => stage.classList.toggle('calm', f.querySelector('video').paused));
    f.querySelector('video').addEventListener('ended', () => { if (i === on) pick((i + 1) % films.length); });
  });
}
for (const s of document.querySelectorAll('[data-switch] [role="tablist"]')) tabs(s);

// The agent's calls follow its clip, and pressing one plays that step.
for (const log of document.querySelectorAll('[data-log]')) {
  const film = log.closest('.console').querySelector('.film');
  const rows = [...log.querySelectorAll('li[data-at]')];
  const at = rows.map((r) => +r.dataset.at);
  film.addEventListener('tick', ({ detail: { t } }) => rows.forEach((r, i) => {
    r.classList.toggle('now', t >= at[i] && (i === rows.length - 1 || t < at[i + 1]));
    r.classList.toggle('done', t >= (at[i + 1] ?? Infinity));
  }));
  rows.forEach((r, i) => r.querySelector('button').addEventListener('click', () => film.seek(at[i])));
}

// The terminal prints its lines one after another, then the names appear, the first time it's seen.
const typed = new IntersectionObserver((all) => {
  for (const { target, isIntersecting } of all) if (isIntersecting) { target.classList.add('typed'); typed.unobserve(target); }
}, { threshold: 0.5 });
for (const t of document.querySelectorAll('[data-type]')) {
  [...t.querySelectorAll('pre > *, .names li')].forEach((line, i) => line.style.setProperty('--i', i));
  typed.observe(t);
}

// Copy buttons, on the install command, the setup snippets and every code block in the guide.
for (const [i, pre] of document.querySelectorAll('.page pre').entries()) {
  const code = pre.querySelector('code') ?? pre;
  code.id ||= `code-${i + 1}`;
  pre.tabIndex = 0;
  const box = document.createElement('div');
  box.className = 'code';
  pre.replaceWith(box);
  box.innerHTML = `<span class="copy"><button type="button" class="copy-button" command="--copy" commandfor="${code.id}" aria-label="Copy code">Copy</button><span class="tip" role="status"></span></span>`;
  box.append(pre);
}
const timers = new WeakMap();
async function copy(button, target) {
  let ok = true;
  try { await navigator.clipboard.writeText(target.innerText.trim()); } catch { ok = false; }
  const tip = button.nextElementSibling;
  clearTimeout(timers.get(button));
  tip.textContent = '';
  requestAnimationFrame(() => { tip.textContent = ok ? 'Copied' : 'Copy failed'; });
  timers.set(button, setTimeout(() => { tip.textContent = ''; }, 2000));
}
if ('CommandEvent' in window) {
  document.addEventListener('command', (e) => { if (e.command === '--copy') copy(e.source, e.target); }, true);
} else {
  document.addEventListener('click', (e) => {
    const b = e.target.closest('button[command="--copy"]');
    const t = b && document.getElementById(b.getAttribute('commandfor'));
    if (t) copy(b, t);
  });
}
