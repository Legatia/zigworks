'use strict';
document.documentElement.classList.replace('no-js', 'js');
const still = matchMedia('(prefers-reduced-motion: reduce)').matches;

/* Tabs */
for (const box of document.querySelectorAll('[data-tabs]')) {
  const tabs = [...box.querySelectorAll('[role=tab]')];
  const pick = (t, focus) => {
    for (const o of tabs) {
      const on = o === t;
      o.setAttribute('aria-selected', on ? 'true' : 'false');
      o.tabIndex = on ? 0 : -1;
      document.getElementById(o.getAttribute('aria-controls')).hidden = !on;
    }
    if (focus) t.focus();
  };
  tabs.forEach((t, i) => {
    t.addEventListener('click', () => pick(t, false));
    t.addEventListener('keydown', (e) => {
      const d = e.key === 'ArrowRight' ? 1 : e.key === 'ArrowLeft' ? -1 : 0;
      if (d) { e.preventDefault(); pick(tabs[(i + d + tabs.length) % tabs.length], true); }
    });
  });
  // The visitor's own system first.
  const ua = navigator.userAgent;
  const mine = /Windows/.test(ua) ? 't-win' : /Linux|X11/.test(ua) && !/Android/.test(ua) ? 't-linux' : null;
  if (mine && box.querySelector('#' + mine)) pick(box.querySelector('#' + mine), false);
}

/* Copy */
for (const b of document.querySelectorAll('[data-copy]')) {
  b.addEventListener('click', async () => {
    try {
      await navigator.clipboard.writeText(document.getElementById(b.dataset.copy).textContent);
      b.textContent = 'Copied';
    } catch { b.textContent = 'Not copied'; }
    setTimeout(() => { b.textContent = 'Copy'; }, 1600);
  });
}

/* The reply is typed once, and the head speaks it. */
const talk = { level: 0, on: false };
const reply = document.querySelector('[data-reply]');
const answers = document.querySelector('.answers');
if (reply && !still) {
  const full = reply.textContent;
  reply.setAttribute('aria-label', full);
  reply.textContent = '';
  let i = 0;
  const step = () => {
    if (i >= full.length) { talk.on = false; answers.classList.add('on'); return; }
    talk.on = true;
    const ch = full[i++];
    reply.textContent = full.slice(0, i);
    setTimeout(step, /[.;:?]/.test(ch) ? 260 : ch === ',' ? 140 : 22);
  };
  setTimeout(step, 900);
} else if (answers) answers.classList.add('on');

/* The head: the desk's base head (head-NOTICE.txt), drawn as its mesh. */
const canvas = document.querySelector('[data-head]');
if (canvas) fetch('head.bin').then((r) => (r.ok ? r.arrayBuffer() : Promise.reject())).then((buf) => {
  const h = new Uint32Array(buf, 0, 4);
  if (h[0] !== 0x4E594547 || h[3] !== 2) return;
  const n = h[1], ne = h[2];
  let o = 16;
  const P = new Int16Array(buf, o, n * 3); o += n * 6;
  const J = new Int16Array(buf, o, n * 3); o += n * 6;
  const B = new Int16Array(buf, o, n * 3); o += n * 6;
  const Nr = new Int8Array(buf, o, n * 4); o += n * 4;
  const E = new Uint16Array(buf, o, ne * 2);
  const sx = new Float32Array(n), sy = new Float32Array(n), face = new Float32Array(n);
  const ctx = canvas.getContext('2d');
  const stage = canvas.parentElement;
  // An edge's colour comes from how far its surface faces the viewer: the rim is magenta, the front cyan.
  const bands = ['rgba(255,43,214,0.55)', 'rgba(150,120,255,0.42)', 'rgba(34,229,255,0.36)', 'rgba(154,243,255,0.5)'];
  let w = 0, hgt = 0, dpr = 1, yaw = -0.35, pitch = 0.02, tyaw = -0.35, tpitch = 0.02, seen = true, blinkAt = 2200, hover = false;

  const size = () => {
    dpr = Math.min(devicePixelRatio || 1, 2);
    w = stage.clientWidth; hgt = stage.clientHeight;
    canvas.width = Math.round(w * dpr); canvas.height = Math.round(hgt * dpr);
  };
  size();
  new ResizeObserver(() => { size(); if (still) draw(0); }).observe(stage);
  new IntersectionObserver((es) => { seen = es[0].isIntersecting; }).observe(canvas);
  stage.addEventListener('pointermove', (e) => {
    const r = stage.getBoundingClientRect();
    hover = true;
    tyaw = ((e.clientX - r.left) / r.width - 0.74) * 1.1;
    tpitch = ((e.clientY - r.top) / r.height - 0.45) * 0.5;
  });
  stage.addEventListener('pointerleave', () => { hover = false; });

  function draw(t) {
    const wide = w >= 760;
    // On a wide stage the head stands to the right of the words; on a narrow one above them.
    const cx = wide ? w * 0.74 : w * 0.5, cy = wide ? hgt * 0.5 : hgt * 0.25;
    const R = wide ? Math.min(hgt * 0.56, w * 0.3) : Math.min(w * 0.4, hgt * 0.23);
    if (!hover) { tyaw = -0.3 + Math.sin(t / 3100) * 0.22; tpitch = 0.02 + Math.sin(t / 4300) * 0.05; }
    yaw += (tyaw - yaw) * 0.06; pitch += (tpitch - pitch) * 0.06;
    let blink = 0;
    if (!still) {
      const d = t - blinkAt;
      if (d > 0) blink = d < 90 ? d / 90 : d < 220 ? 1 - (d - 90) / 130 : 0;
      if (d > 220) blinkAt = t + 2400 + Math.random() * 3600;
      const want = talk.on ? 0.18 + 0.32 * Math.abs(Math.sin(t / 83) * Math.sin(t / 211)) : 0;
      talk.level += (want - talk.level) * 0.3;
    }
    const jaw = talk.level, cyw = Math.cos(yaw), syw = Math.sin(yaw), cp = Math.cos(pitch), sp = Math.sin(pitch), k = R / 30000;
    for (let i = 0, j = 0; i < n; i++, j += 3) {
      const x = P[j] + J[j] * jaw + B[j] * blink, y = P[j + 1] + J[j + 1] * jaw + B[j + 1] * blink, z = P[j + 2] + J[j + 2] * jaw + B[j + 2] * blink;
      const x1 = x * cyw + z * syw, z1 = z * cyw - x * syw;
      const y1 = y * cp - z1 * sp, z2 = z1 * cp + y * sp;
      const f = 1 / (1 - z2 / 140000);
      sx[i] = cx + x1 * k * f; sy[i] = cy - y1 * k * f;
      const q = i * 4, nz1 = Nr[q + 2] * cyw - Nr[q] * syw;
      face[i] = (nz1 * cp + Nr[q + 1] * sp) / 127;
    }
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
    ctx.clearRect(0, 0, w, hgt);
    ctx.lineWidth = 0.6;
    for (let b = 0; b < 4; b++) {
      const lo = [0.02, 0.22, 0.5, 0.8][b], hi = [0.22, 0.5, 0.8, 9][b];
      ctx.beginPath();
      for (let e = 0; e < ne * 2; e += 2) {
        const a = E[e], c = E[e + 1], z = (face[a] + face[c]) / 2;
        if (z < lo || z >= hi) continue;
        ctx.moveTo(sx[a], sy[a]); ctx.lineTo(sx[c], sy[c]);
      }
      ctx.strokeStyle = bands[b];
      ctx.stroke();
    }
  }
  if (still) { draw(0); return; }
  const loop = (t) => { if (seen && !document.hidden) draw(t); requestAnimationFrame(loop); };
  requestAnimationFrame(loop);
}).catch(() => {});
