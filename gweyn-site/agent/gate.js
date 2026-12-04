// The gate in the page: gate.wasm (harness's gate.zig, rules.zig, log.zig and
// receipt.zig, built by build.sh) behind plain functions. The page, the bridge
// frame and the Node tests load this same file.

/**
 * One loaded gate.wasm with one rules file.
 */
export class Gate {
  /**
   * @param {WebAssembly.Instance} instance gate.wasm, instantiated.
   */
  constructor(instance) {
    this.x = instance.exports;
    this.rulesText = "";
  }

  /**
   * Instantiate gate.wasm from its bytes. Every import it may name is a stub that
   * answers ENOSYS (52): the gate makes no system call for a site's decision.
   *
   * @param {BufferSource} bytes gate.wasm.
   * @return {Promise<Gate>}
   */
  static async fromBytes(bytes) {
    const module = await WebAssembly.compile(bytes);
    const imports = {};
    for (const entry of WebAssembly.Module.imports(module)) {
      imports[entry.module] ||= {};
      if (entry.kind === "function") imports[entry.module][entry.name] = () => 52;
    }
    return new Gate(await WebAssembly.instantiate(module, imports));
  }

  /**
   * Fetch gate.wasm and a rules file, and load the rules.
   *
   * @param {string|URL} wasmUrl
   * @param {string|URL} rulesUrl
   * @return {Promise<Gate>}
   * @throws {Error} When either cannot be read, or a rule does not read.
   */
  static async load(wasmUrl, rulesUrl) {
    const [wasm, rules] = await Promise.all([fetch(wasmUrl, { cache: "no-cache" }), fetch(rulesUrl, { cache: "no-cache" })]);
    if (!wasm.ok) throw new Error(`gate.wasm: HTTP ${wasm.status}`);
    if (!rules.ok) throw new Error(`agent-rules.ini: HTTP ${rules.status}`);
    const gate = await Gate.fromBytes(await wasm.arrayBuffer());
    gate.loadRules(await rules.text());
    return gate;
  }

  /**
   * Call one exported function with a text and read its answer.
   *
   * @param {string} name The export, such as "gw_decide".
   * @param {string} text Its input.
   * @return {Uint8Array} The answer's bytes (a copy).
   * @throws {Error} With the function's own reason when it says it failed.
   */
  call(name, text) {
    const bytes = new TextEncoder().encode(text);
    const ptr = this.x.gw_alloc(Math.max(bytes.length, 1));
    if (!ptr) throw new Error("gate.wasm: out of memory");
    try {
      new Uint8Array(this.x.memory.buffer, ptr, bytes.length).set(bytes);
      const status = this.x[name](ptr, bytes.length);
      const answer = new Uint8Array(this.x.memory.buffer, this.x.gw_out_ptr(), this.x.gw_out_len()).slice();
      if (status !== 0) {
        let why = "failed";
        try { why = JSON.parse(new TextDecoder().decode(answer)).error; } catch {}
        throw new Error(why);
      }
      return answer;
    } finally {
      this.x.gw_free(ptr, Math.max(bytes.length, 1));
    }
  }

  /**
   * @param {string} name
   * @param {object} value
   * @return {object} The function's JSON answer.
   */
  callJson(name, value) {
    return JSON.parse(new TextDecoder().decode(this.call(name, JSON.stringify(value))));
  }

  /**
   * Load a rules file in harness's format. Later decisions use it.
   *
   * @param {string} text
   * @return {number} How many rules it holds.
   * @throws {Error} "line N: ..." for a line that does not read.
   */
  loadRules(text) {
    const answer = JSON.parse(new TextDecoder().decode(this.call("gw_rules", text)));
    this.rulesText = text;
    return answer.rules;
  }

  /**
   * Decide one call. A site action is harness's `mcp` tool with `site/NAME {ARGS}`.
   *
   * @param {object} call
   * @param {string} call.tool The action's name, or HOST/NETWORK for a partner.
   * @param {object} [call.args] Its arguments.
   * @param {string} [call.effect] read, write or irreversible.
   * @param {string} [call.server] "site" (default) or "partner".
   * @param {string} [call.outside] The partner whose reply entered the conversation.
   * @param {boolean} [call.frame] Asked from another site's bridge frame.
   * @param {number} [call.now] Unix seconds.
   * @return {{action: string, why: string, rule_action: string, rule: string, outside: boolean, arg: string}}
   */
  decide({ tool, args = {}, effect = "write", server = "site", outside = "", frame = false, now = Math.floor(Date.now() / 1000) }) {
    return this.callJson("gw_decide", { server, tool, args, effect, outside, frame, now });
  }

  /**
   * One action-log line in harness's form.
   *
   * @param {object} line seq, now, kind, rid, run, by, agent, fields ([name, value] pairs),
   *   outside (list), prev.
   * @return {{line: string, hash: string}}
   */
  line(line) {
    return this.callJson("gw_line", line);
  }

  /**
   * The bytes a receipt's signature covers (receipt.signedBytes).
   *
   * @param {object} receipt action, now, head_seq, head_hash, key, entries ([{role, line}]).
   * @return {Uint8Array}
   */
  receiptBytes(receipt) {
    return this.call("gw_receipt_bytes", JSON.stringify(receipt));
  }

  /**
   * The receipt's JSON (receipt.render), with the signature.
   *
   * @param {object} receipt As for receiptBytes, plus sig (128 hex characters).
   * @return {string}
   */
  receiptText(receipt) {
    return new TextDecoder().decode(this.call("gw_receipt_render", JSON.stringify(receipt)));
  }
}
