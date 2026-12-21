// Clips: play while in view, with a pause button of their own; still for people who asked for less motion.
const still = matchMedia('(prefers-reduced-motion: reduce)');
const paused = new WeakSet();
const seen = new IntersectionObserver((all) => {
  for (const { target: v, isIntersecting } of all) {
    if (!isIntersecting) v.pause();
    else if (!still.matches && !paused.has(v)) v.play().catch(() => {});
  }
}, { threshold: 0.35 });
for (const v of document.querySelectorAll('.clip video')) {
  const b = Object.assign(document.createElement('button'), { type: 'button', className: 'play' });
  const show = () => { b.textContent = v.paused ? 'Play' : 'Pause'; b.setAttribute('aria-label', `${b.textContent}: ${v.getAttribute('aria-label')}`); };
  b.addEventListener('click', () => {
    if (v.paused) { paused.delete(v); v.play(); } else { paused.add(v); v.pause(); }
  });
  v.addEventListener('play', show);
  v.addEventListener('pause', show);
  v.controls = false;
  v.after(b);
  show();
  seen.observe(v);
}
still.addEventListener('change', () => { if (still.matches) document.querySelectorAll('.clip video').forEach((v) => v.pause()); });

// Ink: arrows and boxes are drawn when they come into view. Without this script they are simply there.
if (!still.matches) {
  const ink = new IntersectionObserver((all) => {
    for (const e of all) if (e.isIntersecting) { e.target.classList.replace('undrawn', 'drawn'); ink.unobserve(e.target); }
  }, { threshold: 0.3 });
  for (const d of document.querySelectorAll('[data-ink]')) { d.classList.add('undrawn'); ink.observe(d); }
}

// Copy buttons, on the brew command and on every code block.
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

// The live blob: press a box to stop or start it, and the VM's size follows.
const vm = document.querySelector('.vm-live');
if (vm) {
  const boxes = [...vm.querySelectorAll('button')], say = vm.querySelector('output');
  const update = () => {
    const on = boxes.filter((b) => b.ariaPressed === 'true').length;
    vm.style.setProperty('--full', on / boxes.length);
    say.textContent = on === 0 ? 'Nothing running. The VM shrinks back.' : on === boxes.length ? 'All aboard.' : `${on} running. The rest went back to your Mac.`;
    vm.dataset.mood = on === 0 ? 'sleepy' : on === boxes.length ? 'wink' : 'happy';
  };
  for (const b of boxes) b.addEventListener('click', () => { b.ariaPressed = String(b.ariaPressed !== 'true'); update(); });
  update();
}
