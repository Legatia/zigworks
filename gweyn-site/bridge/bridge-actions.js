// The actions gweyn.si shares with other agent sites, through its action bridge.
// Another site's runtime loads bridge/action-bridge.html in a hidden frame here, on
// gweyn.si's origin, and its agents may call these three reads. They return only
// what the public page shows, so they are shared with every site ("*"). No write is
// shared: the install plan and the card stay on gweyn.si's own page.
//
// Each read passes the same gate as on the page (gate.wasm, agent-rules.ini). There
// is no visitor to ask in a hidden frame, so an "ask" is refused here. No receipt is
// made in the frame.
import { Gate } from "../agent/gate.js";
import { Facts } from "../agent/facts.js";
import { readActions } from "../agent/actions.js";
import { trustedHtml } from "../runtime/trusted-types.js";

const base = new URL("../", import.meta.url);

/**
 * The page's facts: index.html, fetched and parsed here, since the frame has no page.
 */
async function pageFacts(readmes) {
  if (typeof DOMParser === "undefined") throw new Error("No DOMParser here.");
  const response = await fetch(new URL("index.html", base), { cache: "no-cache" });
  if (!response.ok) throw new Error(`index.html: HTTP ${response.status}`);
  const doc = new DOMParser().parseFromString(trustedHtml(await response.text()), "text/html");
  return new Facts(doc, readmes);
}

/**
 * Register the shared reads with the bridge's registry.
 *
 * @param {{register: (definition: object) => string}} actions
 */
export async function registerActions(actions) {
  const [gate, readmes] = await Promise.all([
    Gate.load(new URL("agent/gate.wasm", base), new URL("agent-rules.ini", base)),
    fetch(new URL("agent/projects.json", base), { cache: "no-cache" }).then((r) => r.json()),
  ]);
  const facts = await pageFacts(readmes);
  const names = Object.keys(readmes.projects);
  for (const def of readActions(() => facts, names)) {
    actions.register({
      ...def,
      availability: "bridge",
      callerOrigins: ["*"],
      execute: (args) => {
        const d = gate.decide({ tool: def.name, args, effect: def.effect, frame: true });
        if (d.action !== "allow") return { ok: false, reason: `gweyn.si's rules refuse it here (${d.why}).` };
        return def.execute(args);
      },
    });
  }
}
