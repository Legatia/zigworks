// The facts the assistant reads, from the page's own HTML: the projects it links,
// the releases table, the research lines and harness's install steps. On the page it
// reads `document`; in the bridge frame, index.html fetched and parsed. README facts
// come from projects.json (written by projects.mjs). Nothing is copied by hand.

const REPO_TREE = "https://github.com/Legatia/zigworks/tree/main/";

/** The install tabs, by the name the actions take. */
export const SYSTEMS = { macos: "p-mac", windows: "p-win", linux: "p-linux", "command-line": "p-cli" };

const text = (el) => (el ? el.textContent.replace(/\s+/g, " ").trim() : "");

/**
 * Reads facts from one parsed page.
 */
export class Facts {
  /**
   * @param {Document} doc The page (the live one, or index.html parsed).
   * @param {{projects: object}} readmes projects.json.
   */
  constructor(doc, readmes) {
    this.doc = doc;
    this.readmes = readmes.projects;
  }

  /**
   * Every project the page links, by its repository folder, in page order.
   *
   * @return {string[]}
   */
  names() {
    const names = [];
    for (const a of this.doc.querySelectorAll(`a[href^="${REPO_TREE}"]`)) {
      // the page's own content, never the chat or the plan drawn from it
      if (a.closest("#assistant")) continue;
      const name = a.getAttribute("href").slice(REPO_TREE.length).split("/")[0];
      if (name && !names.includes(name)) names.push(name);
    }
    return names;
  }

  /**
   * The releases table: one row per tagged release.
   *
   * @return {Map<string, {version: string, date: string, what: string, link: string}>}
   */
  releases() {
    const out = new Map();
    for (const row of this.doc.querySelectorAll("table.releases tbody tr")) {
      const a = row.querySelector("th a");
      const cells = row.querySelectorAll("td");
      if (!a || cells.length < 3) continue;
      out.set(text(a), { version: text(cells[0]), date: text(cells[1]), what: text(cells[2]), link: a.getAttribute("href") });
    }
    return out;
  }

  /**
   * Where the page names a project: each research line and each item of "What we are
   * building next" that links it.
   *
   * @param {string} name
   * @return {object[]}
   */
  mentions(name) {
    const out = [];
    for (const article of this.doc.querySelectorAll("article.line")) {
      for (const li of article.querySelectorAll(".arts li")) {
        const a = li.querySelector("a");
        if (!a || !this.namesLink(a, name)) continue;
        out.push({
          section: "What we work on",
          line: text(article.querySelector("h3")),
          question: text(article.querySelector(".q")),
          detail: text(article.querySelector(".q + p")),
          entry: text(a),
          status: text(li.querySelector(".st")),
        });
      }
    }
    for (const li of this.doc.querySelectorAll("#next .next li")) {
      if (![...li.querySelectorAll("a")].some((a) => this.namesLink(a, name))) continue;
      out.push({ section: "What we are building next", item: text(li.querySelector("h3")), detail: [...li.querySelectorAll("p")].map(text).join(" ") });
    }
    return out;
  }

  /**
   * Whether a link on the page is about a project: its repository folder, or an
   * entry whose words start with the name ("harness: the desk's avatar").
   */
  namesLink(a, name) {
    const href = a.getAttribute("href") || "";
    if (href.startsWith(REPO_TREE)) return href.slice(REPO_TREE.length).split("/")[0] === name;
    if (href.startsWith("https://github.com/Legatia/zigworks/blob/main/")) return href.split("/")[7] === name;
    return text(a).split(":")[0] === name;
  }

  /**
   * One project's status: its tagged release when the releases table has one.
   */
  status(name, releases = this.releases()) {
    const r = releases.get(name);
    return r ? `released ${r.version}` : "source";
  }

  /**
   * @return {object} Every project with its status and the lines that name it.
   */
  list() {
    const releases = this.releases();
    const projects = this.names().map((name) => {
      const r = releases.get(name);
      return {
        name,
        status: this.status(name, releases),
        released: r ? r.date : null,
        what: r ? r.what : null,
        lines: [...new Set(this.mentions(name).map((m) => m.line || m.item))],
        link: `${REPO_TREE}${name}`,
      };
    });
    return {
      projects,
      counts: { projects: projects.length, released: projects.filter((p) => p.status !== "source").length },
      note: text(this.doc.querySelector("#releases .fine")),
    };
  }

  /**
   * @param {string} name
   * @return {object|null} One project's facts, or null when the page does not link it.
   */
  project(name) {
    if (!this.names().includes(name)) return null;
    const r = this.releases().get(name);
    const readme = this.readmes[name] || null;
    return {
      name,
      status: this.status(name),
      release: r ? { version: r.version, date: r.date, what: r.what, link: r.link } : null,
      onThePage: this.mentions(name),
      readme: readme ? { says: readme.summary, build: readme.build, zig: readme.zig, link: readme.readme } : null,
      link: `${REPO_TREE}${name}`,
    };
  }

  /**
   * harness's install steps for one system, from the Install section.
   *
   * @param {string} system macos, windows, linux or command-line.
   * @return {object|null}
   */
  install(system) {
    const panel = this.doc.getElementById(SYSTEMS[system]);
    if (!panel) return null;
    const paragraphs = [...panel.querySelectorAll("p")].filter((p) => !p.classList.contains("warn") && !p.querySelector("a.button"));
    const download = panel.querySelector("a.button");
    const code = panel.querySelector("pre code");
    const state = this.doc.querySelector("#install .state p");
    return {
      system,
      project: "harness",
      steps: paragraphs.map(text),
      download: download ? download.getAttribute("href") : null,
      commands: code ? code.textContent.trim().split("\n") : [],
      warning: text(panel.querySelector(".warn")) || null,
      checksums: text(this.doc.querySelector("#install .install .fine")),
      state: text(state),
    };
  }

  /**
   * How to get one project, for the install plan: its release, else its build.
   *
   * @param {string} name
   * @return {{status: string, how: string, link: string}}
   */
  how(name) {
    const r = this.releases().get(name);
    const readme = this.readmes[name];
    if (r) return { status: `released ${r.version}`, how: `Download the ${r.version} release`, link: r.link };
    const build = readme && readme.build ? `Build from source: ${readme.build}${readme.zig ? ` (Zig ${readme.zig})` : ""}` : "Build from source (see its README)";
    return { status: "source", how: build, link: readme ? readme.readme : `${REPO_TREE}${name}` };
  }
}
