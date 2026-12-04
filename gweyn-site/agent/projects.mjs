// Writes agent/projects.json: for each project the page links, two facts from its
// own README in this repository: what it is (the README's opening) and the command
// that builds it. The assistant reads them; nothing here is written by hand.
//
//   node gweyn-site/agent/projects.mjs           # writes agent/projects.json
//   node gweyn-site/agent/projects.mjs --check   # exits 1 when it is out of date
import { readFileSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const site = path.resolve(here, "..");
const repo = path.resolve(site, "..");
const REPO_URL = "https://github.com/Legatia/zigworks";

/**
 * The projects the page links: every repository folder named in index.html.
 *
 * @param {string} html
 * @return {string[]} Folder names, in the order the page first names them.
 */
export function pageProjects(html) {
  const names = [];
  for (const m of html.matchAll(/href="https:\/\/github\.com\/Legatia\/zigworks\/tree\/main\/([a-z0-9_-]+)"/g)) {
    if (!names.includes(m[1])) names.push(m[1]);
  }
  return names;
}

/**
 * Markdown made plain: links to their text, no backticks or emphasis marks.
 *
 * @param {string} text
 * @return {string}
 */
function plain(text) {
  return text.replace(/\[([^\]]+)\]\([^)]+\)/g, "$1").replace(/`/g, "").replace(/\*\*([^*]+)\*\*/g, "$1").replace(/\s+/g, " ").trim();
}

/**
 * What the README says the project is: its first paragraph after the title, and the
 * next one too when the first is short, cut at a sentence end before 700 characters.
 *
 * @param {string} md
 * @return {string}
 */
export function summary(md) {
  const lines = md.split("\n");
  let i = lines.findIndex((l) => l.startsWith("# "));
  const paragraphs = [];
  let current = [];
  for (i += 1; i < lines.length && paragraphs.length < 2; i++) {
    const l = lines[i];
    if (l.startsWith("#") || l.startsWith("```")) break;
    if (!l.trim()) {
      if (current.length) paragraphs.push(current.join(" "));
      current = [];
      continue;
    }
    if (/^\s*([-*|>]|\d+\.)\s/.test(l)) break;
    current.push(l.trim());
  }
  if (current.length && paragraphs.length < 2) paragraphs.push(current.join(" "));
  let text = plain(paragraphs[0] || "");
  if (text.length < 160 && paragraphs[1]) text = `${text} ${plain(paragraphs[1])}`;
  if (text.length > 700) {
    const cut = text.slice(0, 700);
    const end = Math.max(cut.lastIndexOf(". "), cut.lastIndexOf(".” "));
    text = end > 0 ? cut.slice(0, end + 1) : cut;
  }
  return text;
}

/**
 * The README's build command: the first `zig build -Doptimize=...`, else the first
 * plain `zig build` on a line of its own.
 *
 * @param {string} md
 * @return {string|null}
 */
export function buildCommand(md) {
  const opt = md.match(/zig build -Doptimize=(ReleaseSafe|ReleaseFast|ReleaseSmall)/);
  if (opt) return opt[0];
  return /^\$?\s*zig build\s*(#.*)?$/m.test(md) ? "zig build" : null;
}

/**
 * @return {object} projects.json's content.
 */
export function collect() {
  const html = readFileSync(path.join(site, "index.html"), "utf8");
  const projects = {};
  for (const name of pageProjects(html)) {
    const md = readFileSync(path.join(repo, name, "README.md"), "utf8");
    const zig = md.match(/Zig (\d+\.\d+\.\d+)/);
    projects[name] = {
      readme: `${REPO_URL}/blob/main/${name}/README.md`,
      summary: summary(md),
      build: buildCommand(md),
      zig: zig ? zig[1] : null,
    };
  }
  return {
    about: "Written by agent/projects.mjs from each project's README.md in the repository. Do not edit by hand.",
    projects,
  };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const file = path.join(here, "projects.json");
  const text = `${JSON.stringify(collect(), null, 2)}\n`;
  if (process.argv.includes("--check")) {
    let old = "";
    try { old = readFileSync(file, "utf8"); } catch {}
    if (old !== text) {
      console.error("agent/projects.json is out of date: run node gweyn-site/agent/projects.mjs");
      process.exit(1);
    }
    console.log("OK: agent/projects.json is up to date.");
  } else {
    writeFileSync(file, text);
    console.log(`Wrote ${file}: ${Object.keys(JSON.parse(text).projects).length} projects.`);
  }
}
