// The in-tab action log, in harness's line format, and receipts in harness's
// format, signed by this browser with an Ed25519 key it made non-extractable.
// gate.wasm writes every line and builds every receipt (log.zig, receipt.zig);
// this file keeps them and asks the browser to sign.

const ZERO = "0".repeat(64);
const hex = (bytes) => [...new Uint8Array(bytes)].map((b) => b.toString(16).padStart(2, "0")).join("");

/**
 * The action log of this tab: lines in log.zig's form, each carrying the SHA-256
 * of the line before. Lost on reload; receipts already made stay valid.
 */
export class ActionLog {
  /**
   * @param {import("./gate.js").Gate} gate
   */
  constructor(gate) {
    this.gate = gate;
    this.lines = [];
    this.last = ZERO;
  }

  /**
   * Append one line.
   *
   * @param {object} line kind, rid (0: this line starts a run), run, by, agent,
   *   fields ([name, value] pairs), outside (list).
   * @return {{seq: number, line: string}}
   */
  append({ kind, rid = 0, run = "chat", by = null, agent = null, fields = [], outside = [] }) {
    const seq = this.lines.length + 1;
    const made = this.gate.line({ seq, now: Math.floor(Date.now() / 1000), kind, rid, run, by, agent, fields, outside, prev: this.last });
    this.lines.push(made.line);
    this.last = made.hash;
    return { seq, line: made.line };
  }

  /** @return {string} Line `seq`. */
  at(seq) {
    return this.lines[seq - 1];
  }
}

/**
 * This browser's Ed25519 key, made once with WebCrypto as non-extractable and kept
 * in IndexedDB, so this browser signs with the same key next time. No script, this
 * page's included, can read the private key's bytes.
 */
export class BrowserKey {
  static DB = "gweyn-receipts";
  static STORE = "keys";
  static ID = "ed25519";

  constructor(pair, publicHex) {
    this.pair = pair;
    this.publicHex = publicHex;
  }

  /**
   * Open this browser's key, making it the first time.
   *
   * @return {Promise<BrowserKey|null>} null when this browser cannot make an Ed25519
   *   key, or keep one.
   */
  static async open() {
    let pair = null;
    try {
      pair = await BrowserKey.stored();
    } catch {
      pair = null;
    }
    if (!pair) {
      try {
        pair = await crypto.subtle.generateKey({ name: "Ed25519" }, false, ["sign", "verify"]);
      } catch {
        return null;
      }
      try { await BrowserKey.store(pair); } catch {}
    }
    try {
      const raw = await crypto.subtle.exportKey("raw", pair.publicKey);
      return new BrowserKey(pair, hex(raw));
    } catch {
      return null;
    }
  }

  static db() {
    return new Promise((resolve, reject) => {
      const req = indexedDB.open(BrowserKey.DB, 1);
      req.onupgradeneeded = () => req.result.createObjectStore(BrowserKey.STORE);
      req.onsuccess = () => resolve(req.result);
      req.onerror = () => reject(req.error);
    });
  }

  static async stored() {
    const db = await BrowserKey.db();
    try {
      return await new Promise((resolve, reject) => {
        const req = db.transaction(BrowserKey.STORE).objectStore(BrowserKey.STORE).get(BrowserKey.ID);
        req.onsuccess = () => resolve(req.result || null);
        req.onerror = () => reject(req.error);
      });
    } finally {
      db.close();
    }
  }

  static async store(pair) {
    const db = await BrowserKey.db();
    try {
      await new Promise((resolve, reject) => {
        const tx = db.transaction(BrowserKey.STORE, "readwrite");
        tx.objectStore(BrowserKey.STORE).put(pair, BrowserKey.ID);
        tx.oncomplete = () => resolve();
        tx.onerror = () => reject(tx.error);
      });
    } finally {
      db.close();
    }
  }

  /**
   * @param {Uint8Array} bytes
   * @return {Promise<string>} The signature, hex.
   */
  async sign(bytes) {
    return hex(await crypto.subtle.sign({ name: "Ed25519" }, this.pair.privateKey, bytes));
  }
}

/**
 * The receipts of this tab: one for each action the gate decided.
 */
export class Receipts {
  /**
   * @param {import("./gate.js").Gate} gate
   * @param {ActionLog} log
   * @param {BrowserKey|null} key
   */
  constructor(gate, log, key) {
    this.gate = gate;
    this.log = log;
    this.key = key;
    this.list = [];
    this.listeners = new Set();
    this.queue = Promise.resolve();
  }

  onChange(fn) {
    this.listeners.add(fn);
  }

  /**
   * Make and sign the receipt of one action: its run's first line, its gate line and
   * its result line, when it has one. Receipts are made one at a time, in order.
   *
   * @param {object} action
   * @param {number} action.start The run's first line.
   * @param {number} action.decision The gate line.
   * @param {number} [action.result] The result line.
   * @param {string} action.label What the panel shows.
   * @return {Promise<object>} The receipt's entry: seq, label, decision, text (null
   *   when this browser has no key).
   */
  add(action) {
    const job = this.queue.then(() => this.make(action));
    this.queue = job.catch(() => {});
    return job;
  }

  async make({ start, decision, result = null, label, outcome }) {
    const seq = result || decision;
    const entry = { seq, label, outcome, text: null, problem: null };
    if (!this.key) {
      entry.problem = "This browser cannot make an Ed25519 key, so nothing is signed.";
    } else {
      const entries = [];
      if (start && start !== decision) entries.push({ role: "start", line: this.log.at(start) });
      entries.push({ role: "decision", line: this.log.at(decision) });
      if (result) entries.push({ role: "result", line: this.log.at(result) });
      const head = this.log.lines.length;
      const signed = { action: seq, now: Math.floor(Date.now() / 1000), head_seq: head, head_hash: this.log.last, key: this.key.publicHex, entries };
      try {
        const sig = await this.key.sign(this.gate.receiptBytes(signed));
        entry.text = this.gate.receiptText({ ...signed, sig });
      } catch (error) {
        entry.problem = `Not signed: ${error.message}`;
      }
    }
    this.list.push(entry);
    for (const fn of this.listeners) {
      try { fn(entry); } catch (error) { console.error(error); }
    }
    return entry;
  }
}
