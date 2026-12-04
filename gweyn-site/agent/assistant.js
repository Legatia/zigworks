// The assistant's parts on this page, made once: the gate (gate.wasm and
// agent-rules.ini), this browser's key, the tab's action log and receipts, the
// install plan, the card for harness, and the gated actions. site.js mounts the
// chat; site-actions.js hands the actions to the runtime. Both wait for `ready`.
import { Gate } from "./gate.js";
import { Facts } from "./facts.js";
import { Plan } from "./plan.js";
import { Butler } from "./butler.js";
import { ActionLog, BrowserKey, Receipts } from "./receipts.js";
import { Guard } from "./guard.js";
import { pageActions } from "./actions.js";
import { askVisitor } from "./dialog.js";

const base = new URL("../", import.meta.url);

async function start() {
  const [gate, readmes, key] = await Promise.all([
    Gate.load(new URL("agent/gate.wasm", base), new URL("agent-rules.ini", base)),
    fetch(new URL("agent/projects.json", base), { cache: "no-cache" }).then((r) => {
      if (!r.ok) throw new Error(`projects.json: HTTP ${r.status}`);
      return r.json();
    }),
    BrowserKey.open(),
  ]);
  const names = Object.keys(readmes.projects);
  const facts = () => new Facts(document, readmes);
  const plan = new Plan(names);
  const butler = new Butler(new URL("cards/releases.ini", base));
  const log = new ActionLog(gate);
  const receipts = new Receipts(gate, log, key);
  const guard = new Guard({ gate, log, receipts, ask: askVisitor });
  const actions = pageActions({ facts, names, plan, butler }).map((def) => guard.wrap(def));
  return { gate, readmes, names, facts, plan, butler, log, receipts, key, guard, actions };
}

/** The parts, once they are ready. Rejects when the gate cannot start. */
export const assistant = { ready: start() };
// site.js reports a failure; this keeps it from being reported twice.
assistant.ready.catch(() => {});
