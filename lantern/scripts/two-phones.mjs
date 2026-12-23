// Two (and a third) phones on the node, in a real Chrome: they join, text,
// ask who is OK, call each other with sound, and lose the node and find it
// again. Needs Node 22 and Chrome; the microphone is Chrome's own test tone.
//
//   node scripts/two-phones.mjs path/to/lantern [folder for pictures]
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { get } from "node:https";

// With NODE=https://lantern.home:PORT (a node elsewhere, reached through a
// tunnel to this machine) it starts none, and leaves out losing it.
const [bin, pictures] = process.argv.slice(2);
const elsewhere = process.env.NODE;
if (!bin && !elsewhere) { console.error("usage: node scripts/two-phones.mjs path/to/lantern [folder for pictures]"); process.exit(2); }
const chrome = [process.env.CHROME, "C:/Program Files/Google/Chrome/Application/chrome.exe", "/usr/bin/google-chrome", "/usr/bin/chromium", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"].find((p) => p && existsSync(p));
if (!chrome) { console.log("SKIP: no Chrome here (CHROME=path names one)"); process.exit(0); }

const dir = mkdtempSync(join(tmpdir(), "lantern-"));
const http = 18080 + (process.pid % 900), https = http + 1000;
const sleep = (ms) => new Promise((ok) => setTimeout(ok, ms));
let failed = 0, count = 0;
const check = (what, ok, more = "") => { count++; if (!ok) failed++; console.log(`${ok ? "ok" : "not ok"} ${count} - ${what}${ok ? "" : " " + more}`); };

let server, folder = "state";
const start = async (...more) => {
  server = spawn(bin, ["serve", "--http", String(http), "--https", String(https), "--state", join(dir, folder), "--wifi", "LANTERN", "--password", "test-1234", ...more], { stdio: "inherit" });
  // (another node on this port answers as well: then this one has ended)
  for (let i = 0; i < 50 && !ended(); i++) { try { if ((await fetch(`http://127.0.0.1:${http}/api/about`)).ok) { await sleep(300); if (!ended()) return; } } catch {} await sleep(100); }
  throw new Error("the node didn't start");
};
const ended = () => server.exitCode !== null || server.signalCode !== null;
const stop = async () => { if (ended()) return; const gone = new Promise((ok) => server.once("exit", ok)); server.kill(); await gone; };

const browser = spawn(chrome, ["--headless=new", "--mute-audio", "--remote-debugging-port=0", `--user-data-dir=${join(dir, "chrome")}`, "--no-first-run", "--disable-gpu", "--ignore-certificate-errors", "--use-fake-device-for-media-stream", "--use-fake-ui-for-media-stream", "--autoplay-policy=no-user-gesture-required", "--host-resolver-rules=MAP lantern.home 127.0.0.1", "about:blank"], { stdio: ["ignore", "ignore", "pipe"] });
const wsUrl = await new Promise((ok, no) => { let t = ""; browser.stderr.on("data", (d) => { t += d; const m = /ws:\/\/\S+/.exec(t); if (m) ok(m[0]); }); setTimeout(() => no(new Error("Chrome didn't start")), 20000); });
const ws = new WebSocket(wsUrl);
await new Promise((ok) => ws.addEventListener("open", ok));
let id = 0;
const waiting = new Map(), keys = new Map(), told = new Map(); // (told: how often a phone's secret went over the plain page)
ws.addEventListener("message", (e) => { const m = JSON.parse(e.data); if (m.id && waiting.has(m.id)) { waiting.get(m.id)(m); waiting.delete(m.id); } if (m.method === "Network.responseReceived") keys.set(m.sessionId, (m.params.response.securityDetails || {}).keyExchangeGroup); if (m.method === "Network.requestWillBeSent" && m.params.request.url.startsWith("http:") && m.params.request.headers["X-Lantern"]) told.set(m.sessionId, (told.get(m.sessionId) || 0) + 1); });
const cdp = (method, params = {}, sessionId) => new Promise((ok, no) => { const n = ++id; waiting.set(n, (m) => (m.error ? no(new Error(method + ": " + m.error.message)) : ok(m.result))); ws.send(JSON.stringify({ id: n, method, params, sessionId })); });

// each phone is a browser of its own: nothing shared
// (with `beside`: another tab of that one)
async function phone(url, language = "en-GB", beside = null) {
  const { browserContextId } = beside || (await cdp("Target.createBrowserContext"));
  const { targetId } = await cdp("Target.createTarget", { url: "about:blank", browserContextId });
  const { sessionId: s } = await cdp("Target.attachToTarget", { targetId, flatten: true });
  await cdp("Page.enable", {}, s);
  await cdp("Network.enable", {}, s);
  await cdp("Emulation.setDeviceMetricsOverride", { width: 390, height: 780, deviceScaleFactor: 2, mobile: true }, s);
  await cdp("Emulation.setUserAgentOverride", { userAgent: "Mozilla/5.0 (Linux; Android 16) Chrome/140 Mobile", acceptLanguage: language }, s);
  await cdp("Page.navigate", { url }, s);
  const p = {
    browserContextId,
    eval: async (js) => { const r = await cdp("Runtime.evaluate", { expression: js, awaitPromise: true, returnByValue: true, userGesture: true }, s); if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text); return r.result.value; },
    until: async (js, ms = 8000) => { const end = Date.now() + ms; while (Date.now() < end) { try { if (await p.eval(js)) return true; } catch {} await sleep(100); } return false; },
    // what runs in it before each page's own
    first: (source) => cdp("Page.addScriptToEvaluateOnNewDocument", { source }, s),
    go: (to) => cdp("Page.navigate", { url: to }, s),
    click: (sel) => p.eval(`document.querySelector(${JSON.stringify(sel)}).click()`),
    text: (sel) => p.eval(`document.querySelector(${JSON.stringify(sel)}).textContent`),
    join: async (name) => { await p.until(`!document.getElementById("join").hidden`); await p.eval(`document.getElementById("name").value = ${JSON.stringify(name)}; document.getElementById("joinForm").requestSubmit()`); return p.until(`!document.getElementById("here").hidden && S.me > 0`); },
    open: (name) => p.eval(`[...document.querySelectorAll("#people button")].find((b) => b.querySelector(".who").firstChild.data === ${JSON.stringify(name)}).click()`),
    say: (text) => p.eval(`document.getElementById("say").value = ${JSON.stringify(text)}; document.getElementById("sayForm").requestSubmit()`),
    shot: async (name) => { if (pictures) writeFileSync(join(pictures, name + ".png"), Buffer.from((await cdp("Page.captureScreenshot", { format: "png" }, s)).data, "base64")); },
    // what its https connection got its keys from, as Chrome sees it
    keys: () => keys.get(s),
    told: () => told.get(s) || 0,
    dark: () => cdp("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: "dark" }] }, s),
    // sound that came in over the call: bytes, and whether it was more than silence
    heard: () => p.eval(`(async () => { let b = 0, e = 0; (await C.pc.getStats()).forEach((r) => { if (r.type === "inbound-rtp" && r.kind === "audio") { b += r.bytesReceived; e += r.totalAudioEnergy || 0; } }); return { b, e }; })()`),
    path: () => p.eval(`(async () => { const st = await C.pc.getStats(); let l; st.forEach((r) => { if (r.type === "candidate-pair" && r.state === "succeeded") l = st.get(r.localCandidateId); }); return l ? l.candidateType : ""; })()`),
  };
  return p;
}

try {
  if (!elsewhere) await start();
  const page = elsewhere || `https://127.0.0.1:${https}/`;
  const anna = await phone(page), marek = await phone(page, "pl-PL"), ola = await phone(elsewhere || `http://127.0.0.1:${http}/`);
  await anna.shot("1-join");
  check("a phone joins with a name", await anna.join("Anna"));
  check("another, whose page is in Polish", (await marek.join("Marek")) && (await marek.text("#imOk")) === "U mnie wszystko dobrze");
  check("a third on the plain page", await ola.join("Ola"));
  check("the https page has post-quantum keys, and node and Chrome agree", anna.keys() === "X25519MLKEM768" && (await anna.eval(`call("about").then((a) => a.keys)`)) === "X25519MLKEM768", String(anna.keys()));
  const older = await new Promise((ok) => get({ host: "127.0.0.1", port: new URL(page).port, path: "/api/about", headers: { host: "lantern.home" }, servername: "lantern.home", ecdhCurve: "X25519", rejectUnauthorized: false }, (r) => { let b = ""; r.on("data", (d) => { b += d; }); r.on("end", () => ok(JSON.parse(b).keys)); }).on("error", (e) => ok(e.message)));
  check("a phone that knows only the older keys gets in with those", older === "X25519", String(older));
  check("each sees who is there", (await anna.until(`S.people.size === 3`)) && (await marek.until(`document.querySelectorAll("#people li").length === 3`)));

  await anna.open("Everyone"); await marek.open("Wszyscy"); await ola.open("Everyone");
  await anna.say("Is everybody here?");
  check("a text to everyone reaches everyone", (await marek.until(`document.getElementById("texts").textContent.includes("Is everybody here?")`)) && (await ola.until(`document.getElementById("texts").textContent.includes("Is everybody here?")`)));
  await marek.say("Tak, zażółć <b>gęślą</b> jaźń 👍");
  check("with every letter, and nothing in it runs", (await anna.until(`document.getElementById("texts").textContent.includes("zażółć <b>gęślą</b> jaźń 👍")`)) && (await anna.eval(`!document.querySelector("#texts b")`)));
  await anna.shot("2-everyone");
  await anna.click("#back"); await marek.click("#back"); await ola.click("#back");
  await sleep(300);
  await anna.open("Marek"); await anna.say("Only for you");
  check("a text to one reaches the one", await marek.until(`[...S.texts.values()].some((m) => m.text === "Only for you") && document.querySelector("#people .new")`));
  await sleep(500);
  check("and nobody else", !(await ola.eval(`[...S.texts.values()].some((m) => m.text === "Only for you")`)));

  await ola.click("#needHelp"); await ola.click("#askAll");
  check("a call for help comes first in the list, in red", await marek.until(`(document.querySelector("#people li.needs .who") || {}).firstChild?.data === "Ola"`));
  check("everyone is asked whether they are OK", await marek.until(`document.getElementById("asked").textContent.startsWith("Ola pyta")`));
  await marek.click("#imOk");
  check("and the answer is seen", await ola.until(`document.querySelector("#people .state.ok")`));
  await anna.eval(`(() => { const f = window.fetch; let no = 2; window.fetch = (u, o) => { if (!String(u).endsWith("/state")) return f(u, o); if (!no--) window.fetch = f; return no < 0 ? f(u, o) : Promise.resolve(new Response('{"error":"slow"}', { status: 429 })); }; })()`);
  await anna.click("#needHelp");
  check("a call for help that is refused says so", await anna.until(`$("stateError").textContent.startsWith("Your call for help hasn't gone out yet") && $("stateError").checkVisibility()`));
  await anna.shot("12-help-waits");
  check("and goes out all the same", (await marek.until(`[...S.people.values()].find((p) => p.name === "Anna").state === "help"`)) && (await anna.until(`!$("stateError").textContent && $("needHelp").getAttribute("aria-pressed") === "true"`)));
  await anna.click("#imOk"); await marek.until(`[...S.people.values()].find((p) => p.name === "Anna").state === "ok"`);
  await marek.dark(); await marek.shot("3-people-dark"); await ola.shot("4-plain-page");
  if (!elsewhere) check("the plain page can't call and says how", (await ola.eval(`!canCall() || window.isSecureContext`)) && (await ola.eval(`!document.getElementById("secureHint").hidden`)));

  check("a call can be made to who can take one", await anna.until(`!document.getElementById("callThem").hidden`));
  await anna.click("#callThem");
  check("it rings at the other end", await marek.until(`document.getElementById("call").open && !document.getElementById("callTake").hidden && document.getElementById("callWho").textContent === "Anna dzwoni do ciebie"`));
  await marek.shot("5-ringing");
  await marek.click("#callTake");
  check("answered, both are connected", (await anna.until(`C.up`, 15000)) && (await marek.until(`C.up`, 15000)));
  await sleep(2500);
  const a = await anna.heard(), m = await marek.heard();
  check("sound comes in at both ends", a.b > 3000 && m.b > 3000 && a.e > 0 && m.e > 0, JSON.stringify({ a, m }));
  check("straight from phone to phone", (await anna.path()) === "host", await anna.path());
  await anna.shot("6-in-call");
  await ola.eval(`fetch("/api/signal", { method: "POST", headers: { "X-Lantern": S.token }, body: JSON.stringify({ to: S.people.get(S.me).id === 1 ? 2 : 1, data: JSON.stringify({ kind: "offer", call: "x", sdp: "v=0" }) }) })`);
  await sleep(600);
  check("a second caller doesn't break in", (await anna.eval(`C.up`)) && (await marek.eval(`C.up`)));
  await marek.click("#callEnd");
  check("hung up, it ends at both ends", (await anna.until(`!C.id && document.getElementById("callState").textContent === "The call has ended."`)) && (await marek.eval(`!C.id && !document.getElementById("call").open`)));
  check("and the microphones are let go", await anna.eval(`C.mic === null`));
  await anna.click("#callEnd");
  await anna.click("#callThem");
  await marek.until(`C.ringing`); await marek.click("#callEnd");
  check("a declined call says so", await anna.until(`document.getElementById("callState").textContent === "They can't talk now."`));
  await anna.click("#callEnd");
  await marek.until(`!C.id`);
  await anna.click("#callThem");
  check("called again at once it doesn't ring, and the caller hears why", (await anna.until(`document.getElementById("callState").textContent === "They can't talk now."`)) && (await marek.eval(`!$("call").open && !C.no`)));
  await anna.click("#callEnd");
  check("who rings and hangs up a hundred times is heard five times, and gets one answer", (await marek.eval(`(async () => {
    const f = window.fetch, before = calls, from = 4000000000;
    let steps = 0;
    window.fetch = (u, o) => { steps += String(u).endsWith("/signal"); return f(u, o); };
    for (let i = 0; i < 100; i++) { onSignal(from, { kind: "offer", call: "c" + i, sdp: "v=0" }); onSignal(from, { kind: "bye", call: "c" + i }); }
    await new Promise((ok) => setTimeout(ok, 500));
    window.fetch = f;
    $("call").close();
    return (calls - before) + " " + steps;
  })()`)) === "5 1");
  await marek.eval(`(window.before = true, location.reload())`);
  await marek.until(`!window.before && S.me > 0 && S.seq > 0`); await sleep(700);
  check("the page opened anew, a declined call doesn't ring once more", await marek.eval(`!$("call").open && !C.no && !rang.size`));
  check("after a call ended muted, the next one is not", await (async () => {
    await anna.click("#callThem");
    await marek.until(`C.ringing`); await marek.click("#callTake");
    if (!(await anna.until(`C.up`, 15000))) return false;
    await anna.click("#callMute");
    const muted = await anna.eval(`$("callMute").textContent === "Unmute" && C.mic.getTracks().every((t) => !t.enabled)`);
    await anna.click("#callEnd"); await marek.until(`!C.id`); await marek.eval(`$("call").close()`);
    await anna.click("#callThem");
    await marek.until(`C.ringing`); await marek.click("#callTake");
    const up = await anna.until(`C.up`, 15000);
    const open = await anna.eval(`$("callMute").textContent === "Mute" && C.mic.getTracks().every((t) => t.enabled)`);
    await anna.click("#callEnd"); await marek.until(`!C.id`); await marek.eval(`$("call").close()`);
    return muted && up && open;
  })());
  check("hung up while the browser asks for the microphone, it is let go", await anna.eval(`(async () => {
    const d = navigator.mediaDevices, ask = d.getUserMedia.bind(d);
    let give, got;
    d.getUserMedia = async (w) => { got = await ask(w); await new Promise((ok) => { give = ok; }); return got; };
    $("callThem").click();
    while (!give) await new Promise((ok) => setTimeout(ok, 20));
    $("callEnd").click(); give();
    await new Promise((ok) => setTimeout(ok, 200));
    delete d.getUserMedia;
    return got.getTracks().every((t) => t.readyState === "ended") && !C.mic && !C.pc;
  })()`));

  // what a call is called is the caller's to choose: hanging up has to end the
  // microphone all the same
  await marek.eval(`(() => {
    const d = navigator.mediaDevices, ask = d.getUserMedia.bind(d);
    window.given = []; window.hold = null;
    d.getUserMedia = async (w) => { const s = await ask(w); given.push(...s.getTracks()); if (hold) await hold; return s; };
    window.live = () => given.filter((t) => t.readyState !== "ended").length;
  })()`);
  const offer = (name) => anna.eval(`(async () => {
    const pc = window.odd = new RTCPeerConnection();
    pc.addTransceiver("audio");
    await pc.setLocalDescription(await pc.createOffer());
    await send([...S.people.values()].find((p) => p.name === "Marek").id, { kind: "offer", call: ${JSON.stringify(name)}, sdp: pc.localDescription.sdp });
  })()`);
  const shut = async (p) => { await p.eval(`if ($("call").open) $("callEnd").click(); if ($("call").open) $("callEnd").click()`); };
  let odd = "";
  for (const name of ["", 7, null, ["x"], "x".repeat(65)]) {
    await offer(name);
    await sleep(500);
    if (!(await marek.eval(`$("call").open`))) continue;
    odd += JSON.stringify(name).slice(0, 12) + " rang; ";
    await marek.click("#callTake"); await sleep(700); await shut(marek);
    if (await marek.eval(`live()`)) odd += "its microphone stayed on; ";
  }
  check("a call without a proper name of its own doesn't ring, and leaves no microphone on", !odd, odd);
  await marek.eval(`(() => { let go; hold = new Promise((ok) => { go = ok; }); window.go = () => { hold = null; go(); }; })()`);
  await offer("again");
  await marek.until(`!$("callTake").hidden`); await marek.click("#callTake");
  await marek.until(`given.length > 0 && live() > 0`); await shut(marek);
  await marek.eval(`keep.set("over", null)`); // (or it wouldn't ring at all)
  await offer("again");
  await marek.until(`!$("callTake").hidden`);
  await marek.eval(`go()`);
  await sleep(500);
  check("hung up while the browser asks, and called again by the same name: it rings, and nothing is on", (await marek.eval(`$("call").open && !$("callTake").hidden && !C.pc && !C.mic && live() === 0`)));
  await marek.click("#callTake");
  check("answered then, it has the microphone, and hung up it hasn't", (await marek.until(`C.mic && live() === 1`)) && (await (async () => { await shut(marek); return marek.eval(`live() === 0 && !C.mic && !$("call").open`); })()));
  // the network slow, "sent" comes only when the two are connected already (and
  // the clocks of both pages run ten times as fast: 40 s are 4)
  for (const p of [anna, marek]) await p.eval(`(() => {
    const st = window.setTimeout, f = window.fetch;
    window.setTimeout = (g, ms, ...a) => st(g, ms >= 20000 ? ms / 10 : ms, ...a);
    window.fetch = async (u, o) => { const r = await f(u, o); if (String(u).endsWith("/signal") && !C.up) for (let i = 0; i < 60 && !C.up; i++) await new Promise((ok) => st(ok, 50)); return r; };
    window.usual = () => { window.setTimeout = st; window.fetch = f; };
  })()`);
  await anna.click("#callThem");
  await marek.until(`C.ringing`); await marek.click("#callTake");
  const joined = (await anna.until(`C.up`)) && (await marek.until(`C.up`));
  await sleep(5000);
  check("a call set up over a slow network isn't cut by the time it had for that", joined && (await anna.eval(`C.up`)) && (await marek.eval(`C.up`)));
  for (const p of [anna, marek]) await p.eval(`usual()`);
  await shut(anna); await marek.until(`!C.no`); await shut(marek);

  await anna.click("#back").catch(() => {});
  await anna.until(`!$("here").hidden`); await anna.open("Marek");
  await anna.say("ż".repeat(501));
  check("a text that is too long stays to be made shorter", (await anna.eval(`$("say").value.length === 501 && $("sayError").textContent.startsWith("That's too long")`)) && !(await anna.eval(`S.out.length`)));
  await anna.shot("10-too-long");
  await anna.say("ż".repeat(500));
  check("and at its longest it goes", (await marek.until(`[...S.texts.values()].some((m) => m.text === "ż".repeat(500))`)) && (await anna.eval(`$("say").value === "" && $("sayError").textContent === ""`)));

  await ola.eval(`(() => { const f = window.fetch; window.fetch = (u, o) => { if (!String(u).includes("/news")) return f(u, o); window.fetch = f; return Promise.reject(new TypeError("lost")); }; })()`);
  await ola.click("#imOk"); // (which is news, so that it asks again)
  check("one question lost, the page says so, and soon that all is well", (await ola.until(`S.lost`)) && (await ola.until(`!S.lost && document.getElementById("line").textContent.includes("here")`, 5000)));

  const link = page + "#t=" + (await ola.eval(`S.token`));
  const other = await phone(link);
  check("a link that says who one is asks first", (await other.until(`!$("brought").hidden && $("broughtWhat").textContent === "Go on as Ola?"`)) && (await other.eval(`!S.token && !location.hash`)));
  await other.shot("8-go-on-as");
  await other.click("#broughtNo");
  check("and no is no", (await other.until(`!$("join").hidden`)) && (await other.eval(`!S.token && !keep.get("token")`)));
  // Ola's own phone goes on from the plain page (a node elsewhere has none here)
  const same = elsewhere ? await phone(link) : ola, old = await ola.eval(`S.token`), plain = await ola.eval(`location.origin + "/"`);
  if (!elsewhere) await ola.click("#secureLink");
  await same.until(`!$("brought").hidden`);
  // a second tab with the same link, asked at the same time
  const tab = await phone(link, "en-GB", same);
  await tab.until(`!$("brought").hidden`);
  // the node takes the new secret, and the page is closed before it hears so
  await same.eval(`(() => { const f = window.fetch; window.fetch = (u, o) => { const r = f(u, o); if (!String(u).endsWith("/renew")) return r; return r.then(() => { window.taken = true; return new Promise(() => {}); }); }; })()`);
  await same.click("#broughtYes");
  const taken = await same.until(`window.taken`);
  await same.eval(`location.reload()`);
  check("yes goes on as that person, over a page closed too early too", taken && (await same.until(`!window.taken && S.me > 0 && S.people.get(S.me).name === "Ola" && !keep.get("changing")`)));
  await tab.click("#broughtYes");
  check("and so does the second tab", (await tab.until(`S.me > 0 && S.people.get(S.me).name === "Ola"`)) && (await tab.eval(`S.token`)) === (await same.eval(`S.token`)));
  const late = await phone(link, "en-GB", same);
  check("a tab opened with that link later is who one is, and isn't asked to join", await late.until(`S.me > 0 && S.people.get(S.me).name === "Ola" && $("join").hidden`));
  check("with a new secret: the one from the plain page opens nothing any more", (await same.eval(`S.token.length === 32 && keep.get("token") === S.token && S.token !== ${JSON.stringify(old)}`)) && (await same.eval(`fetch("/api/news?after=0", { headers: { "X-Lantern": ${JSON.stringify(old)} } }).then((r) => r.status)`)) === 401);
  if (!elsewhere) {
    await ola.go(plain);
    check("back on the plain page, it says where to go on", await ola.until(`!$("join").hidden && !$("joinMoved").hidden && $("joinMovedLink").href.startsWith("https:") && !S.token`));
    await ola.shot("11-moved");
    await ola.click("#joinMovedLink");
    check("and there one is still who one was, unasked", await ola.until(`location.protocol === "https:" && S.me > 0 && S.people.get(S.me).name === "Ola"`));
  }
  // the secret changed by one tab while the other's call for help is on its way
  await tab.eval(`(() => { const f = window.fetch; window.fetch = async (u, o) => { if (String(u).endsWith("/state")) { window.fetch = f; await new Promise((ok) => { window.go = ok; }); } return f(u, o); }; })()`);
  await tab.click("#needHelp"); await tab.until(`window.go`);
  await same.eval(`(async () => { const t = "ab".repeat(16); await call("renew", { token: t }); keep.set("was", S.token); S.token = t; keep.set("token", t); })()`);
  await tab.eval(`window.go()`);
  check("a call for help isn't lost when another tab changes the secret", (await anna.until(`[...S.people.values()].find((p) => p.name === "Ola").state === "help"`)) && (await tab.until(`!$("stateError").textContent`)));
  await sleep(500);
  check("and both tabs are still who they were", (await tab.eval(`S.running && S.token === "ab".repeat(16) && $("join").hidden && S.people.get(S.me).name === "Ola"`)) && (await same.eval(`S.running && $("join").hidden`)));

  // a node whose disk is full
  const jan = await phone(page);
  await jan.join("Jan");
  const was = await jan.eval(`S.token`), jan2 = await phone(page + "#t=" + was);
  await jan2.until(`!$("brought").hidden`);
  await jan2.eval(`(() => { const f = window.fetch; window.fetch = (u, o) => String(u).endsWith("/renew") ? Promise.resolve(new Response('{"error":"kept"}', { status: 503 })) : f(u, o); })()`);
  await jan2.click("#broughtYes");
  check("a new secret the node couldn't write down: one goes on with the old one, and reads so", await jan2.until(`S.me > 0 && S.token === ${JSON.stringify(was)} && $("heard").textContent.startsWith("The network has no room")`));
  await jan2.shot("13-heard");
  await jan2.eval(`location.reload()`);
  check("opened again, it is changed", await jan2.until(`S.me > 0 && S.token !== ${JSON.stringify(was)} && !$("heard").textContent && !keep.get("changing")`));

  if (!elsewhere) {
  await stop();
  check("the node gone, the page says so", await anna.until(`S.lost && document.getElementById("line").classList.contains("lost")`, 6000));
  await anna.say("Written while away");
  check("a text waits", await anna.until(`document.querySelector("#texts li.waiting")`));
  await anna.shot("7-lost");
  await marek.click("#needHelp");
  check("a call for help waits too, and the page says so", await marek.until(`$("stateError").textContent.startsWith("Twoja prośba o pomoc jeszcze nie wyszła")`, 12000));
  await start();
  check("the node back, the text goes, once", (await marek.until(`[...S.texts.values()].filter((m) => m.text === "Written while away").length === 1`, 15000)) && (await anna.until(`!document.querySelector("#texts li.waiting") && !S.lost`)));
  check("and so does the call for help", await anna.until(`[...S.people.values()].find((p) => p.name === "Marek").state === "help"`, 8000));
  check("and everyone is still who they were", (await marek.eval(`S.people.get(S.me).name`)) === "Marek" && (await marek.eval(`[...S.texts.values()].some((m) => m.text === "Is everybody here?")`)));

  // the node set up anew: its numbers mean other people
  await stop();
  await anna.until(`S.lost`, 6000);
  await anna.say("Marek only, waiting");
  rmSync(join(dir, "state", "kept.jsonl"));
  await start();
  await marek.eval(`(S.heard = true, setTap("ok", S.token), stating = true)`);
  await marek.until(`!$("join").hidden`, 15000);
  await marek.eval(`stating = false`);
  const eve = await phone(page), zoe = await phone(page);
  await eve.join("Eve"); await zoe.join("Zoe"); await marek.join("Marek"); // Zoe has the number Marek had
  check("the node set up anew, one joins again", await anna.join("Anna"));
  check("and what was between a phone and the old node isn't carried over", await marek.eval(`!$("heard").textContent && !tapped() && S.people.get(S.me).state === "none"`));
  await sleep(1500);
  const read = (p) => p.eval(`[...S.texts.values()].some((m) => m.text === "Marek only, waiting")`);
  check("a text waiting for one goes to nobody there unasked", (await zoe.eval(`S.me`)) === 2 && !(await read(eve)) && !(await read(zoe)) && !(await read(marek)));
  check("and its writer is asked", await anna.until(`!$("unsent").hidden && $("unsentList").textContent.includes("to Marek") && $("unsentList").querySelector(".main").disabled`));
  await anna.shot("9-unsent");
  check("who was picked is forgotten at yet another node", await anna.eval(`(() => {
    const s = () => $("unsentList").querySelector("select"), was = S.node;
    s().value = [...s().options].find((o) => o.text === "Eve").value; s().dispatchEvent(new Event("change"));
    draw(); const kept = s().value !== "";
    atNode("another"); draw();
    const gone = s().value === "" && $("unsentList").querySelector(".main").disabled && !keep.names("out.").some((k) => json(k).pick);
    atNode(was); draw();
    return kept && gone;
  })()`));
  await anna.eval(`(() => { const s = $("unsentList").querySelector("select"); s.value = [...s.options].find((o) => o.text === "Marek").value; s.dispatchEvent(new Event("change")); $("unsentList").querySelector(".main").click(); })()`);
  check("sent where the writer says", (await marek.until(`[...S.texts.values()].some((m) => m.text === "Marek only, waiting")`)) && !(await read(zoe)) && (await anna.until(`$("unsent").hidden`)));

  // a node whose plain page only leads on: who joined on it before is still who
  // they were, with the page open or opened again
  const iza = await phone(plain), jo = await phone(plain);
  await iza.join("Iza"); await jo.join("Jo");
  await stop();
  await iza.until(`S.lost`, 6000); await jo.until(`S.lost`, 6000);
  const before = iza.told() + jo.told();
  await iza.click("#needHelp");
  await start("--plain", "link");
  await jo.go(plain);
  check("a node for https alone: its plain page only leads on", (await jo.until(`!$("only").hidden && $("onlyLink").href.startsWith("https:")`)) && (await jo.eval(`$("join").hidden && $("here").hidden && !$("stateError").textContent`)));
  check("one that was open too, and it says that the call for help waits", (await iza.until(`!$("only").hidden && $("stateError").checkVisibility() && $("stateError").textContent.startsWith("Your call for help hasn't gone out yet. It goes out from")`)) && (await iza.eval(`$("here").hidden && !$("line").textContent`)));
  await iza.shot("14-only-https");
  await sleep(2000);
  check("neither says its secret there once more, nor has the link it before it is tapped", before > 0 && iza.told() + jo.told() === before && (await iza.eval(`!$("onlyLink").href.includes("#")`)), `${before} ${iza.told()} ${jo.told()}`);
  await iza.go(plain);
  check("loaded again, it still says that the call waits", await iza.until(`!$("only").hidden && $("stateError").textContent.startsWith("Your call for help hasn't gone out yet. It goes out from")`));
  check("and the node takes nothing there", (await jo.eval(`call("say", { to: 0, text: "x", n: 1 }).then(() => "", (e) => e.why)`)) === "plain");
  for (const p of [iza, jo]) { await p.click("#onlyLink"); await p.until(`!$("brought").hidden`); await p.click("#broughtYes"); }
  check("to where one goes on as who one was", (await jo.until(`location.protocol === "https:" && S.me > 0 && S.people.get(S.me).name === "Jo"`)) && (await iza.until(`S.me > 0 && S.people.get(S.me).name === "Iza"`)));
  check("and the call for help goes out from there, only that", (await anna.until(`[...S.people.values()].find((p) => p.name === "Iza").state === "help"`, 15000)) && (await anna.eval(`[...S.people.values()].find((p) => p.name === "Jo").state === "none"`)) && (await iza.until(`!$("stateError").textContent && !tapped()`)));
  const odd = await phone(page + "#t=" + "0".repeat(32) + "&help", "en-GB", anna);
  check("a link with a secret that is nobody's calls for no help", (await odd.until(`S.me > 0 && S.people.get(S.me).name === "Anna" && $("stateError").textContent.endsWith("Tap it again here.")`)) && (await odd.eval(`!tapped() && S.people.get(S.me).state !== "help"`)));

  // the question who one is, with a call for help waiting for the answer
  const state = (name) => anna.eval(`[...S.people.values()].find((p) => p.name === ${JSON.stringify(name)}).state`);
  const waits = `!$("brought").hidden && $("stateError").textContent.endsWith("It goes out once you say who you are.")`;
  const again = `S.me > 0 && $("here").checkVisibility() && $("stateError").textContent.endsWith("Tap it again here.")`;
  const vic = await phone(page); await vic.join("Vic");
  const lent = await phone(page + "#t=" + (await eve.eval(`S.token`)) + "&help", "en-GB", vic);
  check("asked who one is, the page says that the call for help waits for that", await lent.until(waits));
  await lent.shot("15-who-waits");
  await eve.eval(`(async () => { const t = "cd".repeat(16); await call("renew", { token: t }); S.token = t; keep.set("token", t); })()`);
  await lent.click("#broughtYes");
  check("a yes that comes too late calls for nobody's help, and says so", (await lent.until(again)) && (await lent.eval(`S.people.get(S.me).name`)) === "Vic" && (await state("Vic")) !== "help" && (await state("Eve")) !== "help");
  await lent.eval(`location.hash = "#t=" + "cd".repeat(16) + "&help"`);
  check("a link opened in a tab that shows the page already asks too, and leaves the address", (await lent.until(waits)) && (await lent.eval(`!location.hash`)));
  await lent.click("#broughtNo");
  check("and after a no it says that the call hasn't gone out", (await lent.until(again)) && (await state("Vic")) !== "help" && (await state("Eve")) !== "help");
  // (all of them are one address to the node, which takes 24 connections from one)
  for (const p of [lent, vic, odd, iza, marek]) await p.go("about:blank");
  const jos = await jo.eval(`S.token`);
  const later = await phone(page + "#t=" + jos + "&help");
  await later.until(waits); await stop();
  await later.click("#broughtYes"); await later.until(`S.lost && changing()`); await later.go("about:blank");
  await start("--plain", "link");
  await later.go(page);
  check("a yes while the node is away, and the page closed: the call goes out when it is open again", (await later.until(`S.me > 0 && S.people.get(S.me).name === "Jo"`)) && (await anna.until(`[...S.people.values()].find((p) => p.name === "Jo").state === "help"`, 15000)) && (await later.eval(`!keep.get("changing")`)));
  const zoes = page + "#t=" + (await zoe.eval(`S.token`)), one = await phone(zoes), two = await phone(zoes, "en-GB", one);
  for (const p of [one, two]) await p.until(`!$("brought").hidden`);
  await Promise.all([one.click("#broughtYes"), two.click("#broughtYes")]);
  check("two tabs that say yes at once are both that person", (await one.until(`S.me > 0 && S.people.get(S.me).name === "Zoe"`)) && (await two.until(`S.me > 0 && S.people.get(S.me).name === "Zoe"`)) && (await one.eval(`S.token`)) === (await two.eval(`S.token`)));

  // a yes that waits for the node, and what comes after it; on a node of its own
  for (const p of [later, one, two, jo, zoe, eve, anna]) await p.go("about:blank");
  await stop(); folder = "state2"; await start("--plain", "link");
  const wim = await phone(page); await wim.join("Wim");
  const person = (name) => wim.eval(`call("join", { name: ${JSON.stringify(name)} }, 10000, "").then((j) => j.token)`);
  const secret = {}; for (const n of ["Ada", "Ben", "Cyd", "Dov", "Eli", "Gus"]) secret[n] = await person(n);
  const link = (name, tap = "") => page + "#t=" + secret[name] + tap;
  const sees = (name, s) => `[...S.people.values()].find((p) => p.name === ${JSON.stringify(name)}).state ${s}`;
  const is = (name) => `S.running && S.me > 0 && (S.people.get(S.me) || {}).name === ${JSON.stringify(name)}`;
  // (asks for a new secret go out once the gate is open)
  const gate = `(() => { const f = window.fetch; window.gate = new Promise((ok) => { window.open_ = ok; }); window.fetch = async (u, o) => { if (String(u).endsWith("/renew")) { await window.gate; return f(u, { ...o, signal: undefined }); } return f(u, o); }; })()`;

  const ada = await phone(link("Ada", "&ok")), ben = await phone(link("Ben", "&help")), cyd = await phone("about:blank"), eli = await phone(link("Eli", "&help"), "en-GB", wim);
  await cyd.first(`if (!sessionStorage.ahead) { sessionStorage.ahead = 1; const n = Date.now; Date.now = () => n() + 3600000; }`); await cyd.go(link("Cyd", "&help"));
  const four = [ada, ben, cyd, eli], waitsHere = `(changing().tap || keep.get("tap"))`;
  for (const p of four) await p.until(`!$("brought").hidden`);
  await stop();
  for (const p of four) { await p.click("#broughtYes"); await p.until(`S.lost && changing() && tapWaits()`.replace("tapWaits()", waitsHere)); }
  check("a yes while the node is away says that the call for help waits", await eli.eval(`$("stateError").textContent.endsWith("Stay on this page: I keep trying.")`));
  await wim.click("#imOk");
  for (const p of [ada, ben, cyd]) await p.go("about:blank");
  await start("--plain", "link");
  await ada.go(link("Ada", "&help"));
  check("a newer call for help goes before an I'm OK that waited", (await ada.until(is("Ada"))) && (await wim.until(sees("Ada", `=== "help"`))));
  await ben.go(page + "#t=" + (await wim.eval(`S.token`)));
  await ben.until(`!$("brought").hidden`); await ben.click("#broughtNo");
  check("a no to being another leaves the yes from before, and its call for help", (await ben.until(is("Ben"))) && (await wim.until(sees("Ben", `=== "help"`))));
  await cyd.go(page);
  check("a call kept with a clock that was ahead isn't sent by itself later, and the page says so", (await cyd.until(is("Cyd"))) && (await cyd.until(`$("stateError").textContent.endsWith("Tap it again here.") && !tapped()`)) && (await wim.eval(sees("Cyd", `!== "help"`))));
  check("an I'm OK in another tab takes the place of a call that waits", (await eli.until(is("Eli"))) && (await wim.until(sees("Wim", `=== "ok"`))) && (await wim.eval(sees("Eli", `!== "help"`))) && (await eli.eval(`$("stateError").textContent.endsWith("Tap it again here.")`)));

  // a tab that sleeps in the middle of it
  const asleep = await phone("about:blank"); await asleep.first(gate); await asleep.go(link("Dov", "&help"));
  await asleep.until(`!$("brought").hidden`); await asleep.click("#broughtYes"); await asleep.until(`changing()`);
  const awake = await phone(page, "en-GB", asleep);
  check("another tab doesn't wait for one that sleeps: it is that person, and the call for help goes out", (await awake.until(is("Dov"))) && (await wim.until(sees("Dov", `=== "help"`))));
  await awake.click("#imOk"); await wim.until(sees("Dov", `=== "ok"`));
  await asleep.eval(`window.open_()`);
  check("woken, the first is that person too, and calls for help no more", (await asleep.until(is("Dov"))) && (await sleep(500), await wim.eval(sees("Dov", `=== "ok"`))) && (await asleep.eval(`S.token`)) === (await awake.eval(`S.token`)));
  const form = await phone(page); await form.until(`!$("join").hidden`);
  const slow = await phone("about:blank", "en-GB", form); await slow.first(gate); await slow.go(link("Gus", "&help"));
  await slow.until(`!$("brought").hidden`); await slow.click("#broughtYes"); await slow.until(`changing()`);
  await form.join("Hal");
  check("a name given in another tab says that the call that waited hasn't gone out", await form.until(`${is("Hal")} && $("stateError").textContent.endsWith("Tap it again here.")`));
  await form.go("about:blank"); await form.go(page);
  check("a new name ends a yes from before", (await form.until(is("Hal"))) && (await form.eval(`!changing()`)) && (await wim.eval(sees("Gus", `!== "help"`))));

  await wim.open("Everyone"); await wim.eval(`$("say").value = "half a sen"`);
  await wim.eval(`location.hash = "#t=" + "0".repeat(32) + "&help"`);
  check("a link opened over a text that is being written leaves the text", (await wim.until(`${again} && !location.hash`)) && (await wim.eval(`$("say").value`)) === "half a sen");
  await wim.eval(`(() => { const f = window.fetch; window.fetch = (u, o) => (String(u).endsWith("/state") ? Promise.resolve(new Response('{"error":"slow"}', { status: 429 })) : f(u, o)); $("needHelp").click(); })()`);
  await wim.until(`$("stateError").textContent.endsWith("I keep trying.")`); await wim.eval(`window.before = true; location.hash = "#t=" + "0".repeat(32)`);
  check("and over a call for help that waits, that goes out", await wim.until(`!window.before && !location.hash && S.me > 0 && S.people.get(S.me).state === "help"`));
  const bare = await phone("about:blank"); await bare.first(`Object.defineProperty(window, "localStorage", { get() { throw new Error("none"); } }); Object.defineProperty(navigator, "locks", { value: { request() { throw new DOMException("none", "SecurityError"); } } })`);
  await bare.go(page + "#t=" + (await cyd.eval(`S.token`)) + "&help"); await bare.until(`!$("brought").hidden`); await bare.click("#broughtYes");
  check("in a browser that keeps nothing one goes on as who one was too, and the call for help goes out", (await bare.until(is("Cyd"))) && (await wim.until(sees("Cyd", `=== "help"`))));

  // which tap was the last one: in two tabs, on two phones, and in pages closed meanwhile
  for (const p of [wim, ...four, asleep, awake, form, slow, bare]) await p.go("about:blank");
  await stop(); folder = "state3"; await start("--plain", "link");
  const kim = await phone(page); await kim.join("Kim");
  for (const n of ["Max", "Ned", "Pia", "Rob", "Tom", "Uma"]) secret[n] = await kim.eval(`call("join", { name: "${n}" }, 10000, "").then((j) => j.token)`);
  const kimSees = (name, s) => kim.until(sees(name, s)), stays = async (name, s) => { await sleep(700); return kim.eval(sees(name, s)); };
  const tapAgain = `$("stateError").textContent.endsWith("hasn't gone out. Tap it again here.")`;
  const tooOld = `$("stateError").textContent.endsWith("so it no longer counts. Tap it again here.")`;
  const lea = await phone("about:blank"); await lea.first(gate.replace("/renew", "/state")); await lea.go(page); await lea.join("Lea");
  const lea2 = await phone(page, "en-GB", lea); await lea2.until(is("Lea"));
  await lea.click("#imOk"); await sleep(50); await lea2.click("#needHelp"); await kimSees("Lea", `=== "help"`);
  await lea.eval(`window.open_()`);
  check("an I'm OK that comes in after a later call for help from another tab doesn't take it back", await stays("Lea", `=== "help"`));
  await lea2.click("#imOk");
  check("one that was tapped after it does", await kimSees("Lea", `=== "ok"`));

  const max = await phone(link("Max", "&ok")), ned = await phone(link("Ned", "&ok")), pia = await phone(link("Pia", "&help")), kept = [max, ned, pia];
  for (const p of kept) await p.until(`!$("brought").hidden`);
  await stop();
  for (const p of kept) { await p.click("#broughtYes"); await p.until(`S.lost && changing() && tapWaits()`.replace("tapWaits()", waitsHere)); await p.go("about:blank"); }
  await lea.until(`S.lost`); await lea.click("#needHelp"); await sleep(100); await lea.go("about:blank");
  await start("--plain", "link");
  check("a call for help from a page closed meanwhile goes out from another of that person", await kimSees("Lea", `=== "help"`));
  await kim.eval(`call("state", { state: "help" }, 10000, "${secret.Max}")`); await kimSees("Max", `=== "help"`);
  await max.go(page); await max.until(is("Max"));
  check("nor does one that was kept take back a call made on another phone", await stays("Max", `=== "help"`));
  await ned.go(page + "#t=" + "0".repeat(32) + "&help");
  check("nor does one go out after a newer tap for help, though that one's link is dead", (await ned.until(is("Ned"))) && (await stays("Ned", `=== "none"`)) && (await ned.eval(tapAgain)));
  await pia.go(link("Rob")); await pia.until(`!$("brought").hidden`); await pia.click("#broughtYes");
  check("a yes to being another says that the call for help from before hasn't gone out", (await pia.until(is("Rob"))) && (await pia.until(tapAgain)) && (await stays("Rob", `=== "none"`)) && (await kim.eval(sees("Pia", `=== "none"`))));

  const tom = await phone(link("Tom", "&help"), "en-GB", pia); await tom.until(`!$("brought").hidden`);
  await stop(); await tom.click("#broughtYes"); await tom.until(`S.lost && changing()`); await pia.until(`S.lost`); await pia.click("#needHelp"); await sleep(100);
  for (const p of [pia, tom]) await p.go("about:blank");
  await start("--plain", "link"); await tom.go(page);
  check("so does a page after a call from another of its tabs that was closed too early", (await tom.until(is("Tom"))) && (await tom.until(tapAgain)));
  const uma = await phone("about:blank"); await uma.first(`if (!sessionStorage.gated) { sessionStorage.gated = 1; ${gate.replace("/renew", "/state")}; }`);
  await uma.go(link("Uma", "&help")); await uma.until(`!$("brought").hidden`); await uma.click("#broughtYes"); await uma.until(is("Uma")); await uma.go("about:blank"); await uma.go(page);
  check("a page closed between the yes and the call sends it when it is open again", await kimSees("Uma", `=== "help"`));
  const long = await phone("about:blank"); await long.first(`(() => { const f = window.fetch; window.fetch = (u, o) => (String(u).endsWith("/renew") ? Promise.reject(new TypeError("away")) : f(u, o)); })()`);
  await long.go(link("Pia", "&help")); await long.until(`!$("brought").hidden`); await long.click("#broughtYes"); await long.until(`S.lost && changing()`);
  await long.eval(`for (const k of ["changing", "tap"]) { const v = JSON.parse(keep.get(k)); if (v && v.at) keep.set(k, JSON.stringify({ ...v, at: v.at - 700000, tried: v.at - 700000 })); }`); await sleep(2500);
  const soon = await phone(page, "en-GB", long);
  check("a page that has waited for long keeps its call when another tab is opened", (await soon.until(is("Pia"))) && (await kimSees("Pia", `=== "help"`)));

  // nothing goes out as somebody else: neither a call for help nor a text
  for (const p of [kim, lea, lea2, max, ned, pia, tom, uma, long, soon]) await p.go("about:blank");
  await stop(); folder = "state4"; await start("--plain", "link");
  const kit = await phone(page), ann = await phone(page), bob = await phone(page), cat = await phone(page);
  await kit.join("Kit"); await ann.join("Ann"); await bob.join("Bob"); await cat.join("Cat");
  for (const p of [ann, bob, cat]) await p.until(`S.me > 0`);
  const kitSees = (name, s) => kit.until(sees(name, s)), still = async (name, s) => { await sleep(700); return kit.eval(sees(name, s)); };
  await stop();
  for (const p of [ann, bob, cat]) { await p.until(`S.lost`); await p.click("#needHelp"); await p.until(`$("stateError").textContent.endsWith("I keep trying.")`); }
  rmSync(join(dir, "state4", "kept.jsonl")); await start("--plain", "link"); await kit.join("Kit");
  const asks = `!$("join").hidden && /^Your call for help hasn't gone out yet. It goes out if you give the same name as before, by \\d+:\\d\\d( [AP]M)?[.]$/.test($("stateError").textContent)`;
  check("at a node set up anew the page asks for the name, for the call for help too", (await ann.until(asks, 15000)) && (await bob.until(asks, 15000)) && (await cat.until(asks, 15000)));
  await ann.join("Ann"); await bob.join("Nina");
  check("under the same name the call goes out", await kitSees("Ann", `=== "help"`));
  check("under another it doesn't, and the page says so", (await bob.until(`${is("Nina")} && ${tapAgain}`)) && (await still("Nina", `=== "none"`)));
  const fay = await kit.eval(`call("join", { name: "Fay" }, 10000, "").then((j) => j.token)`);
  await cat.go(page + "#t=" + fay); await cat.until(`!$("brought").hidden`); await cat.click("#broughtYes");
  check("nor as the person of a link", (await cat.until(`${is("Fay")} && ${tapAgain}`)) && (await still("Fay", `=== "none"`)));

  // (holds up a page's next tap, or answers all of them by itself until told otherwise)
  const slow1 = (ms) => `(() => { const f = window.fetch; window.back = () => { window.fetch = f; }; window.fetch = async (u, o) => { if (!String(u).endsWith("/state")) return f(u, o); if (!${ms}) return new Response('{"error":"slow"}', { status: 429 }); window.back(); await new Promise((ok) => setTimeout(ok, ${ms})); return f(u, o); }; })()`;
  const dan = await phone(page); await dan.join("Dan"); await dan.until(`S.me > 0`);
  await dan.eval(slow1(0)); await dan.click("#needHelp"); await dan.until(`$("stateError").textContent.endsWith("I keep trying.")`);
  const eva = await kit.eval(`call("join", { name: "Eva" }, 10000, "").then((j) => j.token)`), dans = await dan.eval(`S.token`);
  const dan2 = await phone(page + "#t=" + eva, "en-GB", dan); await dan2.until(`!$("brought").hidden`); await dan2.click("#broughtYes"); await dan2.until(is("Eva"));
  await kit.eval(`call("renew", { token: "ef".repeat(16) }, 10000, "${dans}")`); await dan.eval(`window.back()`);
  check("nor as whom the phone became in another tab", (await dan.until(`${is("Eva")} && ${tapAgain}`, 45000)) && (await still("Eva", `=== "none"`)));
  const gil = await phone(page), hal = await phone(page); await gil.join("Gil"); await hal.join("Hal"); await gil.until(`S.me > 0`); await hal.until(`S.me > 0`);
  await gil.eval(slow1(600)); await gil.click("#needHelp"); await sleep(200); await gil.click("#imOk");
  check("an I'm OK right after a call for help that is still on its way takes it back", (await kitSees("Gil", `=== "ok"`)) && (await still("Gil", `=== "ok"`)));
  await hal.eval(slow1(0)); await hal.click("#imOk"); await hal.until(`$("stateError").textContent.endsWith("I keep trying.")`);
  await hal.eval(`(() => { const t = json("tap"); keep.set("tap", JSON.stringify({ ...t, at: t.at + 300000, tried: t.tried + 300000 })); window.back(); })()`);
  check("with the clock set back, an I'm OK that waited isn't taken for a new one", (await hal.until(tapAgain)) && (await still("Hal", `=== "none"`)));
  await ann.click("#imOk"); await kitSees("Ann", `=== "ok"`);

  await stop();
  for (const p of [ann, bob, gil, hal]) await p.until(`S.lost`);
  await bob.click("#imOk"); await bob.until(`$("stateError").textContent.endsWith("I keep trying.")`);
  await bob.eval(`location.hash = "#t=" + S.token + "&help"`); await sleep(300);
  await ann.click("#needHelp"); await hal.click("#imOk"); await gil.open("Everyone"); await gil.say("Gil wrote this"); await sleep(300);
  for (const p of [ann, gil, hal]) await p.go("about:blank");
  await start("--plain", "link");
  check("one's own link with a call for help, opened over an I'm OK that waits: the call goes out", (await kitSees("Nina", `=== "help"`)) && (await bob.until(`!S.lost && !tapped()`)) && (await still("Nina", `=== "help"`)));
  await kit.until(`!S.lost`); await kit.click("#askAll"); await kit.until(`S.asked.at > 0`); await hal.go(page);
  check("an I'm OK from before the question to all doesn't answer it", (await hal.until(`${is("Hal")} && $("asked").textContent.startsWith("Kit")`)) && (await still("Hal", `=== "none"`)));
  const gils = await kit.eval(`S.texts.size`);
  await gil.go(page + "#t=" + (await cat.eval(`S.token`))); await gil.until(`!$("brought").hidden`); await gil.click("#broughtYes");
  check("a text that waited doesn't go out as somebody else: its writer is asked", (await gil.until(`${is("Fay")} && !$("unsent").hidden && $("unsentList").textContent.includes("Written under another name, to Everyone")`)) && (await sleep(500), await kit.eval(`S.texts.size`)) === gils);
  await gil.shot("16-as-other");
  check("and the secret one had as the other isn't kept", await gil.eval(`!keep.get("tap")`));
  await ann.go(page + "#t=" + (await gil.eval(`S.token`)) + "&ok"); await ann.until(`!$("brought").hidden`); await ann.click("#broughtYes");
  check("an I'm OK as another doesn't hide that one's call for help hasn't gone out", (await ann.until(`${is("Fay")} && ${tapAgain}`)) && (await still("Fay", `=== "none"`)) && (await kit.eval(sees("Ann", `=== "none"`))));

  // the name given again: in two tabs, written otherwise, or too late
  for (const p of [kit, ann, bob, cat, dan, dan2, gil, hal]) await p.go("about:blank");
  await stop(); folder = "state5"; await start("--plain", "link");
  const anew = async () => { rmSync(join(dir, "state5", "kept.jsonl")); await start("--plain", "link"); await jim.join("Jim"); };
  const jim = await phone(page); await jim.join("Jim");
  const jimSees = (name, s) => jim.until(sees(name, s)), remains = async (name, s) => { await sleep(700); return jim.eval(sees(name, s)); };
  const token = (name) => jim.eval(`call("join", { name: "${name}" }, 10000, "").then((j) => j.token)`);
  const helps = async (p, tap = "#needHelp") => { await p.click(tap); await p.until(`$("stateError").textContent.includes("I keep trying.")`); };
  const amy = await phone(page), bea = await phone(page), lou = await phone(page), moe = await phone(page), ned2 = await phone(page);
  await token("Lou");
  await amy.join("Amy"); await bea.join("Bea"); await lou.join("Lou"); await moe.join("Moe"); await ned2.join("Ned");
  const amy2 = await phone(page, "en-GB", amy), bea2 = await phone(page, "en-GB", bea);
  await amy2.until(is("Amy")); await bea2.until(is("Bea")); await lou.until(is("Lou 2")); await moe.until(is("Moe")); await ned2.until(is("Ned"));
  // (opened again while the node is away, as from the phone's own store)
  await moe.first(`if (sessionStorage.away) { const f = window.fetch; window.fetch = (u, o) => (sessionStorage.away ? Promise.reject(new TypeError("away")) : f(u, o)); }`);
  await moe.eval(`sessionStorage.away = 1`); await moe.go(page); await moe.until(`!$("here").hidden && S.lost`);
  await stop();
  for (const p of [amy, amy2, bea, bea2, lou, ned2]) await p.until(`S.lost`);
  for (const p of [amy, bea, lou, moe, ned2]) await helps(p);
  await anew(); await moe.eval(`sessionStorage.removeItem("away")`);
  check("asked for the name again, each tab says until when the call waits for it", (await Promise.all([amy, amy2, bea, bea2, lou, moe, ned2].map((p) => p.until(asks, 15000)))).every(Boolean));
  await lou.shot("17-same-name");
  await amy.join("Amy"); await jimSees("Amy", `=== "help"`); await amy2.join("amy");
  check("the name given in both tabs, both are that one person, whose call went out", (await amy2.until(`${is("Amy")} && !$("stateError").textContent`)) && (await amy.eval(`S.token`)) === (await amy2.eval(`S.token`)) && (await jim.eval(`[...S.people.values()].filter((p) => /^amy/i.test(p.name)).length`)) === 1);
  await bea.join("Nia"); await bea.until(`${is("Nia")} && ${tapAgain}`); await bea2.join("Bea");
  check("another name given in the first, the second doesn't go on promising the call", (await bea2.until(`${is("Bea")} && ${tapAgain}`)) && (await remains("Bea", `=== "none"`)) && (await jim.eval(sees("Nia", `=== "none"`))));
  await lou.join("lou");
  check("who was Lou 2 and is lou now is the same person", await jimSees("lou", `=== "help"`));
  await moe.join("  MOE ");
  check("so is one whose page was opened again before the call", await jimSees("MOE", `=== "help"`));
  await ned2.eval(`(() => { const t = json("tap"); keep.set("tap", JSON.stringify({ ...t, tried: t.tried - 700000 })); })()`); await ned2.join("Ned");
  check("after more than ten minutes a call needs a new tap", (await ned2.until(`${is("Ned")} && ${tapAgain}`)) && (await remains("Ned", `=== "none"`)));
  check("Flat 3 and Flat 4 are two, and so are Ann and Anna", await jim.eval(`fits("Ann", " ann 2") && fits("Ann  2", "ann") && !fits("Flat 3", "Flat 4") && !fits("Ann", "Anna") && !fits("", "Ann") && !fits("", "")`));

  // one tab is in again at a node set up anew, the other hasn't heard of it
  for (const p of [bea, bea2, lou, moe, ned2]) await p.go("about:blank");
  await amy2.eval(`(() => { const f = window.fetch; window.fetch = (u, o) => Promise.reject(new TypeError("away")); window.back = () => { window.fetch = f; }; })()`);
  await stop(); await amy2.until(`S.lost`); await anew();
  await amy.until(`!$("join").hidden`, 15000); await amy.join("Amy"); await helps(amy2); await amy2.eval(`window.back()`);
  check("a call from a tab that was out of reach goes out as the same person at the new node", (await jimSees("Amy", `=== "help"`)) && (await amy2.until(`${is("Amy")} && !$("stateError").textContent`)));

  // whose call for help waits, and whose goes out
  const una = await phone(page), rays = await token("Ray"); await una.join("Una"); await una.until(is("Una"));
  await una.eval(slow1(0)); await helps(una);
  await una.go(page + "#t=" + rays + "&help");
  check("a link of another, with a call for help too: the question says whose waits, and whose will go out", await una.until(`!$("brought").hidden && $("stateError").textContent === "Una's call for help hasn't gone out yet. If you go on as Ray, it won't. Only Ray's will."`));
  await una.shot("18-whose-call");
  await una.click("#broughtNo");
  check("after a no the one that waited goes out, and only that", (await jimSees("Una", `=== "help"`)) && (await remains("Ray", `=== "none"`)) && (await una.until(`!$("stateError").textContent`)));
  await una.click("#imOk"); await jimSees("Una", `=== "ok"`);
  await una.eval(slow1(0)); await helps(una);
  await una.eval(`(() => { S.running = false; const t = json("tap"); setTimeout(() => keep.set("tap", JSON.stringify({ ...t, tried: Date.now() - 700000 })), 1700); })()`); await sleep(2000);
  await una.go(page + "#t=" + rays + "&ok");
  const unas = await una.until(`!$("brought").hidden && $("stateError").textContent === "Una's call for help hasn't gone out yet. If you go on as Ray, it won't."`);
  await una.click("#broughtYes");
  check("an old call isn't dropped without a word for an I'm OK of another", unas && (await una.until(`${is("Ray")} && ${tapAgain}`)) && (await remains("Ray", `=== "none"`)));

  // texts: two tabs keep one list, and none goes out as somebody else
  const said = (text) => jim.eval(`[...S.texts.values()].filter((m) => m.text === ${JSON.stringify(text)}).map((m) => (S.people.get(m.from) || {}).name).join()`);
  const mute = `(() => { const f = window.fetch; window.fetch = (u, o) => (String(u).endsWith("/say") ? Promise.reject(new TypeError("away")) : f(u, o)); window.back = () => { window.fetch = f; }; })()`;
  const vera = await phone(page), kims = await token("Kim"); await vera.join("Vera"); await vera.until(is("Vera"));
  await vera.eval(mute); await vera.open("Everyone"); await vera.say("Vera, from the first tab");
  const vera2 = await phone("about:blank", "en-GB", vera); await vera2.first(mute); await vera2.go(page); await vera2.until(is("Vera"));
  await vera.say("Vera, a second one"); await vera2.eval(`window.back()`); await vera2.open("Everyone"); await vera2.say("Vera, from the other tab");
  await jim.until(`[...S.texts.values()].some((m) => m.text === "Vera, from the other tab")`);
  await vera.go("about:blank"); await vera.go(page);
  check("a text of a tab that was closed isn't lost when another tab has sent its own", (await jim.until(`[...S.texts.values()].some((m) => m.text === "Vera, a second one")`)) && (await said("Vera, from the first tab")) === "Vera");
  await vera2.go("about:blank"); await vera.until(is("Vera")); await vera.eval(mute); await vera.open("Everyone"); await vera.say("Vera, not for Kim");
  await vera2.go(page + "#t=" + kims); await vera2.until(`!$("brought").hidden`); await vera2.click("#broughtYes"); await vera2.until(`${is("Kim")} && !$("unsent").hidden`);
  await vera2.eval(`[...$("unsentList").querySelectorAll("li")].find((l) => l.textContent.includes("not for Kim")).querySelector(".quiet").click()`);
  await vera.eval(`window.back()`); await jim.click("#imOk"); // (which is news, so that it tries again)
  await vera.until(`!S.out.length`);
  check("a text deleted in one tab doesn't go out from another", (await sleep(500), await said("Vera, not for Kim")) === "" && (await vera.eval(`!S.out.length && S.people.get(S.me).name === "Vera"`)));
  await vera2.go("about:blank");
  await vera.eval(`(() => { const f = window.fetch, open = new Promise((ok) => { window.open_ = ok; }); window.fetch = async (u, o) => { if (String(u).endsWith("/say") && !window.once) { window.once = 1; throw new TypeError("away"); } if (String(u).endsWith("/about")) await open; return f(u, { ...o, signal: undefined }); }; })()`);
  await vera.eval(`$("here").hidden || [...document.querySelectorAll("#people button")][0].click()`); await vera.say("Vera, one"); await vera.until(`S.lost`); await vera.say("Vera, two");
  const veras = await vera.eval(`S.token`), third = await phone(page + "#t=" + (await token("Zac")), "en-GB", vera);
  await third.until(`!$("brought").hidden`); await third.click("#broughtYes"); await third.until(is("Zac"));
  await jim.eval(`call("renew", { token: "fe".repeat(16) }, 10000, "${veras}")`);
  const became = await vera.until(`S.token === keep.get("token")`, 40000); await vera.eval(`window.open_()`);
  check("a text that waits for the node doesn't go out as whom the phone became meanwhile", became && (await vera.until(`${is("Zac")} && !$("unsent").hidden`)) && (await sleep(500), (await said("Vera, one")) + (await said("Vera, two"))) === "");

  // one person in two tabs, and two people with one name
  for (const p of [jim, amy, amy2, una, vera, vera2, third]) await p.go("about:blank");
  await stop(); folder = "state6"; await start("--plain", "link");
  const lee = await phone(page); await lee.join("Lee");
  const leeSees = (name, s) => lee.until(sees(name, s)), keeps = async (name, s) => { await sleep(700); return lee.eval(sees(name, s)); };
  const made = (name) => lee.eval(`call("join", { name: "${name}" }, 10000, "").then((j) => j.token)`), line = (p) => p.text("#stateError");
  const again6 = async (first = stop) => { await first(); rmSync(join(dir, "state6", "kept.jsonl")); await start("--plain", "link"); await lee.join("Lee"); };
  // (out of reach alone, once the question that is out has its answer)
  const cut = async (p) => {
    await p.eval(`(() => { const f = window.fetch; window.fetch = () => Promise.reject(new TypeError("away")); window.back = () => { window.fetch = f; }; })()`);
    await lee.eval(`call("say", { to: 0, text: "news", n: 0 })`); await p.until(`S.lost`);
  };
  const asked = async (url, beside) => { const p = await phone(url, "en-GB", beside); await p.until(`!$("brought").hidden`); return p; };

  const nia = await phone(page); await nia.join("Nia"); await cut(nia); await helps(nia);
  const nia2 = await asked(page + "#t=" + (await made("Ray")), nia), wont = await line(nia2);
  await nia2.click("#broughtYes"); await nia2.until(`${is("Ray")} && ${tapAgain}`); await nia.eval(`window.back()`);
  check("a yes to being another ends the call in a tab that is still open too, as the question says", wont === "Nia's call for help hasn't gone out yet. If you go on as Ray, it won't." && (await nia.until(`!S.lost && ${tapAgain}`)) && (await keeps("Nia", `=== "none"`)) && (await lee.eval(sees("Ray", `=== "none"`))));
  for (const p of [nia, nia2]) await p.go("about:blank");

  const ann1 = await phone(page), ron = await phone(page); await ann1.join("Ann"); await ron.join("Ron");
  for (const p of [ann1, ron]) { await cut(p); await helps(p); }
  await ron.go("about:blank"); await again6();
  await ron.go(page + "#t=" + (await made("Ron"))); await ron.until(`!$("brought").hidden`);
  const rons = await line(ron); await ron.click("#broughtYes");
  check("nor does it go out as another of the same name at a node set up anew", rons === "Ron's call for help hasn't gone out yet. If you go on as Ron, it won't." && (await ron.until(`${is("Ron")} && ${tapAgain}`)) && (await keeps("Ron", `=== "none"`)));
  const ann2 = await asked(page + "#t=" + (await made("Ann")), ann1);
  await ann2.click("#broughtYes"); await ann2.until(is("Ann")); await helps(ann1); await ann1.eval(`window.back()`);
  check("nor one that is tapped after the yes, in the tab of the Ann from before", (await ann1.until(`${is("Ann")} && ${tapAgain}`)) && (await keeps("Ann", `=== "none"`)));
  for (const p of [ann1, ann2, ron]) await p.go("about:blank");

  const kays = await made("Kay"), kay2 = await phone(page); await kay2.join("Kay"); await kay2.until(is("Kay 2"));
  await kay2.eval(slow1(0)); await helps(kay2); await kay2.go(page + "#t=" + kays + "&help"); await kay2.until(`!$("brought").hidden`);
  check("Kay and Kay 2 on one node are two, and the question says so", (await line(kay2)) === "Kay 2's call for help hasn't gone out yet. If you go on as Kay, it won't. Only Kay's will.");
  await kay2.click("#broughtNo"); await leeSees("Kay 2", `=== "help"`); await kay2.go("about:blank");

  const slowJoin = `(() => { const f = window.fetch; window.fetch = async (u, o) => { if (String(u).endsWith("/join")) await new Promise((ok) => setTimeout(ok, 400)); return f(u, o); }; })()`;
  const ivy = await phone("about:blank"), ivy2 = await phone("about:blank", "en-GB", ivy);
  for (const p of [ivy, ivy2]) { await p.first(slowJoin); await p.go(page); await p.until(`!$("join").hidden`); }
  await Promise.all([ivy.join("Ivy"), ivy2.join("ivy")]);
  check("the name given in two tabs at the same moment makes one person", (await ivy.eval(`S.token`)) === (await ivy2.eval(`S.token`)) && (await lee.until(`[...S.people.values()].some((p) => /^ivy/i.test(p.name))`)) && (await sleep(300), await lee.eval(`[...S.people.values()].filter((p) => /^ivy/i.test(p.name)).length`)) === 1);
  for (const p of [ivy, ivy2]) await p.go("about:blank");
  await again6(); // (a node takes eight names from one address, and all of these are one)

  // (a page from before this version writes the secret alone)
  const abe = await phone(page), bobs = await made("Bob"); await abe.join("Abe"); await abe.until(is("Abe"));
  await abe.eval(`(leave(), localStorage.setItem("lantern.token", "${bobs}"))`); await abe.join("Abe");
  check("who gives their name isn't taken for whom an older page made of the phone", await abe.until(is("Abe 2")));
  await abe.go("about:blank");

  const eve6 = await phone(page); await eve6.join("Eve"); await eve6.eval(mute); await eve6.open("Everyone");
  for (let i = 1; i <= 5; i++) await eve6.say("Eve, " + i);
  const eve7 = await phone("about:blank", "en-GB", eve6);
  await eve7.first(`(() => { const f = window.fetch; let on; const open = new Promise((ok) => { on = ok; }); window.back = on; window.fetch = async (u, o) => { if (String(u).endsWith("/say")) { window.out = (window.out || 0) + 1; await open; } return f(u, { ...o, signal: undefined }); }; })()`);
  await eve7.go(page); await eve7.until(`window.out === 1`); await eve6.eval(`window.back()`); await lee.click("#imOk"); await eve6.until(`!S.out.length`, 15000); await eve7.eval(`window.back()`); await eve7.until(`!S.out.length`);
  await lee.until(`[...S.texts.values()].some((m) => m.text === "Eve, 5")`);
  check("texts that two tabs hold arrive once, though the first of them comes in again after the last", (await sleep(500), await lee.eval(`[...S.texts.values()].filter((m) => m.text.startsWith("Eve, ")).map((m) => m.text.slice(5)).join("")`)) === "12345");
  for (const p of [eve6, eve7]) await p.go("about:blank");

  const zed = await phone(page); await zed.join("Zed"); await zed.eval(mute); await zed.open("Everyone"); await zed.say("Zed wrote this");
  const zed2 = await asked(page + "#t=" + (await made("Kim")), zed); await zed2.click("#broughtYes");
  const unsent = await zed2.until(`${is("Kim")} && !$("unsent").hidden`);
  await zed.eval(`window.back()`); await lee.click("#imOk"); // (which is news, so that it tries again)
  await zed.until(`!S.out.length`, 15000);
  const gone = await zed2.until(`$("unsent").hidden && !S.out.length`, 3000), came = await lee.until(`[...S.texts.values()].some((m) => m.text === "Zed wrote this")`, 3000);
  check("a text that its own tab sends after all isn't offered as not sent in the other", unsent && gone && came, JSON.stringify({ unsent, gone, came }));
  for (const p of [zed, zed2]) await p.go("about:blank");

  const ida = await phone(page); await ida.join("Ida"); await ida.until(is("Ida"));
  await ida.eval(`keep.set("out", JSON.stringify([2, 1].map((n) => ({ text: "Ida wrote " + n, to: 0, name: "", node: S.node, by: S.me, n }))))`);
  await ida.go("about:blank"); await ida.go(page);
  check("texts that an older page kept in one list go out from this one, in their order", (await lee.until(`[...S.texts.values()].map((m) => m.text).filter((s) => s.startsWith("Ida")).join() === "Ida wrote 2,Ida wrote 1"`)) && (await ida.until(`!S.out.length && keep.get("out") === null`)));
  await ida.go("about:blank");
  await again6();

  const gus = await phone(page), hals = await made("Hal"); await gus.join("Gus"); await cut(gus); await helps(gus);
  await gus.eval(`location.hash = "#t=${hals}&help"`);
  const notHal = "The call for help from the link you opened hasn't gone out. Open that link again in a moment.";
  const both = await gus.until(`$("stateError").textContent === ${JSON.stringify("Your call for help hasn't gone out yet. Stay on this page: I keep trying.\n" + notHal)}`);
  await gus.shot("19-two-calls"); await gus.eval(`window.back()`);
  check("a link with another's call, opened out of reach over one that waits: the page says which goes out and which doesn't", both && (await leeSees("Gus", `=== "help"`)) && (await gus.until(`$("stateError").textContent === ${JSON.stringify(notHal)}`)) && (await keeps("Hal", `=== "none"`)));
  await gus.go("about:blank");

  const tia = await phone(page), sue = await phone(page); await tia.join("Tia"); await sue.join("Sue");
  const sue2 = await phone(page, "en-GB", sue); await sue2.until(is("Sue"));
  await cut(tia); await tia.click("#imOk"); await sleep(100); await lee.click("#askAll"); await lee.until(`S.asked.at > 0`);
  await stop(); await start("--plain", "link"); await lee.until(`!S.lost && S.asked.at === 0`, 15000); await tia.eval(`window.back()`);
  check("an I'm OK from before a question that the node has forgotten doesn't count, and the page says so", (await tia.until(`!S.lost && ${tooOld}`)) && (await keeps("Tia", `=== "none"`)));
  await tia.click("#imOk");
  check("tapped again it does", await leeSees("Tia", `=== "ok"`));
  await tia.go("about:blank");

  // (a node that doesn't answer: the only try of the call for help ends after the question)
  const ugo = await phone(page); await ugo.join("Ugo"); await ugo.until(is("Ugo"));
  await ugo.eval(`(() => { const f = window.fetch; window.fetch = async (u, o) => { if (!String(u).endsWith("/state")) return f(u, o); window.fetch = f; await new Promise((ok) => { window.back = ok; }); throw new TypeError("away"); }; })()`);
  await ugo.click("#needHelp"); await ugo.until(`window.back`); await sleep(300); await ugo.click("#imOk"); await sleep(300);
  await lee.click("#askAll"); await ugo.until(`S.asked.at > 0`); await ugo.eval(`window.back()`);
  check("an I'm OK from before a question doesn't answer it when the call for help before it was still being tried after", (await ugo.until(tooOld)) && (await keeps("Ugo", `=== "none"`)), await line(ugo));
  await cut(ugo); await helps(ugo, "#imOk");
  const now7 = await ugo.eval(`($("needHelp").click(), $("stateError").textContent)`);
  check("while an answer waits, a tap for help is spoken of at once", now7 === "Your call for help hasn't gone out yet. Stay on this page: I keep trying.", now7);
  await ugo.click("#imOk"); await sleep(100);
  await stop(); await start("--plain", "link"); await lee.until(`!S.lost && S.asked.at === 0`, 15000); await ugo.eval(`window.back()`);
  check("nor does an I'm OK from between a question and the node's next start answer it", (await ugo.until(`!S.lost && ${tooOld}`)) && (await keeps("Ugo", `=== "none"`)), await line(ugo));
  await ugo.go("about:blank");
  await again6(async () => { await stop(); for (const p of [sue, sue2]) await p.until(`S.lost`); await helps(sue); });
  for (const p of [sue, sue2]) await p.until(asks, 15000);
  await sue.join("Sue"); await leeSees("Sue", `=== "help"`); await sue.click("#imOk"); await leeSees("Sue", `=== "ok"`); await sue2.join("Sue");
  check("a tab that was away while its person called and was OK again asks for no new tap", (await sue2.until(`${is("Sue")} && !$("stateError").textContent`)) && (await keeps("Sue", `=== "ok"`)) && !(await line(sue2)));
  for (const p of [sue, sue2]) await p.go("about:blank");

  // the first tab is Kim's at a node set up anew, the second is still Zed's
  const kim6 = await phone(page); await kim6.join("Zed"); await kim6.until(is("Zed"));
  const zed6 = await phone(page, "en-GB", kim6); await zed6.until(is("Zed"));
  await zed6.eval(`window.fetch = () => Promise.reject(new TypeError("away"))`);
  await again6(); await kim6.until(`!$("join").hidden`, 15000); await kim6.join("Kim"); await kim6.until(is("Kim"));
  await helps(zed6); await zed6.go("about:blank"); await kim6.click("#needHelp");
  check("a call for help of who had another tab, now closed, isn't lost without a word when this one calls", (await leeSees("Kim", `=== "help"`)) && (await sleep(500), await kim6.eval(tapAgain)) && (await lee.eval(`![...S.people.values()].some((p) => p.name === "Zed")`)), await line(kim6));
  await cut(kim6); await kim6.eval(`keep.set("tap", JSON.stringify({ what: "help", by: "0".repeat(32), name: "Zed", node: S.node, at: Date.now() - 1000, tried: Date.now() - 1000 }))`);
  await kim6.click("#imOk"); await sleep(100); await lee.click("#askAll"); await lee.until(`S.asked.at > 0`); await kim6.eval(`window.back()`);
  check("and stays said beside an I'm OK that comes too late", (await kim6.until(`$("stateError").textContent.startsWith("What you tapped before hasn't gone out. Tap it again here.\\n") && ${tooOld}`)) && (await keeps("Kim", `=== "none"`)), await line(kim6));
  await kim6.go("about:blank");

  // The second tab of a phone hears nothing of a node set up anew, and its call
  // for help is on its way while the first tab gives a name there and taps "I'm
  // OK": after its first try failed, or during the first one.
  await again6();
  const held = (fails) => `(() => { const f = window.fetch; let left = ${fails}; const open = new Promise((ok) => { window.back = () => { window.fetch = f; ok(); }; }); window.fetch = async (u, o) => { const s = String(u); if (!s.includes("/news") && !s.endsWith("/state")) return f(u, o); if (s.endsWith("/state")) { if (left-- > 0) throw new TypeError("away"); window.held = 1; } await open; return f(u, { ...o, signal: undefined }); }; })()`;
  const pairs = await Promise.all([["Zed", "Kim", 1], ["Max", "Tim", 0], ["Una", "Una", 0], ["Roy", "Jon", 0]].map(async ([was, now, fails]) => {
    const a = await phone(page); await a.join(was); await a.until(is(was));
    const b = await phone(page, "en-GB", a); await b.until(is(was)); await b.eval(held(fails));
    return { was, now, a, b };
  }));
  const fay6 = await phone(page); await fay6.join("Fay"); await cut(fay6); await helps(fay6); const at = await fay6.eval(`clock(waiting().at)`); await fay6.go("about:blank");
  await again6();
  const [zeds, maxs, unas6, roys] = await Promise.all(pairs.map(async ({ was, now, a, b }) => {
    await a.until(`!$("join").hidden`, 15000); await a.join(now); await a.until(is(now)); await b.until(`!S.lost`);
    await b.click("#needHelp"); await b.until(`window.held`); const before = await line(b);
    if (now === "Jon") { await a.eval(slow1(0)); await helps(a, "#imOk"); } else { await a.click("#imOk"); await leeSees(now, `=== "ok"`); }
    await b.eval(`window.back()`); await b.until(is(now)); await leeSees(now, `=== "ok"`); await sleep(700);
    return { before, again: await b.eval(tapAgain), after: await line(b), called: await lee.eval(`[...S.people.values()].some((p) => p.state === "help" || p.name === ${JSON.stringify(was === now ? "" : was)})`) };
  }));
  check("a call for help that an answer of another in the other tab ends isn't lost without a word", zeds.before.endsWith("I keep trying.") && zeds.again && !zeds.called, JSON.stringify(zeds));
  check("nor when that was its first try, and nothing was said yet", !maxs.before && maxs.again && !maxs.called, JSON.stringify(maxs));
  check("nor when that answer waits as well, and goes out from here", roys.again && !roys.called, JSON.stringify(roys));
  check("the same person's newer answer needs no word", !unas6.after && !unas6.called, JSON.stringify(unas6));
  for (const { b } of pairs) await b.go("about:blank");

  await fay6.go(page + "#t=" + (await made("Fay")) + "&help"); await fay6.until(`!$("brought").hidden`);
  const fays6 = await line(fay6); await fay6.shot("20-two-of-one-name"); await fay6.click("#broughtYes");
  check("at a node set up anew, a link with a call of the same name: the question tells the two calls apart", fays6 === `Fay's call for help from ${at} hasn't gone out yet. If you go on, it won't. Only the one from the link you opened will.` && (await leeSees("Fay", `=== "help"`)) && (await fay6.until(`!$("stateError").textContent`)), fays6);
  await fay6.go("about:blank");

  const gus6 = await phone(page), hal6 = await made("Hal"); await lee.eval(`call("state", { state: "help", ago: 0 }, 10000, "${hal6}")`);
  await gus6.join("Gus"); await gus6.eval(slow1(0)); await helps(gus6); await gus6.go(page + "#t=" + hal6); await gus6.until(`!$("brought").hidden`); await gus6.click("#broughtYes");
  await gus6.until(`${is("Hal")} && S.people.get(S.me).state === "help"`); await lee.eval(`call("say", { to: 0, text: "news", n: 0 })`); await sleep(500);
  check("a yes to one who needs help already doesn't hide that the call from before hasn't gone out", await gus6.eval(tapAgain), await line(gus6));
  await gus6.click("#needHelp");
  check("tapped again there, nothing more is said", await gus6.until(`!$("stateError").textContent`));
  await gus6.go("about:blank");

  const una6 = pairs[2].a; await una6.click("#needHelp"); await leeSees("Una", `=== "help"`); await cut(una6); await una6.click("#imOk"); await sleep(100);
  await lee.click("#askAll"); await lee.until(`S.asked.at > 0`); await una6.eval(`window.back()`);
  check("an I'm OK from before a question takes back a call for help, and its page says that it answers nothing", (await una6.until(`!S.lost && ${tooOld}`)) && (await keeps("Una", `=== "none"`)) && (await una6.eval(tooOld)), await line(una6));
  await una6.shot("21-too-old"); await una6.click("#imOk");
  check("tapped again, that one counts too", (await leeSees("Una", `=== "ok"`)) && (await una6.until(`!$("stateError").textContent`)));
  for (const p of [pairs[0].a, pairs[1].a, pairs[3].a]) await p.go("about:blank");

  const una7 = await phone(page, "en-GB", una6); await una7.until(is("Una"));
  const twenty = (from) => `(() => { S.with = 0; for (let i = 1; i <= 20; i++) { $("say").value = "Una ${from}" + i; $("sayForm").requestSubmit(); } })()`;
  await Promise.all([una6.eval(twenty("a")), una7.eval(twenty("b"))]);
  await Promise.all([una6, una7].map((p) => p.until(`!S.out.length`, 40000))); await una7.go("about:blank"); await una7.go(page); await una7.until(`${is("Una")} && !S.out.length`, 20000); await sleep(500);
  const texts = await lee.eval(`[...S.texts.values()].map((m) => m.text).filter((s) => s.startsWith("Una "))`);
  check("twenty texts written at once in each of two tabs arrive, each once", texts.length === 40 && new Set(texts).size === 40, `${texts.length} arrived, ${new Set(texts).size} different`);
  }
} catch (e) {
  check("the test ran to its end", false, e.stack);
} finally {
  try { server.kill(); } catch {}
  try { await cdp("Browser.close"); } catch {}
  await sleep(500);
  try { rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 }); } catch {}
}
console.log(`# ${count} checks, ${failed} failed`);
process.exit(failed ? 1 : 0);
