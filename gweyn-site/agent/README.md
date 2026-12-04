# gweyn.si's assistant, and harness's gate in the page

gweyn.si is an open agentic website, as the Open Agentic Web Challenge
defines it (`cognizant-ai-labs/agentic-web`, MVP profile 0.3): it publishes
`agent-manifest.json` and a network, `gweyn.network.json`, runs that network in
the visitor's browser with the challenge's runtime (`runtime/`), and calls, and
is called by, other agentic sites.

What it adds: every action the assistant takes on the page passes harness's own
gate, compiled to WebAssembly, against a public rules file, and leaves a
receipt that `harness receipt verify` accepts. The design, with every decision
and its cost, is in `docs/superpowers/specs/2026-12-04-gweyn-agentic-site-design.md`.

## What runs where

| File | What it is |
|---|---|
| `../agent-manifest.json`, `../gweyn.network.json`, `../links.json` | The public agent files. Network URL: `https://gweyn.si/gweyn`. |
| `../agent-rules.ini` | The rules, in harness's format, public. |
| `../site.js` | Mounts the chat, the install plan, the receipts and the card. |
| `../site-actions.js` | Hands the runtime the actions, each gated. |
| `actions.js` | The eight actions: four reads, three writes to the install plan, and `hand_to_butler`. |
| `guard.js` | The gate in the action layer: decide, ask, run, write the log, make the receipt. |
| `gate.wasm`, `gate.js` | harness's `gate.zig`, `rules.zig`, `log.zig` and `receipt.zig`, and their loader. |
| `gate_wasm.zig`, `build.sh` | The wrapper that exports them, and the script that builds `gate.wasm`. |
| `receipts.js` | The tab's action log, this browser's key, the receipts. |
| `privacy.js` | What is taken out of a request to a partner site. |
| `facts.js`, `projects.json`, `projects.mjs` | The page's facts, and each project's README facts (written by `projects.mjs`). |
| `plan.js`, `butler.js`, `dialog.js` | The install plan, the card for harness, the gate's dialog. |
| `../bridge/` | What other agent sites get: the three public reads, through the same gate. |
| `../cards/releases.ini` | The card for harness: a line in its chat for each new release. |
| `../runtime/` | The challenge's runtime at `ffae6f28aeb9`, with a small patch (`runtime/NOTICE`). |
| `../partner-demo/` | A second agentic site for the demo and the tests, served locally only. |
| `tests/` | Node and headless Chrome tests, with a stand-in model. |

## The gate

A site action is harness's `mcp` tool with the argument `site/NAME {ARGS}`;
`gate.decide` is harness's own. A read is an MCP read (`mcp_read`): allowed
unless a rule says otherwise. Everything else is asked unless a rule allows it.
The published rules allow the reads, ask every write and the card, deny
`clear_plan` to the assistant, and ask partner calls (the runtime's consent
card is that question).

Once a partner site's reply has entered the conversation (the runtime's trace
shows a `remote_fetch`, `remote_call`, `mcp_call` or `rest_call` ending, whatever
its status), every write and irreversible action is asked,
whatever the rules say, until New chat or a reload. The dialog says why: "A
reply from HOST entered this conversation. This request may come from that
site, not from you." That is in the wrapper's code, after harness's decision;
reads stay as the rules say and a deny stays a deny.

Before a request leaves for a partner, email addresses and phone numbers are
replaced by `[email removed]` and `[phone removed]` (`privacy.js` says the
pattern). The consent card shows the request after that, and the partner call's
log line says what was removed.

## Build gate.wasm

```shell
ZIG=~/.local/zig/zig-aarch64-macos-0.17.1/zig gweyn-site/agent/build.sh
```

It copies `harness/src` unchanged into a temporary folder beside
`gate_wasm.zig`, compiles for `wasm32-wasi` (ReleaseSmall), and writes
`gate.wasm` and `gate.wasm.txt` (the Zig version and the SHA-256 of the sources
and the result). The build is reproducible: the test rebuilds it and compares.
Never edit `gate.wasm` by hand. In this repository, take the shared build lock
first (`mkdir ~/Desktop/zig-tools-wt/.buildlock`, `rmdir` after).

After a README of a project changes: `node gweyn-site/agent/projects.mjs`.

## Run the tests

They need Node 22 or newer, Google Chrome, and harness built in this
repository (`cd harness && zig build`). No model, no key, no network: a
stand-in model on 127.0.0.1:8092 scripts the tool calls; gweyn.si is served on
`http://127.0.0.1:8090` with `vercel.json`'s headers and the partner demo on
`http://localhost:8091`. Every harness command runs with a temporary
`HARNESS_HOME` and `HOME`.

```shell
ZIG=~/.local/zig/zig-aarch64-macos-0.17.1/zig node --test "gweyn-site/agent/tests/*.test.mjs"
node gweyn-site/agent/tests/shots.mjs OUT_DIR      # screenshots at 1440 and 390 px
```

Without `ZIG` the rebuild check of `gate.wasm` is skipped.

- `gate.test.mjs`: the gate's decision for every action is its rule's line in
  `agent-rules.ini`; the outside-text override; the frame; log lines;
  the guard; the privacy pattern; receipts checked by `harness receipt verify
  --key`, and a changed field, a changed line and another key refused; harness
  reads the card; `projects.json` and `gate.wasm` are up to date.
- `site.test.mjs`: the public files offline, the spec's part of the
  challenge's interim check (`build_network.mjs --check`): the network parses
  and passes the runtime's validation, the manifest matches it, the visitor's
  key pays, partners are allowed and labelled, the actions match the
  manifest, the bridge shares reads only, the hosting headers, the runtime is
  the pinned copy, no personal data in published files.
- `browser.test.mjs`: headless Chrome. The page loads with no console error
  under the production headers; it works with JavaScript off; reads run
  unasked; the write is asked (allowed and declined); a deny gives a refused
  receipt; the card is asked, shown and copied; the page's decisions match
  `agent-rules.ini`; a receipt downloads and `harness receipt verify` accepts
  it; the key survives a reload and cannot be exported; a partner's request
  loses its email and phone, and its reply makes an allowed write ask;
  another site calls gweyn.si and gets the three reads through its bridge.

## The challenge's own checks

The official validator is not published yet. The skill's interim scripts can
be run from a checkout of `cognizant-ai-labs/agentic-web` (they are not copied
here). `build_network.mjs` reads a `.hocon`; JSON is HOCON, so in a scratch copy
of `gweyn-site/`:

```shell
cp gweyn.network.json gweyn.hocon
node AGENTIC_WEB/skills/agentify-website/scripts/build_network.mjs gweyn.hocon --manifest agent-manifest.json --check
node AGENTIC_WEB/skills/agentify-website/scripts/check_partner.mjs http://127.0.0.1:8090/gweyn
node AGENTIC_WEB/skills/agentify-website/scripts/check_partner.mjs http://localhost:8091/partner_demo --origin http://127.0.0.1:8090
```

On 2026-12-04, at `ffae6f28aeb9`: the build check said "OK: these files are up
to date" with two warnings that stay on purpose (no CRUSE block; this site's
own `partner_rules`, which add the privacy and outside-text lines). Both
partner checks said OK; the first warns that the bridge page is redirected
(`vercel.json`'s `cleanUrls`), which the runtime follows.

## Verify a receipt

Download one from Receipts, take the key shown there, and run harness:

```shell
harness receipt verify gweyn-receipt-12.json --key 3f1c…   # the key the page shows
```

It checks the signature with that key, that the fields are what the signed
lines say, and that the lines chain. "Log: not checked" is expected: the log
was in the visitor's tab.

## Try it locally

```shell
node gweyn-site/agent/tests/serve.mjs --demo
```

Open `http://127.0.0.1:8090/`, open Model and key, and use a key of your own
with a spending limit. Ask "What does the tool directory say about harness?",
allow the card, and watch the gate ask for the write the directory's reply
asks for. On `localhost` and `127.0.0.1` the runtime also keeps a saved key in
a cookie any local site can read: delete the setup when done, and close the
tab.

## What it proves, and what it does not

- A receipt proves that this browser's key signed these log lines. It does
  not prove the lines are true: any script on gweyn.si's origin could ask the
  browser to sign other lines, as anyone who can write harness's data folder
  can. It does not prove that the site, or a person, signed it.
- The key is non-extractable: no script can read its bytes, this page's
  included. Clearing the site's data makes a new key; older receipts still
  verify with the old public key.
- The log lives in the tab and is lost on reload. A receipt's "issued" is the
  visitor's clock.
- A receipt holds the message that started its run, as the visitor typed it.
  Read a receipt before you hand it on.
- The gate decides what the assistant does on this page. It does not decide
  what the visitor's model provider does with what it is sent.

## Not built

- Receipts for reads other sites make through the bridge (the frame has no
  visitor and partitioned storage).
- A server of any kind: no publisher-funded model, no plan across devices.
- The partner demo on a public origin: going live needs its https URL in the
  network's tool and `link_labels`, and its origin in the manifest's
  `allowed_peers`.
- The skill's CRUSE chat forms (not needed here).
