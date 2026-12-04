// Mounts the assistant in the section "Ask about our work": the runtime's chat, the
// install plan, the receipts and the card for harness. The page works without it:
// when anything here fails, the status line says so and the rest is left alone.
import { assistant } from "./agent/assistant.js";

const $ = (selector, el = document) => el.querySelector(selector);
const make = (tag, props = {}, ...children) => {
  const el = document.createElement(tag);
  Object.assign(el, props);
  el.append(...children);
  return el;
};

const GREETING = "Ask about Gweyn Research's projects, how to install them, or what to put on your install plan.";
const NEEDS_KEY = "To start, open Model and key below, choose a provider and paste your key. It stays in this browser.";

/** The install plan, drawn from the plan's state, with the page's own controls. */
function mountPlan({ plan, names, facts }) {
  const list = $("[data-plan-list]");
  const empty = $("[data-plan-empty]");
  const pick = $("[data-plan-pick]");
  for (const name of names) pick.append(make("option", { value: name, textContent: name }));
  const draw = () => {
    list.replaceChildren();
    for (const name of plan.items) {
      const how = facts().how(name);
      const remove = make("button", { type: "button", className: "chip", textContent: "Remove" });
      remove.setAttribute("aria-label", `Remove ${name}`);
      remove.addEventListener("click", () => plan.remove(name));
      list.append(make("li", {},
        make("span", { className: "plan-name" }, make("b", { textContent: name }), make("span", { className: `st${how.status === "source" ? "" : " rel"}`, textContent: how.status })),
        make("a", { href: how.link, textContent: how.how }),
        remove));
    }
    empty.hidden = plan.items.length > 0;
    $("[data-plan-clear]").disabled = plan.items.length === 0;
  };
  $("[data-plan-add]").addEventListener("click", () => plan.add(pick.value));
  $("[data-plan-clear]").addEventListener("click", () => plan.clear());
  plan.onChange(draw);
  draw();
}

/** The receipts: one line per gated action, each with its download. */
function mountReceipts({ receipts, key }) {
  const list = $("[data-receipts]");
  const empty = $("[data-receipts-empty]");
  $("[data-key]").textContent = key ? key.publicHex : "none: this browser cannot make an Ed25519 key";
  receipts.onChange((entry) => {
    empty.hidden = true;
    const li = make("li", {},
      make("span", { className: "seq", textContent: `#${entry.seq}` }),
      make("span", { className: "what", textContent: entry.label }),
      make("span", { className: "outcome", textContent: entry.outcome }));
    if (entry.text) {
      const button = make("button", { type: "button", className: "chip", textContent: "Download" });
      button.setAttribute("aria-label", `Download receipt ${entry.seq}`);
      button.addEventListener("click", () => {
        const url = URL.createObjectURL(new Blob([entry.text], { type: "application/json" }));
        const a = make("a", { href: url, download: `gweyn-receipt-${entry.seq}.json` });
        document.body.append(a);
        a.click();
        a.remove();
        setTimeout(() => URL.revokeObjectURL(url), 10_000);
      });
      li.append(button);
    } else if (entry.problem) {
      li.append(make("span", { className: "problem", textContent: entry.problem }));
    }
    list.prepend(li);
  });
}

/** The card for harness, shown when the assistant hands it over. */
function mountButler({ butler }) {
  const panel = $("#butler");
  butler.onChange(({ card }) => {
    $("[data-card]", panel).textContent = card;
    panel.hidden = false;
  });
}

/** Name the consent card for screen readers and move focus to it, as the skill's site.js does. */
function focusConsentCard() {
  const cards = document.querySelectorAll("#ns-msgs .ns-consent");
  const card = cards[cards.length - 1];
  const title = card && $(".ns-consent-title", card);
  if (!title) return;
  card.setAttribute("role", "group");
  card.setAttribute("aria-label", title.textContent);
  const active = document.activeElement;
  if (active && active !== document.body && !active.closest("#agent-app")) return;
  title.tabIndex = -1;
  title.focus();
}

async function start() {
  const status = $("#assistant-status");
  const section = $("#assistant");
  let parts;
  try {
    parts = await assistant.ready;
  } catch (error) {
    status.textContent = "The assistant could not start: its gate did not load. The rest of the page works.";
    console.error("Gate startup failed", error);
    return;
  }
  section.classList.add("ready");
  mountPlan(parts);
  mountReceipts(parts);
  mountButler(parts);
  try {
    const siteBase = new URL("./", import.meta.url).href;
    const { boot } = await import("./runtime/index.js");
    const booted = await boot("#agent-app", {
      originUrl: siteBase,
      sandboxWorkerUrl: new URL("runtime/sandbox-worker.js", siteBase).href,
    });
    const engine = booted.engine;
    const { guard } = parts;
    // The gate's dialog is the one dialog: the runtime's own step says yes only for
    // actions the gate owns, and no for anything else.
    engine.onActionConfirm = async (items) => items.every((item) => item.origin === location.origin && guard.names.has(item.action));
    const defaultConsent = engine.onConsent;
    engine.onConsent = async (info) => {
      const answer = defaultConsent(info);
      focusConsentCard();
      const decision = await answer;
      guard.consented(info, decision);
      return decision;
    };
    engine.peerHooks = guard.peerHooks(engine);
    guard.watch(booted.trace);
    const reset = engine.resetHistory.bind(engine);
    engine.resetHistory = () => {
      reset();
      guard.clearOutside();
    };
    const needsKey = !engine.mockLLM && (!engine.byokKey || engine.byokKey === "demo");
    const first = $("#ns-msgs .ns-msg.bot");
    if (first) first.textContent = needsKey ? NEEDS_KEY : GREETING;
    status.textContent = needsKey ? "The assistant needs your model and key." : "The assistant is connected.";
    window.gweyn = parts;
  } catch (error) {
    status.textContent = "The assistant could not load. The rest of the page works.";
    console.error("Assistant startup failed", error);
  }
}

await start();
