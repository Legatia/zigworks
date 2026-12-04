# harness: setup that needs no file edited by hand (2026-12-03)

The gaps file lists as done by hand today: "`/setup` offering escalation
(`[butler] escalate` is written by hand)"; "OAuth sign-in and token
refresh for Gmail and Outlook (a token from the environment)"; "a Google
refresh token through setup (by hand)"; "`/setup car` for a Tesla (the
car file and `carcloud login` by hand)"; "`/setup` status lines for the
evening and the manner". This design takes them in that order of value
and says what is left.

## Sources read (2026-12-03)

- https://developers.google.com/identity/protocols/oauth2/native-app :
  authorization endpoint `https://accounts.google.com/o/oauth2/v2/auth`,
  token endpoint `https://oauth2.googleapis.com/token`; the loopback
  redirect `http://127.0.0.1:port`; "Always use PKCE"; `client_secret`
  optional for desktop clients ("Desktop apps are public clients and
  cannot keep secrets confidential"); `prompt=consent` "to ensure a new
  refresh token is issued".
- https://developers.google.com/workspace/gmail/imap/xoauth2-protocol :
  "The scope for IMAP, POP, and SMTP access is `https://mail.google.com/`."
- https://learn.microsoft.com/en-us/exchange/client-developer/legacy-protocols/how-to-authenticate-an-imap-pop-smtp-application-by-using-oauth :
  scopes `https://outlook.office.com/IMAP.AccessAsUser.All` and
  `https://outlook.office.com/SMTP.Send`, with `offline_access` for a
  refresh token; "available for both Microsoft 365 … and Outlook.com
  users".
- https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-auth-code-flow :
  `https://login.microsoftonline.com/{tenant}/oauth2/v2.0/authorize` and
  `/token`, tenant `common`; public clients "must not use secrets"; PKCE
  recommended; for native apps the redirect `http://localhost`; a refresh
  answer carries a new refresh token to keep.
- https://developer.tesla.com/docs/fleet-api/authentication/third-party-tokens :
  `https://auth.tesla.com/oauth2/v3/authorize`, token
  `https://fleet-auth.prd.vn.cloud.tesla.com/oauth2/v3/token`; the code
  exchange needs `client_secret` and `audience`; the refresh token is
  single use and lasts 3 months.

## Calls

**Call 1: escalation is `/setup escalate`.** What: `/setup escalate`
alone says who is told now and lists the members; `/setup escalate 5m
anna, 15m piotr` shows the line `[butler] escalate = …` and one question
[Turn on] [Not now]; `/setup escalate off` asks the same way before it
writes `escalate = no`. Yes writes config.ini through the code `harness
config set` uses (the line changed in place, the file parsed before it is
kept) and reloads. Why: it is the last butler setting written by hand,
and a wrong name there fails silently until an emergency. Cost if wrong:
one more command to learn; the file can still be edited.

**Call 2: only members can be named.** What: a name `/members` does not
list is refused with how to add it; a member whose code still waits is
taken, and the answer says they are told only once they joined. Why:
`[butler] escalate` accepts any name today and says nothing until the
alert. Cost if wrong: an owner must add the member first.

**Call 3: the desk shares the command, not a screen.** What: `/setup
escalate` typed in the desk's chat works as in Telegram (every command
does); no setup screen is added, since that needs the desk's C files,
which this build may not edit. Cost: no form for it on the desk.

**Call 4: `/setup` says the emergencies, the evening and the manner.**
What: three lines more in `/setup`'s status: who an unanswered urgent
alert goes to (or that it stays with the owner), whether the evening
message is on and when, and the manner (the butler's, and how the owner
is addressed, or plain). Each ends with the command that changes it.
Why: the gaps file; the owner sees in one place what is on. Cost if
wrong: a longer status.

**Call 5: mail sign-in is `/setup mail signin`.** What: `/setup mail
signin mine|butler google|microsoft CLIENT_ID`. harness says a link in
the chat; the owner opens it in a browser on the machine where harness
runs and signs in; the provider sends the browser back to
`http://127.0.0.1:PORT/callback`, where harness waits 15 minutes. The
flow is `oauth.zig`'s (PKCE with S256, a state, the listener), started
with the provider's endpoints instead of MCP discovery. Why: it is the
code that already signs in to MCP servers. Cost if wrong: an owner whose
harness runs on another machine must open the link there (or forward the
port); the terminal's `harness mcp login` has the same limit.

**Call 6: the owner brings the OAuth client.** What: the command takes a
client id the owner made (Google Cloud console, a "Desktop app" client;
Microsoft Entra, a public client with the IMAP and SMTP permissions). A
client secret, when the provider gives one (Google's desktop clients),
is the stored secret `mail-oauth-client`, sent to the token endpoint
only. Why, said plainly in the help: there is no Gweyn-registered app,
so Google and Microsoft know no "harness" to offer on their consent
screens; and with the owner's own client no third party sits between
their mailbox and their machine. Cost if wrong: ten minutes in a cloud
console before mail works; a Google client left in "Testing" gives
refresh tokens that stop after a week (Google's rule; the README says
so).

**Call 7: endpoints and scopes are fixed in the code.** What: Google:
the two endpoints above, scope `https://mail.google.com/`, with
`access_type=offline` and `prompt=consent`. Microsoft: tenant `common`,
scopes `https://outlook.office.com/IMAP.AccessAsUser.All
https://outlook.office.com/SMTP.Send offline_access`. A fourth word, an
`http://127.0.0.1:PORT` address, replaces the provider's host for
trying against harness's stand-in (as `/setup car` takes one). Why: the
owner should not type endpoints; the tests must never reach a provider.
Cost if wrong: a provider that moves an endpoint needs a new build.

**Call 8: tokens are kept where harness keeps secrets.** What: the
sign-in (access token, refresh token, client, token endpoint) is the
secret `oauth-mail-mine` or `oauth-mail-butler`, as `mcp-NAME` is for
MCP servers; the access token alone is also written to `mail-mine` or
`mail-butler`, the secret mcp.ini already hands mailmcp. mail.ini's
mailbox gets `auth = xoauth2` when setup next writes it. Nothing is
said in the chat or written to a file or the log; the tokens are masked.
Why: mailmcp and mcp.ini need no change. Cost if wrong: on Windows the
Credential Manager keeps 2560 bytes a secret: a longer access token
(Microsoft's can be) was refused there and the answer said so.
Since 2026-12-03 (the Windows session): such a token is kept in parts
(`Store.putLong`, as a login's passkeys are), and every read of a
secret puts the parts together (`Store.get`), so mailmcp and mcp.ini
still need no change. Run against the real Credential Manager with a
made-up token of 6000 bytes; not run with a real Microsoft sign-in.

**Call 9: renewed before it expires, by harness.** What: every minute
harness looks at each mail sign-in; one that expires within five
minutes is renewed with its refresh token (`oauth.Keeper`), the new
access token written to the mailbox's secret, and the MCP servers
restarted as `/reload` does, when nothing is running. A renewal the
provider refuses is told once in main: "Sign in again: /setup mail
signin …". Why: mailmcp reads its token from the environment at start.
Cost if wrong: one reload an hour; a mail call in the seconds between
expiry and the restart fails once.

**Call 10: Google calendar does not share it yet.** What: not built.
calmcp renews its own token from `CALDAV_REFRESH_TOKEN` and a client
secret; handing it the refresh token harness got would be a second
holder of a single-use-in-practice credential, and `/setup calendar`
would need the token lines in calendar.ini. Cost: the calendar's Google
token stays by hand.

**Call 11: `/setup car` for a Tesla is not built.** What: nothing.
Why: Tesla's sign-in needs a client secret, a registered partner domain
that hosts a public key, and the car paired with that key
(tesla-http-proxy signs commands); none of it can be made or tried
without the owner's Tesla account, and a setup that writes a car file
it can't check would be the hand-written file with more steps. Cost:
the gap stays.

## Not built

A setup screen on the desk; the Google calendar's refresh token; `/setup
car` for a Tesla; device-code sign-in (for a harness on another
machine); any run against Google, Microsoft or Tesla: the sign-in is
tested only against harness's stand-in authorization server, and
Microsoft's rule for `127.0.0.1` redirects is not tried.
