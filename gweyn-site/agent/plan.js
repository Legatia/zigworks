// The install plan: projects the visitor put on it, kept for this tab. The page's
// own Add, Remove and Clear buttons and the assistant's actions call the same
// methods, so both follow one set of rules.

/**
 * The plan's state and its rules. Rendering is the page's (site.js).
 */
export class Plan {
  static KEY = "gweyn-install-plan";

  /**
   * @param {string[]} names The projects that may be on it.
   */
  constructor(names) {
    this.names = names;
    this.items = [];
    this.listeners = new Set();
    try {
      const saved = JSON.parse(sessionStorage.getItem(Plan.KEY) || "[]");
      if (Array.isArray(saved)) this.items = saved.filter((n) => names.includes(n));
    } catch {}
  }

  onChange(fn) {
    this.listeners.add(fn);
  }

  changed() {
    try { sessionStorage.setItem(Plan.KEY, JSON.stringify(this.items)); } catch {}
    for (const fn of this.listeners) {
      try { fn(this.items.slice()); } catch (error) { console.error(error); }
    }
  }

  /**
   * @param {string} name
   * @return {{ok: boolean, reason?: string, plan: string[]}}
   */
  add(name) {
    if (!this.names.includes(name)) return { ok: false, reason: `${name} is not a project on this page.`, plan: this.items.slice() };
    if (this.items.includes(name)) return { ok: false, reason: `${name} is already on the plan.`, plan: this.items.slice() };
    this.items.push(name);
    this.changed();
    return { ok: true, plan: this.items.slice() };
  }

  remove(name) {
    if (!this.items.includes(name)) return { ok: false, reason: `${name} is not on the plan.`, plan: this.items.slice() };
    this.items = this.items.filter((n) => n !== name);
    this.changed();
    return { ok: true, plan: this.items.slice() };
  }

  clear() {
    if (!this.items.length) return { ok: false, reason: "The plan is already empty.", plan: [] };
    this.items = [];
    this.changed();
    return { ok: true, plan: [] };
  }
}
