# iMessage

harness can talk to you over iMessage too, beside Telegram, WhatsApp and
the desk. Nothing goes through a service of ours or anyone else's: harness
reads this Mac's own Messages database and tells the Messages app to send.
You write from your iPhone to an Apple ID made for harness, signed in to
Messages on the Mac that runs harness.

**State: experimental.** It is tested against a stand-in of Messages'
database and a stand-in for `osascript` only. It has not met the real
Messages app yet, so expect the first real setup to turn something up,
and please report it.

macOS only. On Windows and Linux, `[imessage] on = yes` is a config error.

Everything goes through the same gate, log and queue as Telegram. There is
no new way to approve: a question's choices are numbered, and its answer is
checked as a Telegram button press is.

## What it needs

- **An Apple ID of harness's own.** Making it is yours: harness can't, and
  doesn't try. Use an address you control (Apple may ask for a phone
  number to verify it). Don't sign Messages in with your own Apple ID:
  then your texts to "yourself" can't be told from harness's replies, and
  every other chat of yours is in the same database. harness refuses to
  start iMessage when a handle in `owner` or `members` is the Mac's own
  Messages account.
- **Full Disk Access** for the program that runs harness (Terminal, or
  the app that starts `harness run`), so it can read
  `~/Library/Messages/chat.db`. Full Disk Access lets that program read
  every file of your user account, not just Messages'. Give it only to a
  program you trust with that; another reason the Mac's Messages should
  hold harness's chats only.
- **Automation** for Messages, under that same program, so it may tell
  Messages to send.

harness never asks for these permissions itself and never works around a
refusal. `harness doctor` says which one is missing and where it is given.

## Setup

1. **Make harness's Apple ID** (appleid.apple.com).
2. **Sign Messages in** on the Mac that runs harness: Messages, Settings,
   iMessage, sign in with harness's Apple ID. Under "You can be reached
   for messages at", keep its address checked.
3. **Full Disk Access:** System Settings, Privacy & Security, Full Disk
   Access: turn on the program that runs harness (add it with + if it
   isn't listed). Quit and reopen that program.
4. **Automation:** macOS asks the first time a program tells Messages to
   do something. Do that yourself, once, from the program that runs
   harness, so the question isn't left waiting on a Mac nobody is at:

   ```
   osascript -e 'tell application "Messages" to get name'
   ```

   Answer **OK**. It shows up in System Settings, Privacy & Security,
   Automation, as Messages under that program, where you can turn it off
   again.
5. **config.ini:**

   ```ini
   [imessage]
   on = yes
   owner = +15550100001, owner@example.com   ; your own handles, comma-separated
   ; members = +15550100002                   ; handles household members write from
   ; poll = 2s                                ; how often the database is read, 1 to 60 s
   ```

   Write phone numbers in E.164 (`+`, the country code, the number) and
   Apple ID addresses as they are. harness compares them exactly (an
   address in any case). A message from a handle in neither list is
   logged with the handle's last four characters and its length, never
   its words.
6. **Restart `harness run`.** The log says `imessage reading`.
7. Write to harness's Apple ID from your iPhone.

A change to `[imessage]` takes effect at the next start of `harness run`,
not at `/reload`.

## How it works

- **Reading:** every `poll` seconds harness runs
  `/usr/bin/sqlite3 -readonly` on the database for the rows after the last
  one it took. It keeps that row's number in `state/imessage-seen`,
  written before the rows are acted on, so a message is taken once, also
  across a restart. harness never writes to the database.
- **No backlog:** on the first start harness begins at the newest row;
  what came before is not read.
- **Only new messages:** one sent more than an hour ago (or more than five
  minutes ahead of this Mac's clock) is not taken; the log says `dropped`,
  `not sent within the last hour`, without its words. After harness was
  down for longer than that, send what you wrote again.
- **Only iMessage.** An SMS or RCS message, also from your own number, is
  dropped and logged (`not iMessage`): an SMS sender is easy to fake, an
  iMessage handle is Apple's.
- **Only one-to-one chats.** A group chat is never a way in; its messages
  are dropped and logged (`a group chat`). A message that Messages has
  written but not yet put in a chat is waited for, for up to 10 seconds,
  and what you wrote after it waits with it; then it is dropped and logged
  (`in no chat`).
- **Only typed messages.** Tapbacks, edits, unsends and stickers are
  skipped. An edited message is not an edit of the turn.
- **Attachments are not read.** A message with a picture or a file is
  taken for its words, and harness says the attachment was not read.
- **One conversation per handle:** `imessage` for the first of your
  handles, `imessage-2` and on for the others, made at the first message.
  Commands work there as in Telegram.
- **Sending:** `/usr/bin/osascript` runs a fixed script that tells
  Messages to send over iMessage, never SMS. The handle and the text are
  the script's arguments, never part of the script. Replies longer than
  4,000 bytes are split on a line or a word. A send that fails or takes
  more than 30 seconds is logged (`imessage not sent`) and tried once
  more; your next message is not held up by it.
- **Messages refuses** (no Automation): nothing is tried again. iMessage
  turns off until harness restarts, main says so, and `harness doctor`
  says where to allow it.
- **Moving a handle** between `owner` and `members`, or taking it out,
  takes effect at the next start: its old conversation is removed then
  (the log says `conversation removed`).
- **Household members** write from a handle in `members` and join as in
  Telegram: `/member add NAME` gives you a code, they send `/join CODE`.
  From then on they are members as in [Household](household.md).

## Questions

iMessage has no buttons. A question ends with its choices numbered and a
short code:

```
shell: echo hello

1 Allow once  2 Allow 24 h  3 Always  4 Deny
Reply with a number (code K7Q).
```

- A reply that is only a choice's number answers the newest open question
  of that conversation. harness says which question it answered
  (`Answering "shell: echo hello" (K7Q): Allow once`), then how it went.
- With two questions open in one conversation, add the code to answer an
  older one: `4 K7Q`.
- A number no open question has (no question open, a code that isn't
  one, a choice past the last) is a message like any other. Words while a
  command's approval waits are its answer, as in Telegram: the command is
  not run, and the agent gets your words.
- Only your handles' numbers approve. A member's number answers only an
  urgent alert's I'm on it, as a member's button does in Telegram.
- After a restart, a question asked before it is answered on the desk, in
  Telegram, or with `/inbox`, not by number.

## Privacy

- Your messages go from your iPhone to Apple and back as any iMessage
  does, end to end encrypted, and land in this Mac's Messages database,
  which Messages keeps as it keeps any chat. harness doesn't delete them.
- What you write goes to the model as a Telegram message does, and is in
  the log where a Telegram message's words are. Dropped messages are
  logged without their words.
- Anyone can write to harness's Apple ID. Their messages sit in the
  database; harness doesn't read them to the agent and never answers.

## What harness never does

- Asks for Full Disk Access or Automation, or works around a refusal.
- Writes to Messages' database, or reads another Mac's.
- Sends SMS, or sends to a handle not in `owner` or `members`.
- Reads group chats, attachments, or messages from before its first
  start.
- Runs where the Mac's Messages account is one of your handles.

## Not supported

- Pictures, files, voice messages and locations from iMessage; files to
  iMessage.
- Group chats, SMS, typing indicators, read receipts.
- Changing a message: how a question was answered comes in a new message.
- Links in a post are sent as plain text.
- `HARNESS_IMESSAGE_SQLITE` and `HARNESS_IMESSAGE_OSASCRIPT` name
  stand-ins for the tests (scripts/smoke.sh); harness says so at start
  when one is set.
