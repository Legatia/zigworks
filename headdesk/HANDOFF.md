# headdesk: where it came from

This file was the handoff note of 18 November 2026, written before any code
existed, for the session that was to start the work. It is kept as history,
rewritten on 16 December 2026 to say what became of each point. What
headdesk is and does now is in [README.md](README.md); what changed between
versions is in [CHANGELOG.md](CHANGELOG.md).

## The question it started with

Do real apps start, draw and open a menu on a small display server written
in Zig alone that offers only shared-memory buffers (no GPU buffers)? If
Chromium or Electron had needed GPU buffers, the plan was to fall back to
wlroots.

The answer was yes. GTK 4, Qt 6, Chrome and Firefox each started, drew and
opened a menu on 19 November 2026; the table is under
[Apps tried](README.md#apps-tried). headdesk stayed pure Zig with no C
libraries. Buffers the CPU can map were added later as `zwp_linux_dmabuf_v1`,
without a GPU.

## What was decided then, and what held

| On 18 November 2026 | Now |
|---|---|
| Pure Zig 0.17.1, a static binary, if the experiment passes | So it is |
| No stage as a wrapper around headless sway | None was built |
| `headdesk` was a working name | It is the name |
| Commands planned: start, windows, shot, click, key, type, wait, step, log | All exist, with more; see the README's [Commands](README.md#commands) |
| Text "inserted directly, layout-independent" | `type` sends key presses on a keymap headdesk writes; `fill` hands text to fields that offer it. No input method |
| Limits to state: "settled" is not "done"; no accessibility tree in the first version; no sandboxing claim | The first is in [Limits](README.md#limits). 0.1.0 did read the accessibility tree and did have boxes; the README says how strong a box is |
| One process per desktop, with its own runtime directory, no privileges | So it is |

## Reading done before the code: `research/`

- `agent-headless-desktop-and-kvm.md`: the full report (other tools, three
  routes, risks). Its staged plan starts with a sway wrapper; that stage was
  dropped.
- `zig_headless_compositor_route.md`: notes on Zig and Wayland.
- `agent_desktops_on_linux.md`: notes on existing agent desktops.

Nothing in the research was built or run when it was written; figures about
other tools are their own, and sizes and times in it are guesses.
