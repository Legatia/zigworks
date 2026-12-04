// A small Chrome DevTools Protocol client over Node's own WebSocket, for the browser
// tests and the screenshots. It starts Google Chrome headless with a fresh profile
// and removes it after. Nothing is installed.
import { spawn } from "node:child_process";
import { mkdtemp, readFile, rm } from "node:fs/promises";
import { existsSync } from "node:fs";
import os from "node:os";
import path from "node:path";

const CHROME = process.env.CHROME || [
  "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
  "/usr/bin/google-chrome",
  "/usr/bin/chromium",
].find((p) => existsSync(p));

const wait = (ms) => new Promise((r) => setTimeout(r, ms));

export class Chrome {
  /**
   * Start Chrome and connect.
   *
   * @param {object} [o]
   * @param {string} [o.downloads] Where downloads go.
   * @return {Promise<Chrome>}
   */
  static async launch({ downloads } = {}) {
    if (!CHROME) throw new Error("Google Chrome was not found; set CHROME.");
    const profile = await mkdtemp(path.join(os.tmpdir(), "gweyn-chrome-"));
    const proc = spawn(CHROME, [
      "--headless=new", "--remote-debugging-port=0", `--user-data-dir=${profile}`,
      "--no-first-run", "--no-default-browser-check", "--disable-background-networking",
      "--disable-component-update", "--disable-sync", "--hide-scrollbars", "--mute-audio",
      "--window-size=1440,900", "about:blank",
    ], { stdio: ["ignore", "ignore", "pipe"] });
    let port = 0;
    for (let i = 0; i < 100 && !port; i++) {
      try {
        port = Number((await readFile(path.join(profile, "DevToolsActivePort"), "utf8")).split("\n")[0]);
      } catch {
        await wait(100);
      }
    }
    if (!port) {
      proc.kill("SIGKILL");
      throw new Error("Chrome did not start.");
    }
    const version = await (await fetch(`http://127.0.0.1:${port}/json/version`)).json();
    const chrome = new Chrome(proc, profile, version.webSocketDebuggerUrl);
    await chrome.open();
    if (downloads) await chrome.send("Browser.setDownloadBehavior", { behavior: "allow", downloadPath: downloads, eventsEnabled: true });
    return chrome;
  }

  constructor(proc, profile, ws) {
    this.proc = proc;
    this.profile = profile;
    this.wsUrl = ws;
    this.id = 0;
    this.calls = new Map();
    this.listeners = new Set();
  }

  open() {
    return new Promise((resolve, reject) => {
      this.ws = new WebSocket(this.wsUrl);
      this.ws.onopen = () => resolve();
      this.ws.onerror = (e) => reject(new Error(`CDP: ${e.message || "socket error"}`));
      // a closed socket fails every call still waiting, so nothing hangs
      this.ws.onclose = () => {
        for (const { reject: bad } of this.calls.values()) bad(new Error("CDP: Chrome closed the connection"));
        this.calls.clear();
      };
      this.ws.onmessage = ({ data }) => {
        const msg = JSON.parse(data);
        if (msg.id && this.calls.has(msg.id)) {
          const { resolve: ok, reject: bad, timer } = this.calls.get(msg.id);
          clearTimeout(timer);
          this.calls.delete(msg.id);
          if (msg.error) bad(new Error(`${msg.error.message} ${msg.error.data || ""}`));
          else ok(msg.result);
        } else if (msg.method) {
          for (const fn of this.listeners) fn(msg);
        }
      };
    });
  }

  send(method, params = {}, sessionId) {
    const id = ++this.id;
    if (this.ws.readyState !== WebSocket.OPEN) return Promise.reject(new Error(`CDP: not connected (${method})`));
    this.ws.send(JSON.stringify({ id, method, params, ...(sessionId ? { sessionId } : {}) }));
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.calls.delete(id);
        reject(new Error(`CDP: no answer to ${method} in 30 s`));
      }, 30_000);
      this.calls.set(id, { resolve, reject, timer });
    });
  }

  /**
   * A new tab.
   *
   * @param {object} [o]
   * @param {number} [o.width]
   * @param {number} [o.height]
   * @param {string} [o.beforeLoad] A script run in every document before its own.
   * @return {Promise<Page>}
   */
  async newPage({ width = 1440, height = 900, beforeLoad = "" } = {}) {
    const { targetId } = await this.send("Target.createTarget", { url: "about:blank" });
    const { sessionId } = await this.send("Target.attachToTarget", { targetId, flatten: true });
    const page = new Page(this, sessionId, targetId);
    this.listeners.add((msg) => { if (msg.sessionId === sessionId) page.event(msg); });
    await page.send("Page.enable");
    await page.send("Runtime.enable");
    await page.send("Log.enable");
    await page.send("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: 1, mobile: width < 600 });
    if (beforeLoad) await page.send("Page.addScriptToEvaluateOnNewDocument", { source: beforeLoad });
    return page;
  }

  async close() {
    try { await Promise.race([this.send("Browser.close"), wait(2000)]); } catch {}
    await wait(300);
    try { this.ws.close(); } catch {}
    try { this.proc.kill("SIGKILL"); } catch {}
    await rm(this.profile, { recursive: true, force: true });
  }
}

export class Page {
  constructor(chrome, sessionId, targetId) {
    this.chrome = chrome;
    this.sessionId = sessionId;
    this.targetId = targetId;
    // console errors, uncaught exceptions and browser log errors (CSP, failed loads)
    this.errors = [];
    this.loaded = 0;
  }

  send(method, params) {
    return this.chrome.send(method, params, this.sessionId);
  }

  event({ method, params }) {
    if (method === "Runtime.consoleAPICalled" && (params.type === "error" || params.type === "assert")) {
      this.errors.push(`console: ${params.args.map((a) => a.value ?? a.description ?? "").join(" ")}`);
    } else if (method === "Runtime.exceptionThrown") {
      this.errors.push(`exception: ${params.exceptionDetails.exception?.description || params.exceptionDetails.text}`);
    } else if (method === "Log.entryAdded" && params.entry.level === "error") {
      this.errors.push(`log: ${params.entry.text} ${params.entry.url || ""}`);
    } else if (method === "Page.loadEventFired") {
      this.loaded += 1;
    }
  }

  async goto(url) {
    const before = this.loaded;
    await this.send("Page.navigate", { url });
    await this.waitFor(() => this.loaded > before, 20_000, `load ${url}`);
  }

  /** Run one of the test's own expressions in the page (CDP Runtime.evaluate, awaited); its value. */
  async evaluate(expression) {
    const r = await this.send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true, replMode: true });
    if (r.exceptionDetails) throw new Error(`evaluate: ${r.exceptionDetails.exception?.description || r.exceptionDetails.text}`);
    return r.result.value;
  }

  /**
   * Wait until a check holds: a function here, or an expression in the page.
   */
  async waitFor(check, timeout = 15_000, what = "") {
    const end = Date.now() + timeout;
    while (Date.now() < end) {
      const ok = typeof check === "function" ? await check() : await this.evaluate(check).catch(() => false);
      if (ok) return ok;
      await wait(100);
    }
    throw new Error(`timed out waiting for ${what || check}`);
  }

  /** Type into the chat and send. */
  async ask(text) {
    await this.evaluate(`(() => { const i = document.querySelector("#ns-input"); i.value = ${JSON.stringify(text)}; document.querySelector("#ns-send").click(); })()`);
  }

  async screenshot(file) {
    const { data } = await this.send("Page.captureScreenshot", { format: "png" });
    const { writeFile } = await import("node:fs/promises");
    await writeFile(file, Buffer.from(data, "base64"));
  }

  /** A screenshot of one element, whole, beyond the viewport if need be. */
  async screenshotOf(selector, file) {
    const box = await this.evaluate(`(() => { const r = document.querySelector(${JSON.stringify(selector)}).getBoundingClientRect(); return { x: r.left + scrollX, y: r.top + scrollY, width: r.width, height: r.height }; })()`);
    const { data } = await this.send("Page.captureScreenshot", { format: "png", captureBeyondViewport: true, clip: { ...box, scale: 1 } });
    const { writeFile } = await import("node:fs/promises");
    await writeFile(file, Buffer.from(data, "base64"));
  }

  async close() {
    try { await this.chrome.send("Target.closeTarget", { targetId: this.targetId }); } catch {}
  }
}
