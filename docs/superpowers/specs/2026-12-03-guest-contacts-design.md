# Guests: a number that is not a listed contact

2026-12-03. Status: design, written before the code. Builds on
[callmcp](2026-12-03-callmcp-design.md), its
[SIP and speech](2026-12-03-callmcp-sip-speech-design.md) and
[incoming](2026-12-03-callmcp-incoming-design.md) specs,
[smsmcp](2026-12-01-smsmcp-design.md) with
[Signal](2026-12-03-smsmcp-signal-design.md), and
[a whole errand](2026-12-03-harness-errands-design.md).

The gap: an errand finds a plumber by search and cannot ring or text
them. `callmcp` and `smsmcp` reach only the people their contact files
list, by name, so the errand's page says a found number is "for you to
ring". A butler must be able to ring someone it was told to find.

Every choice below is the builder's and is marked **Call**: what, why,
cost if wrong.

## What a guest is

A phone number that is not a listed contact, reached once-off. The agent
gives the number. The owner sees the number every time and is asked
every time. Nothing here widens a contact list.

## Calls that hold for all three projects

1. **Call: a guest is a number, asked every time, with the number
   shown; it is not a way to add contacts.** (Decided before this spec;
   recorded here.) Why: a number the agent brings is a stranger's. The
   owner is the only check on whether it is the right stranger. Cost if
   wrong: one tap for every call and every text to someone found by
   search.

2. **Call: off unless the file says `guests = ask`.** The only other
   value is `off`. With it off no guest tool is listed, a call of one is
   "no tool called …", and nothing else changes. Any other word
   (`yes`, `allow`, `auto`) is an error with the line. Why: the word in
   the file says what it turns on. Cost: an owner must edit two files
   before an errand can ring a found number.

3. **Call: the number is given in full international form** (`+`, the
   country code, the number; spaces and dashes are taken out). A
   national form (a leading 0, `00…`) is refused. Why: no tool here
   knows which country a bare number is in. Cost: a number copied from a
   local page must be completed by the agent, and the owner sees the
   completed form.

4. **Call: who the number belongs to is a label, `said_to_be`: one line
   of at most 80 bytes, required, shown to the owner, written to the log
   as `"said_to_be"`, shown back in quotes as "said to be …".** No rule
   reads it. Why: the label comes from a search result or a page, which
   is text from outside. Cost: none known; the owner reads a label that
   may be wrong, next to a number that is exact.

5. **Call: a guest is never added to the contacts by a tool.** No tool
   writes either contact file. Why: listing someone is the owner's act.
   Cost: someone rung three times as a guest must be listed by hand to
   be rung a fourth time in thirty days.

6. **Call: a listed contact's number is refused as a guest** ("use the
   contact's own tool"). Why: the contact's own settings (consent, `ask`,
   limits, the channel) must not be passed by. The contact's name is not
   said in the refusal. Cost: none known.

7. **Call: a `+1` number is never a guest**, for calls and for texts.
   Why: callmcp calls a `+1` number only with the owner's statement in
   the file that the person agreed (`us_consent = yes`); a guest has no
   such statement, and the stricter reading is kept for texts too. Cost
   if wrong: an owner in the United States, Canada or the Caribbean
   cannot reach a found tradesperson as a guest and must list them.

8. **Call: the premium-rate table is still the one written from memory**
   (about forty rows by leading digits, unverified, partial). It now
   also stands between the agent and any number it brings. Why: no
   checked table exists in the tree. Cost if wrong: a premium-rate range
   the table lacks can be rung or texted after the owner's tap; the cap
   of a few guests a day and three contacts to one number bound it. The
   READMEs say so in plain words.

## callmcp

9. **Call: one tool, `call_guest {number, said_to_be, purpose}`**, with
   `_meta["anthropic/requiresUserInteraction"]: true` and
   `annotations.destructiveHint: true`, as `call_start` has. The number
   and the label are the tool's own arguments, so they are in what the
   owner is shown. `ask` stays an error in the file. Why: the existing
   asked tool's pattern. Cost: callmcp cannot check that the client
   asks; harness does (below).

10. **Call: every number rule of a call holds, in this order, and none
    can be skipped**: the number's form; the label; the purpose; the
    file's `owner` and `callback`; not a contact's number; never called
    (emergency numbers, short codes, fewer than ten digits, premium-rate
    and satellite ranges); never `+1`; not in `blocked.txt`; the guest
    hours when the file has them; one call at a time (the same claim,
    lock and recovery as `call_start`); three calls in thirty days to
    that number; the guests' cap for a day. Then the same carrier path:
    the tool speaks the fixed opening, which says that an AI assistant
    is calling and for whom. Why: one code path for placing a call, so a
    guest cannot be a way round a rule. Cost: none known.

11. **Call: at most `guests_per_day` guest calls in 24 hours, default 3,
    1 to 10.** Counted from the log (`start` lines marked
    `"guest":true`), so it holds across restarts. A call that rang and
    was not taken counts, as it does for a contact. Why: an errand rings
    "three plumbers"; more than a few strangers a day is a nuisance
    machine. Cost: a fourth candidate waits a day or is rung by the
    owner.

12. **Call: callmcp has no hours for calls it places; guests get an
    optional one**: `guest_hours = 08:00-20:00` read on
    `guest_utc_offset` (default `+00:00`, a fixed offset as `[answer]`
    has). When the file has no `guest_hours`, any hour is allowed. Why:
    the brief says "hours if the file has calling hours", and the file
    had none for calls placed. No default hours: callmcp does not know
    the owner's offset, and the owner is awake to be asked. Cost if
    wrong: an owner who taps yes at night rings a stranger at night.

13. **Call: in answers and in the log a guest is "the guest at
    +NUMBER"; the label is never the name.** `call_listen` says "the
    guest at +386… said: "…"". The start line is
    `{"event":"start",…,"contact":"","number":"+…","guest":true,"said_to_be":"…"}`.
    `call_log` shows "a guest at +… (said to be "…")" with guests on and
    "a guest" with guests off. Why: what the other side says proves
    nothing about who they are, and a label in the name's place would
    read as a fact. Cost: longer lines.

14. **Call: `call_never_again` takes `number` for a guest**, when guests
    are on: the open guest call's number, or a number the log has a
    guest call to. It is appended to `blocked.txt` as `+N guest TIME`,
    and an open call to it is ended with goodbye. A contact's number is
    refused there (use the name); a number never rung as a guest is
    refused. Why: a stranger who says "don't call again" must be
    honoured, and the list is by number already. Cost: none known.

15. **Call: calls coming in are unchanged.** A guest who rings back is a
    caller who is not a contact: answered or not by `[answer] who`, shown
    by number in `call_messages`. Why: caller id can be forged; having
    been rung gives a number no standing. Cost: under `who = contacts` a
    plumber's callback is not answered by callmcp; the owner's own phone
    rings as before.

16. **Call: `open.json` gains `"guest":true`** so that a guest call left
    open by a callmcp that died is still counted as a guest call. Its
    label is lost with the process.

## smsmcp

17. **Call: one tool, `sms_guest {number, said_to_be, text}`**, marked
    as `sms_guarded` is. The number and the whole text are its arguments,
    so they are in what the owner is shown. There is no setting that
    sends a guest text unasked. One call sends one text.

18. **Call: a text message only, never Signal and never iMessage.** Why:
    a Signal message goes out from the owner's Signal account and shows
    a stranger the owner's profile; the number may not be on Signal, and
    smsmcp never falls back from one line to another; a tradesperson
    found by search is reached by a text message. Cost: someone who
    reads only Signal is not reached as a guest; list them.

19. **Call: the limits.** The text is at most 480 bytes, as every text.
    It counts toward `max_per_day`. At most `guests_per_day` guest texts
    in 24 hours (default 3, 1 to 10). At most 3 texts to one guest
    number in 30 days. The number rules of calls are copied into smsmcp
    (`src/numbers.zig`): at least ten digits, no emergency number, no
    premium-rate or satellite range, no `+1`. Why: a short code or a
    premium-rate number costs money by text as by call. Cost: the table
    is a second copy and must be kept in step by hand; the two projects
    share no code today (`ini.zig`, `jv.zig`, `when.zig` are copies
    too).

20. **Call: `guests = ask` needs `log`.** The log line of a guest text
    holds the number and the label (never the text):
    `{"tool":"sms_guest","contact":"","result":"sent","id":"…","guest":"+…","said_to_be":"…"}`.
    The caps and the reply window are read back from it at start. Why:
    without a file a restart would forget every cap. Cost: the log, which
    held names only, now holds guests' numbers; it is the owner's file.

21. **Call: an optional `blocked = FILE`**: numbers never texted as
    guests, one a line, `#` for comments, read at each `sms_guest`.
    smsmcp never writes it. It may name callmcp's `blocked.txt`. Why:
    someone who asked not to be called should not be texted as a guest;
    smsmcp has no list of its own. Cost: smsmcp has no tool that adds to
    it: a guest who texts "stop" is stopped by the 3-in-30 cap and the
    owner's own No, or by the owner's hand in the file.

22. **Call: replies from a guest are read with `sms_guest_replies`, for
    48 hours after a text to that number** (`guest_reply_hours`, 1 to
    168). A message is shown when its sender is that number, its own
    time is at or after the guest text and within the window, and the
    window is still open now. It is shown as outside text: in quotes, on
    one line, as "the guest at +… (said to be "…")". Login codes are
    always hidden for a guest; no setting shows them. A message whose
    time cannot be read is counted, not shown. After the window the
    number is a stranger's again: counted in `sms_inbox`, never shown.
    `sms_inbox` and `sms_wait` are unchanged and never show a guest.
    A reply may be up to two minutes older than the guest text by the
    phone's clock and still count as after it: the two clocks differ.
    Why 48 hours: a tradesperson answers the same day or the next;
    longer and a recycled or spoofed number has a longer way in. Cost:
    a reply on day three is not read by the agent; the owner sees it on
    their phone.

23. **Call: `sms_guest_replies` also says what became of each guest
    text** (the phone's delivery status), since `sms_status` takes
    contacts only.

## harness errands

24. **Call: the guest tools are contact tools.** `call_guest` is a call
    and `sms_guest` a text; the target is the tool's `number`, with
    spaces and dashes taken out. It is a candidate's when it equals the
    candidate's `phone` in the same form. A candidate needs no name in
    a contact file for it. Counted as a contact exactly like
    `call_start` and `sms_send`, under the errand's cap and the day's
    cap, when the call is allowed. Why: the same counting, so a guest is
    no way round a cap. Cost: none known.

25. **Call: a guest call may be proposed, and "Contact them" does not
    cover it.** `errand propose` takes a guest call for a candidate with
    a full number, checks it, counts it toward the caps, and writes it
    out in the question, marked "a guest", with a line that says it is
    asked again when it is made. No permit is kept for it. When the
    agent makes the call the gate asks, with the whole input. `bind`
    never answers a guest call with a permit, also when a record on disk
    holds one. A proposal of guest calls alone is refused with what to
    do instead (make the call; the owner is asked then): the tap would
    cover nothing. Why: the decision above; the approval of first
    contacts is one tap for several calls, and a stranger's number needs
    its own. Cost: in a mixed proposal a guest contact takes two taps
    (the proposal, then the call).

26. **Call: harness asks about a guest tool every time, whatever
    mcp.ini says.** harness does not read
    `anthropic/requiresUserInteraction`; what is asked every time is
    what mcp.ini lists under `money =`. A tool named `call_guest` or
    `sms_guest` is treated as listed there, with no amount: no grant, no
    allow rule and no learned rule lifts the question, there is no
    "Allow 24 h", runs nobody watches do not make it, and `/dryrun` and
    a deny rule still decide. Why: an owner who forgets the line in
    mcp.ini would otherwise get a 24-hour grant on a tool that rings
    strangers. By name, not by the mark, because the mark is on tools
    whose behaviour must not change in this build (`cal_create` and the
    rest). Cost: another server's tool with one of these two names is
    asked every time too.

27. **Call: the page says which it is.** A candidate with a number and
    no contact-file name reads "a guest: call_guest or sms_guest, asked
    every time with the number" when a guest tool runs and the number is
    in full international form; "for you to ring" otherwise, with the
    reason when the number's form is the reason.

28. **Call: what a guest says is text from outside, as a contact's is.**
    It can fill an offer's fixed fields and an outcome's line, and
    nothing else. Nothing new is built for this: the errand's rules
    already hold; one test goes through the guest path.

## Built

2026-12-03, all of the above, against stand-ins only.

- callmcp: `guests`, `guests_per_day`, `guest_hours`,
  `guest_utc_offset`; `call_guest`; `call_never_again` by number; the
  log's `guest` and `said_to_be`; `check` and `--help`. One code path
  places a contact's call and a guest's (`place`).
- smsmcp: `guests`, `guests_per_day`, `guest_reply_hours`, `blocked`;
  `sms_guest`, `sms_guest_replies`; `src/numbers.zig`, the copy of
  callmcp's number rules.
- harness: `errands.guestTool`, `fullNumber`, the guest tools in
  `contactCall`, `propose`, `bind`, the page and the channels line;
  `agent.mcpTools` makes a guest tool a tool that is asked every time;
  the stand-in `harness-fake --mcp --trades guests`.
- Found while building: the door of callmcp's SIP carrier copied its
  arena into the door before the arena's last four allocations
  (`sip.zig`, `listenFn`). When one of them needed a new block, that
  block was never given back, and callmcp ended with a leak report on
  stderr. This is the smoke check "with agent = yes: ten tools…" that
  the incoming build's ledger entry called unexplained. It failed in
  five runs of five here, with and without the guest code. The strings
  are now made before the copy.

## What the tools cannot enforce

- That the client asks. callmcp and smsmcp mark the tools; harness asks
  (Call 26). Another client may not.
- That the number is whose the label says.
- That a range missing from the premium-rate table is not costly.
- That the callee's country allows a call from an AI assistant, or a
  text from a stranger. That is the owner's to check.

## Not built

A checked premium-rate table. Guests on Signal or iMessage. A tool that
adds a guest to a contact file. A never-text list that smsmcp writes.
A wait (`sms_wait`) for a guest's reply: the errand waits and wakes
instead. Days of the week and summer time for `guest_hours`. A guest
call from a run nobody watches. Anything on a real line: every test
uses stand-ins.

## Tests

callmcp `config.zig`, `state.zig`, `server.zig`: off by default and not
listed; on: the marks; the number's form; a contact's number; blocked,
emergency, short, premium, `+1`; hours; one call at a time; 3 in 30;
the day's cap across a restart; the log's `said_to_be`; not added to the
contacts; `call_never_again` by number; a guest call left open counts.
smsmcp `numbers.zig`, `config.zig`, `server.zig`: the same for one text,
480 bytes, SMS only, the reply window, codes hidden, a restart.
harness `errands.zig`: the guest tools as contact tools, a proposal that
keeps no permit, `bind` never a permit; `agent.zig`: a guest tool is
asked every time without a line in mcp.ini; `core.zig` with
`harness-fake --mcp --trades guests`: a "Contact them" Yes does not let
a guest call through unasked, and what the guest says moves no limit.
Each project's `scripts/smoke.sh` gets numbered checks.
