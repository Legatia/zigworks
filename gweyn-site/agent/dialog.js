// The page's one dialog for an asked action: what will happen, why it is asked,
// the action and its arguments, and two buttons named after what they do.
import { COMMAND } from "./butler.js";

const WORDS = {
  add_to_plan: (a) => ({ title: `Add ${a.project} to your install plan?`, confirm: "Add it", decline: "Don't add" }),
  remove_from_plan: (a) => ({ title: `Remove ${a.project} from your install plan?`, confirm: "Remove it", decline: "Keep it" }),
  clear_plan: () => ({ title: "Clear your install plan?", confirm: "Clear it", decline: "Keep it" }),
  hand_to_butler: () => ({
    title: "Show the card for harness and copy its command?",
    confirm: "Show and copy",
    decline: "Don't",
    details: [["Command", COMMAND], ["The card", "says a line in harness's chat for each new Gweyn Research release"]],
    note: "Copying replaces what you copied last. Nothing runs on this computer.",
  }),
};

/**
 * What the dialog says for one call. Plain data, so the tests can read it.
 *
 * @param {object} q def, args, decision, outside.
 * @return {object}
 */
export function dialogContent({ def, args, decision, outside }) {
  const words = (WORDS[def.name] || ((/* a */) => ({ title: `Let the assistant run ${def.name}?`, confirm: "Allow once", decline: "Don't allow" })))(args || {});
  const line = /^rule on line (\d+)/.exec(decision.rule || "");
  let why;
  if (outside && decision.rule_action === "allow") {
    // the reply made it ask: say what the rules alone would have done
    why = line
      ? { text: `Without that reply, line ${line[1]} of this site's rules would allow it.`, rules: true }
      : { text: "Without that reply, it would run unasked.", rules: false };
  } else if (line) {
    why = { text: `Asked by line ${line[1]} of this site's rules.`, rules: true };
  } else {
    why = { text: decision.rule === "default for this tool" ? "Asked because no rule allows it." : `Asked: ${decision.rule}.`, rules: false };
  }
  const details = [["Action", `${decision.arg.split(" ")[0]} (${def.effect}), on this page`]];
  for (const [k, v] of Object.entries(args || {})) details.push([k[0].toUpperCase() + k.slice(1), String(v)]);
  return {
    ...words,
    why,
    outside: outside ? `A reply from ${outside} entered this conversation. This request may come from that site, not from you.` : "",
    details: [...details, ...(words.details || [])],
  };
}

/**
 * Ask the visitor. Escape and the decline button say no; no answer in time says
 * "timeout"; the runtime giving up on the action (signal) closes it too.
 *
 * @param {object} q def, args, decision, outside, signal, timeoutMs.
 * @return {Promise<"allow"|"deny"|"timeout">}
 */
export function askVisitor(q) {
  const c = dialogContent(q);
  return new Promise((resolve) => {
    const dialog = document.createElement("dialog");
    dialog.className = "gate-ask";
    dialog.setAttribute("aria-labelledby", "gate-ask-title");
    const h = document.createElement("h2");
    h.id = "gate-ask-title";
    h.tabIndex = -1;
    h.textContent = c.title;
    dialog.append(h);
    if (c.outside) {
      const o = document.createElement("p");
      o.className = "gate-outside";
      o.textContent = c.outside;
      dialog.append(o);
    }
    const why = document.createElement("p");
    why.className = "gate-why";
    if (c.why.rules) {
      const a = document.createElement("a");
      a.href = new URL("../agent-rules.ini", import.meta.url).href;
      a.target = "_blank";
      a.rel = "noopener";
      a.textContent = "this site's rules";
      const [before, after] = c.why.text.split("this site's rules");
      why.append(before, a, after);
    } else {
      why.textContent = c.why.text;
    }
    dialog.append(why);
    const dl = document.createElement("dl");
    for (const [k, v] of c.details) {
      const dt = document.createElement("dt");
      dt.textContent = k;
      const dd = document.createElement("dd");
      dd.textContent = v;
      dl.append(dt, dd);
    }
    dialog.append(dl);
    if (c.note) {
      const n = document.createElement("p");
      n.className = "gate-note";
      n.textContent = c.note;
      dialog.append(n);
    }
    const row = document.createElement("div");
    row.className = "gate-buttons";
    const yes = document.createElement("button");
    yes.type = "button";
    yes.className = "button primary";
    yes.dataset.answer = "allow";
    yes.textContent = c.confirm;
    const no = document.createElement("button");
    no.type = "button";
    no.className = "button";
    no.dataset.answer = "deny";
    no.textContent = c.decline;
    row.append(yes, no);
    dialog.append(row);

    let done = false;
    let timer = 0;
    const finish = (answer) => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      q.signal?.removeEventListener("abort", onAbort);
      if (dialog.open) dialog.close();
      dialog.remove();
      resolve(answer);
    };
    const onAbort = () => finish("timeout");
    yes.addEventListener("click", () => finish("allow"));
    no.addEventListener("click", () => finish("deny"));
    dialog.addEventListener("cancel", (e) => { e.preventDefault(); finish("deny"); });
    timer = setTimeout(() => finish("timeout"), q.timeoutMs || 270_000);
    q.signal?.addEventListener("abort", onAbort, { once: true });
    document.body.append(dialog);
    dialog.showModal();
    h.focus();
  });
}
