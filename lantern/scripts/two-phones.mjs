// Two (and a third) phones on the node, in a real Chrome: they join, text,
// ask who is OK, call each other with sound, and lose the node and find it
// again. Needs Node 22 and Chrome; the microphone is Chrome's own test tone.
//
//   node scripts/two-phones.mjs path/to/lantern [folder for pictures]
import { spawn } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync, existsSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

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

let server;
const start = async () => {
  server = spawn(bin, ["serve", "--http", String(http), "--https", String(https), "--state", join(dir, "state"), "--wifi", "LANTERN", "--password", "test-1234"], { stdio: "inherit" });
  for (let i = 0; i < 50; i++) { try { if ((await fetch(`http://127.0.0.1:${http}/api/about`)).ok) return; } catch {} await sleep(100); }
  throw new Error("the node didn't start");
};
const stop = async () => { const gone = new Promise((ok) => server.once("exit", ok)); server.kill(); await gone; };

const browser = spawn(chrome, ["--headless=new", "--remote-debugging-port=0", `--user-data-dir=${join(dir, "chrome")}`, "--no-first-run", "--disable-gpu", "--ignore-certificate-errors", "--use-fake-device-for-media-stream", "--use-fake-ui-for-media-stream", "--autoplay-policy=no-user-gesture-required", "--host-resolver-rules=MAP lantern.home 127.0.0.1", "about:blank"], { stdio: ["ignore", "ignore", "pipe"] });
const wsUrl = await new Promise((ok, no) => { let t = ""; browser.stderr.on("data", (d) => { t += d; const m = /ws:\/\/\S+/.exec(t); if (m) ok(m[0]); }); setTimeout(() => no(new Error("Chrome didn't start")), 20000); });
const ws = new WebSocket(wsUrl);
await new Promise((ok) => ws.addEventListener("open", ok));
let id = 0;
const waiting = new Map();
ws.addEventListener("message", (e) => { const m = JSON.parse(e.data); if (m.id && waiting.has(m.id)) { waiting.get(m.id)(m); waiting.delete(m.id); } });
const cdp = (method, params = {}, sessionId) => new Promise((ok, no) => { const n = ++id; waiting.set(n, (m) => (m.error ? no(new Error(method + ": " + m.error.message)) : ok(m.result))); ws.send(JSON.stringify({ id: n, method, params, sessionId })); });

// each phone is a browser of its own: nothing shared
async function phone(url, language = "en-GB") {
  const { browserContextId } = await cdp("Target.createBrowserContext");
  const { targetId } = await cdp("Target.createTarget", { url: "about:blank", browserContextId });
  const { sessionId: s } = await cdp("Target.attachToTarget", { targetId, flatten: true });
  await cdp("Page.enable", {}, s);
  await cdp("Emulation.setDeviceMetricsOverride", { width: 390, height: 780, deviceScaleFactor: 2, mobile: true }, s);
  await cdp("Emulation.setUserAgentOverride", { userAgent: "Mozilla/5.0 (Linux; Android 16) Chrome/140 Mobile", acceptLanguage: language }, s);
  await cdp("Page.navigate", { url }, s);
  const p = {
    eval: async (js) => { const r = await cdp("Runtime.evaluate", { expression: js, awaitPromise: true, returnByValue: true, userGesture: true }, s); if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text); return r.result.value; },
    until: async (js, ms = 8000) => { const end = Date.now() + ms; while (Date.now() < end) { try { if (await p.eval(js)) return true; } catch {} await sleep(100); } return false; },
    click: (sel) => p.eval(`document.querySelector(${JSON.stringify(sel)}).click()`),
    text: (sel) => p.eval(`document.querySelector(${JSON.stringify(sel)}).textContent`),
    join: async (name) => { await p.until(`!document.getElementById("join").hidden`); await p.eval(`document.getElementById("name").value = ${JSON.stringify(name)}; document.getElementById("joinForm").requestSubmit()`); return p.until(`!document.getElementById("here").hidden && S.me > 0`); },
    open: (name) => p.eval(`[...document.querySelectorAll("#people button")].find((b) => b.querySelector(".who").firstChild.data === ${JSON.stringify(name)}).click()`),
    say: (text) => p.eval(`document.getElementById("say").value = ${JSON.stringify(text)}; document.getElementById("sayForm").requestSubmit()`),
    shot: async (name) => { if (pictures) writeFileSync(join(pictures, name + ".png"), Buffer.from((await cdp("Page.captureScreenshot", { format: "png" }, s)).data, "base64")); },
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

  if (!elsewhere) {
  await stop();
  check("the node gone, the page says so", await anna.until(`S.lost && document.getElementById("line").classList.contains("lost")`, 6000));
  await anna.say("Written while away");
  check("a text waits", await anna.until(`document.querySelector("#texts li.waiting")`));
  await anna.shot("7-lost");
  await start();
  check("the node back, the text goes, once", (await marek.until(`[...S.texts.values()].filter((m) => m.text === "Written while away").length === 1`, 15000)) && (await anna.until(`!document.querySelector("#texts li.waiting") && !S.lost`)));
  check("and everyone is still who they were", (await marek.eval(`S.people.get(S.me).name`)) === "Marek" && (await marek.eval(`[...S.texts.values()].some((m) => m.text === "Is everybody here?")`)));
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
