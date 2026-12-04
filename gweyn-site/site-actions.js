// The actions the assistant may take on this page (agent-manifest.json, actions).
// The runtime loads this module and calls registerActions. Each action is gated:
// agent/guard.js wraps its execute, so the gate (gate.wasm, agent-rules.ini)
// decides it before it runs. The definitions are in agent/actions.js.
import { assistant } from "./agent/assistant.js";

/**
 * Register every action, gated. Fails, and the assistant does not start, when the
 * gate cannot start: no action runs ungated.
 *
 * @param {{register: (definition: object) => string}} actions The runtime's registry.
 */
export async function registerActions(actions) {
  const parts = await assistant.ready;
  for (const definition of parts.actions) actions.register(definition);
}
