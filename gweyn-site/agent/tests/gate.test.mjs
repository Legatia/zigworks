// gate.wasm, the action log, receipts and the guard, in Node. The receipts are
// checked by harness itself: `harness receipt verify FILE --key HEX`.
//   node --test "gweyn-site/agent/tests/*.test.mjs"
import { test, after } from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { execFile } from "node:child_process";
import { readFileSync } from "node:fs";
import { mkdtemp, readFile, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { SITE, RULES, loadGate, harness, harnessHome, firstRule, withBuildLock } from "./helpers.mjs";
import { pageActions } from "../actions.js";
import { ActionLog, BrowserKey, Receipts } from "../receipts.js";
import { Guard } from "../guard.js";
import { removePrivate, describeRemoved } from "../privacy.js";
import { collect } from "../projects.mjs";

const NAMES = Object.keys(JSON.parse(readFileSync(path.join(SITE, "agent/projects.json"), "utf8")).projects);
const ACTIONS = pageActions({ facts: () => null, names: NAMES, plan: null, butler: null });
const sample = (def) => (def.inputSchema.required || []).reduce((o, k) => ({ ...o, [k]: def.inputSchema.properties[k].enum[0] }), {});
const sha = (s) => createHash("sha256").update(s).digest("hex");
// temporary folders, removed when the tests end
const made = [];
const tmp = async () => { const d = await mkdtemp(path.join(os.tmpdir(), "gweyn-test-")); made.push(d); return d; };
after(() => Promise.all(made.map((d) => rm(d, { recursive: true, force: true }))));

test("every action's decision is its rule's in agent-rules.ini, by line", async () => {
  const gate = await loadGate();
  for (const def of ACTIONS) {
    const d = gate.decide({ tool: def.name, args: sample(def), effect: def.effect });
    const want = firstRule(RULES, d.arg);
    assert.ok(want, `${def.name}: agent-rules.ini has a rule for it`);
    assert.equal(d.action, want.action, def.name);
    assert.equal(d.why, `rule on line ${want.line}`, def.name);
  }
  // the published rules: reads run, every change is asked, clearing is refused
  for (const def of ACTIONS) {
    const d = gate.decide({ tool: def.name, args: sample(def), effect: def.effect });
    const want = def.effect === "read" ? "allow" : def.name === "clear_plan" ? "deny" : "ask";
    assert.equal(d.action, want, def.name);
  }
});

test("with no rule, harness's defaults for an MCP tool: a read runs, anything else asks", async () => {
  const gate = await loadGate("");
  assert.deepEqual(
    [gate.decide({ tool: "x", effect: "read" }), gate.decide({ tool: "x", effect: "write" })].map((d) => [d.action, d.why]),
    [["allow", "a read: its server's reads = in mcp.ini"], ["ask", "default for this tool"]],
  );
});

test("once a partner's reply is in: every write and irreversible action asks; reads and denies stay", async () => {
  const allowAll = "allow mcp site/*\ndeny mcp site/clear_plan *\n";
  const gate = await loadGate(allowAll);
  for (const def of ACTIONS) {
    const before = gate.decide({ tool: def.name, args: sample(def), effect: def.effect });
    const after = gate.decide({ tool: def.name, args: sample(def), effect: def.effect, outside: "localhost:8091" });
    if (def.name === "clear_plan") {
      assert.equal(after.action, "deny");
      assert.equal(after.why, "rule on line 2");
    } else if (def.effect === "read") {
      assert.deepEqual([after.action, after.why, after.outside], [before.action, before.why, false], def.name);
    } else {
      assert.equal(before.action, "allow", def.name);
      assert.equal(after.action, "ask", def.name);
      assert.equal(after.outside, true);
      assert.equal(after.why, "a reply from localhost:8091 entered this conversation (the rules: allow, rule on line 1)");
    }
  }
});

test("in another site's frame an ask is refused; a partner call is decided as partner/HOST/NETWORK", async () => {
  const gate = await loadGate("ask mcp site/get_plan *\nallow mcp site/list_projects *\nask mcp partner/*\n");
  const d = gate.decide({ tool: "get_plan", effect: "read", frame: true });
  assert.deepEqual([d.action, d.why], ["deny", "no one to ask in another site's frame (rule on line 1)"]);
  assert.equal(gate.decide({ tool: "list_projects", effect: "read", frame: true }).action, "allow");
  const p = gate.decide({ server: "partner", tool: "localhost:8091/partner_demo", args: { request: "hi" }, outside: "x" });
  assert.deepEqual([p.action, p.why, p.arg], ["ask", "rule on line 3", 'partner/localhost:8091/partner_demo {"request":"hi"}']);
});

test("a rules line that does not read is named", async () => {
  const gate = await loadGate();
  assert.throws(() => gate.loadRules("allow mcp site/a *\n\npermit mcp x\n"), /^Error: line 3: /);
  assert.throws(() => gate.loadRules("allow fetch *.example.com\n"), /line 1: an allow rule for fetch/);
});

test("the log's lines are harness's: seq, time, kind, the run, the fields, outside, prev chained", async () => {
  const gate = await loadGate();
  const log = new ActionLog(gate);
  const t = log.append({ kind: "turn", by: "visitor", agent: "gweyn_assistant", fields: [["text", 'say "hi"\n']] });
  const g = log.append({ kind: "gate", rid: t.seq, agent: "gweyn_assistant", fields: [["tool", "mcp"], ["decision", "allow"], ["why", "rule on line 14"], ["arg", "site/list_projects {}"]], outside: ["partner localhost:8091"] });
  const r = log.append({ kind: "tool", rid: t.seq, agent: "gweyn_assistant", fields: [["tool", "mcp"], ["arg", "site/list_projects {}"], ["is_error", false], ["output", "ż".repeat(1500)], ["bytes", 3000]] });
  assert.match(t.line, /^\{"seq":1,"time":"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ","kind":"turn","rid":1,"run":"chat","by":"visitor","agent":"gweyn_assistant","text":"say \\"hi\\"\\n","prev":"0{64}"\}$/);
  assert.match(g.line, /"kind":"gate","rid":1,"run":"chat","agent":"gweyn_assistant","tool":"mcp","decision":"allow","why":"rule on line 14","arg":"site\/list_projects \{\}","outside":\["partner localhost:8091"\],"prev":"/);
  assert.equal(JSON.parse(g.line).prev, sha(t.line));
  assert.equal(JSON.parse(r.line).prev, sha(g.line));
  assert.equal(log.last, sha(r.line));
  // a field over 2048 bytes is cut on a character boundary, with "…"
  const out = JSON.parse(r.line).output;
  assert.ok(out.endsWith("…") && Buffer.byteLength(out.slice(0, -1)) <= 2048, "output cut at 2048 bytes");
});

/** A tab's worth of actions, through the guard, with a scripted visitor. */
async function guarded({ rules = RULES, answers = [] } = {}) {
  const gate = await loadGate(rules);
  const log = new ActionLog(gate);
  const key = await BrowserKey.open();
  const receipts = new Receipts(gate, log, key);
  const asked = [];
  const ask = async (q) => { asked.push(q); return answers.shift() || "deny"; };
  const guard = new Guard({ gate, log, receipts, ask });
  return { gate, log, key, receipts, guard, asked };
}

const def = (name) => ACTIONS.find((a) => a.name === name);

test("the guard: a read runs unasked, a write is asked, a deny never runs; each leaves a receipt", async () => {
  const { guard, receipts, asked, log } = await guarded({ answers: ["allow", "deny"] });
  const ran = [];
  const fn = async (args) => { ran.push(args); return { ok: true }; };
  guard.startTurn("TEST");
  assert.deepEqual(await guard.run(def("list_projects"), fn, {}), { ok: true });
  assert.equal(asked.length, 0);
  assert.deepEqual(await guard.run(def("add_to_plan"), fn, { project: "trigrep" }), { ok: true });
  assert.equal(asked.length, 1);
  assert.equal(asked[0].decision.why, "rule on line 20");
  const declined = await guard.run(def("add_to_plan"), fn, { project: "headterm" });
  assert.equal(declined.ok, false);
  const refused = await guard.run(def("clear_plan"), fn, {});
  assert.match(refused.reason, /rules refuse it \(rule on line 24\)/);
  assert.deepEqual(ran, [{}, { project: "trigrep" }], "only the allowed calls ran");
  await receipts.queue;
  assert.deepEqual(receipts.list.map((r) => r.outcome), ["allowed by the rules", "allowed by the visitor", "declined", "refused by the rules"]);
  const lines = log.lines.map((l) => JSON.parse(l));
  assert.deepEqual(lines.filter((l) => l.kind === "gate").map((l) => [l.decision, l.why]), [
    ["allow", "rule on line 14"],
    ["allow", "allowed once by the visitor (asked: rule on line 20)"],
    ["deny", "denied by the visitor (asked: rule on line 20)"],
    ["deny", "rule on line 24"],
  ]);
});

test("the guard: after a partner's reply, the write is asked with the reason, and the line says where the text came from", async () => {
  const { guard, asked, log } = await guarded({ rules: "allow mcp site/*\n", answers: ["deny"] });
  guard.startTurn("TEST");
  guard.markOutside("localhost:8091");
  const r = await guard.run(def("add_to_plan"), async () => ({ ok: true }), { project: "trigrep" });
  assert.equal(r.ok, false);
  assert.equal(asked[0].outside, "localhost:8091");
  const gateLine = JSON.parse(log.lines.at(-1));
  assert.deepEqual(gateLine.outside, ["partner localhost:8091"]);
  assert.equal(gateLine.why, "denied by the visitor (asked: a reply from localhost:8091 entered this conversation (the rules: allow, rule on line 1))");
  guard.clearOutside();
  assert.equal(guard.outsideHost(), "");
});

test("the guard: a partner request loses its email and phone before the card; the card's answer and the reply make a receipt", async () => {
  const { guard, receipts, log } = await guarded();
  guard.startTurn("TEST");
  const sent = guard.partnerRequest(null, "Ask about harness. Mail sam@example.com or call +1 555 010 2030 on 2026-12-04.", { url: "http://localhost:8091/partner_demo", host: "localhost:8091" });
  assert.equal(sent, "Ask about harness. Mail [email removed] or call [phone removed] on 2026-12-04.");
  guard.consented({ kind: "network", peerOrigin: "localhost:8091" }, "allow");
  guard.partnerReply({ text: "The directory lists harness." }, { host: "localhost:8091" });
  await receipts.queue;
  const [gateLine, result] = log.lines.slice(-2).map((l) => JSON.parse(l));
  assert.equal(gateLine.removed, "1 email address, 1 phone number");
  assert.equal(gateLine.why, "allowed once by the visitor on the consent card (the rules: rule on line 30)");
  assert.equal(gateLine.arg, 'partner/localhost:8091/partner_demo {"request":"Ask about harness. Mail [email removed] or call [phone removed] on 2026-12-04."}');
  assert.equal(result.output, "The directory lists harness.");
  assert.equal(receipts.list.at(-1).outcome, "partner answered");
  // a deny rule refuses before the card, and nothing is sent
  const strict = await guarded({ rules: "deny mcp partner/*\n" });
  strict.guard.startTurn("TEST");
  assert.throws(() => strict.guard.partnerRequest(null, "hi", { url: "http://localhost:8091/partner_demo", host: "localhost:8091" }), /rules refuse contact with localhost:8091 \(rule on line 1\)/);
});

test("the guard follows the runtime's trace: a message starts a run; a partner's files, reply, MCP or REST call mark outside text", async () => {
  const { guard, log } = await guarded();
  const trace = new EventTarget();
  guard.watch(trace);
  const emit = (ev) => trace.dispatchEvent(new CustomEvent("event", { detail: ev }));
  emit({ kind: "run", phase: "start", parent: null, input: "hello" });
  assert.equal(JSON.parse(log.lines.at(-1)).text, "hello");
  emit({ kind: "remote_fetch", phase: "start", peerOrigin: "a.example:1" });
  assert.equal(guard.outsideHost(), "", "nothing came back yet");
  // a partner whose files fail validation: the error can quote them
  emit({ kind: "remote_fetch", phase: "end", status: "error", peerOrigin: "a.example:1" });
  assert.equal(guard.outsideHost(), "a.example:1");
  emit({ kind: "remote_call", phase: "end", status: "ok", peerOrigin: "b.example" });
  emit({ kind: "mcp_call", phase: "end", status: "ok", peerOrigin: "c.example" });
  emit({ kind: "rest_call", phase: "end", status: "ok", url: "https://d.example/api" });
  assert.deepEqual(guard.outside, ["a.example:1", "b.example", "c.example", "d.example"]);
  // the visitor's own message is not outside text
  emit({ kind: "run", phase: "start", parent: null, input: "again" });
  assert.equal(guard.outside.length, 4);
});

test("the privacy pattern: emails and phone numbers out, dates and versions kept", () => {
  const cases = [
    ["write to a.b-c+d@mail.example.org today", "write to [email removed] today", 1, 0],
    ["call (555) 010-2030 or +44 20 7946 0958", "call [phone removed] or [phone removed]", 0, 2],
    ["harness 0.4.1 on 2026-12-04 10 people, 212.40 zł", "harness 0.4.1 on 2026-12-04 10 people, 212.40 zł", 0, 0],
    ["order 1234567", "order [phone removed]", 0, 1],
  ];
  for (const [input, want, emails, phones] of cases) {
    const got = removePrivate(input);
    assert.deepEqual([got.text, got.emails, got.phones], [want, emails, phones], input);
  }
  assert.equal(describeRemoved({ emails: 2, phones: 1 }), "2 email addresses, 1 phone number");
});

test("harness receipt verify accepts the receipts the page code makes, and refuses a changed one", async () => {
  const { guard, receipts, key } = await guarded({ answers: ["allow", "deny"] });
  assert.ok(key, "this Node has Ed25519 in WebCrypto");
  guard.startTurn("Add trigrep to my plan, then clear it.");
  await guard.run(def("get_project"), async () => ({ name: "trigrep" }), { project: "trigrep" });
  await guard.run(def("add_to_plan"), async () => ({ ok: true }), { project: "trigrep" });
  await guard.run(def("remove_from_plan"), async () => ({ ok: true }), { project: "trigrep" });
  await guard.run(def("clear_plan"), async () => ({ ok: true }), {});
  await receipts.queue;
  const dir = await tmp();
  const outcomes = [];
  for (const r of receipts.list) {
    const file = path.join(dir, `r${r.seq}.json`);
    await writeFile(file, r.text);
    const ok = await harness(["receipt", "verify", file, "--key", key.publicHex]);
    assert.equal(ok.code, 0, ok.out);
    assert.match(ok.out, /^Signature: valid, checked with the key you gave/m);
    assert.match(ok.out, /^Fields: match the signed lines\./m);
    outcomes.push(ok.out.trim().split("\n").at(-1));
  }
  assert.deepEqual(outcomes, [
    "OK: action 3, mcp, allow (rule on line 15), by visitor.",
    "OK: action 5, mcp, allow (allowed once by the visitor (asked: rule on line 20)), by visitor.",
    "OK: action 6, mcp, deny (denied by the visitor (asked: rule on line 21)), by visitor.",
    "OK: action 7, mcp, deny (rule on line 24), by visitor.",
  ]);
  // a changed field (the first "why" is the field): the fields no longer match the lines
  const text = receipts.list[1].text;
  const field = path.join(dir, "field.json");
  await writeFile(field, text.replace("rule on line 20", "rule on line 19"));
  const badField = await harness(["receipt", "verify", field, "--key", key.publicHex]);
  assert.equal(badField.code, 1);
  assert.match(badField.out, /^Fields: FAILED/m);
  // a changed signed line: the signature and the chain fail
  const line = path.join(dir, "line.json");
  await writeFile(line, text.replaceAll("rule on line 20", "rule on line 19"));
  const badLine = await harness(["receipt", "verify", line, "--key", key.publicHex]);
  assert.equal(badLine.code, 1);
  assert.match(badLine.out, /^Signature: FAILED/m);
  assert.match(badLine.out, /^Lines: FAILED: line 5 does not follow line 4\./m);
  // another key: refused
  const other = await harness(["receipt", "verify", path.join(dir, `r${receipts.list[0].seq}.json`), "--key", "0".repeat(63) + "1"]);
  assert.equal(other.code, 1);
  assert.match(other.out, /names another key/);
});

test("harness reads the published card: one feed, a line per release, no tools", async () => {
  const home = await harnessHome();
  const init = await harness(["init"], home);
  assert.equal(init.code, 0, init.out);
  made.push(home);
  const added = await harness(["trigger", "add", path.join(SITE, "cards/releases.ini"), "--yes"], home);
  assert.equal(added.code, 0, added.out);
  assert.match(added.out, /Added gweyn-releases: Polls 1 feed every 6 h, no model call; a new item says: New Gweyn Research release: \{title\} \{link\}/);
});

test("projects.json is what projects.mjs writes from the READMEs", async () => {
  const now = `${JSON.stringify(collect(), null, 2)}\n`;
  assert.equal(await readFile(path.join(SITE, "agent/projects.json"), "utf8"), now, "run node gweyn-site/agent/projects.mjs");
});

test("gate.wasm is what build.sh makes from harness's sources (rebuilt under the build lock)", { skip: !process.env.ZIG && "set ZIG to the Zig 0.17.1 compiler to rebuild" }, async () => {
  const out = await tmp();
  await withBuildLock(() => new Promise((resolve, reject) => {
    execFile(path.join(SITE, "agent/build.sh"), [out], { env: { ...process.env } }, (error, stdout, stderr) => (error ? reject(new Error(stderr || error.message)) : resolve(stdout)));
  }));
  assert.equal(sha(readFileSync(path.join(out, "gate.wasm"))), sha(readFileSync(path.join(SITE, "agent/gate.wasm"))));
  assert.equal(readFileSync(path.join(out, "gate.wasm.txt"), "utf8"), readFileSync(path.join(SITE, "agent/gate.wasm.txt"), "utf8"));
});
