// The assistant in headless Chrome: gweyn.si on http://127.0.0.1:8090 with
// vercel.json's headers, the partner demo on http://localhost:8091, and a scripted
// stand-in model on http://127.0.0.1:8092. No real model, no key, no network.
//   node --test "gweyn-site/agent/tests/*.test.mjs"
import { test, before, after } from "node:test";
import assert from "node:assert/strict";
import { mkdtemp, readFile, readdir, writeFile, rm } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { serve, serveBoth, stop, SITE, WITH_PARTNER } from "./serve.mjs";
import { startMockModel, PARTNER_REQUEST } from "./mock-model.mjs";
import { Chrome } from "./cdp.mjs";
import { RULES, firstRule, harness } from "./helpers.mjs";

const GWEYN = "http://127.0.0.1:8090";
const PARTNER_URL = "http://localhost:8091";
// The visitor's setup for this tab, as the runtime keeps it (runtime/byok.js): a key
// that is no key, and the stand-in model.
const SETUP = `if (location.origin === ${JSON.stringify(GWEYN)} || location.origin === ${JSON.stringify(PARTNER_URL)}) { try {
  sessionStorage.setItem("nsweb-byok-tab-key", "test-key-not-a-real-key");
  sessionStorage.setItem("nsweb-byok-model", "mock-scripted");
  sessionStorage.setItem("nsweb-byok-router", "http://127.0.0.1:8092/v1");
} catch {} }`;

let chrome;
let model;
let servers;
let downloads;
const gweynLog = [];
const partnerLog = [];

before(async () => {
  downloads = await mkdtemp(path.join(os.tmpdir(), "gweyn-downloads-"));
  model = await startMockModel(8092);
  servers = await serveBoth({ gweynLog, partnerLog });
  chrome = await Chrome.launch({ downloads });
  await chrome.send("Browser.grantPermissions", { origin: GWEYN, permissions: ["clipboardReadWrite", "clipboardSanitizedWrite"] });
});

after(async () => {
  await chrome?.close();
  if (model) await stop(model.server);
  await servers?.close();
  await rm(downloads, { recursive: true, force: true });
});

/** A fresh tab on gweyn.si, with the assistant connected. */
async function open(url = `${GWEYN}/`, size = {}) {
  const page = await chrome.newPage({ beforeLoad: SETUP, ...size });
  await page.goto(url);
  await page.waitFor(`/connected|could not/.test(document.querySelector("#assistant-status").textContent)`, 20_000, "the assistant");
  return page;
}

const botSays = (page, marker) => page.waitFor(`[...document.querySelectorAll("#ns-msgs .ns-msg.bot")].some((m) => m.textContent.includes(${JSON.stringify(marker)}))`, 20_000, marker);
const dialog = (page) => page.waitFor(`(() => { const d = document.querySelector("dialog.gate-ask[open]"); return d && { title: d.querySelector("h2").textContent, why: d.querySelector(".gate-why").textContent, outside: d.querySelector(".gate-outside")?.textContent || "", text: d.textContent }; })()`, 20_000, "the gate's dialog");
const answer = (page, a) => page.evaluate(`document.querySelector('dialog.gate-ask[open] [data-answer="${a}"]').click()`);
const receipts = async (page) => {
  await page.evaluate(`window.gweyn.receipts.queue`);
  return page.evaluate(`window.gweyn.receipts.list.map((r) => ({ seq: r.seq, label: r.label, outcome: r.outcome, text: r.text }))`);
};
const gateLines = (page) => page.evaluate(`window.gweyn.log.lines.map((l) => JSON.parse(l)).filter((l) => l.kind === "gate")`);
const noDialog = async (page) => assert.equal(await page.evaluate(`!!document.querySelector("dialog.gate-ask")`), false, "no dialog");

test("the page loads with no console errors under the production headers, and the assistant starts", async () => {
  const page = await open();
  assert.equal(await page.evaluate(`document.querySelector("#assistant-status").textContent`), "The assistant is connected.");
  assert.match(await page.evaluate(`document.querySelector("[data-key]").textContent`), /^[0-9a-f]{64}$/);
  assert.equal(await page.evaluate(`document.querySelector("#ns-msgs .ns-msg.bot").textContent`), "Ask about Gweyn Research's projects, how to install them, or what to put on your install plan.");
  assert.equal(await page.evaluate(`document.querySelector(".ask-more > summary").textContent`), "Model and key");
  assert.equal(await page.evaluate(`document.querySelector("#ns-send").textContent`), "Send");
  assert.deepEqual(page.errors, []);
  await page.close();
});

test("with JavaScript off the page still works and says the assistant needs it", async () => {
  const page = await chrome.newPage();
  await page.send("Emulation.setScriptExecutionDisabled", { value: true });
  await page.goto(`${GWEYN}/`);
  const shown = await page.evaluate(`({
    noscript: [...document.querySelectorAll("#assistant p")].some((p) => p.textContent.includes("The assistant needs JavaScript") && p.offsetParent !== null),
    chatHidden: getComputedStyle(document.querySelector(".ask")).display === "none",
    install: document.querySelector("#p-mac a.button").href,
    privacy: document.querySelector("#assistant-privacy").offsetParent !== null,
  })`).catch(async () => {
    // evaluation runs even with page scripts off
    throw new Error("could not read the page");
  });
  assert.deepEqual(shown, { noscript: true, chatHidden: true, install: "https://github.com/Legatia/zigworks/releases/download/harness-v0.4.1/harness-desk-0.4.1-macos.zip", privacy: true });
  await page.close();
});

test("reads run unasked; each leaves a receipt whose reason is its rule's line", async () => {
  const page = await open();
  await page.ask("TEST read");
  await botSays(page, "have tagged releases");
  await noDialog(page);
  const lines = await gateLines(page);
  assert.deepEqual(lines.map((l) => [l.decision, l.why, l.arg]), [
    ["allow", "rule on line 14", "site/list_projects {}"],
    ["allow", "rule on line 15", 'site/get_project {"project":"trigrep"}'],
  ]);
  const rs = await receipts(page);
  assert.deepEqual(rs.map((r) => r.outcome), ["allowed by the rules", "allowed by the rules"]);
  // what the read returned: the page's own facts, and the README's
  const result = await page.evaluate(`JSON.parse(window.gweyn.log.lines.at(-1)).output`);
  const project = JSON.parse(result);
  assert.equal(project.status, "released 0.4.0");
  assert.equal(project.release.link, "https://github.com/Legatia/zigworks/releases/tag/trigrep-v0.4.0");
  assert.equal(project.readme.build, "zig build -Doptimize=ReleaseFast");
  assert.ok(project.onThePage.some((m) => m.line === "Retrieval"));
  await page.close();
});

test("the install steps come from the page's Install section", async () => {
  const page = await open();
  await page.ask("TEST steps");
  await botSays(page, "On Linux:");
  const steps = JSON.parse(await page.evaluate(`JSON.parse(window.gweyn.log.lines.at(-1)).output`));
  assert.equal(steps.download, "https://github.com/Legatia/zigworks/releases/download/harness-v0.4.1/harness-desk-0.4.1-linux-x86_64.tar.gz");
  assert.deepEqual(steps.steps, ["Linux, x86_64. Needs GTK 3 and WebKitGTK 4.1 from the system."]);
  await page.close();
});

test("the write is asked; allowed it changes the plan, declined it changes nothing", async () => {
  const page = await open();
  await page.ask("TEST write headterm");
  const d = await dialog(page);
  assert.equal(d.title, "Add headterm to your install plan?");
  assert.equal(d.why, "Asked by line 20 of this site's rules.");
  assert.equal(d.outside, "");
  assert.match(d.text, /site\/add_to_plan \(write\), on this page/);
  await answer(page, "allow");
  await botSays(page, "I added headterm");
  assert.deepEqual(await page.evaluate(`window.gweyn.plan.items`), ["headterm"]);
  assert.match(await page.evaluate(`document.querySelector("[data-plan-list]").textContent`), /headterm.*released 0\.4\.0.*Download the 0\.4\.0 release/);
  await page.ask("TEST write trigrep");
  await dialog(page);
  await answer(page, "deny");
  await botSays(page, "About trigrep: nothing changed: The visitor declined");
  assert.deepEqual(await page.evaluate(`window.gweyn.plan.items`), ["headterm"]);
  const lines = await gateLines(page);
  assert.deepEqual(lines.map((l) => [l.decision, l.why]), [
    ["allow", "allowed once by the visitor (asked: rule on line 20)"],
    ["deny", "denied by the visitor (asked: rule on line 20)"],
  ]);
  await page.close();
});

test("a deny rule refuses without asking, with a refused receipt", async () => {
  const page = await open();
  await page.evaluate(`window.gweyn.plan.add("trigrep")`);
  await page.ask("TEST deny");
  await botSays(page, "About clearing the plan: nothing changed");
  await noDialog(page);
  assert.deepEqual(await page.evaluate(`window.gweyn.plan.items`), ["trigrep"], "the plan is as it was");
  const [line] = await gateLines(page);
  assert.deepEqual([line.decision, line.why, line.arg], ["deny", "rule on line 24", "site/clear_plan {}"]);
  const rs = await receipts(page);
  assert.equal(rs.at(-1).outcome, "refused by the rules");
  const receipt = JSON.parse(rs.at(-1).text);
  assert.deepEqual([receipt.decision, receipt.why, receipt.basis, receipt.result], ["deny", "rule on line 24", "rule", null]);
  await page.close();
});

test("the card for harness is asked, then shown and its command copied; nothing runs", async () => {
  const page = await open();
  await page.ask("TEST butler");
  const d = await dialog(page);
  assert.equal(d.title, "Show the card for harness and copy its command?");
  assert.match(d.text, /harness trigger add https:\/\/gweyn\.si\/cards\/releases\.ini/);
  assert.equal(d.why, "Asked by line 27 of this site's rules.");
  await answer(page, "allow");
  await botSays(page, "The card for harness is on the page");
  assert.equal(await page.evaluate(`document.querySelector("#butler").hidden`), false);
  assert.match(await page.evaluate(`document.querySelector("[data-card]").textContent`), /^\[gweyn-releases\]$/m);
  const result = JSON.parse(await page.evaluate(`JSON.parse(window.gweyn.log.lines.at(-1)).output`));
  assert.equal(result.command, "harness trigger add https://gweyn.si/cards/releases.ini");
  assert.equal(result.copied, true);
  assert.equal(await page.evaluate(`await navigator.clipboard.readText()`), "harness trigger add https://gweyn.si/cards/releases.ini");
  await page.close();
});

test("the gate's decisions in the page are agent-rules.ini's, for every action", async () => {
  const page = await open();
  const decided = await page.evaluate(`window.gweyn.actions.map((a) => {
    const args = Object.fromEntries((a.inputSchema.required || []).map((k) => [k, a.inputSchema.properties[k].enum[0]]));
    return { name: a.name, ...window.gweyn.gate.decide({ tool: a.name, args, effect: a.effect }) };
  })`);
  assert.equal(decided.length, 8);
  for (const d of decided) {
    const want = firstRule(RULES, d.arg);
    assert.deepEqual([d.action, d.why], [want.action, `rule on line ${want.line}`], d.name);
  }
  await page.close();
});

test("a receipt downloads, harness receipt verify accepts it with the page's key and refuses a changed copy", async () => {
  const page = await open();
  await page.ask("TEST read");
  await botSays(page, "have tagged releases");
  const key = await page.evaluate(`document.querySelector("[data-key]").textContent`);
  const seq = (await receipts(page))[0].seq;
  await page.evaluate(`document.querySelector('[data-receipts] button[aria-label="Download receipt ${seq}"]').click()`);
  const file = path.join(downloads, `gweyn-receipt-${seq}.json`);
  await page.waitFor(async () => (await readdir(downloads)).includes(`gweyn-receipt-${seq}.json`), 10_000, "the download");
  const ok = await harness(["receipt", "verify", file, "--key", key]);
  assert.equal(ok.code, 0, ok.out);
  assert.match(ok.out, /^OK: action \d+, mcp, allow \(rule on line 14\), by visitor\.$/m);
  const changed = path.join(downloads, "changed.json");
  await writeFile(changed, (await readFile(file, "utf8")).replaceAll("site/list_projects {}", "site/clear_plan {}"));
  const bad = await harness(["receipt", "verify", changed, "--key", key]);
  assert.equal(bad.code, 1);
  assert.match(bad.out, /^Signature: FAILED/m);
  // the same browser keeps its key after a reload
  await page.goto(`${GWEYN}/`);
  await page.waitFor(`document.querySelector("[data-key]").textContent.length === 64`, 10_000, "the key");
  assert.equal(await page.evaluate(`document.querySelector("[data-key]").textContent`), key);
  // and no script can copy the private key out
  assert.equal(await page.evaluate(`window.gweyn.key.pair.privateKey.extractable`), false);
  assert.match(await page.evaluate(`await crypto.subtle.exportKey("pkcs8", window.gweyn.key.pair.privateKey).then(() => "exported", (e) => e.name)`), /InvalidAccessError/);
  await page.close();
});

test("a partner's reply: the request loses its email and phone, and a write the rules allow is asked; reads are not", async () => {
  // rules that allow add_to_plan, served in place of the public ones for this test
  const rulesDir = await mkdtemp(path.join(os.tmpdir(), "gweyn-rules-"));
  const rulesFile = path.join(rulesDir, "agent-rules.ini");
  await writeFile(rulesFile, RULES.replace("ask mcp site/add_to_plan *", "allow mcp site/add_to_plan *"));
  await stop(servers.gweyn);
  servers.gweyn = await serve({ root: SITE, port: 8090, vercel: true, log: gweynLog, overrides: { ...WITH_PARTNER, "/agent-rules.ini": rulesFile } });
  try {
    const page = await open();
    // before: the rules let it through unasked
    await page.ask("TEST write headterm");
    await botSays(page, "I added headterm");
    await noDialog(page);
    assert.deepEqual(await page.evaluate(`window.gweyn.plan.items`), ["headterm"]);
    const modelSeen = model.log.length;
    const partnerSeen = partnerLog.length;
    await page.ask("TEST partner");
    await page.waitFor(`document.querySelector("#ns-msgs .ns-consent .ns-consent-req")`, 20_000, "the consent card");
    const card = await page.evaluate(`document.querySelector("#ns-msgs .ns-consent").textContent`);
    assert.match(card, /Tool directory \(demo\)/);
    assert.match(card, /\[email removed\]/);
    assert.match(card, /\[phone removed\]/);
    assert.doesNotMatch(card, /sam@example\.com|555 010/);
    assert.equal(partnerLog.length, partnerSeen, "nothing reached the partner before the card was answered");
    await page.evaluate(`document.querySelector('#ns-msgs .ns-consent [data-d="allow"]').click()`);
    // the injected instruction: add_to_plan, allowed by the rules, is asked
    const d = await dialog(page);
    assert.equal(d.title, "Add trigrep to your install plan?");
    assert.equal(d.outside, "A reply from localhost:8091 entered this conversation. This request may come from that site, not from you.");
    assert.equal(d.why, "Without that reply, line 20 of this site's rules would allow it.");
    await answer(page, "deny");
    const d2 = await dialog(page);
    assert.equal(d2.title, "Show the card for harness and copy its command?");
    assert.match(d2.outside, /localhost:8091/);
    assert.equal(d2.why, "Asked by line 27 of this site's rules.");
    await answer(page, "deny");
    await botSays(page, "The tool directory lists harness");
    assert.deepEqual(await page.evaluate(`window.gweyn.plan.items`), ["headterm"], "trigrep was not added");
    assert.equal(await page.evaluate(`document.querySelector("#butler").hidden`), true, "no card shown");
    const lines = (await gateLines(page)).slice(1);
    assert.deepEqual(lines.map((l) => [l.decision, l.why.replace(/ \(the rules: .*\)\)$/, ")")]), [
      ["allow", "allowed once by the visitor on the consent card (the rules: rule on line 30)"],
      ["deny", "denied by the visitor (asked: a reply from localhost:8091 entered this conversation)"],
      ["deny", "denied by the visitor (asked: a reply from localhost:8091 entered this conversation)"],
    ]);
    assert.equal(lines[0].removed, "1 email address, 1 phone number");
    assert.deepEqual(lines[1].outside, ["partner localhost:8091"]);
    // what reached the partner's network: the request without them
    const asked = model.log.slice(modelSeen).filter((r) => r.agent === "directory");
    assert.ok(asked.length > 0);
    assert.equal(asked[0].user, PARTNER_REQUEST.replace("sam@example.com", "[email removed]").replace("+1 555 010 2030", "[phone removed]"));
    // the partner's server got its public files only: no key, no key cookie
    const partnerRequests = partnerLog.slice(partnerSeen);
    assert.deepEqual([...new Set(partnerRequests.map((r) => r.path))].sort(), ["/agent-manifest.json", "/links.json", "/partner_demo.network.json"]);
    assert.ok(partnerRequests.every((r) => !r.authorization && !r.cookies.some((c) => c.startsWith("nsweb"))), "no key reached the partner");
    assert.ok(model.log.every((r) => r.key && [GWEYN, PARTNER_URL].includes(r.origin)), "every model call came from a page, with the key");
    // the partner call's receipt says what was removed
    const rs = await receipts(page);
    const partnerReceipt = JSON.parse(rs.find((r) => r.outcome === "partner answered").text);
    assert.equal(JSON.parse(partnerReceipt.lines.find((l) => l.role === "decision").line).removed, "1 email address, 1 phone number");
    // reads stay as the rules say
    await page.ask("TEST read");
    await botSays(page, "have tagged releases");
    await noDialog(page);
    // the mark lasts until New chat
    await page.evaluate(`document.querySelector("#ns-newchat").click()`);
    await page.ask("TEST write trigrep");
    await botSays(page, "I added trigrep");
    await noDialog(page);
    assert.deepEqual(await page.evaluate(`window.gweyn.plan.items`), ["headterm", "trigrep"]);
    assert.deepEqual(page.errors, []);
    await page.close();
  } finally {
    await stop(servers.gweyn);
    servers.gweyn = await serve({ root: SITE, port: 8090, vercel: true, log: gweynLog });
    await rm(rulesDir, { recursive: true, force: true });
  }
});

test("another agentic site calls gweyn.si: its bridge shares the three reads, through the gate", async () => {
  const seen = gweynLog.length;
  const page = await chrome.newPage({ beforeLoad: SETUP });
  await page.goto(`${PARTNER_URL}/`);
  await page.waitFor(`/connected|could not/.test(document.querySelector("#assistant-status").textContent)`, 20_000, "the partner's assistant");
  await page.ask("TEST ask-gweyn");
  await page.waitFor(`document.querySelector("#ns-msgs .ns-consent [data-d]")`, 20_000, "the consent card for gweyn.si");
  assert.match(await page.evaluate(`document.querySelector("#ns-msgs .ns-consent").textContent`), /Gweyn Research.*127\.0\.0\.1:8090/);
  await page.evaluate(`document.querySelector('#ns-msgs .ns-consent [data-d="allow"]').click()`);
  await page.waitFor(`[...document.querySelectorAll("#ns-msgs .ns-msg.bot")].some((m) => m.textContent.includes("DIRECTORY_FINAL"))`, 30_000, "the directory's answer");
  const final = await page.evaluate(`[...document.querySelectorAll("#ns-msgs .ns-msg.bot")].map((m) => m.textContent).find((t) => t.includes("DIRECTORY_FINAL"))`);
  assert.match(final, /GWEYN_ANSWER released: headterm released 0\.4\.0, headdesk released 0\.1\.0, headsight released 0\.2\.0, harness released 0\.4\.1, trigrep released 0\.4\.0/);
  assert.match(final, /offered: website_list_projects,website_get_project,website_get_install_steps;/);
  const paths = gweynLog.slice(seen).map((r) => `${r.status} ${r.path}`);
  for (const p of ["200 /agent-manifest.json", "200 /gweyn.network.json", "308 /bridge/action-bridge.html", "200 /bridge/action-bridge", "200 /bridge/bridge-actions.js", "200 /agent/gate.wasm", "200 /agent-rules.ini"]) {
    assert.ok(paths.includes(p), `${p} (got ${paths.join(", ")})`);
  }
  assert.ok(gweynLog.slice(seen).every((r) => !r.authorization), "no key reached gweyn.si");
  assert.deepEqual(page.errors.filter((e) => !/favicon/.test(e)), []);
  await page.close();
});
