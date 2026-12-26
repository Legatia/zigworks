# Research, media and logins

## Research

`fetch` turns pages into readable text (headings, lists, tables, links
with full addresses; menus, footers and scripts dropped) and returns long
pages in parts, each saying where the next starts. `browse` does the same
after a headless Chrome or Chromium has run the page's JavaScript, with a
fresh throwaway profile each time (no cookies, no sign-ins), loading
nothing from any host but the page's own and saving no downloads. It is
offered only when a browser is found (`[browser] path`, or the usual
install places).

`fetch` follows up to 5 redirects, never from https to http or to an
address with a name before `@`; each passes the gate as a fetch of its own
(on a host the call already reached only a `deny` rule stops it), and the
answer says where it ended. `fetch`, `search`, `browse` and each `web`
action end when the turn's time is up, redirects and all; `/stop` ends
one under way.

`research` (offered while `/deep on`, or started with `/deep QUESTION` or
`harness research`) is a run of its own: many wordings, several result
pages and engines, pages read in full, and a cited report in
`documents/research/`. It is asked every time (an `allow research` rule does not
lift that) and refused in runs nobody watches. Its page reads use `fetch` only and are not asked. All of it:
[Deep research](research.md).

## Tools the agent writes

`tool_save` lets the agent save a small program of its own as a tool
(`tools/NAME/`: `tool.ini` and its files). Harness first runs the tool's
`check` in a sandbox without the network, in a scratch folder that holds
only the tool's files; a check that fails goes back to the agent
unasked. One that passes is asked every time, showing `tool.ini`, the
files' names and sizes and the check's last lines. Where no sandbox can
run, nothing is saved.

An installed tool is called `own__NAME` by the model and `own/NAME` (or
`own/*`, `*`) in a definition's `tools`. Each call runs in the same kind
of sandbox, in a fresh copy of the tool's files, with its params as JSON
on standard input, for at most the tool's `seconds` (120 at most); what
it prints is the result, cut like a command's output, and marks the run
as a command's output does. Such a call (`own NAME` at the gate) is
allowed by default, since it sees and reaches nothing; `deny own NAME`
stops one. Where no sandbox can run it is asked every time. `/owntools`
lists them, `/owntool rm NAME` removes one. All of it:
[Self-change](self-change.md#tools-the-agent-writes).

## Media

`download` saves image, sound and video files into `media/` in the
workspace, where `send`, `read_file` and shell commands reach them.

```
download {"url": "https://www.youtube.com/watch?v=…", "audio": false, "height": 720}
download {"url": "https://www.youtube.com/playlist?list=…", "count": 5}
download {"url": "https://www.youtube.com/playlist?list=…", "from": 6, "count": 5}
download {"url": "https://www.instagram.com/p/…", "images": true, "count": 10}
download {"url": "https://www.twitch.tv/…", "live": 120}
download {"url": "https://www.youtube.com/watch?v=…", "transcript": true, "language": "de"}
```

- **A file's own address** (an answer whose type is image, audio or
  video) is saved by harness itself, straight to the file.
- **Anything else** (a page with a video on it, a short link, a stream)
  goes to [yt-dlp](https://github.com/yt-dlp/yt-dlp) when it is
  installed. yt-dlp is what knows the platforms (YouTube, X, TikTok,
  Instagram, Bilibili, Douyin, Vimeo, Reddit and many more). harness does
  not ship it and does not update it. It is looked for when harness
  starts and on `/reload`: `[media] ytdlp`, then next to the `harness`
  program, then on PATH. Without it the answer says what is missing.
- **`images: true`** sends it to
  [gallery-dl](https://github.com/mikf/gallery-dl) instead: the pictures
  of a photo post or a gallery (Instagram, X, Reddit, Pixiv, Tumblr,
  Flickr and many more). Looked for like yt-dlp: `[media] gallerydl`,
  next to `harness`, PATH. Not shipped, not updated.
- **ffmpeg** (`[media] ffmpeg`, then PATH) joins a video's picture and
  sound where a platform keeps them apart. Without it the video is the
  best single file that has both, often a smaller one. `live` needs it.
- For YouTube yt-dlp also needs a JavaScript runtime (its README names
  deno) on the PATH harness was started with.

The answer is the path, the size and, from yt-dlp, the title and length:

```
saved media/youtube-dQw4w9WgXcQ.mp4 (12.4 MB)
title: …
length: 3:33
```

Names are ASCII: the address's last part for a file, `SITE-ID.EXT` from
yt-dlp, gallery-dl's name in plain letters. A file is never overwritten
(`name-2.jpg`). `audio: true` saves the sound alone; `height` asks for a
smaller picture than `max_height`, never a larger one.

**Several files.** One file per call unless `count` says more: `count`
files of a playlist, a channel, a post with several videos or (with
`images`) a gallery, `max_items` at most, from the first or from the
file `from` names. There is no "all": a longer list takes several calls,
and when `count` was cut the answer says which `from` the next one
starts at. The answer has a line per file, and says what was left out
and why:

```
saved 2 files
media/youtube-aaa.mp4 (12.4 MB), 3:33, …
media/youtube-ccc.mp4 (8.1 MB), 2:10, …
not kept: youtube-bbb.mp4 is 311.0 MB, over the limit of 200.0 MB ([media] max_mb); it was deleted
```

`max_mb` is per file, `seconds` per call: when the time is up, the files
that were finished are kept and the answer says the rest was not
reached. gallery-dl saves into a folder of its own inside `media/`
(`.gallery-…`); harness moves the finished files in, from the folders
gallery-dl made below it too, and deletes it.

**A stream that is live now** is left out unless `live` says how many
seconds of it to record, from now: 1 to `seconds` less 60, and less
than the turn has left (a longer one is cut, and the answer says so).
One file; it can be MPEG-TS inside whatever its name says. Without
`live` the answer says the stream is live and how to ask.

**`transcript: true`** saves what is said in a video as text, made of its
subtitles; the video itself is not fetched. It goes with `url` and
`language` alone and needs yt-dlp. The text is saved as
`media/EXTRACTOR-ID.LANGUAGE.transcript.txt`, a time in front of each
half minute, and the answer shows as much of it as fits; `read_file` goes
on from there.

```
saved media/youtube-….de.transcript.txt (18.2 KB)
title: …
length: 21:04
subtitles: de, automatic
also there: fr; automatic: en and 156 more

[0:00] …
[0:31] …
[continue with read_file, offset 42]
```

- Without `language` it is the video's own language; subtitles a person
  wrote come before automatic ones. When the video's own language isn't
  known and there are several, the answer lists them and asks for
  `language`.
- "automatic" is a machine's hearing, "translated" a machine's
  translation of it: names and numbers in either can be wrong.
- A video without subtitles has no transcript; harness doesn't listen to
  the sound itself. A live stream has one once it has ended.
- Read are 8 MB of subtitles at most, kept just under 1 MB of text; a
  longer one ends with a line that says it was cut.
- It is a stranger's text: the answer is marked as such, and so is the
  file when `read_file` reads it later.

```ini
[media]
; ytdlp = /opt/homebrew/bin/yt-dlp
; gallerydl = /opt/homebrew/bin/gallery-dl
; ffmpeg = /opt/homebrew/bin/ffmpeg
dir = media          ; a folder in the workspace
max_mb = 200         ; per file, 1 to 4096
max_height = 1080    ; 144 to 4320
seconds = 900        ; per call, 10 to 7200
max_items = 10       ; files per call at most, 1 to 100
; cookies = /path/to/cookies.txt
; cookies_from_browser = firefox
```

A file over `max_mb` is not kept. A call ends after `seconds`, at the
turn's end or on `/stop`, with everything yt-dlp started; what yt-dlp had
saved by then stays in `media/` under a name ending in `.part`, and
yt-dlp goes on from it when the same address is asked for again.

**The gate.** `download` asks by default; "Allow 24 h" covers the
address's host. Rules name addresses as `fetch`'s do, and `fetch`'s rules
say nothing about a download:

```
allow download https://*.youtube.com/*
allow download https://youtu.be/*
deny  download https://*.example.com/*
```

Household members' runs don't have the tool. A helper has it when its
definition or its task names it.

**What the gate does not see.** The gate decides on the address the
agent gives, and on each redirect of harness's own first request on the
same host. A redirect of that request to another host (YouTube sends a
list's address to `consent.youtube.com` in the EU; a short link goes to
its target) is not followed and not asked when yt-dlp (or, with
`images`, gallery-dl) is there: the address goes to the program, which
follows it itself. Without the program it is asked, as a download. What
yt-dlp or gallery-dl then asks for (the platform's servers for the files, every
entry of a list) is not asked about. Neither reads its own configuration
files, and neither gets a stored secret.

**Their sandbox.** On macOS and Linux both run in a sandbox (`[media]
sandbox = on`, the default): the media folder read-write, a home of
their own (`state/media/home`), their own folders and ffmpeg's (and,
where a link leads elsewhere, as Homebrew's and pipx's do, that folder
and the one above it) and the cookies file read-only, nothing else of
yours. They reach any outside host through a door (as `network = hosts`
above), so each connection is a log line of the run, and never this
machine or your local network. A platform's servers can't be listed in
advance; what matters is what they can't reach. They run as you, as
before, with `cookies_from_browser` (they must read the browser's cookie
store and, on macOS, the Keychain), with `sandbox = off`, where no
sandbox can be made (Linux without bubblewrap), and on Windows.
`harness doctor` says which (`Media sandbox`). A yt-dlp installed with
`pip install --user` keeps its code in a folder the sandbox does not
read: it does not start, the answer says so, and `sandbox = off` (or a
Homebrew or pipx install) is the fix.

**Cookies.** Both settings are off unless you set them. `cookies` hands
yt-dlp and gallery-dl that cookies.txt. With `cookies_from_browser` they
read that browser's cookie store themselves, every site's cookies in it,
to send the platform's own; on macOS the system may ask for the
keychain. Names: brave, chrome, chromium, edge, firefox, opera, safari,
vivaldi, whale (gallery-dl does not know all of them; its error comes
back).

`harness doctor` has two lines: `Media`, where yt-dlp and ffmpeg were
found, and `Photo posts`, where gallery-dl was; or what is missing and
what that leaves out. ffmpeg is also started once (`ffmpeg -version`):
one that is there but does not run (a library it was built against was
updated away, as Homebrew can leave it) makes the line not ok, and
`live` says so before it starts.

**Copy-protected services are not covered and will not be.** Netflix,
Disney+, Prime Video, Spotify, Apple Music and the like send their files
encrypted (DRM). Saving them means breaking that protection; yt-dlp and
gallery-dl do not, and harness does not. What these services offer
themselves is their own offline mode.

Not in it either: a whole playlist or channel in one call (`max_items`
at most, then `from`), subtitles as a file with their exact times, a
transcript of a video that has no subtitles, converting, installing or
updating yt-dlp and gallery-dl, a cap on the folder's size.

The tests use stand-ins for yt-dlp and gallery-dl. One test goes to the
real platforms with the real programs, and only when asked:

```sh
HARNESS_NET_TESTS=1 HARNESS_REAL_VIDEO=URL HARNESS_REAL_LIST=URL \
HARNESS_REAL_PHOTOS=URL HARNESS_REAL_LIVE=URL \
  zig build unit -Dtest-filter=download_with_the_real_programs
```

Run that way on 2026-11-29 (macOS, yt-dlp 2026.11.23, gallery-dl
1.32.21): a YouTube video, the 2nd and 3rd of a YouTube list as sound,
a Wikimedia Commons photo, and a running YouTube stream told apart and
left out, then 10 s of it recorded (10.0 s by ffprobe: H.264 and AAC in
MPEG-TS, under an `.mp4` name), and a list's address that YouTube
redirects to its consent page, with no redirect allowed.

## Logins

The agent can have accounts of its own: a GitHub account for a bot, a
newsletter sign-up, a test shop. They are the agent's accounts, never
yours: don't give it your own passwords.

```
harness login add github-bot --site github.com --username agent-bot@example.com
Password for github-bot (not shown; empty: the agent makes one when it signs up):
TOTP secret for github-bot (not shown; empty for none):
Added github-bot to logins.ini (site github.com). Stored its password and TOTP secret in the macOS Keychain.

harness login list
harness login rm github-bot       # its secrets and its browser profile too
```

`logins.ini` holds the name, site and username; the password, the TOTP
secret and the passkeys go to the key store (`login-NAME-password`,
`login-NAME-totp`, `login-NAME-passkeys`). `/logins` lists them in chat.

The agent uses them through `web`, an interactive headless Chrome: open a
page, type into a field, click, press Enter, Tab or Escape, read. Each
action returns the address, the page's fields, buttons and links numbered
by `ref`, and its text. One browser per turn, closed when the turn ends
or on `/stop`. Opened with a login, it uses the login's own profile in
`profiles/NAME`, so the cookies (those that end with the session too), and
with them the sign-in, stay for the next turn. Without one, a throwaway
profile is deleted afterwards. Chrome's own password manager is off in
every profile; downloads are refused, and a tab or window a page opens is
closed before it loads anything (the agent is told its address). A click
is the mouse's, at the element's centre; one under a banner or dialog is
refused. Alerts and leaving-the-page questions are accepted, confirm and
prompt dialogs dismissed, and the agent sees their text when they come
from the page's own host.

The model types placeholders, never values: `{login:NAME.username}`,
`{login:NAME.password}`, `{login:NAME.code}` (the current TOTP code).
Harness fills them in, and the log, the gate and the model see only the
placeholder.

- **Bound to the site.** A value is typed only into a page on the very
  host the gate allowed the login on, and only on the login's site or a
  name below it (`github.com`, `gist.github.com`; not
  `github.com.evil.com`), over https (http only for `localhost`). The
  check and the typing are one script in the page, run where the page's
  own scripts can't change what it sees, so a redirect in between can't
  catch the value. Only fields of the page itself (its open shadow roots
  too), never of frames. A placeholder is the whole text of a `type`
  action, and goes only into a matching field: a password into a password
  field, a username into a text or e-mail field, a code into a text,
  number or phone field (or one marked for one-time codes).
- **Sign-ups.** A login stored without a password gets one (24 letters,
  digits and symbols) the first time its password placeholder is typed on
  its site; it is stored before it is typed.
- **Passkeys.** A browser opened with a login has a software security key
  holding that login's passkeys. After every action harness reads it back:
  new passkeys for the login's site are stored, any other is removed and
  the agent is told. So the agent can add a passkey in a site's settings
  and sign in with it next time, and can't make or use one for another
  site. If the stored passkeys can't be read, none are loaded and new ones
  aren't saved; the agent is told.
- **The gate.** `web` asks for each host (a 24 h grant covers the host),
  again when a click lands on a host not yet allowed in this session;
  `login` asks the first time a browser uses a login on a host (`NAME
  HOST`; a 24 h grant covers that login there). Scheduled runs: asking is
  refusing, as everywhere. Helpers never get `web`.
- **Masked.** Every login's password, TOTP secret and current code are
  masked in what `web` returns; stored login passwords in all tool output.

- **Handing a cart over.** `hand_over` with a request's id gives this
  browser's cookies for that request's shop to spendmcp, for its checkout
  window: the agent sees only how many, and the domain (see
  [Purchases](mcp-and-connectors.md#purchases-spendmcp)).

Not handled: CAPTCHAs, codes sent by SMS or e-mail (the agent asks you),
and typing cards (keygate's checkout window does that, not `web`).

## Goals

`goal` is the agent's tool for what you want reached over days
([Goals](self-change.md#goals)): `list` and `show NAME`; in a goal's own
run (or a run you started) `note NAME TEXT`, what it did and what comes
next, and `done NAME LINE` when it is reached; `add` with the whole
`goals.ini` section, asked every time; `rm NAME` and `pause NAME`,
asked. A note is at most 2000 bytes and a goal keeps 16 KB of them. It
is offered in conversations only you read and in a goal's own runs,
never to helpers.

```
goal {"action": "add", "text": "[zig-018]\ngoal = Keep me current on Zig 0.18.\nevery = 1d\ntools = search, fetch"}
goal {"action": "note", "name": "zig-018", "text": "Read the 0.18 milestone. Next: the std.Io changes."}
goal {"action": "done", "name": "zig-018", "text": "0.18 is out and the code builds on it."}
```
