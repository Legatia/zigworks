'use strict';
document.documentElement.classList.replace('no-js', 'js');
const still = matchMedia('(prefers-reduced-motion: reduce)').matches;
const $ = (s, el = document) => el.querySelector(s);

/* Tabs */
function tabs(box, onPick) {
  const all = [...box.querySelectorAll('[role=tab]')];
  const pick = (t, focus) => {
    for (const o of all) {
      const on = o === t;
      o.setAttribute('aria-selected', on ? 'true' : 'false');
      o.tabIndex = on ? 0 : -1;
      const panel = o.getAttribute('aria-controls') && document.getElementById(o.getAttribute('aria-controls'));
      if (panel) panel.hidden = !on;
    }
    if (focus) t.focus();
    if (onPick) onPick(t);
  };
  all.forEach((t, i) => {
    t.addEventListener('click', () => pick(t, false));
    t.addEventListener('keydown', (e) => {
      const d = e.key === 'ArrowRight' ? 1 : e.key === 'ArrowLeft' ? -1 : 0;
      if (d) { e.preventDefault(); pick(all[(i + d + all.length) % all.length], true); }
    });
  });
  return pick;
}
const install = $('[data-tabs]');
if (install) {
  const pick = tabs(install);
  // The visitor's own system first.
  const ua = navigator.userAgent;
  const mine = /Windows/.test(ua) ? 't-win' : /Linux|X11/.test(ua) && !/Android/.test(ua) ? 't-linux' : null;
  if (mine) pick(document.getElementById(mine), false);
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

/* The desk's examples. Each is a short scene: what you wrote (or nothing,
   when harness speaks first), its reply, the answers offered, and what the
   side panel and the stage's status line say. */
const scenes = {
  day: {
    you: 'What does tomorrow hold?', at: '21:40', state: 'resting',
    reply: "Dentist at 9:30; leave by 9:05. A parcel from the bookshop arrives before noon. The boiler's service is due this week: shall I book Friday at 10:00?",
    yes: 'Book it', no: 'Not now', needs: 'Boiler service: book Friday 10:00?',
    done: 'Booked: Friday 10:00. It is in your calendar.', lately: 'Booked the boiler service',
  },
  research: {
    you: 'Compare the three flats near Kazimierz.', at: '10:13', state: '1 running, 2 helpers',
    reply: 'On it, with two helpers: one reads the listings, the other checks the commute from each. The comparison will be in House search when they are done.',
  },
  home: {
    at: '14:02', state: '1 urgent item', urgent: true,
    reply: 'The sensor under the kitchen sink has been wet for two minutes. Shall I close the main water valve?',
    yes: 'Close the valve', no: "I'm on it", needs: 'Leak in the kitchen: close the valve?',
    done: 'The valve is closed. I will ask again before opening it.', lately: 'Closed the main water valve',
  },
  errands: {
    at: '18:30', state: 'resting',
    reply: "This week's order from the grocer is ready: 14 items, 212.40 zł, delivery tomorrow between 8:00 and 10:00. Buy it?",
    yes: 'Buy it', no: 'Not now', needs: 'Grocery order: 14 items, 212.40 zł',
    done: 'Ordered. The receipt is in Errands.', lately: 'Ordered the groceries',
  },
};
const talk = { level: 0, on: false };
const desk = $('[data-desk]');
if (desk) {
  const log = $('[data-log]', desk), needs = $('[data-needs]', desk), state = $('[data-state]', desk), lately = $('[data-lately]', desk);
  let run = 0;
  const line = (cls, who, text) => {
    const li = document.createElement('li'), w = document.createElement('span'), p = document.createElement('p');
    li.className = cls; w.className = 'who'; w.textContent = who; p.textContent = text;
    li.append(w, p); log.append(li);
    return p;
  };
  const type = (p, text, then) => {
    const mine = run;
    if (still) { p.textContent = text; then(); return; }
    let i = 0;
    const step = () => {
      if (mine !== run) return;
      if (i >= text.length) { talk.on = false; then(); return; }
      talk.on = true;
      const ch = text[i++];
      p.textContent = text.slice(0, i);
      setTimeout(step, /[.;:?]/.test(ch) ? 240 : ch === ',' ? 130 : 20);
    };
    step();
  };
  const setNeeds = (text, urgent) => {
    needs.textContent = '';
    if (!text) { needs.textContent = 'No open items'; needs.className = 'item none'; return; }
    const dot = document.createElement('span');
    dot.className = 'dot hot';
    needs.className = urgent ? 'item urgent' : 'item';
    needs.append(dot, text);
  };
  const play = (name, wait) => {
    const s = scenes[name], mine = ++run;
    talk.on = false;
    log.textContent = '';
    state.textContent = s.state;
    desk.classList.toggle('urgent', !!s.urgent);
    setNeeds(s.needs, s.urgent);
    if (s.you) line('you', 'you, ' + s.at, s.you);
    setTimeout(() => {
      if (mine !== run) return;
      const p = line('it', 'Alfie, ' + s.at, '');
      type(p, s.reply, () => {
        if (!s.yes) return;
        const row = document.createElement('span');
        row.className = 'answers';
        for (const [label, quiet] of [[s.yes, false], [s.no, true]]) {
          const b = document.createElement('button');
          b.type = 'button'; b.className = quiet ? 'chipbtn quiet' : 'chipbtn'; b.textContent = label;
          b.addEventListener('click', () => {
            row.remove();
            line('you', 'you, ' + s.at, label + '.');
            if (quiet) return;
            setNeeds('', false);
            desk.classList.remove('urgent');
            state.textContent = 'resting';
            type(line('it', 'Alfie, ' + s.at, ''), s.done, () => {
              const li = document.createElement('li'), t = document.createElement('time');
              t.textContent = s.at; li.append(t, s.lately);
              lately.prepend(li);
              while (lately.children.length > 3) lately.lastChild.remove();
            });
          });
          row.append(b);
        }
        p.parentElement.append(row);
      });
    }, wait);
  };
  tabs($('[data-scenes]', desk), (t) => play(t.dataset.scene, 350));
  play('day', still ? 0 : 900);
}

/* Sections: rails that fill as they cross the screen, headings that resolve,
   rows that come in, numbers that count. All of it off under reduced motion. */
const rails = [...document.querySelectorAll('[data-rail]')], bar = $('[data-progress]');
const header = $('.top');
if (header) addEventListener('scroll', () => header.classList.toggle('stuck', scrollY > 8), { passive: true });
let queued = false;
const onScroll = () => {
  queued = false;
  const vh = innerHeight, doc = document.documentElement;
  if (bar) bar.style.setProperty('--p', Math.min(1, scrollY / Math.max(1, doc.scrollHeight - vh)).toFixed(4));
  for (const r of rails) {
    const top = r.getBoundingClientRect().top;
    r.style.setProperty('--p', Math.max(0, Math.min(1, (vh * 0.95 - top) / (vh * 0.6))).toFixed(4));
  }
};
if (!still) {
  addEventListener('scroll', () => { if (!queued) { queued = true; requestAnimationFrame(onScroll); } }, { passive: true });
  addEventListener('resize', onScroll);
  onScroll();
  const count = (el) => {
    const to = +el.dataset.count, t0 = performance.now();
    const step = (t) => {
      const k = Math.min(1, (t - t0) / 1100), e = 1 - Math.pow(1 - k, 3);
      el.textContent = Math.round(to * e).toLocaleString('en-US');
      if (k < 1) requestAnimationFrame(step);
    };
    requestAnimationFrame(step);
  };
  const io = new IntersectionObserver((es) => {
    for (const e of es) {
      if (!e.isIntersecting) continue;
      io.unobserve(e.target);
      e.target.classList.add('in');
      if (e.target.dataset.count) count(e.target);
    }
  });
  for (const group of document.querySelectorAll('.block')) {
    const items = group.querySelectorAll(':scope > h2, :scope > p, .pillars li, .next li, .evidence > div, .tablewrap, :scope > div > h2, :scope > div > h3, :scope > div > p, .does > div, .facts li, .people li, .flow, .install, .state, .rail .tag, [data-count]');
    let i = 0;
    for (const el of items) {
      if (!el.matches('.tag, [data-count]')) { el.classList.add('rv'); el.style.setProperty('--i', String(i++ % 8)); }
      io.observe(el);
    }
  }
}

/* The head: the desk's base head (head-NOTICE.txt) drawn as a scan: the
   surface in contour lines, cyan from the left, magenta behind on the right,
   and a band that passes down it. */
const VS = `
attribute vec3 aPos, aJaw, aBlink; attribute vec4 aNrm;
uniform mat3 uRot; uniform float uJaw; uniform vec2 uScale, uCentre;
varying vec3 vN, vP;
void main() {
  vP = aPos / 30000.0;
  vec3 p = uRot * ((aPos + aJaw * uJaw) / 30000.0);
  float f = 1.0 / (1.0 - p.z / 4.6);
  vN = uRot * aNrm.xyz;
  gl_Position = vec4(uCentre + p.xy * f * uScale, -p.z * 0.5, 1.0);
}`;
const FS = `
#extension GL_OES_standard_derivatives : enable
#ifdef GL_FRAGMENT_PRECISION_HIGH
precision highp float;
#else
precision mediump float;
#endif
uniform float uAlert, uScan; uniform vec3 uBase, uA, uB;
varying vec3 vN, vP;
void main() {
  vec3 n = normalize(vN);
  vec3 rimc = mix(uB, vec3(0.95, 0.28, 0.22), uAlert);
  float key = max(dot(n, normalize(vec3(-0.7, 0.35, 0.6))), 0.0);
  float rim = pow(max(dot(n, normalize(vec3(0.95, 0.12, -0.2))), 0.0), 2.0);
  float f = dot(vP, vec3(0.0, 0.93, 0.37)) * 34.0;
  float w = fwidth(f);
  float d = abs(fract(f - 0.5) - 0.5);
  float line = (1.0 - smoothstep(w * 0.35, w * 1.25, d)) * (1.0 - smoothstep(0.3, 0.75, w));
  float band = exp(-pow((vP.y - uScan) * 7.0, 2.0));
  float s = line * clamp(0.28 + 0.72 * key + rim * 0.7 + band * 0.6, 0.0, 1.0);
  vec3 c = mix(uBase, mix(uA, rimc, clamp(rim * 1.3 - key * 0.4, 0.0, 1.0)), s);
  float a = smoothstep(-0.93, -0.74, vP.y) * (1.0 - (1.0 - smoothstep(-0.42, -0.02, vP.z)) * (1.0 - smoothstep(-0.3, 0.3, vP.y)));
  gl_FragColor = vec4(c * a, a);
}`;
const heads = [...document.querySelectorAll('[data-head]')];
if (heads.length) fetch('head.bin').then((r) => (r.ok ? r.arrayBuffer() : Promise.reject())).then((buf) => { for (const c of heads) head(c, buf); }).catch(() => {});
function head(canvas, buf) {
  const onDesk = canvas.dataset.head === 'desk';
  const h = new Uint32Array(buf, 0, 4);
  if (h[0] !== 0x33594547) return;
  const n = h[1], nt = h[2];
  const gl = canvas.getContext('webgl', { alpha: true, antialias: true, premultipliedAlpha: true });
  if (!gl || !gl.getExtension('OES_standard_derivatives')) return;
  const sh = (kind, src) => { const s = gl.createShader(kind); gl.shaderSource(s, src); gl.compileShader(s); return s; };
  const prog = gl.createProgram();
  gl.attachShader(prog, sh(gl.VERTEX_SHADER, VS)); gl.attachShader(prog, sh(gl.FRAGMENT_SHADER, FS));
  gl.linkProgram(prog);
  if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) { console.error(gl.getProgramInfoLog(prog)); return; }
  gl.useProgram(prog);
  let o = 16;
  const attr = (name, size, type, norm, bytes) => {
    const loc = gl.getAttribLocation(prog, name), at = o;
    o += n * bytes;
    if (loc < 0) return; // in the file, not drawn (the blink shape)
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
    gl.bufferData(gl.ARRAY_BUFFER, new Uint8Array(buf, at, n * bytes), gl.STATIC_DRAW);
    gl.enableVertexAttribArray(loc);
    gl.vertexAttribPointer(loc, size, type, norm, 0, 0);
  };
  attr('aPos', 3, gl.SHORT, false, 6); attr('aJaw', 3, gl.SHORT, false, 6); attr('aBlink', 3, gl.SHORT, false, 6); attr('aNrm', 4, gl.BYTE, true, 4);
  gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, gl.createBuffer()); gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, new Uint16Array(buf, o, nt * 3), gl.STATIC_DRAW);
  const U = (name) => gl.getUniformLocation(prog, name);
  const uRot = U('uRot'), uJaw = U('uJaw'), uScan = U('uScan'), uScale = U('uScale'), uCentre = U('uCentre'), uAlert = U('uAlert'), uBase = U('uBase'), uA = U('uA'), uB = U('uB');
  gl.enable(gl.DEPTH_TEST); gl.depthFunc(gl.LEQUAL);
  gl.enable(gl.BLEND); gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
  gl.clearColor(0, 0, 0, 0);
  // The head takes its colours from the theme around it.
  const tint = () => {
    const cs = getComputedStyle(canvas);
    for (const [u, name] of [[uBase, '--head-base'], [uA, '--head-a'], [uB, '--head-b']]) {
      const v = parseInt(cs.getPropertyValue(name).trim().slice(1), 16);
      gl.uniform3f(u, (v >> 16) / 255, ((v >> 8) & 255) / 255, (v & 255) / 255);
    }
  };
  tint();
  document.addEventListener('themechange', () => { tint(); if (still) draw(0); });

  const stage = canvas.parentElement, pose = $('[data-pose]', stage), mesh = $('[data-mesh]', stage);
  let posed = -1e9, jaw = 0;
  if (mesh) mesh.textContent = n.toLocaleString('en-US') + ' vertices  ' + nt.toLocaleString('en-US') + ' triangles';
  let w = 0, hgt = 0, yaw = -0.42, pitch = 0.02, tyaw = -0.42, tpitch = 0.02, seen = true, hover = false, alert = 0;
  const size = () => {
    const dpr = Math.min(devicePixelRatio || 1, 2);
    w = stage.clientWidth; hgt = stage.clientHeight;
    canvas.width = Math.round(w * dpr); canvas.height = Math.round(hgt * dpr);
    gl.viewport(0, 0, canvas.width, canvas.height);
  };
  size();
  new ResizeObserver(() => { size(); if (still) draw(0); }).observe(stage);
  new IntersectionObserver((es) => { seen = es[0].isIntersecting; }).observe(canvas);
  stage.addEventListener('pointermove', (e) => {
    const r = stage.getBoundingClientRect();
    hover = true;
    tyaw = ((e.clientX - r.left) / r.width - 0.5) * 1.2;
    tpitch = ((e.clientY - r.top) / r.height - 0.45) * 0.5;
  });
  stage.addEventListener('pointerleave', () => { hover = false; });

  function draw(t) {
    const cx = 0.5, cy = onDesk ? 0.54 : 0.5;
    const R = onDesk ? Math.min(hgt * 0.46, w * 0.3) : Math.min(hgt * 0.47, w * 0.42);
    if (!hover) { tyaw = (onDesk ? 0 : -0.36) + Math.sin(t / 3100) * 0.2; tpitch = 0.02 + Math.sin(t / 4300) * 0.05; }
    yaw += (tyaw - yaw) * 0.06; pitch += (tpitch - pitch) * 0.06;
    let scan = 2;
    if (!still) {
      // One pass down the head every six seconds.
      scan = 1.3 - ((t % 6000) / 2600) * 2.6;
      const want = onDesk && talk.on ? 0.16 + 0.34 * Math.abs(Math.sin(t / 83) * Math.sin(t / 211)) : 0;
      jaw += (want - jaw) * 0.3;
    }
    alert += ((onDesk && desk.classList.contains('urgent') ? 1 : 0) - alert) * (still ? 1 : 0.08);
    const cyw = Math.cos(yaw), syw = Math.sin(yaw), cp = Math.cos(pitch), sp = Math.sin(pitch);
    // Column-major: yaw about y, then pitch about x.
    gl.uniformMatrix3fv(uRot, false, [cyw, syw * sp, -syw * cp, 0, cp, sp, syw, -cyw * sp, cyw * cp]);
    gl.uniform1f(uJaw, jaw); gl.uniform1f(uScan, scan); gl.uniform1f(uAlert, alert);
    gl.uniform2f(uScale, 2 * R / w, 2 * R / hgt);
    gl.uniform2f(uCentre, cx * 2 - 1, 1 - cy * 2);
    gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
    gl.drawElements(gl.TRIANGLES, nt * 3, gl.UNSIGNED_SHORT, 0);
    if (pose && t - posed > 120) {
      posed = t;
      pose.textContent = 'yaw ' + yaw.toFixed(2) + '  pitch ' + pitch.toFixed(2) + '  jaw ' + jaw.toFixed(2);
    }
  }
  if (still) { draw(0); return; }
  const loop = (t) => { if (seen && !document.hidden) draw(t); requestAnimationFrame(loop); };
  requestAnimationFrame(loop);
}

/* Theme: the system's, until the visitor picks one. */
const toggle = $('[data-theme-toggle]');
if (toggle) {
  const root = document.documentElement, mq = matchMedia('(prefers-color-scheme: dark)');
  let saved = null;
  try { saved = localStorage.getItem('theme'); } catch {}
  const apply = (t) => {
    if (t) root.dataset.theme = t;
    const dark = (root.dataset.theme || (mq.matches ? 'dark' : 'light')) === 'dark';
    toggle.textContent = dark ? 'Light' : 'Dark';
    toggle.setAttribute('aria-label', dark ? 'Switch to the light theme' : 'Switch to the dark theme');
    document.dispatchEvent(new Event('themechange'));
  };
  toggle.hidden = false;
  apply(saved === 'dark' || saved === 'light' ? saved : null);
  toggle.addEventListener('click', () => {
    const next = toggle.textContent === 'Dark' ? 'dark' : 'light';
    try { localStorage.setItem('theme', next); } catch {}
    apply(next);
  });
  mq.addEventListener('change', () => apply(null));
}
