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

/* The head: the desk's base head (head-NOTICE.txt), lit the way the desk
   lights a portrait: cyan from the left, magenta behind on the right. */
const VS = `
attribute vec3 aPos, aJaw, aBlink; attribute vec4 aNrm;
uniform mat3 uRot; uniform float uJaw, uBlink; uniform vec2 uScale, uCentre;
varying vec3 vN, vO; varying float vEye, vY, vZ;
void main() {
  vY = aPos.y / 30000.0; vZ = aPos.z / 30000.0;
  vec3 p = uRot * ((aPos + aJaw * uJaw + aBlink * uBlink) / 30000.0);
  float f = 1.0 / (1.0 - p.z / 4.6);
  vN = uRot * aNrm.xyz; vO = aNrm.xyz; vEye = aNrm.w * 127.0;
  gl_Position = vec4(uCentre + p.xy * f * uScale, -p.z * 0.5, 1.0);
}`;
const FS = `
precision mediump float;
uniform float uAlert;
varying vec3 vN, vO; varying float vEye, vY, vZ;
void main() {
  vec3 n = normalize(vN);
  vec3 cyan = vec3(0.13, 0.9, 1.0), mag = mix(vec3(1.0, 0.17, 0.84), vec3(1.0, 0.3, 0.24), uAlert);
  float key = pow(max(dot(n, normalize(vec3(-0.8, 0.35, 0.45))), 0.0), 2.0);
  float rim = pow(max(dot(n, normalize(vec3(0.95, 0.12, -0.28))), 0.0), 2.6);
  float top = max(dot(n, vec3(0.0, 1.0, 0.1)), 0.0);
  float edge = pow(1.0 - max(n.z, 0.0), 3.0);
  vec3 c = vec3(0.028, 0.032, 0.062) + cyan * key * 0.36 + mag * rim * 0.95 + vec3(0.3, 0.34, 0.6) * top * 0.08 + cyan * edge * 0.10;
  c += vec3(1.0) * pow(max(dot(n, normalize(vec3(-0.5, 0.45, 1.0))), 0.0), 40.0) * 0.16;
  if (vEye > 0.5) {
    float d = normalize(vO).z;
    vec3 e = vec3(0.05, 0.06, 0.1) + cyan * key * 0.12 + mag * rim * 0.3;
    e = mix(e, cyan * 0.55, smoothstep(0.9, 0.925, d) * (1.0 - smoothstep(0.965, 0.978, d)));
    e = mix(e, vec3(0.0), smoothstep(0.965, 0.978, d));
    c = e + vec3(1.0) * pow(max(dot(n, normalize(vec3(-0.35, 0.4, 1.0))), 0.0), 90.0) * 0.8;
  }
  float a = smoothstep(-0.93, -0.74, vY) * (1.0 - (1.0 - smoothstep(-0.42, -0.02, vZ)) * (1.0 - smoothstep(-0.3, 0.3, vY)));
  gl_FragColor = vec4(c * a, a);
}`;
const canvas = $('[data-head]');
if (canvas) fetch('head.bin').then((r) => (r.ok ? r.arrayBuffer() : Promise.reject())).then((buf) => {
  const h = new Uint32Array(buf, 0, 4);
  if (h[0] !== 0x33594547) return;
  const n = h[1], nt = h[2];
  const gl = canvas.getContext('webgl', { alpha: true, antialias: true, premultipliedAlpha: true });
  if (!gl) return;
  const sh = (kind, src) => { const s = gl.createShader(kind); gl.shaderSource(s, src); gl.compileShader(s); return s; };
  const prog = gl.createProgram();
  gl.attachShader(prog, sh(gl.VERTEX_SHADER, VS)); gl.attachShader(prog, sh(gl.FRAGMENT_SHADER, FS));
  gl.linkProgram(prog);
  if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) { console.error(gl.getProgramInfoLog(prog)); return; }
  gl.useProgram(prog);
  let o = 16;
  const attr = (name, size, type, norm, bytes) => {
    const loc = gl.getAttribLocation(prog, name);
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
    gl.bufferData(gl.ARRAY_BUFFER, new Uint8Array(buf, o, n * bytes), gl.STATIC_DRAW);
    gl.enableVertexAttribArray(loc);
    gl.vertexAttribPointer(loc, size, type, norm, 0, 0);
    o += n * bytes;
  };
  attr('aPos', 3, gl.SHORT, false, 6); attr('aJaw', 3, gl.SHORT, false, 6); attr('aBlink', 3, gl.SHORT, false, 6); attr('aNrm', 4, gl.BYTE, true, 4);
  gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, gl.createBuffer()); gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, new Uint16Array(buf, o, nt * 3), gl.STATIC_DRAW);
  const U = (name) => gl.getUniformLocation(prog, name);
  const uRot = U('uRot'), uJaw = U('uJaw'), uBlink = U('uBlink'), uScale = U('uScale'), uCentre = U('uCentre'), uAlert = U('uAlert');
  gl.enable(gl.DEPTH_TEST); gl.depthFunc(gl.LEQUAL);
  gl.enable(gl.BLEND); gl.blendFunc(gl.ONE, gl.ONE_MINUS_SRC_ALPHA);
  gl.clearColor(0, 0, 0, 0);

  const stage = canvas.parentElement;
  let w = 0, hgt = 0, yaw = -0.42, pitch = 0.02, tyaw = -0.42, tpitch = 0.02, seen = true, blinkAt = 2200, hover = false, alert = 0;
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
    tyaw = ((e.clientX - r.left) / r.width - 0.77) * 1.2;
    tpitch = ((e.clientY - r.top) / r.height - 0.45) * 0.5;
  });
  stage.addEventListener('pointerleave', () => { hover = false; });

  function draw(t) {
    const wide = w >= 760;
    // On a wide stage the head stands to the right of the words; on a narrow one above them.
    const cx = wide ? 0.77 : 0.5, cy = wide ? 0.5 : 0.25;
    const R = wide ? Math.min(hgt * 0.5, w * 0.27) : Math.min(w * 0.4, hgt * 0.22);
    if (!hover) { tyaw = -0.36 + Math.sin(t / 3100) * 0.2; tpitch = 0.02 + Math.sin(t / 4300) * 0.05; }
    yaw += (tyaw - yaw) * 0.06; pitch += (tpitch - pitch) * 0.06;
    let blink = 0;
    if (!still) {
      const d = t - blinkAt;
      if (d > 0) blink = d < 90 ? d / 90 : d < 220 ? 1 - (d - 90) / 130 : 0;
      if (d > 220) blinkAt = t + 2400 + Math.random() * 3600;
      const want = talk.on ? 0.16 + 0.34 * Math.abs(Math.sin(t / 83) * Math.sin(t / 211)) : 0;
      talk.level += (want - talk.level) * 0.3;
    }
    alert += ((desk && desk.classList.contains('urgent') ? 1 : 0) - alert) * (still ? 1 : 0.08);
    const cyw = Math.cos(yaw), syw = Math.sin(yaw), cp = Math.cos(pitch), sp = Math.sin(pitch);
    // Column-major: yaw about y, then pitch about x.
    gl.uniformMatrix3fv(uRot, false, [cyw, syw * sp, -syw * cp, 0, cp, sp, syw, -cyw * sp, cyw * cp]);
    gl.uniform1f(uJaw, talk.level); gl.uniform1f(uBlink, blink); gl.uniform1f(uAlert, alert);
    gl.uniform2f(uScale, 2 * R / w, 2 * R / hgt);
    gl.uniform2f(uCentre, cx * 2 - 1, 1 - cy * 2);
    gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
    gl.drawElements(gl.TRIANGLES, nt * 3, gl.UNSIGNED_SHORT, 0);
  }
  if (still) { draw(0); return; }
  const loop = (t) => { if (seen && !document.hidden) draw(t); requestAnimationFrame(loop); };
  requestAnimationFrame(loop);
}).catch(() => {});
