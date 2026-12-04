// The site actions: what the assistant may do on this page, each a website_* tool.
// The reads are shared with other agent sites through bridge/bridge-actions.js too.
// Every action passes the gate first (guard.js wraps execute); the effects here are
// the site's, and the model cannot change them.
import { SYSTEMS } from "./facts.js";

/**
 * The three public reads: the projects, one project, harness's install steps.
 *
 * @param {() => import("./facts.js").Facts} facts Fresh facts at each call.
 * @param {string[]} names The projects' names, for the schema's enum.
 * @return {object[]} Action definitions.
 */
export function readActions(facts, names) {
  return [
    {
      name: "list_projects",
      description: "List every Gweyn Research project on this page: name, status (\"released VERSION\" for a tagged release, else \"source\"), release date, what the release is, the research lines that name it, and its repository link. Changes nothing. Call it before answering which projects exist or which are released.",
      effect: "read",
      inputSchema: { type: "object", properties: {}, additionalProperties: false },
      execute: () => facts().list(),
    },
    {
      name: "get_project",
      description: "One project's facts: status, its release (version, date, link), where this page names it and what it says there, and from its README what it is and the command that builds it. Changes nothing.",
      effect: "read",
      inputSchema: {
        type: "object",
        properties: { project: { type: "string", enum: names, description: "The project's name, as list_projects gives it." } },
        required: ["project"],
        additionalProperties: false,
      },
      execute: ({ project }) => facts().project(project) || { ok: false, reason: `${project} is not on this page.` },
    },
    {
      name: "get_install_steps",
      description: "How to install harness on one system, from this page's Install section: what it needs, the download link, any warning about the first run, the commands for the command line, where the checksums are, and the state of the release. Changes nothing.",
      effect: "read",
      inputSchema: {
        type: "object",
        properties: { system: { type: "string", enum: Object.keys(SYSTEMS), description: "macos, windows, linux, or command-line for harness alone without the desktop app." } },
        required: ["system"],
        additionalProperties: false,
      },
      execute: ({ system }) => facts().install(system) || { ok: false, reason: `No install steps for ${system}.` },
    },
  ];
}

/**
 * Every action on this page: the reads, the plan, and the card for harness.
 *
 * @param {object} page
 * @param {() => import("./facts.js").Facts} page.facts
 * @param {string[]} page.names
 * @param {import("./plan.js").Plan} page.plan
 * @param {import("./butler.js").Butler} page.butler
 * @return {object[]} Action definitions.
 */
export function pageActions({ facts, names, plan, butler }) {
  const project = { type: "string", enum: names, description: "The project's name, as list_projects gives it." };
  const planState = () => plan.items.map((name) => ({ name, ...facts().how(name) }));
  const withPlan = (result) => ({ ...result, plan: planState() });
  return [
    ...readActions(facts, names),
    {
      name: "get_plan",
      description: "Read the visitor's install plan on this page: each project on it, its status, and how to get it. Changes nothing.",
      effect: "read",
      inputSchema: { type: "object", properties: {}, additionalProperties: false },
      execute: () => ({ plan: planState() }),
    },
    {
      name: "add_to_plan",
      description: "Put one project on the visitor's install plan on this page. Call it only when the visitor asks. The visitor is shown it first, and can remove it on the page.",
      effect: "write",
      inputSchema: { type: "object", properties: { project }, required: ["project"], additionalProperties: false },
      execute: ({ project: name }) => withPlan(plan.add(name)),
    },
    {
      name: "remove_from_plan",
      description: "Take one project off the visitor's install plan. Call it only when the visitor asks. The visitor is shown it first.",
      effect: "write",
      inputSchema: { type: "object", properties: { project }, required: ["project"], additionalProperties: false },
      execute: ({ project: name }) => withPlan(plan.remove(name)),
    },
    {
      name: "clear_plan",
      description: "Empty the visitor's install plan. This site's rules refuse it to the assistant: the visitor clears the plan with the page's own Clear button. Do not call it; tell the visitor where the button is.",
      effect: "write",
      inputSchema: { type: "object", properties: {}, additionalProperties: false },
      execute: () => withPlan(plan.clear()),
    },
    {
      name: "hand_to_butler",
      description: "Show the card for harness (the visitor's butler) on this page and copy the command that adds it: harness trigger add https://gweyn.si/cards/releases.ini. The card watches Gweyn Research's releases feed and says a line in harness's chat for each new release. It runs nothing on the visitor's computer. Call it only when the visitor asks; the visitor is asked first.",
      effect: "irreversible",
      inputSchema: {
        type: "object",
        properties: { card: { type: "string", enum: ["releases"], description: "The card: releases." } },
        required: ["card"],
        additionalProperties: false,
      },
      execute: () => butler.hand(),
    },
  ];
}
