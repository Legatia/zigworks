// Boots the runtime for the demo directory. The local server serves gweyn-site's
// runtime/ at /runtime/ here too (agent/tests/serve.mjs), so the demo needs no copy.
const status = document.querySelector("#assistant-status");
try {
  const siteBase = new URL("./", import.meta.url).href;
  const { boot } = await import("./runtime/index.js");
  const booted = await boot("#agent-app", { originUrl: siteBase, sandboxWorkerUrl: new URL("runtime/sandbox-worker.js", siteBase).href });
  window.partnerDemo = booted;
  status.textContent = "The assistant is connected.";
} catch (error) {
  status.textContent = "The assistant could not load.";
  console.error("Assistant startup failed", error);
}
