# harness: cases, and company agents attached to a case

2026-12-06. Status: design, written before the code. Builds on
`harness/research/helpers-and-transfer-agents.md` ("The helper's work",
"What harness has for helpers under Alfie", "What harness lacks"), the
errands design (`2026-12-03-harness-errands-design.md`), the receipts
design (`2026-12-03-harness-receipts-design.md`), the persona and topics
design (`2026-11-24-harness-persona-and-topics-design.md`: Alfie is the
only voice, one chat with topics, no sub-bot chats) and the fintech
design's Part A (`2026-11-25-harness-fintech-design.md`).

The brief: a matter with an institution that runs for weeks or months
(inherited shares at a transfer agent, an insurance claim, a pension
transfer, a council permit, a bank dispute). harness has the helper
machinery but nothing that carries such a case: errands give up after
30 days, waits stop at 14 days, and done needs a booking. On top of
that, the owner's ruling on agents from other companies: "external
helper should live in the sandbox thing we built". Such an agent runs on
the company's servers, so its sandbox is a fence around what we send it
and what we do with its answers.

Every choice below that the owner did not make is the builder's and is
marked **Call**: what, why, cost if wrong.

## What a case is

A record with its own number, one file per case in `state/cases/N`
(JSON), rewritten whole before anything acts on a change, so a restart
loses nothing. It holds:

- its title in the owner's words, the conversation it lives in, who
  started it (the owner's command, or the agent from the owner's
  message), its state (`open`, `closed` with an outcome, `cancelled`);
- its helper: the agent definition delegated for this case ("" none);
- its deadline (`by`, a day) if it has one;
- parties: the institutions and people on the other side, each with a
  name, mail addresses or `@domain`s, a phone;
- reference numbers: a label, a value, and the party they belong to;
- steps, a checklist in order: the text, who does it (`you`, the
  institution, Alfie), a due day, when it was done and by whom;
- documents: workspace paths with their SHA-256 and size when linked;
- letters: in and out, by mail, post, a call, a scanned letter or a
  company agent; the party, one line of what, the reference, the
  document, and for post the carrier and the tracking number;
- the fee: a cap (amount and currency), the payments counted against it,
  and the money calls declared for it that are not yet made;
- the share list: the values a company agent of this case may be sent;
- the company agents attached to it, pinned (below);
- notes for this case only;
- what it waits for and until when;
- the record: one event per change, each with when, who, one line of
  what, and where an approval or a log line stands behind it, the inbox
  item and the log line's number.

1. **Call: a new record, not an errand and not a workflow.** Why: an
   errand is shaped for "find, contact, book" (candidates, offers, a
   booking) and its limits (30 days, 14-day waits, done needs a booking)
   are right for that; a workflow is a routine's steps, not a matter's
   checklist. A case reuses the errand's pattern (record on disk, tool
   writes it, the agent works in turns, harness's code holds the rules)
   but has its own fields. Cost if wrong: two similar modules
   (`errands.zig`, `cases.zig`); a later pass could make an errand a
   kind of case.

2. **Call: where the fintech spec's Part A fits, it is reused; where it
   assumes a company, it is not.** Kept: one record per piece of work, a
   deadline shown everywhere, documents with SHA-256, states set by
   harness's code and never by model text, a case's runs seeing only
   that case, nothing sent by itself because a deadline is near.
   Different: the path is `state/cases/N`, not `cases/PACK/ID/` (no packs
   on a personal install); documents stay where they are in the
   workspace and are linked by path and hash, not copied into
   `evidence/`; there is no `decision.ini`, because every approval is an
   event with its inbox item; the states are three (`open`, `closed`,
   `cancelled`) and "who owes the next step" replaces gathering, needs a
   person, returned and approved. Cost if wrong: a company pack would
   need a folder per case; the record converts.

3. **Call: who owes the next step is read from the checklist.** It is
   the first step not done: yours, the institution's, or Alfie's. With no
   step left it is Alfie's (to close it or add one). A wait shows as
   "waiting on PARTY until DAY". Why: one field set by the model would
   drift; the checklist is what the owner reads. Cost: a case whose
   steps are out of order says the wrong one until they are reordered
   (`/case N step K first` is not built; remove and add).

## The owner's tasks

4. **Call: a step marked `you` is the owner's task.** It has a due day,
   reminders, and only the owner marks it done (`/case N done K`). The
   agent's `done` refuses a step of the owner's: it cannot say that the
   owner signed, posted or showed ID. Why: the brief (sign, get the
   medallion stamp, post the originals, show ID are the owner's). Cost:
   one command per step.

5. **Call: reminders at 3 days before, the day before and on the day
   (from 09:00), then once a week while it is overdue,** each once, filed
   in the Errands topic with the step and `/case N done K`. Quiet hours
   hold them as any post. The topic card's Pending line lists every open
   task of the owner's ("Case 1: sign the stock power form, due 12 Dec").
   Why: the topic card's Pending is "what waits on you". Cost: a task
   with no due day is listed but never reminded.

6. **Call: the owner's done moves the case on.** It is written on the
   record, and a turn starts in the case's conversation with harness's
   note and the page (as an errand's wake: outside text, never the
   owner's words), so Alfie takes the next step. Cost: a turn's model
   call for each done; a done the owner marks in a burst starts one turn
   per case per minute at most.

## Replies and long waits

7. **Call: harness matches replies itself, never a model.** A mail
   matches a case when its sender is one of the case's parties (the whole
   address, or a party's `@domain`), and either one of that party's
   reference values is in its subject or text, or the party has no
   reference yet. When two cases match, one whose reference is in the
   mail wins; still two, it is filed on neither and the owner is told.
   Kept on the case: the sender, the subject (one line, 120 bytes), the
   day, the mailbox's id; never the text. Why: the brief, and the
   deliveries rule (mail is read by harness, kept as facts). Cost: a reply
   from an address the case doesn't list is missed until the party gets
   it.

8. **Call: the owner's mail is read for cases every 30 minutes, the last
   14 days, with the same reads deliveries use** (`mail_list`,
   `mail_read`), and only while an open case has a party with mail. A
   matched reply ends the case's wait and starts a turn there. Cost: as
   deliveries'.

9. **Call: a scanned letter is a document.** The owner (or the agent)
   links the scan by path; `case` `match` (sender, reference) files it as
   a letter in on the case those match, by the same rule as mail. Reading
   what the scan says is the documents work (PDFs and images to the
   model), not this one. Cost: the sender and reference are typed, not
   read from the scan, until that work lands.

10. **Call: waits last up to 365 days; a case never gives up by
    itself.** A wait's end, or a matched reply, starts one turn. The
    case's deadline is said 7 days and 1 day before, once each; nothing
    happens by itself when it passes. A case with nothing on its record
    for 60 days is said once ("Case 1 has had nothing new for 60 days").
    Why: these matters are slow, and dropping one silently is worse than
    one line. Cost: a forgotten case stays open until the owner closes
    it.

## Fees

11. **Call: a fee is a money call declared for the case.** `case` `fee`
    takes the whole call (`tool`, `input`) and what it is for; harness
    reads the amount from the call as the money checks do (mcp.ini's
    `amount =`), and refuses it when the payments so far plus the
    declared ones plus this one are over the case's cap. When the agent
    then makes that exact call (canonical JSON), the gate checks the cap
    again and refuses it over the cap; otherwise it is decided as every
    money call is: asked every time, under the caps, `/dryrun` stands.
    Once allowed, it is a payment on the case with its inbox item and
    log line. Why: no payment rail is added; the case only links and
    caps. Cost: a money call not declared is not on the case (it is still
    asked); a server without `amount =` can't be declared.

12. **Call: the owner's own payment is a note** (`/case N paid 50 USD
    for the bond`) counted against the cap, and refused over it until
    `/case N fee max` raises the cap. Cost: the owner's note isn't
    checked against anything.

## The record of the whole case

13. **Call: the record is signed with the receipts' key.** `harness case
    N record [--out FILE]` writes one JSON object: the case's file as it
    is (one string, its bytes exact), each document re-hashed now
    (same, changed or missing), and a receipt for every event that names
    a log line (`harness receipt`'s own format, each signed on its own).
    The record is signed over:

    ```
    harness case-record 1
    case N
    issued 2026-12-06T10:00:00Z
    key PUBLIC_KEY
    case-sha256 HASH
    doc PATH SHA256 STATUS
    receipt SEQ SIGNATURE
    ```

    `harness case verify FILE [--key HEX]` checks it as `receipt verify`
    does. Why: the brief ("signable with the existing receipts"), one
    key, one way to check. Cost: as receipts': it proves who signed and
    that it is whole, not that the lines are true.

## Notes for one case

14. **Call: a case's notes live in its record, in `state/`, not in
    memory and not in the workspace.** Only runs bound to the case read
    them: the owner's own conversations' turns (with `case` `show`), and
    the helper delegated for that case. Schedules, triggers, workflows,
    members and other helpers have no `case` tool. Why: memory is one
    store, the owner's, and every run may recall it; `state/` is outside
    the workspace, so `read_file` doesn't reach it. A `note` after outside
    text is asked, as `remember` is. A workspace folder per case
    (`cases/N/`) for its documents is suggested, and folders.ini can give
    it roles (`[cases/1] read = owner, agent:main, agent:clerk`); harness
    does not write folders.ini itself. Cost: notes aren't found by
    `recall`.

## Postal mail

15. **Call: the owner posts it; harness follows it.** `/case N posted
    CARRIER NUMBER; to PARTY; what` writes a letter out on the case and
    tracks the number through Deliveries (`state/deliveries`, its
    carrier's page, its lines). The case's page shows the parcel's last
    status. Cost: a postal service whose pages need a browser (Poczta
    Polska's, USPS's) says nothing until it does.

## Who works on a case

16. **Call: Alfie works the case in turns of its conversation, and the
    case's helper is a definition delegated with `case: N`.** The
    `delegate` task takes `case`; a helper run of a case gets a `case`
    tool of its own case only (show, note, step, done of a step not
    yours, doc, letter) and, if its definition lists them, that case's
    company agent tools. Helpers' hard limits stay as in the code: no
    `send`, `ask_owner`, money, `web`, `people`, `delegate`, `job`,
    `errand`, `remember`, `skill_save`, `agent_save`, `trigger`,
    `workflow`, `app_draft`, `app_save` or `env_save`. Contacts and
    payments stay Alfie's. Why: the owner's ruling (Alfie is the only
    voice). Cost: a helper can't act on what it learns until Alfie reads
    its answer.

17. **Call: the `case` tool is offered where errands are:** turns of the
    owner's own conversations, not private ones, never a member's, a
    schedule's, a trigger's or a workflow's. Gate kind `case`, allowed by
    default; `start` and `note` are asked after outside text; `share` is
    always asked. Cost: none known.

## Company agents ("guests")

A company's own agent (a transfer agency's, a bank's, an insurer's)
reached over MCP at the company's address. It is not ours and not the
owner's program. Its fence:

18. **Call: a guest is an mcp.ini section with `guest_of = N` and
    `company = NAME`, at a `url`.** A section with `guest_of` and a
    `command` is refused: a program on this machine is no company's
    agent. Remote MCP (Streamable HTTP) is already supported; the token
    or sign-in is the section's as for any server.

    ```ini
    [transferco]
    url = https://agent.transferco.example/mcp
    login = oauth
    guest_of = 1
    company = TransferCo
    reads = status, documents_needed
    ```

19. **Call: tied to one case, reachable only by that case's helper.**
    Its tools are in no run's list but a helper delegated with `case: 1`
    whose definition lists them (`tools: read_file, case,
    transferco/*`). Never Alfie's, never a schedule's.

20. **Call: attaching is the owner's, and pins it.** `/case 1 guest
    transferco` writes on the case the company's name and its url as
    mcp.ini has them now, and the company's result key (below) if it
    publishes one; the reply shows the share list in full. Until then
    its calls are refused ("not attached"). A call is refused when the
    case is closed, the guest was removed, or mcp.ini's url or
    `guest_of` differ from what was pinned. Why: the address the owner
    saw is the address used. Cost: moving the company's address needs
    `/case 1 guest transferco` again.

21. **Call: the share list is an allow-list, checked on every call's
    arguments.** Each value the call sends (every string and number in
    its input, at any depth; field names aren't values) passes when it
    is one of the list's values, or is free text that holds no
    identifier the list lacks: no run of 3 or more digits, no `@`, no
    word or value of the case's own (a reference, a party's mail or
    phone, a note's line, a document's path) that the list lacks; free
    text is at most 500 bytes a value. Anything else refuses the call,
    naming the value's field and why. The list is set only by the
    owner's `/case N share LABEL = VALUE`, or by the agent's `share`,
    which asks the owner every time showing the company, its address and
    the whole list after the change. Why: the lead's line, "a per-case
    list of what may be sent to it, shown to the owner once, everything
    else refused". Cost: a question with a date or an amount in it is
    refused unless that value is on the list.

22. **Call: every call is named, and the company's writes are asked
    every time.** Each question says the company, its address, the case
    and the values sent. A tool its section lists under `reads =` goes
    to the gate as a read; every other tool of a guest is asked every
    time as money is (no "Allow 24 h", no grant, no allow rule), whatever
    mcp.ini's `money =` says. In a run nobody watches every guest call is
    refused. Every call made is an event on the case: the tool, the
    values sent, the reply's SHA-256 and its signature's state.

23. **Call: after a guest's reply, every write in that run is asked.**
    Its reply is outside text (`mcp NAME`, as other servers' results).
    While a run has read it, a write the gate would allow (a file write,
    a command, an MCP call that isn't a read, money, `remember`, a
    `people` note, `case` changes; not a post to the owner) is asked instead, naming the
    company; unattended it is refused. The mark passes from the helper to
    Alfie with its answer, as helpers' marks do today. Why: the lead's
    point 5. Cost: more questions in a turn that read a company's answer.

24. **Call: code a company ships runs in harness's sandbox.** harness
    never runs a guest's file by itself. In a run that read a guest's
    reply, a command on the host is refused; it runs in an environment
    (`environment = NAME` in the helper's definition, a sandbox with
    `network = off`). Limiting such a sandbox to the company's own host
    is the per-host network work on another branch; until it lands, the
    sandbox's network is off or the whole network. Cost: a helper with no
    sandbox environment can't run a company's checker at all.

25. **Call: a guest's signature, when it publishes a key.** A minimal
    scheme, Ed25519 as receipts:

    - its key: `ORIGIN/.well-known/si.gweyn-result-key.json` on the
      guest's own https origin (the origin of its pinned url), JSON
      `{"alg":"ed25519","key":"64 hex"}`; read once when the owner
      attaches it (or given with `/case N guest NAME key HEX`) and pinned
      on the case;
    - its signature: the tool result's `_meta["si.gweyn/signature"]`,
      `{"alg":"ed25519","sig":"128 hex"}`, over these bytes:

      ```
      mcp-result 1
      tool TOOL
      sha256 HASH
      ```

      where HASH is the SHA-256 of the result's text content (its text
      items joined by a line feed, as harness reads them);
    - the result's state, written on the case and shown to the model with
      the result: `verified`, `failed` (the text is prefixed with a
      harness line saying so), `unsigned` (the company has a key and this
      result has no signature), or nothing when it publishes no key.

    Why: the lead's point 6 asks for the company's own signature when it
    gives one; no standard exists. Cost: no replay protection beyond the
    tool's name (a signed answer to one question could be replayed as
    the answer to the same tool with other arguments); a key change at
    the company fails every answer until the owner attaches it again.

## Not built

- A step's order changed in place; steps are added and marked done.
  Small.
- Reading a scanned letter's sender and reference from the image or PDF
  (needs the documents work on its branch). Small once that lands.
- Per-host network for a sandbox a guest's code runs in (the sandbox
  networking branch). Small once that lands: the helper's environment
  names the host.
- A guest's signature bound to the request (its arguments, a nonce, a
  time). Small, needs a company to agree to it.
- The company agent's own approval of what we sent (a signed receipt
  from them of our request). Medium; no company offers it.
- Fees in other currencies than the cap's: refused, not converted. Small.
- Cases in the desk's pages (a case's page as HTML). Small.
- Errands moved onto cases. Medium.
- Not run: anything against a real company agent, mail server or carrier;
  tests use stand-ins.
