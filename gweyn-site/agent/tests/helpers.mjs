// What the tests share: paths, harness, the build lock, and the first rule that
// decides a call, worked out here in JavaScript to hold gate.wasm against.
import { execFile } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { mkdir, mkdtemp, rm, rmdir, stat } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { Gate } from "../gate.js";

const here = path.dirname(fileURLToPath(import.meta.url));
export const SITE = path.resolve(here, "../..");
export const REPO = path.resolve(SITE, "..");
export const RULES = readFileSync(path.join(SITE, "agent-rules.ini"), "utf8");

/** harness, built in this repository (HARNESS_BIN overrides). */
export const HARNESS = process.env.HARNESS_BIN || path.join(REPO, "harness/zig-out/bin/harness");

export async function loadGate(rules = RULES) {
  const gate = await Gate.fromBytes(readFileSync(path.join(SITE, "agent/gate.wasm")));
  gate.loadRules(rules);
  return gate;
}

/** A temporary home for harness (HOME and HARNESS_HOME inside it). */
export function harnessHome() {
  return mkdtemp(path.join(os.tmpdir(), "gweyn-harness-home-"));
}

/**
 * Run harness with a temporary HARNESS_HOME and HOME: never the owner's.
 *
 * @return {Promise<{code: number, out: string}>}
 */
export async function harness(args, home = null) {
  if (!existsSync(HARNESS)) throw new Error(`harness is not built at ${HARNESS}: run zig build in harness/ (take the build lock), or set HARNESS_BIN`);
  const own = !home;
  home ||= await harnessHome();
  const result = await new Promise((resolve) => {
    execFile(HARNESS, args, { env: { PATH: process.env.PATH, HOME: home, HARNESS_HOME: path.join(home, "harness") }, cwd: home }, (error, stdout, stderr) => {
      resolve({ code: error ? (error.code ?? 1) : 0, out: `${stdout}${stderr}` });
    });
  });
  if (own) await rm(home, { recursive: true, force: true });
  return result;
}

/**
 * The shared build lock for a zig build: mkdir, waiting 20 s while another holds it;
 * a lock older than 20 minutes is stale and taken over.
 */
export async function withBuildLock(fn) {
  const lock = path.join(os.homedir(), "Desktop/zig-tools-wt/.buildlock");
  for (;;) {
    try {
      await mkdir(lock);
      break;
    } catch {
      try {
        if (Date.now() - (await stat(lock)).mtimeMs > 20 * 60_000) await rmdir(lock);
      } catch {}
      await new Promise((r) => setTimeout(r, 20_000));
    }
  }
  try {
    return await fn();
  } finally {
    await rmdir(lock).catch(() => {});
  }
}

/**
 * The rule that decides `arg` (site/NAME {ARGS}) in a rules file of plain lines
 * with no sections: the first deny that matches, else the first allow or ask.
 *
 * @return {{action: string, line: number}|null}
 */
export function firstRule(text, arg) {
  const rules = [];
  text.split("\n").forEach((raw, i) => {
    const line = raw.trim();
    if (!line || line.startsWith("#")) return;
    const m = /^(allow|ask|deny)[ \t]+(\S+)[ \t]+(.+)$/.exec(line);
    if (m) rules.push({ action: m[1], tool: m[2], pattern: m[3].trim(), line: i + 1 });
  });
  const glob = (p, s) => new RegExp(`^${p.split("*").map((x) => x.replace(/[.+?^${}()|[\]\\]/g, "\\$&")).join(".*")}$`, "s").test(s);
  const hit = (r) => r.tool === "mcp" && glob(r.pattern, arg);
  const deny = rules.find((r) => r.action === "deny" && hit(r));
  if (deny) return { action: "deny", line: deny.line };
  const other = rules.find((r) => r.action !== "deny" && hit(r));
  return other ? { action: other.action, line: other.line } : null;
}
