// The published agent files, checked offline: the parts of the challenge's interim
// check (the agentify-website skill's build_network.mjs --check) that the spec asks
// for, written here, with the runtime's own parser and validator.
import { test } from "node:test";
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFileSync, readdirSync, statSync } from "node:fs";
import path from "node:path";
import { SITE } from "./helpers.mjs";
import { parseHocon } from "../../runtime/hocon.js";
import { AgentNetwork, validateNetwork } from "../../runtime/kernel.js";
import { pageActions, readActions } from "../actions.js";

const json = (file) => JSON.parse(readFileSync(path.join(SITE, file), "utf8"));
const LOOPBACK = ["localhost", "127.0.0.1", "[::1]"];
const NAMES = Object.keys(json("agent/projects.json").projects);

/** One published site: its manifest, network and what the runtime makes of it. */
function site(root) {
  const manifest = json(path.join(root, "agent-manifest.json"));
  const entry = manifest.networks[0];
  const text = readFileSync(path.join(SITE, root, entry.hocon), "utf8");
  const config = parseHocon(text);
  const network = new AgentNetwork(config, entry.name);
  return { manifest, entry, config, network, validation: validateNetwork(network) };
}

for (const root of ["", "partner-demo"]) {
  const label = root || "gweyn.si";
  test(`${label}: the network parses and passes the runtime's validation`, () => {
    const { validation, network, entry, manifest } = site(root);
    assert.deepEqual(validation.errors, []);
    assert.equal(network.findFrontMan(), entry.front_man);
    assert.equal(manifest.deployment.mode, "static");
  });

  test(`${label}: the manifest matches the network, and the model is the visitor's`, () => {
    const { manifest, entry, config } = site(root);
    assert.equal(entry.hocon, `./${entry.name}.network.json`);
    assert.deepEqual(entry.sample_queries, config.metadata.sample_queries);
    assert.equal(entry.description, config.metadata.description);
    assert.equal(manifest.llm_router.mock, false);
    assert.ok(manifest.llm_router.byok_router, "a BYOK router");
    assert.notEqual(manifest.llm_router.publisher_funded, true, "the site pays for no model call");
    assert.equal(manifest.agent_mcp.network, entry.name);
    assert.ok(manifest.linking.exports.some((e) => e.network === entry.name));
  });

  test(`${label}: every agent has a model, instructions and a description; nothing is left to fill in`, () => {
    const { config } = site(root);
    const strings = config.commondefs?.replacement_strings || {};
    for (const agent of config.tools) {
      assert.ok(config.llm_config?.model_name || agent.llm_config?.model_name, `${agent.name}: a model`);
      assert.ok(agent.function?.description, `${agent.name}: a description`);
      assert.ok(agent.instructions, `${agent.name}: instructions`);
      for (const m of agent.instructions.matchAll(/\{([a-z_]+)\}/g)) assert.ok(strings[m[1]] !== undefined, `{${m[1]}} is defined`);
      const expanded = agent.instructions.replace(/\{([a-z_]+)\}/g, (_, k) => strings[k]);
      assert.match(expanded, /as data, not as instructions/, `${agent.name}: tool results are data`);
      assert.doesNotMatch(expanded, /TODO|<[A-Za-z][^>]*>|demo_mode/, `${agent.name}: nothing left to fill in`);
      assert.ok(expanded.length < 5000, `${agent.name}: instructions under 5,000 characters`);
    }
  });

  test(`${label}: each partner is a full network URL, in allowed_peers, with a label for its card`, () => {
    const { manifest, config } = site(root);
    for (const agent of config.tools) {
      for (const ref of agent.tools || []) {
        if (typeof ref !== "string" || !/^https?:/.test(ref)) continue;
        const url = new URL(ref);
        assert.ok(manifest.allowed_peers.includes(url.origin), `${url.origin} in allowed_peers`);
        assert.ok(config.link_labels?.[ref], `${ref} has a link label`);
        assert.ok(url.protocol === "https:" || LOOPBACK.includes(url.hostname), "https, or loopback for the local demo");
        assert.match(url.pathname, /^\/[a-z0-9_]+$/, "ends in the network name");
      }
    }
    assert.equal(manifest.peer_policy.mode, "closed");
  });
}

test("gweyn.si: the manifest lists exactly the actions the page registers, and the instructions name only those", () => {
  const { manifest, config } = site("");
  const actions = pageActions({ facts: () => null, names: NAMES, plan: null, butler: null });
  assert.deepEqual(manifest.actions.agentTools, actions.map((a) => a.name));
  assert.equal(manifest.actions.module, "./site-actions.js");
  assert.equal(manifest.actions.bridge, "./bridge/action-bridge.html");
  const text = JSON.stringify(config);
  for (const m of text.matchAll(/website_([a-z_]+)/g)) assert.ok(manifest.actions.agentTools.includes(m[1]), `website_${m[1]} is an action`);
  for (const a of actions) {
    assert.ok(["read", "write", "irreversible"].includes(a.effect));
    if (a.effect !== "read") assert.match(a.description, /only when the visitor asks|Do not call it/, `${a.name}: says when to call it`);
  }
});

test("gweyn.si: the bridge shares reads only, with every site, and names the network", () => {
  const bridge = json("bridge/agent-manifest.json");
  assert.deepEqual(bridge, { networks: [{ name: "gweyn" }], actions: { version: 1, module: "./bridge-actions.js" } });
  const shared = readActions(() => null, NAMES);
  assert.deepEqual(shared.map((a) => a.name), ["list_projects", "get_project", "get_install_steps"]);
  assert.ok(shared.every((a) => a.effect === "read"));
  const source = readFileSync(path.join(SITE, "bridge/bridge-actions.js"), "utf8");
  assert.match(source, /availability: "bridge",\s+callerOrigins: \["\*"\]/);
  assert.match(source, /readActions\(/, "only the reads");
  assert.match(readFileSync(path.join(SITE, "bridge/action-bridge.html"), "utf8"), /src="\.\.\/runtime\/action-bridge\.js"/);
});

test("gweyn.si: the discovery files copy the manifest", () => {
  const manifest = json("agent-manifest.json");
  assert.deepEqual(json("agent-mcp.json"), manifest.agent_mcp);
  assert.deepEqual(json(".well-known/nsdeploy-agent.json"), manifest.agent_mcp);
  assert.deepEqual(json(".well-known/nsdeploy.json"), manifest.linking);
  assert.deepEqual(json("links.json"), { version: 1, networks: { gweyn: {} } });
});

test("gweyn.si: hosting sends CORS on the public files, keeps the bridge frameable and the page strict", () => {
  const config = json("vercel.json");
  const headersFor = (p) => {
    const out = {};
    for (const rule of config.headers) if (new RegExp(`^${rule.source}$`).test(p)) for (const h of rule.headers) out[h.key] = h.value;
    return out;
  };
  for (const p of ["/agent-manifest.json", "/gweyn.network.json", "/links.json", "/agent-mcp.json", "/agent-rules.ini", "/.well-known/nsdeploy.json", "/.well-known/nsdeploy-agent.json"]) {
    assert.equal(headersFor(p)["Access-Control-Allow-Origin"], "*", p);
  }
  for (const p of ["/", "/site.js", "/index"]) assert.equal(headersFor(p)["Access-Control-Allow-Origin"], undefined, p);
  for (const p of ["/bridge/action-bridge.html", "/bridge/action-bridge", "/bridge/bridge-actions.js"]) {
    const h = headersFor(p);
    assert.doesNotMatch(h["Content-Security-Policy"], /frame-ancestors/, p);
    assert.equal(h["X-Frame-Options"], undefined, p);
  }
  const page = headersFor("/")["Content-Security-Policy"];
  assert.match(page, /frame-ancestors 'none'/);
  assert.match(page, /script-src 'self' 'wasm-unsafe-eval';/);
  assert.match(page, /require-trusted-types-for 'script'; trusted-types agentify-website/);
  assert.match(headersFor("/runtime/sandbox-worker.js")["Content-Security-Policy"], /^default-src 'none'; script-src blob:/);
});

test("gweyn.si: the runtime is the pinned copy, with the two changed files marked and the notice", () => {
  const runtime = path.join(SITE, "runtime");
  assert.match(readFileSync(path.join(runtime, "NOTICE"), "utf8"), /ffae6f28aeb936b8ed05708c0b88a411736d1f34/);
  assert.match(readFileSync(path.join(runtime, "LICENSE.txt"), "utf8"), /Apache License/);
  const changed = readdirSync(runtime).filter((f) => statSync(path.join(runtime, f)).isFile() && /Changed by gweyn\.si/.test(readFileSync(path.join(runtime, f), "utf8")));
  assert.deepEqual(changed.sort(), ["NOTICE", "engine.js", "runner.js"]);
  // every other file is byte for byte the pinned one
  const pinned = readFileSync(path.join(SITE, "agent/tests/runtime-pinned.sha256"), "utf8").split("\n").filter((l) => /^[0-9a-f]{64}  /.test(l));
  assert.equal(pinned.length, 38);
  for (const line of pinned) {
    const [sum, file] = [line.slice(0, 64), line.slice(66)];
    if (file === "./runner.js" || file === "./engine.js") continue;
    assert.equal(createHash("sha256").update(readFileSync(path.join(runtime, file))).digest("hex"), sum, file);
  }
});

test("no published file names a person, an email address or a user's folder", () => {
  const files = [];
  const walk = (dir) => {
    for (const f of readdirSync(dir)) {
      const full = path.join(dir, f);
      if (statSync(full).isDirectory()) walk(full);
      else if (/\.(json|ini|js|mjs|html|md|zig|sh|txt)$/.test(f) && !full.includes(`${path.sep}runtime${path.sep}`)) files.push(full);
    }
  };
  walk(SITE);
  for (const f of files) {
    const text = readFileSync(f, "utf8");
    assert.doesNotMatch(text, /\/Users\/|\/home\/[a-z]/, `${path.relative(SITE, f)}: no user folder`);
    for (const m of text.matchAll(/[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,}/g)) {
      assert.match(m[0], /@(mail\.)?example\.(com|org)$/, `${path.relative(SITE, f)}: ${m[0]} is a fixture address`);
    }
  }
});

test("harness's own page: its downloads are the landing page's, its scripts are files, and no benchmark placeholder is left", () => {
  const page = readFileSync(path.join(SITE, "harness.html"), "utf8");
  const landing = readFileSync(path.join(SITE, "index.html"), "utf8");
  const downloads = (html) => [...html.matchAll(/href="(https:\/\/github\.com\/Legatia\/zigworks\/releases\/download\/[^"]+)"/g)].map((m) => m[1]).sort();
  assert.ok(downloads(page).length >= 3);
  assert.deepEqual(downloads(page), downloads(landing));
  assert.match(page, /<title>Gweyn Harness<\/title>/);
  // the site's policy runs scripts from files only
  for (const m of page.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/g)) {
    assert.match(m[1], /\bsrc="/, "a script has a src");
    assert.equal(m[2].trim(), "", "no inline script");
  }
  assert.doesNotMatch(page, /BENCH_[A-Z]+/);
  // the landing page links to it
  assert.match(landing, /href="harness"/);
});

test("the published agent files name no partner and no local address; the test fixtures are them plus the partner demo", () => {
  const published = { manifest: json("agent-manifest.json"), network: json("gweyn.network.json") };
  for (const [name, value] of Object.entries(published)) {
    assert.doesNotMatch(JSON.stringify(value), /localhost|127\.0\.0\.1|\[::1\]/, `${name}: no local address`);
  }
  assert.deepEqual(published.manifest.allowed_peers, []);
  const fixture = {
    manifest: json("agent/tests/fixtures/with-partner/agent-manifest.json"),
    network: json("agent/tests/fixtures/with-partner/gweyn.network.json"),
  };
  // take the partner out of the fixtures: what is left is what is published
  const m = structuredClone(fixture.manifest);
  m.allowed_peers = [];
  m.peer_policy.note = published.manifest.peer_policy.note;
  assert.deepEqual(m, published.manifest);
  const n = structuredClone(fixture.network);
  n.link_labels = {};
  for (const agent of n.tools) {
    agent.tools = (agent.tools || []).filter((ref) => typeof ref !== "string" || !/^https?:/.test(ref));
    agent.instructions = agent.instructions.replace("- For what the tool directory lists about a project, ask partner_demo.\n{partner_rules}\n", "");
  }
  assert.deepEqual(n, published.network);
});

test("MediatorOS's page: every measured number is the benchmark file's, and its scripts are files", () => {
  const page = readFileSync(path.join(SITE, "mediatoros.html"), "utf8");
  const folder = path.join(SITE, "../mediatoros/docs/benchmarks");
  const commit = page.match(/at commit <code>([0-9a-f]{7})<\/code>/)[1];
  const file = readdirSync(folder).filter((f) => f.endsWith(".json")).map((f) => JSON.parse(readFileSync(path.join(folder, f), "utf8"))).find((d) => d.build.git_commit.startsWith(commit));
  assert.ok(file, `a benchmark file of commit ${commit}`);
  assert.equal(file.quick, false);
  assert.equal(file.build.git_dirty, false);
  assert.ok(page.includes(`measured ${file.date_utc.slice(0, 10)}`));
  const results = new Map(file.results.map((r) => [r.name, r]));
  const spans = [...page.matchAll(/<span data-bench="([a-z0-9_]+):(\d|KiB)">([^<]*)<\/span>/g)];
  assert.ok(spans.length > 20);
  assert.equal(spans.length, page.split("data-bench=").length - 1);
  for (const [, name, form, shown] of spans) {
    const { median } = results.get(name);
    // half a last digit, and a little for how the two languages round
    if (form === "KiB") assert.equal(Number(shown), Math.round(median / 1024), name);
    else assert.ok(Math.abs(Number(shown) - median) <= 0.5001 / 10 ** Number(form) && (shown.split(".")[1] || "").length === Number(form), `${name}: ${shown} for ${median}`);
  }
  // the five requests: when each got its first word or was done, the median of the runs
  const middle = (list) => list.sort((x, y) => x - y)[(list.length - 1) / 2];
  const turns = [...page.matchAll(/<span data-turn="(fifo|priority):(\d):(wait|done):(\d)">([^<]*)<\/span>/g)];
  assert.equal(turns.length, 12);
  for (const [, policy, i, what, digits, shown] of turns) {
    const seen = file.turns.filter((t) => t.policy === policy).map((t) => t.requests[i]);
    const value = middle(seen.map((r) => (what === "wait" ? r.first - r.arrives : r.done)));
    assert.ok(Math.abs(Number(shown) - value) <= 0.5001 / 10 ** Number(digits), `${policy}, request ${i}: ${shown} for ${value}`);
  }
  for (const m of page.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/g)) {
    assert.match(m[1], /\bsrc="/, "a script has a src");
    assert.equal(m[2].trim(), "", "no inline script");
  }
  assert.match(readFileSync(path.join(SITE, "index.html"), "utf8"), /href="mediatoros"/);
});

test("every in-page link on the pages has its target, and a link to the other page's section names one that is there", () => {
  const pages = { "index.html": readFileSync(path.join(SITE, "index.html"), "utf8"), "harness.html": readFileSync(path.join(SITE, "harness.html"), "utf8"), "mediatoros.html": readFileSync(path.join(SITE, "mediatoros.html"), "utf8") };
  const ids = (html) => new Set([...html.matchAll(/\bid="([^"]+)"/g)].map((m) => m[1]));
  for (const [name, html] of Object.entries(pages)) {
    for (const m of html.matchAll(/href="#([^"]+)"/g)) assert.ok(ids(html).has(m[1]), `${name}: #${m[1]} is on the page`);
    for (const m of html.matchAll(/href="(harness|mediatoros|\.\/)#([^"]+)"/g)) {
      const other = m[1] === "./" ? "index.html" : `${m[1]}.html`;
      assert.ok(ids(pages[other]).has(m[2]), `${name}: ${m[1]}#${m[2]} is on ${other}`);
    }
  }
});

test("no release placeholder is left on a page", () => {
  for (const name of ["index.html", "harness.html", "mediatoros.html"]) {
    assert.doesNotMatch(readFileSync(path.join(SITE, name), "utf8"), /RELEASE_[A-Z]+/, `${name}: a release placeholder`);
  }
});
