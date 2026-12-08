# WhatsApp

harness can talk to you on WhatsApp too, beside Telegram and the desk. It
uses Meta's **WhatsApp Business Cloud API**: a personal WhatsApp account has
no API, so harness needs a business phone number of its own in a Meta app.
You write to that number from your own WhatsApp.

**State: experimental.** It is tested against a stand-in of Meta's API
only. It has not met a real WhatsApp number yet, so expect the first
real setup to turn something up, and please report it.

Everything goes through the same gate, log and queue as Telegram. There is
no new way to approve: a question's buttons on WhatsApp are checked as
Telegram's are.

## Setup

1. **A Meta app.** At developers.facebook.com: a business app with the
   WhatsApp product, and a phone number for it (Meta's test number works
   for trying). Note the number's **Phone number ID** (not the number).
2. **The secrets**, never in config.ini:

   ```
   harness secret add whatsapp              # a permanent access token (a system user's)
   harness secret add whatsapp-app-secret   # the app secret (App settings, Basic)
   harness secret add whatsapp-verify       # a verify token you make up (a long random one)
   ```

3. **config.ini:**

   ```ini
   [whatsapp]
   phone_number_id = 123456789012345
   owner = +15550100001                 ; your own numbers, comma-separated
   ; members = +15550100002              ; numbers household members write from
   ; listen = 127.0.0.1:8771             ; the webhook (default)
   ; path = /whatsapp                     ; its path (default)
   ; version = v27.0                      ; the Graph API's version (default)
   ```

   `token`, `app_secret` and `verify_token` name other stored secrets if
   you keep them under other names.

   Write each number in `owner` and `members` exactly as WhatsApp reports
   it (the `wa_id` in a webhook post), not as you dial it: they can differ,
   as for Mexican numbers (52 1 …) and some older Brazilian ones. harness
   compares the digits exactly. A message from a number in neither list is
   logged with its last four digits and how many digits it has; when its
   last four match a listed number, the log line has a `hint`, so you can
   write that number in the form WhatsApp uses.
4. **The webhook through a tunnel.** Meta posts messages to a public https
   address. harness doesn't open one: it listens on 127.0.0.1:8771 only.
   Put it behind your own tunnel or reverse proxy (Cloudflare Tunnel,
   Tailscale Funnel, nginx or Caddy with a certificate) that forwards
   `https://YOUR-NAME.example.com/whatsapp` to `http://127.0.0.1:8771/whatsapp`.
5. **Restart `harness run`.** The log says `whatsapp webhook listening`.
6. **In the Meta app,** WhatsApp, Configuration: the callback URL (your
   public address with the path) and the verify token you stored. Meta
   checks it at once. Then subscribe to the `messages` field.
7. Write to the business number from your own phone.

A change to `[whatsapp]` takes effect at the next start of `harness run`,
not at `/reload`.

## How it works

- **Only your numbers and your members' are answered.** A message from
  any other number is dropped and logged (its last four digits only),
  never answered, and opens nothing. Nobody can become the owner over
  WhatsApp (there is no `/pair` there); members join with `/join` (below).
- **One conversation per number:** `whatsapp` for the first of your
  numbers, `whatsapp-NNNN` (its last four digits) for the others, made at
  the first message. Commands work there as in Telegram.
- **Every post is checked.** Each webhook post must carry
  `X-Hub-Signature-256`, the HMAC-SHA256 of its body with the app secret.
  An unsigned or wrongly signed one is refused (401) before it is read as
  JSON, and logged (`whatsapp webhook refused`, once a minute with a
  count). The handshake answers only with the right verify token.
- **Each message is taken once, and only while it is new.** Meta's
  signature has no time in it, so a captured post would stay valid. harness
  keeps the ids of the messages it took in the last hour in
  `state/whatsapp-seen`, so a message Meta sends twice is taken once, also
  across a restart. A message sent more than an hour ago (or more than five
  minutes ahead of this machine's clock) is not taken; the log says
  `dropped`, `not sent within the last hour`, without its words. After
  harness was down for longer than that, send what you wrote again.
- **Moving a number** between `owner` and `members`, or taking it out of
  `members`, takes effect at the next start: its old conversation is
  removed then (the log says `conversation removed`), so the owner's posts
  never go to a member's number, a member's conversation never becomes the
  owner's, and a number no longer listed gets no more posts.
- **Questions** come as reply buttons: Allow once and Deny, and Allow 24 h
  or Always where the gate offers them. WhatsApp allows three buttons, so
  when the gate offers all four, Always is left out (make such a rule on
  the desk or in Telegram, where its line is shown). A question with more
  than three choices comes as a list; WhatsApp allows ten rows a list, so
  past ten the others follow in more lists (`/inbox`'s Show buttons, up to
  twenty). A press counts only
  from one of your numbers, under the message of its own question; any
  other press does nothing, or is said to be out of date.
- **Replies** are split at WhatsApp's 4,096 characters. A question's text
  past the 1,024 characters of a button message comes first, in plain
  messages.
- **Household members** write from a number in `members`. They join as in
  Telegram: `/member add NAME` gives you a code, they send `/join CODE` to
  the business number. From then on they are members as in
  [Household](household.md); only your buttons approve.

## The 24-hour window

WhatsApp lets a business send free messages only within 24 hours of the
person's last message. Past that only approved templates may go, and
harness sends none. So when your number hasn't written for a day:

- harness can't ask you on WhatsApp. A question for that conversation is
  shown in main instead (Telegram, or the desk), with `[whatsapp]` in
  front, and waits there as any question does;
- posts for it (a late reply, a routine's) go to main the same way;
- a member's chat past its window gets nothing; the log says
  `whatsapp not sent`.

Write anything to the number and the window opens again. harness keeps
each number's last message in `state/whatsapp`.

## Not supported

- Voice notes, photos, files and locations from WhatsApp (you are asked to
  type); files to WhatsApp.
- Templates, so nothing past the 24-hour window.
- A reply in words to a question's message as its answer (it is a new
  message); WhatsApp groups.
- Changing a message: once a question is answered, its buttons stay, and
  how it was answered comes in a new message.
- Links in a post are sent as plain text.
