// The card for harness: a section of harness's triggers.ini, published at
// /cards/releases.ini, that watches the GitHub releases feed and says a line. The
// action shows it and copies the command that adds it. It runs nothing on the
// visitor's machine: harness shows the card and asks before it adds it.

/** Where the card is published. Always the live site: harness takes an https link. */
export const CARD_URL = "https://gweyn.si/cards/releases.ini";
export const COMMAND = `harness trigger add ${CARD_URL}`;

export class Butler {
  /**
   * @param {URL|string} cardFile The card on this site, to show its lines.
   */
  constructor(cardFile) {
    this.cardFile = cardFile;
    this.shown = false;
    this.listeners = new Set();
  }

  onChange(fn) {
    this.listeners.add(fn);
  }

  /** The card's lines, as published. */
  async card() {
    const response = await fetch(this.cardFile, { cache: "no-cache" });
    if (!response.ok) throw new Error(`cards/releases.ini: HTTP ${response.status}`);
    return response.text();
  }

  /**
   * Show the card on the page and copy the command.
   *
   * @return {Promise<object>} What happened: shown, copied, and the command.
   */
  async hand() {
    const card = await this.card();
    let copied = false;
    let note = "";
    try {
      await navigator.clipboard.writeText(COMMAND);
      copied = true;
    } catch (error) {
      note = "The browser did not allow copying. The command is shown on the page with a Copy button.";
    }
    this.shown = true;
    for (const fn of this.listeners) {
      try { fn({ card, copied }); } catch (error) { console.error(error); }
    }
    return {
      ok: true,
      shown: true,
      copied,
      command: COMMAND,
      card: CARD_URL,
      note: note || "Run the command where harness is installed. harness shows the card and asks before it adds it. Nothing ran on this computer.",
    };
  }
}
