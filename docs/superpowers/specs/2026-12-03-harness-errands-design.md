# harness: a whole errand

2026-12-03. Status: design, written before the code. Builds on the
README's "The gate", "Prompt injection", "Inbox", "Errands and upkeep",
"Jobs", "Money" and "People", and on the sibling servers `callmcp`,
`smsmcp`, `mailmcp` and `calmcp`.

The brief: the butler has the pieces (search, people, calls, texts, mail,
the diary, payments with caps) but nothing carries one errand from start
to finish ("find a plumber for the dripping tap, ring three, book one
for next week, put it in the diary"). Every choice below is the
builder's and is marked **Call**: what, why, cost if wrong.

## What an errand is

A record with its own state, one file per errand in
`state/errand-records/N`, rewritten whole before harness acts on a
change. It holds:

- what is wanted, in the owner's words (or the agent's, see Starting);
- the owner's limits: `by` (a day), `max` (an amount and a currency),
  `days` (weekdays), and `book cheapest under X` (a standing choice);
- candidates: a name, a phone number, a mail address, the name they have
  in callmcp's and smsmcp's contact files, and where they were found;
- contacts made: which candidate, which channel, when, the inbox item
  that allowed it, and the outcome in one line;
- offers: who, a price, a time, a note;
- what was chosen and by whom (the owner, or the owner's standing rule);
- the booking, the diary entry, a payment note;
- what it waits for and when it wakes; how it ended and why.

States: `finding`, `contacting`, `waiting`, `choosing`, `booking`, then
one of `done`, `given up`, `cancelled`. The last three are final.

## Calls

1. **Call: the agent does the work in turns of the owner's conversation;
   the errand is the record and the rules, not a second agent.** The
   `errand` tool writes the record. Why: a phone call is a conversation
   only a model can hold, and every turn of the owner's conversation
   already has the gate, the inbox and the log. Cost if wrong: an errand
   moves only when a turn runs (the owner's message, or its wake); it
   does not work in the background between them.

2. **Call: an errand grants nothing.** Each call, text and mail is the
   sibling server's tool, decided by the gate as today: `call_start`,
   `sms_guarded` and `mail_send` are asked every time where mcp.ini
   lists them under `money =`. Why: the brief. Cost: more taps.

3. **Call: the owner may approve "contact these" once, and it covers
   exact calls only.** The agent proposes up to 4 first contacts, each
   one whole tool call (`call_start {"contact":"kowalski","purpose":…}`,
   `mail_send {…}`). harness checks each (a contact tool; its target is
   that candidate's; the errand is open; the caps), then shows the owner
   one question with every call written out, and **Contact them** or
   **No**. On Contact them each of those calls is kept as a permit:
   when the agent then makes a call whose tool and input are the same,
   byte for byte in canonical JSON, the gate's question for it is
   answered by that permit, once. A deny rule, the money caps and
   `/dryrun` still decide. A different purpose, text or recipient, a
   second call to the same person, every later line of the call
   (`call_say`), and any follow-up are asked as today. Permits end with
   the errand, and after 24 hours. Why: this is what Order it and a
   workflow's `yes` already are (the owner's tap on a call shown whole).
   Cost if wrong: an owner who taps without reading starts up to 4
   calls; each is still written out in the question.

4. **Call: a contact counts when a contact tool's call is allowed, found
   by its target.** In a turn of the owner's conversation, a call of
   `call_start`, `sms_send`, `sms_guarded` or `mail_send` whose target
   (the `contact` field, or `to`'s address) is a candidate's in an open
   errand is that errand's contact: counted and written down by harness,
   whoever allowed it. Why: the agent can't forget to record it, and
   can't record one that was not made. Cost: a call to the same person
   for another reason counts toward the errand; a contact by a tool with
   another name is not seen.

5. **Call: caps of 8 contacts an errand and 6 a day over all errands**
   (`[errands] contacts`, `contacts_per_day`). At a cap the call is
   refused, not asked. `/errand N contacts K` raises one errand's cap
   (to 30 at most). Why: a butler who rings twenty plumbers is a
   nuisance. Cost: an errand that needs more stops until the owner says.

6. **Call: contacts are made only in turns of the owner's
   conversation.** A schedule's, a trigger's or a workflow's run, a
   helper and a job get no `errand` tool, and the gate's existing rules
   for them stand (mail is never sent unattended; a guarded call is
   refused). Why: nobody is there to hear what a callee says. Cost: an
   errand can't ring at 08:00 while the owner sleeps; it wakes and asks.

7. **Call: choosing is the owner's.** `errand choose` takes no offer:
   harness puts the offers within the limits to the owner (up to 3,
   cheapest first, and "None of these"). With `book cheapest under X`
   given at the start, harness picks by that rule: the lowest price at
   or under X among offers within `max`, `by` and `days`; a tie goes to
   the offer noted first. The page says who chose. `/errand N choose K`
   is the owner choosing by hand. Why: the brief. Cost: with the
   standing rule, a false low offer read from a callee is chosen;
   bounded by X, and the booking and any payment are still asked.

8. **Call: what others say fills fixed fields and nothing else.** An
   offer is a candidate's number, a price, a currency, a time
   (`YYYY-MM-DD` or `YYYY-MM-DD HH:MM`) and a note of at most 200 bytes
   on one line; an outcome is one line of 200 bytes. The tool refuses
   any other field. No action of the tool changes `what` or a limit:
   only `/errand N limit …` does, and that is the owner's command. A
   candidate added after an approval has no permit. `errand start` is
   asked, with its whole text, once the turn has read outside text
   (as `remember` is), and is not offered to runs nobody watches.
   There is no payee in the record: a payment is a money call like any
   other. Why: the brief's injection rule. Cost: an honest detail that
   fits no field is lost to the note's 200 bytes.

9. **Call: starting.** `/errand new WHAT; by DAY; max N CUR; days
   mon,tue; book cheapest under X` is the owner's, word for word. The
   agent may start one with the `errand` tool from the owner's message
   (allowed by default, asked after outside text); the owner is told at
   once with the limits as harness read them. Why: "the owner states it
   once", in chat. Cost: the agent may misread a limit; the line shows
   it and `/errand N limit` corrects it.

10. **Call: the diary entry is the calendar's own tool.** After `errand
    book` the agent calls `cal_create`, asked as today. When a
    `cal_create` call is allowed whose `start` is the booking's time, in
    a turn of the owner's conversation, harness writes it on the page.
    With no `cal_create` tool the page says the diary was not written.
    Why: the existing calendar path, and no second way to write events.
    Cost: an event made at another time is not linked.

11. **Call: a payment is only noted.** The errand adds no way to pay.
    The agent's money call goes through the caps and is asked every
    time; `errand paid` writes a note the page marks as the agent's
    word, and refuses an amount over `max`. Why: harness can't tell
    which payment belongs to which errand without a payee, and the
    brief forbids adding one from outside text. Cost: the note can be
    wrong; `/money` and the log are the record of what moved.

12. **Call: waiting and waking.** `errand wait` sets a time (5 minutes
    to 14 days) and what it waits for. The tick wakes it: one turn in
    the errand's conversation with harness's note and the page, marked
    as outside text (the path a job's report takes), so `remember` and
    `errand start` are asked in it. Why: the existing tick and queue.
    Cost: a wake in quiet hours runs a turn; questions it asks wait in
    the inbox as any do.

13. **Call: ending.** `done` needs a booking. `give up` needs a reason.
    `/errand N cancel` is the owner's. The tick gives up an errand whose
    `by` day has passed without a booking, and one open for 30 days. An
    ended errand has no permits and no wake; its candidates no longer
    bind calls, so a later call to one of them is a plain question to
    the owner. `/errand N rm` removes an ended one. Cost: a callback
    that comes after the end reaches nobody.

14. **Call: what is missing is said.** The answer to `start` and the
    page name the channels: whether a `call_start`, a text tool, a
    `mail_send` and a `cal_create` exist. callmcp and smsmcp reach only
    people in their contact files, by name; a candidate with a number
    but no such name is listed "for you to ring". (Changed the same
    day: with the servers' guest tools such a candidate is "a guest",
    reached by number and asked every time; see
    [the guests spec](2026-12-03-guest-contacts-design.md).)

15. **Call: only in the owner's own conversations, never private ones.**
    As `/money`. The record is plain text on disk.

16. **Call: the Errands topic card lists open errands** under Pending
    ("Errand 3: find a plumber (waiting)").

## Guests (added 2026-12-03)

[The guests spec](2026-12-03-guest-contacts-design.md) closes the gap
Call 14 names. `call_guest` and `sms_guest` are contact tools: their
target is the number, matched against the candidate's `phone`. A
guest's call is counted like any contact and refused at a cap. The
owner's "Contact them" never covers it (Call 3 does not apply to it):
it is asked on its own at the call, every time, whatever mcp.ini,
grants and rules say. Limits that remain: a candidate whose number is
not in full international form is still "for you to ring"; a `+1`
number is never a guest; a guest's reply is read by the agent only in
a turn, with `sms_guest_replies`, for 48 hours.

## Not built

Ordering from a shop's website with a login. Background work between
turns. Reading a reply text or mail by itself (the agent reads it in a
turn). Linking a payment to an errand. Anything on a real line: every
test uses stand-ins.

## Tests

`errands.zig`: the record round trip, limits read, offers' fixed fields,
the standing choice, caps, contact tools read from a call. `core.zig`
with the stand-in `harness-fake --mcp --trades`: an errand from start to
booking; the permit covers the exact call once; a changed call is asked;
outside text can't start an errand unasked or change a limit; nothing is
covered after cancel; the caps refuse; restart keeps the record; the
wake.
