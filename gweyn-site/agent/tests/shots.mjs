// Screenshots of the assistant, at 1440 and 390 px wide: the section after a few
// actions, and the gate's dialog holding a write after a partner's reply. The same
// local setup as browser.test.mjs (scripted model, two origins).
//   node gweyn-site/agent/tests/shots.mjs OUT_DIR
import { mkdir } from "node:fs/promises";
import path from "node:path";
import { serveBoth, stop } from "./serve.mjs";
import { startMockModel } from "./mock-model.mjs";
import { Chrome } from "./cdp.mjs";

const out = path.resolve(process.argv[2] || ".");
await mkdir(out, { recursive: true });
const SETUP = `if (location.port === "8090" || location.port === "8091") { try {
  sessionStorage.setItem("nsweb-byok-tab-key", "test-key-not-a-real-key");
  sessionStorage.setItem("nsweb-byok-model", "mock-scripted");
  sessionStorage.setItem("nsweb-byok-router", "http://127.0.0.1:8092/v1");
} catch {} }`;

const model = await startMockModel(8092);
const servers = await serveBoth();
const chrome = await Chrome.launch();
const bot = (marker) => `[...document.querySelectorAll("#ns-msgs .ns-msg.bot")].some((m) => m.textContent.includes(${JSON.stringify(marker)}))`;
const theme = process.argv[3] === "dark" ? "dark" : "";
try {
  for (const [name, width, height] of [["desktop", 1440, 900], ["390", 390, 844]]) {
    const page = await chrome.newPage({ width, height, beforeLoad: SETUP + (theme ? `;try { localStorage.setItem("theme", "dark"); } catch {}` : "") });
    await page.goto("http://127.0.0.1:8090/");
    await page.waitFor(`/connected/.test(document.querySelector("#assistant-status").textContent)`, 20_000, "the assistant");
    await page.ask("TEST read");
    await page.waitFor(bot("have tagged releases"), 20_000);
    await page.ask("TEST write headterm");
    await page.waitFor(`document.querySelector("dialog.gate-ask[open]")`, 20_000);
    await page.evaluate(`document.querySelector('dialog.gate-ask [data-answer="allow"]').click()`);
    await page.waitFor(bot("I added headterm"), 20_000);
    const toSection = `document.documentElement.style.scrollBehavior = "auto"; window.scrollTo(0, document.querySelector("#assistant").getBoundingClientRect().top + window.scrollY - 70)`;
    await page.evaluate(toSection);
    await new Promise((r) => setTimeout(r, 400));
    await page.screenshot(path.join(out, `${name}${theme ? "-dark" : ""}-assistant.png`));
    await page.screenshotOf("#assistant", path.join(out, `${name}${theme ? "-dark" : ""}-section.png`));
    await page.ask("TEST partner");
    await page.waitFor(`document.querySelector('#ns-msgs .ns-consent [data-d="allow"]')`, 20_000);
    await page.evaluate(`document.querySelector('#ns-msgs .ns-consent [data-d="allow"]').click()`);
    await page.waitFor(`document.querySelector("dialog.gate-ask[open] .gate-outside")`, 20_000);
    await page.evaluate(toSection);
    await new Promise((r) => setTimeout(r, 300));
    await page.screenshot(path.join(out, `${name}${theme ? "-dark" : ""}-held-write.png`));
    await page.evaluate(`document.querySelector('dialog.gate-ask [data-answer="deny"]').click()`);
    await page.waitFor(`document.querySelector("dialog.gate-ask[open]")`, 20_000);
    await page.evaluate(`document.querySelector('dialog.gate-ask [data-answer="deny"]').click()`);
    await page.waitFor(bot("The tool directory lists harness"), 20_000);
    if (page.errors.length) console.log(name, "errors:", page.errors);
    await page.close();
    console.log(`${name}: done`);
  }
} finally {
  await chrome.close();
  await stop(model.server);
  await servers.close();
}
