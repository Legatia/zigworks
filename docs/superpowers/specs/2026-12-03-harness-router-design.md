# harness: the router, where each model call goes

2026-12-03. Builds on the providers (`2026-11-22-harness-model-providers-design.md`),
the model of private conversations (`2026-11-27-harness-private-model-design.md`)
and the marks for outside text (`outside.zig`). The owner was not asked about
the details; every choice below is the builder's and is marked **Call**.

## Intent

The site says the router "decides, task by task, where the thinking happens:
on this device, on another you own, on one your household shares, or on a
hosted model with private details taken out first."

Today a run's model is `[model] model`, a definition's `model`, or
`private_model` while its conversation is private. Nothing picks between a
machine of the owner's and a hosted provider by what the run is.

This piece adds a `[route]` section: a list of places and plain rules that
pick one for each model call of a run, from facts harness already has. No
model is asked where to go, and nothing is classified.

## The settings

```ini
[route]
place = local:llama3.1:8b own context=8000      ; this computer
place = attic:qwen2.5:32b own context=32000     ; another machine at home
place = anthropic:claude-sonnet-4-5 hosted      ; a provider's
outside = own            ; after the run has read outside text
unattended = own         ; a schedule's, trigger's or workflow's run
member = own             ; a household member's message
room = listed            ; speech in a room
owner = hosted           ; your own messages
hide = Jan Kowalski, +48 600 100 200, Lipowa 7
hide_people = on
```

- `place = PROVIDER:MODEL own|hosted [context=N]`, up to 8, in the order
  they are tried. The provider must exist (a preset or a `[provider NAME]`
  section, `api = anthropic` or `openai`), as for `private_model`.
  `context` is the most input tokens the place takes; unset: no limit known.
- `own`: a machine the owner runs. Nothing sent there leaves the owner's
  machines. `hosted`: anyone else's.
- A rule's value is `listed` (the places in the order written; the default),
  `own` (own places only) or `hosted` (hosted places first, then own ones).
- `hide` and `hide_people`: see "Private details taken out".

**Call: the owner marks a place `own`; harness does not decide it.** As for
`private_model`: a server at home and a rented machine only the owner uses
are both theirs. Cost if wrong: a place marked `own` by mistake gets
private conversations. `harness route` and `harness audit` therefore name
every `own` place whose address is not this computer or a private network
address (127.0.0.0/8, 10/8, 172.16/12, 192.168/16, 100.64/10, `localhost`,
`.local`, `.lan`, `.home.arpa`, `::1`, `fc00::/7`, `fe80::/10`).

**Call: a provider is own or hosted, not both.** Two places at one provider
with different marks are refused when the file is read. A model named
outside the list (a definition's, `worker_model`) is then own exactly when
its provider has an own place.

**Call: "another device you own" and "a household's shared machine" are
providers with an address.** `[provider attic] url = http://192.168.1.20:11434/v1`.
Finding devices, pairing them without an account, and a shared household
machine with its own members are not built.

## What is decided, and from what

A decision is made before each model call of a run: each step of a turn,
of a helper's task, and the summary made when a conversation grows long.

The facts:

| Fact | Where it comes from |
|---|---|
| private | the conversation's `/private` switch, read when the turn starts (as for `private_model`) |
| outside | the run or its conversation carries a mark for outside text (the same marks the gate asks about) |
| unattended | a schedule, a trigger, a workflow or harness's own job started the run |
| who | `owner`, `member:NAME`, `room:NAME` (what started the run) |
| named | the call's model was named for it: a definition's `model`, or `worker_model` / `memory_model` |
| size | the bytes of the request's instructions, messages and tool definitions, divided by 3 |

The order of the decision:

1. **`private_model` is set and the turn is private:** as before this
   piece. `private_model` answers, nothing else is tried, `[route]` is not
   read.
2. **A definition's own `model`** is used, with no other place tried,
   unless rule 3 applies and that model's provider is not own. The log
   says rule `definition`.
3. **Private, and the list has an own place:** own places only. This is
   not a setting.
4. Else the first of `outside`, `unattended`, the who's rule (`owner`,
   `member`, `room`) that applies and says `own` gives own places only.
   If none says `own`, the first that applies and says `hosted` puts the
   hosted places first. Otherwise the list's order (rule `order`).
5. **`worker_model` and `memory_model`** (a helper's model, the summary's)
   are kept when the rule in force is not own-only, or their provider is
   own. Otherwise the routed place answers in their stead.
6. **Size:** a place whose `context` is smaller than the estimate is
   skipped. If none of the allowed places is large enough, the one with
   the largest stated limit is tried alone.
7. **Unreachable:** when the call fails with no answer (no connection, a
   timeout, a cut connection, a TLS failure), no url or no stored key, or
   a 5xx, the next allowed place is tried, in the same turn. A place that
   failed is not tried again in that turn.

**Call: private is fixed, not a rule the owner can loosen.** With an own
place in the list a private turn is never sent to a hosted one: not by a
rule, not by size, not when every own place is down (the turn then ends
with "No place of your own could be reached…"). Cost if wrong: a private
turn fails where the owner would have preferred an answer. That is the
existing rule for `private_model`, kept.

**Call: with no own place in the list, a private turn is routed like any
other,** and `/private on` says, as today, that its words still go to the
providers named. Refusing private turns outright would break `/private`
for an owner who lists only hosted places. `harness route` and the audit
say "private conversations can reach a hosted place" in that case.

**Call: a definition's model wins over `outside`, `unattended` and the
who's rule, as the owner asked ("which wins"), but not over private.**
The definition is the owner's own file. The audit lists each definition
that names a hosted model as a kind of run that can reach a hosted place.

**Call: strictest wins among rules that apply.** `member = own` and
`outside = hosted` for a member's run that read a page: own only. The log
names the rule that decided.

**Call: size is bytes / 3.** No tokenizer is shipped. Dividing by 3
overestimates for English (about 4 bytes a token) and is near for code and
for languages with many multi-byte letters. Cost if wrong: a call goes to
a larger place than needed, or a place refuses a request that looked small
enough (400/413: the turn is dropped, as today).

**Call: 4xx answers do not fall through.** 401/403 (the key), 402 (the
budget), 429 (wait once, as today), 400/413 (the request) end the turn as
before. They are answers about this request or this account, and sending
the same words elsewhere because a budget ran out is the owner's to
choose, not harness's.

**Call: what `[route]` does not cover.** Calls harness makes outside a
run keep their own settings: the memory writer, the daily summaries,
trigger checks, briefs, the people's pass, speech. (A brief for a private
conversation goes to `private_model`, else to the first own place.)
`harness audit` lists them with their providers.

## Private details taken out

Before a call goes to a hosted place (a routed one, a definition's model
or `worker_model` at a hosted provider), listed values are replaced with
placeholders, and the placeholders are put back in the model's reply: its
text and its tool arguments.

What is listed:

- `hide =` values, separated by commas (several lines add up): literal
  strings. Placeholders `[hidden-1]`, `[hidden-2]`, … in the order written.
- `hide_people = on`: from each file in `people/`: `name`, each `called`,
  each mail address, each phone number (as written, and without spaces,
  hyphens, dots and brackets). Placeholders `[name-N]`, `[mail-N]`,
  `[phone-N]`, N by the people's ids in order.

How it matches: byte for byte, ASCII letters in either case, and only at
word edges (the byte before and after is not an ASCII letter or digit,
nor a byte of a non-ASCII character, so "Jan" is not found in "Janów").
Values shorter than 3 bytes are not hidden. The longest value wins where
two start at the same place.

Where: the instructions (memory items and summaries are in them), every
message's text, tool arguments and tool results. Not tool definitions.

**Call: it is string matching, and the README says so.** It does not
catch: a name in another grammatical case or spelling ("Kowalskiego"), a
first name alone unless `called` lists it, an address (the people file has
no address field; list it under `hide`), a value split across JSON escapes
(a name with non-ASCII letters inside a tool's arguments, which are JSON
text, is matched only where the letters are written raw), a value inside
an image or a file's encoded bytes, and anything the owner didn't list.
What the conversation is about still goes out.

**Call: the conversation is kept with the real values.** Each request is
hidden afresh from the stored turns. Placeholders are the same within a
request and from call to call while the lists don't change (so the prompt
cache holds); adding a person can renumber them, which no stored text
depends on.

**Call: a placeholder the model writes that is not in the list is left as
written.** A value put back into tool arguments is JSON-escaped.

**Call: hiding needs `[route]`.** A `hide` line with no place is refused:
without places harness can't tell a hosted provider from an own one.

## What the owner sees

- **The log.** A routed call's `model` line carries `place` (PROVIDER:MODEL),
  `rule`, `passed` (the places before it that were skipped: too small, or
  not reachable in this turn; "" when none) and `hidden` (the replacements
  made in the request). A failed attempt that falls through has its own
  line.
- **`harness route [WORDS]`.** Words: `private`, `outside`, `unattended`,
  `member`, `room`, `agent NAME`, `size N`. It prints the places in the
  order such a run would try them, the rule, and what is hidden. With no
  words: one line for each kind of run. It reads config.ini and the
  definitions; it calls nothing, so it cannot say whether a place is up.
- **`harness audit`.** A section "Where model calls go": the kinds of run
  that can reach a hosted place, own places whose address isn't private,
  what is hidden, and the calls `[route]` does not cover.
- **`/private on`** names the own places a private turn will use when
  `private_model` is not set and the list has one.

## Without `[route]`

Nothing changes: no decision is made, no log field is added, requests are
byte for byte what they were. The tests that exist pass unchanged.

## Not in this

- Pairing devices with no account, finding them on the network, a shared
  household machine with members of its own.
- A classifier, or asking a model where a call should go.
- Checking that an `own` place is really the owner's.
- Starting or stopping a local model; measuring its speed or load.
- A tokenizer.
- Routing of the calls listed above as not covered.
- Hiding in what tools send (a fetch's address, a mail's text): the gate's
  matter, unchanged.
- The desk's setup screen.

## Tests that must exist

`route.zig` (pure):

1. A place line reads (`own`, `hosted`, `context=`); a bad one, a ninth
   one, a duplicate, a provider marked both ways are refused.
2. Each rule picks its places; strictest wins; private is own only when an
   own place exists and is like any other when none does.
3. A definition's model wins except in private; `worker_model` is kept
   unless the rule is own-only and its provider is hosted.
4. Size skips places that are too small; none large enough gives the
   largest alone.
5. Hiding: values replaced at word edges, in either case, longest first;
   put back in text and JSON-escaped in arguments; unknown placeholders
   left; values under 3 bytes not hidden.
6. An address is told private or not.

`agent.zig`, with the stand-in model server as both providers:

7. An owner's turn goes to the first place; the log line names place and
   rule.
8. A private turn goes to an own place; with every own place failing the
   turn ends and no request reaches the hosted one.
9. A place that answers 503 or can't be reached is passed; the next one
   answers; it is not tried again in that turn.
10. After a tool result marked as outside text, `outside = own` sends the
    next step to an own place.
11. A request too large for the first place goes to the second.
12. A hosted call's request holds placeholders, not the values; the reply
    and the tool arguments reach the conversation with the values back; an
    own call's request holds the values.
13. A helper on `worker_model` at a hosted provider is moved to an own
    place in a private turn.
14. Without `[route]`, requests and log lines are what they were (the
    existing tests).

`config.zig`: `[route]` reads; `hide` without a place, an unknown provider
and a speech-only one are refused with the reason.

`core.zig`: a private conversation's turn through the core goes to the own
place; `/private on` names it.

Smoke: `harness route` on a fresh home says there is no `[route]`; with a
section it prints the places and, for `private`, no hosted one;
`harness audit` prints the section.

## Found while building

- The summary of a long conversation never holds a private turn's words
  (it writes "(a private part of the conversation, left out)" in their
  place), with or without this piece. It is still sent to an own place in
  a private turn.
- **Call: `[route]` is not a `harness config set` key.** Repeated `place`
  lines do not fit `SECTION.KEY VALUE`. Cost if wrong: the desk's setup
  screen and scripts must write the file.
- **Call: hosted reach is a list in the audit, not a finding.** The exit
  code is unchanged. A hosted place is the owner's choice, like a narrow
  allow line.
- **Call: the summary's call is tried once.** No next place is asked when
  it fails; the conversation is cut, as before this piece.
- **Call: `/status` and the notes at start do not list the places'
  providers.** `harness route` does. Cost if wrong: a missing key for a
  place shows only as "passed" in the log.
