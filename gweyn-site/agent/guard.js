// The gate in the action layer: every site action, and every call to a partner
// site, is decided by gate.wasm before it runs, written to the tab's action log, and
// given a receipt. Nothing here is in the runtime: the runtime calls each action's
// registered execute, which is the one wrap() returns.
import { removePrivate, describeRemoved } from "./privacy.js";

const bytesOf = (text) => new TextEncoder().encode(text).length;

/**
 * Decides, asks, runs and records.
 */
export class Guard {
  /** The longest an asked action waits: the runtime's limit is 300 s. */
  static ASK_MS = 270_000;

  /**
   * @param {object} parts
   * @param {import("./gate.js").Gate} parts.gate
   * @param {import("./receipts.js").ActionLog} parts.log
   * @param {import("./receipts.js").Receipts} parts.receipts
   * @param {(question: object) => Promise<string>} parts.ask Shows the page's dialog;
   *   answers "allow", "deny" or "timeout".
   * @param {string} [parts.agent] The front agent's name, for the log.
   */
  constructor({ gate, log, receipts, ask, agent = "gweyn_assistant" }) {
    this.gate = gate;
    this.log = log;
    this.receipts = receipts;
    this.ask = ask;
    this.agent = agent;
    this.rid = 0;
    // partner hosts whose reply entered this conversation, in order
    this.outside = [];
    // partner calls waiting for the visitor's card or for the reply, by host
    this.pending = new Map();
    this.names = new Set();
  }

  // ---- the conversation ----

  /**
   * A visitor's message starts a run: its first line holds what they typed.
   *
   * @param {string} text
   */
  startTurn(text) {
    this.rid = this.log.append({ kind: "turn", by: "visitor", agent: this.agent, fields: [["text", text]] }).seq;
  }

  /** A partner's reply entered the conversation. */
  markOutside(host) {
    if (host && !this.outside.includes(host)) this.outside.push(host);
  }

  /** "New chat": the partner's words are out of the history. */
  clearOutside() {
    this.outside = [];
  }

  /** The partner whose reply came in last, or "". */
  outsideHost() {
    return this.outside[this.outside.length - 1] || "";
  }

  /**
   * Follow the runtime's trace: a run's start is a visitor's message. Text from
   * elsewhere is in the conversation once one of these ends, whatever its status:
   * a partner's files fetched (an error can quote them), a partner's network run, an
   * MCP call or a REST call (this network makes neither; a partner's may).
   *
   * @param {EventTarget} trace The runtime's TraceBus.
   */
  watch(trace) {
    trace.addEventListener("event", ({ detail: ev }) => {
      if (ev.kind === "run" && ev.phase === "start" && !ev.parent) this.startTurn(String(ev.input ?? ""));
      else if (ev.phase === "end" && Guard.OUTSIDE.includes(ev.kind)) this.markOutside(ev.peerOrigin || Guard.hostOf(ev.url));
      if (ev.kind === "tool" && ev.phase === "end" && ev.toolKind === "remote network") this.partnerEnded(ev);
    });
  }

  /** The trace spans whose end means text from elsewhere may be in the conversation. */
  static OUTSIDE = ["remote_fetch", "remote_call", "mcp_call", "rest_call"];

  static hostOf(url) {
    try { return new URL(url).host; } catch { return "another site"; }
  }

  // ---- site actions ----

  /**
   * An action definition whose execute passes the gate first.
   *
   * @param {object} def name, description, effect, inputSchema, execute.
   * @return {object} The same definition, gated.
   */
  wrap(def) {
    this.names.add(def.name);
    const run = def.execute;
    return { ...def, timeoutMs: 300_000, execute: (args, ctx) => this.run(def, run, args, ctx) };
  }

  gateLine(rid, decision, why, arg, extra = []) {
    return this.log.append({
      kind: "gate", rid, agent: this.agent,
      fields: [["tool", "mcp"], ["decision", decision], ["why", why], ["arg", arg], ...extra],
      outside: this.outside.map((h) => `partner ${h}`),
    }).seq;
  }

  resultLine(rid, arg, output, isError) {
    return this.log.append({
      kind: "tool", rid, agent: this.agent,
      fields: [["tool", "mcp"], ["arg", arg], ["is_error", isError], ["output", output], ["bytes", bytesOf(output)]],
    }).seq;
  }

  label(def, args) {
    const values = Object.values(args || {}).map(String).join(", ");
    return values ? `${def.name} ${values}` : def.name;
  }

  /**
   * Decide, ask when the gate says so, run, and record.
   */
  async run(def, fn, args, ctx = {}) {
    if (!this.rid) this.startTurn("");
    const rid = this.rid;
    const outside = this.outsideHost();
    const d = this.gate.decide({ tool: def.name, args, effect: def.effect, outside });
    const label = this.label(def, args);
    if (d.action === "deny") {
      const g = this.gateLine(rid, "deny", d.why, d.arg);
      this.receipts.add({ start: rid, decision: g, label, outcome: "refused by the rules" });
      return { ok: false, reason: `This site's rules refuse it (${d.why}). Nothing ran. Do not try again.` };
    }
    let why = d.why;
    let outcome = "allowed by the rules";
    if (d.action === "ask") {
      const answer = await this.ask({ def, args, decision: d, outside: d.outside ? outside : "", signal: ctx.signal, timeoutMs: Guard.ASK_MS });
      if (answer !== "allow") {
        const said = answer === "timeout" ? "no answer from the visitor in time" : "denied by the visitor";
        const g = this.gateLine(rid, "deny", `${said} (asked: ${d.why})`, d.arg);
        this.receipts.add({ start: rid, decision: g, label, outcome: answer === "timeout" ? "not answered" : "declined" });
        return answer === "timeout"
          ? { ok: false, reason: "The visitor did not answer in time. Nothing ran." }
          : { ok: false, reason: "The visitor declined. Nothing ran. Do not try again unless they ask." };
      }
      why = `allowed once by the visitor (asked: ${d.why})`;
      outcome = "allowed by the visitor";
    }
    const g = this.gateLine(rid, "allow", why, d.arg);
    let result;
    let error = null;
    try {
      result = await fn(args, ctx);
    } catch (e) {
      error = e;
    }
    const output = error ? String(error?.message || error) : JSON.stringify(result);
    const r = this.resultLine(rid, d.arg, output, !!error);
    this.receipts.add({ start: rid, decision: g, result: r, label, outcome: error ? `${outcome}, failed` : outcome });
    if (error) throw error;
    return result;
  }

  // ---- partner calls (the runtime's peerHooks, see runtime/NOTICE) ----

  /**
   * The hooks the runtime calls around a partner call.
   *
   * @param {object} engine The runtime's engine, for its remembered "Always allow".
   */
  peerHooks(engine) {
    return {
      request: (text, info) => this.partnerRequest(engine, text, info),
      reply: (result, info) => this.partnerReply(result, info),
    };
  }

  /**
   * Before the consent card: take out emails and phone numbers, and let the gate
   * refuse. An allow or ask still shows the card.
   */
  partnerRequest(engine, text, { url, host }) {
    if (!this.rid) this.startTurn("");
    const rid = this.rid;
    const clean = removePrivate(text);
    const removed = describeRemoved(clean);
    const path = new URL(url).pathname.replace(/^\//, "");
    const d = this.gate.decide({ server: "partner", tool: `${host}/${path}`, args: { request: clean.text }, effect: "write" });
    const extra = removed ? [["removed", removed]] : [];
    const label = `partner ${host}/${path}`;
    if (d.action === "deny") {
      const g = this.gateLine(rid, "deny", d.why, d.arg, extra);
      this.receipts.add({ start: rid, decision: g, label, outcome: "refused by the rules" });
      throw new Error(`This site's rules refuse contact with ${host} (${d.why}). Nothing was sent.`);
    }
    const call = { rid, host, arg: d.arg, rule: d.why, extra, label, tool: path.replace(/[^A-Za-z0-9_]/g, "_").replace(/^_+/, "").slice(0, 60), gate: 0 };
    this.pending.set(host, call);
    // a card "Always allow"ed earlier in this page: the runtime shows none
    if (engine?.consent?.get(host) === "always") {
      call.gate = this.gateLine(rid, "allow", `allowed by the visitor: Always allow for ${host} (the rules: ${d.rule_action}, ${d.rule})`, d.arg, extra);
    }
    return clean.text;
  }

  /**
   * The visitor answered the consent card.
   *
   * @param {object} info The card's info (kind, peerOrigin).
   * @param {string} decision allow, always or decline.
   */
  consented(info, decision) {
    if (info?.kind !== "network") return;
    const call = this.pending.get(info.peerOrigin);
    if (!call || call.gate) return;
    if (decision === "decline") {
      const g = this.gateLine(call.rid, "deny", "denied by the visitor on the consent card", call.arg, call.extra);
      this.receipts.add({ start: call.rid, decision: g, label: call.label, outcome: "declined" });
      this.pending.delete(info.peerOrigin);
      return;
    }
    const how = decision === "always" ? `allowed by the visitor: Always allow for ${call.host}` : "allowed once by the visitor on the consent card";
    call.gate = this.gateLine(call.rid, "allow", `${how} (the rules: ${call.rule})`, call.arg, call.extra);
  }

  /** The partner answered: its reply is the call's result. */
  partnerReply(result, { host }) {
    const call = this.pending.get(host);
    if (!call || !call.gate) return;
    const text = typeof result === "string" ? result : (result?.text ?? JSON.stringify(result));
    this.finishPartner(call, text, /^(Error from|Skipped)/.test(text));
  }

  /** A partner call ended some other way (refused by a limit, failed to load). */
  partnerEnded(ev) {
    for (const call of this.pending.values()) {
      if (call.tool === ev.tool && call.gate) this.finishPartner(call, String(ev.resultPreview || ev.error || ""), true);
    }
  }

  finishPartner(call, text, isError) {
    this.pending.delete(call.host);
    const r = this.resultLine(call.rid, call.arg, text, isError);
    this.receipts.add({ start: call.rid, decision: call.gate, result: r, label: call.label, outcome: isError ? "partner call failed" : "partner answered" });
  }
}
