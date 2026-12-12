// A local static server for gweyn.si and the partner demo, for the tests and the demo.
//
// For gweyn-site it sends the headers vercel.json gives, read as Vercel does
// (`source` patterns, read here as regular expressions, which the forms in
// vercel.json mean in both; later rules win for the same header), with two
// additions: http://localhost:* and http://127.0.0.1:* in connect-src and frame-src,
// which stand for a deployed partner's https origin. It follows cleanUrls: a path
// ending in .html is redirected without it. For the partner demo it sends CORS on
// the public agent files, as the skill's serve_site.mjs does, and serves gweyn-site's
// runtime/ at /runtime/.
//
//   node gweyn-site/agent/tests/serve.mjs --demo
//     gweyn.si on http://127.0.0.1:8090, the partner on http://localhost:8091
import { createServer } from "node:http";
import { readFile, stat } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
export const SITE = path.resolve(here, "../..");
export const PARTNER = path.join(SITE, "partner-demo");
/** gweyn.si's agent files naming the partner demo: served in place of the
 * published ones (which name no partner) whenever the demo runs beside it. */
export const WITH_PARTNER = {
  "/agent-manifest.json": path.join(here, "fixtures", "with-partner", "agent-manifest.json"),
  "/gweyn.network.json": path.join(here, "fixtures", "with-partner", "gweyn.network.json"),
};

const TYPES = {
  ".html": "text/html; charset=utf-8", ".js": "text/javascript; charset=utf-8", ".mjs": "text/javascript; charset=utf-8",
  ".json": "application/json; charset=utf-8", ".css": "text/css; charset=utf-8", ".wasm": "application/wasm",
  ".ini": "text/plain; charset=utf-8", ".txt": "text/plain; charset=utf-8", ".md": "text/plain; charset=utf-8",
  ".svg": "image/svg+xml", ".png": "image/png", ".woff2": "font/woff2", ".bin": "application/octet-stream",
};
const PUBLIC = /^\/([^/]+\.network\.json|agent-manifest\.json|links\.json|agent-mcp\.json|\.well-known\/nsdeploy(-agent)?\.json)$/;
const LOOPBACK = "http://localhost:* http://127.0.0.1:*";

/**
 * vercel.json's header rules, as [regex, headers] pairs.
 */
async function vercelRules(root) {
  const config = JSON.parse(await readFile(path.join(root, "vercel.json"), "utf8"));
  return {
    cleanUrls: !!config.cleanUrls,
    rules: (config.headers || []).map((r) => [new RegExp(`^${r.source}$`), r.headers]),
  };
}

/** A CSP with the loopback origins added to connect-src and frame-src. */
export function withLoopback(csp) {
  return csp.split(";").map((part) => {
    const p = part.trim();
    return /^(connect-src|frame-src)\s/.test(p) ? `${p} ${LOOPBACK}` : p;
  }).join("; ");
}

/**
 * Start one server.
 *
 * @param {object} o
 * @param {string} o.root The folder served.
 * @param {number} o.port
 * @param {string} [o.host] Default 127.0.0.1.
 * @param {boolean} [o.vercel] Send vercel.json's headers (gweyn-site).
 * @param {Object<string,string>} [o.mounts] URL prefix -> folder, such as {"/runtime/": dir}.
 * @param {Object<string,string>} [o.overrides] URL path -> file served in its place.
 * @param {object[]} [o.log] Each request is pushed here: path, status, origin, and
 *   whether an Authorization header or the runtime's key cookie came with it.
 * @return {Promise<import("node:http").Server>}
 */
export async function serve({ root, port, host = "127.0.0.1", vercel = false, mounts = {}, overrides = {}, log = [] }) {
  const config = vercel ? await vercelRules(root) : { cleanUrls: false, rules: [] };
  const server = createServer(async (req, res) => {
    const url = new URL(req.url, `http://${req.headers.host}`);
    let pathname = decodeURIComponent(url.pathname);
    const entry = {
      path: pathname, method: req.method, origin: req.headers.origin || null,
      authorization: !!req.headers.authorization,
      cookies: (req.headers.cookie || "").split(";").map((c) => c.trim().split("=")[0]).filter(Boolean),
    };
    const send = (status, body, headers = {}) => {
      entry.status = status;
      log.push(entry);
      res.writeHead(status, { "Cache-Control": "no-store", ...headers });
      res.end(body);
    };
    if (pathname.includes("..") || pathname.includes("\0")) return send(400, "bad path");
    if (config.cleanUrls && pathname.endsWith(".html")) {
      const clean = pathname.endsWith("/index.html") ? pathname.slice(0, -"index.html".length) : pathname.slice(0, -5);
      return send(308, "", { Location: clean + url.search });
    }
    let file = null;
    if (overrides[pathname]) file = overrides[pathname];
    else {
      let base = root;
      let rel = pathname;
      for (const [prefix, dir] of Object.entries(mounts)) {
        if (pathname.startsWith(prefix)) {
          base = dir;
          rel = pathname.slice(prefix.length - 1);
        }
      }
      const candidates = rel.endsWith("/") ? [`${rel}index.html`] : [rel, `${rel}.html`, `${rel}/index.html`];
      for (const c of candidates) {
        const full = path.join(base, c);
        if (!full.startsWith(base)) continue;
        try {
          if ((await stat(full)).isFile()) { file = full; break; }
        } catch {}
      }
    }
    const headers = {};
    for (const [re, list] of config.rules) {
      if (re.test(pathname)) for (const h of list) headers[h.key] = h.value;
    }
    if (headers["Content-Security-Policy"]) headers["Content-Security-Policy"] = withLoopback(headers["Content-Security-Policy"]);
    if (!vercel && PUBLIC.test(pathname)) headers["Access-Control-Allow-Origin"] = "*";
    if (!file) return send(404, "not found", { "Content-Type": "text/plain", ...headers });
    try {
      const body = await readFile(file);
      send(200, body, { "Content-Type": TYPES[path.extname(file)] || "application/octet-stream", ...headers });
    } catch {
      send(500, "error");
    }
  });
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(port, host, resolve);
  });
  return server;
}

/** Stop a server now, open keep-alive connections too. */
export function stop(server) {
  if (!server.listening) return Promise.resolve();
  server.closeAllConnections();
  return new Promise((r) => server.close(() => r()));
}

/** gweyn.si on 127.0.0.1:8090 and the partner on port 8091 (open it as localhost). */
export async function serveBoth({ gweynLog = [], partnerLog = [], overrides = {} } = {}) {
  const gweyn = await serve({ root: SITE, port: 8090, vercel: true, log: gweynLog, overrides: { ...WITH_PARTNER, ...overrides } });
  const partner = await serve({ root: PARTNER, port: 8091, mounts: { "/runtime/": path.join(SITE, "runtime") }, log: partnerLog });
  // close() stops the servers these properties hold then (a test may replace one)
  return { gweyn, partner, close() { return Promise.all([this.gweyn, this.partner].map(stop)); } };
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  if (!process.argv.includes("--demo")) {
    console.error("Usage: node serve.mjs --demo");
    process.exit(2);
  }
  await serveBoth();
  console.log("gweyn.si:  http://127.0.0.1:8090/");
  console.log("partner:   http://localhost:8091/");
  console.log("Ctrl-C stops both.");
}
