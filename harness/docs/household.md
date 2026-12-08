# Household

The family can use harness too, in a group you added with `/conversation
add` or in their own chat with the bot. Only you approve guarded actions
and money, and members never see your files, memory or other
conversations.

**State: experimental.** Members join through Telegram or WhatsApp,
and neither has met its real service yet; the rules below are tested
against stand-ins, with no real household.

**Adding someone.** `/member add NAME` (a-z, 0-9, `-` and `_`, up to 32)
answers with a code of 8 letters that works once, for 10 minutes. Give it
to the person: they send `/join CODE` to the bot from their own Telegram
account, in a direct chat or in a group you added, or open the
`https://t.me/BOT?start=CODE` link in the answer and press Start. They are
welcomed, and you hear "anna joined". `/members` lists who joined and
whose code waits. `/member add NAME` again gives a new code (the member's
account changes to the one that uses it). `/member rm NAME` removes
someone: their messages are ignored from then on, their own chat is no
longer a conversation, and what they asked of you is withdrawn. An account
you pair with `/pair` stops being a member.

**Where members ask.** In their own chat with the bot (a conversation
named after them, `anna`, or `anna-2` when that name is taken) and in
groups you added. In a group harness takes a member's message only when
it is addressed to the bot: it starts with `@BOT`, or it replies to one
of harness's messages there (since harness started); the rest of the
group's talk is left alone. With the bot's privacy mode on (Telegram's
default) the bot gets only commands and replies to its own messages; for
`@BOT` to reach it, turn privacy mode off (@BotFather, `/setprivacy`,
Disable, then add the bot to the group again). Anyone else's messages are
dropped and logged, as before; an anonymous admin, a post sent as a
channel and Telegram's own service account are never members. Your own
messages in a group are still read only for `/conversation add`.

**What a member's request may do.** It runs as `member:NAME`, in the one
queue with yours, under harness's own instructions for members (not
`agents/main.md`'s), with a memory of their own (never yours), no history,
and only its own conversation to post to (no files). With
no rules for members:

| | |
|---|---|
| Alone | web search; reading a page (`fetch`) until the run has read outside text; their own memory (`remember`, `recall`, in `state/member-memory/NAME`; nothing is kept after outside text) and their own reminders (`reminder`, said to them in the chat they set it from, kept in `state/member-reminders/NAME`); the shared lists (the `household` tool's `list_show`, `list_add`, `list_remove`); reading your calendar (calmcp's `cal_agenda`, `cal_free`, `cal_event`); homemcp's `home_state`, `home_wait` and `home_set` (reading the home, and lights, plugs, heating and blinds within the home file's limits) |
| Asked of you, every time | money tools, homemcp's `home_guarded` among them (locks, alarms, valves, the garage), and every other MCP tool (the car's too) |
| Not at all | changing your calendar (`cal_create`, `cal_move`, `cal_cancel`, `cal_reply`), the rest of the `household` tool (upkeep, medicines, parcels, away mode, clearing a list), the browser (`browse`), a page after outside text, posting anywhere else |
| Never, whatever the rules | commands, files, your memory, `history`, `people`, `web` with your logins, `skill`, `delegate`, `ask_owner`, setting up triggers, workflows or definitions, and every slash command but `/help` and `/list` |

A member's memory and reminders are theirs alone: another member's run,
and yours, never read them, and theirs never reads yours. Speech in a
room has none of them. Members add to the lists, take things off and read
them by message ("add milk", through the model's `household` tool) or
`/list`, never clear them ([Errands and upkeep](errands.md)).

**When you are asked.** The member's request doesn't wait for you. You
get one message in your chat, "Anna asks to unlock the front door." with
[Unlock] [No] (no "Allow 24 h"; a reply in words says no, and the member,
or the whole group when they asked there, reads it), and the member is
told at once that you were asked. Your tap makes that exact
call (the gate decides it again, so a `deny` added since stops it) and
both of you get what the device said back: "The owner said yes: done:
front_door is unlocked". A no, or no answer in time (`approval_seconds`),
is said to the member. Members can't answer these: only your buttons and
replies count. The calls waiting for you are kept in `state/member-asks`,
so they survive a restart. Removing a member drops their messages that
wait and withdraws their questions; a Yes that comes after does nothing,
and you are told.

**Rules for members.** `[member]` sections apply to every member,
`[member:NAME]` to one (`*` works: `[member:k*]`). A section naming
members decides before `[member]`, then the defaults above. For members,
the shared part of `rules` and `[agent:…]` sections only deny or ask:
their `allow` lines were written for your runs. No grant covers a member.
Only an MCP call can wait for you; an `ask` for `fetch` or `browse` in a
member's section refuses it.

```
[member]
allow mcp cloud/car_status *
allow fetch https://*.wikipedia.org/*

[member:kid]
ask mcp */home_set *
deny mcp */home_set {"device":"oven"*
```

**What members should know.** You can read what they ask in the log
(`harness log runs`), as everything harness does. Their chats are never
written to your memory, and their runs never
share a context with yours (a conversation's name used again starts
fresh).

`state/members` keeps them, a JSON line each, rewritten whole before
harness acts on a change; a waiting code only as its SHA-256:

```json
{"name":"anna","user":123456789,"added":"2026-11-23T10:00:00Z","joined":"2026-11-23T10:02:00Z"}
```
