# harness: a tool that saves media

2026-11-28. The owner asked for a "media download tool, if we don't have
everything covered. Especially videos from different platforms". Builds on
`2026-11-19-harness-design.md` (the gate, the workspace) and the web
tools (README, "Web").

What was there before: nothing that saves media. `fetch` and `browse`
give a page's text (1 MiB at most) and refuse anything that is not text,
the browser refuses downloads, and a sandboxed shell command has no
network unless its environment switches it on. `send` already takes
workspace files, so a saved file can be passed on.

The owner was not asked about the details here; they said to go on
building what doesn't need them. Every choice below that isn't in their
sentence is the builder's call and is marked **Call**.

## Intent

"Save this video" with a link from YouTube, X, TikTok, Instagram,
Bilibili, Douyin, Vimeo, Reddit and the like should end with a file in
the workspace that the agent can send, cut or transcribe. So should a
plain link to an image, a sound file or a video file.

## What it adds

A tool `download` and a gate kind of the same name.

```
download {"url": "https://…", "audio": false, "height": 720}
```

1. **A file's own address is saved by harness itself.** harness asks for
   the address as `fetch` does (redirects pass the gate, never from https
   to http, five at most). When the answer is 2xx and is an image, audio
   or video (its content type; or `application/octet-stream` and
   `binary/octet-stream` with a media extension in the address), the body
   goes straight to a file, never through memory. A playlist of parts
   (`mpegurl`, `dash+xml`) is not a file and goes on to 2.
2. **Anything else goes to yt-dlp**, when it is installed: a page with a
   video on it, a short link, a stream. **Call:** yt-dlp is what knows
   the platforms (over a thousand sites) and it changes every few weeks
   as they do; harness neither copies it nor ships it. Without it, 1
   still works and a page's address is answered with what is missing and
   where to set it.
3. **Where it lands.** In `media/` in the workspace (`[media] dir`),
   under an ASCII name: the address's last part for a file (letters,
   digits, `.`, `-`, `_`; the extension from the content type when the
   address has none), `SITE-ID.EXT` for yt-dlp (`youtube-dQw4w9WgXcQ.mp4`).
   **Call:** the title is in the answer, not in the name, so a name never
   needs quoting and never loses a title that is not ASCII to
   underscores. A file is never overwritten by harness (`name-2.jpg`);
   while it arrives its name ends in `.part`. A `media` that is a link
   out of the workspace is refused.
4. **The answer** is the saved file's path inside the workspace, its
   size, and for a video its title and length:
   `saved media/youtube-dQw4w9WgXcQ.mp4 (12.4 MB)`, `title: …`,
   `length: 3:33`. It is outside text (a title is written by a
   stranger): the conversation is marked with the host as for `fetch`.
5. **Limits.** One file per call: of a playlist, or a post with several
   videos, the first (`--no-playlist --playlist-items 1`). At most
   `max_mb` (200) per file: a file whose size is known and over it is not
   started, one that turns out bigger is deleted and the answer says so.
   Video no taller than `max_height` (1080); the call's `height` can ask
   for less, never more. `audio: true` saves the sound alone. At most
   `seconds` (900) per call and never past the turn's end; `/stop` ends
   it, with everything yt-dlp started.
6. **The gate.** `download` is asked by default, like `fetch`; "Allow
   24 h" covers the address's host. Only http and https. Rules take
   address patterns as `fetch`'s do (`allow download https://*.youtube.com/*`).
   A redirect of 1 to another host is decided as a download of its own,
   by `download`'s rules and grants, never `fetch`'s.
   Household members' runs and rooms don't get the tool. A helper gets
   it, under the same gate, when its definition or its task names it;
   the six tools a helper has when nothing is named (`search`, `fetch`,
   `browse`, `read_file`, `recall`, `skill`) stay as they are.
   **Call:** the gate decides on the address the agent gives. What yt-dlp
   then fetches (the platform's own servers for the video's parts, its
   redirects) is not asked hop by hop: it would be a dozen approvals per
   video, for hosts nobody can judge.
7. **How yt-dlp runs.** As a program with a fixed list of arguments,
   never through a shell, the address after `--`. Its own configuration
   files are not read (`--ignore-config`), nothing is cached
   (`--no-cache-dir`). Its environment is the reduced one shell commands
   get (system variables, PATH, HOME; no stored secret).
   **Call:** it runs on the machine, not in the sandbox, in this
   version: it needs the network and writes one folder, and the sandbox's
   network switch is all or nothing. It is the owner's own installed
   program, started only for an address the gate let through.
8. **Sign-ins.** Some platforms give nothing without one. `[media]
   cookies = FILE` (a cookies.txt) or `cookies_from_browser = NAME` hand
   yt-dlp the owner's cookies; both are off unless set. With
   `cookies_from_browser` yt-dlp reads that browser's cookie store
   itself; the README says so next to the setting.
9. **ffmpeg** is needed to join a video's picture and sound when a
   platform keeps them apart (YouTube above 720p does). With it: the best
   picture up to the height, mp4 and m4a preferred. Without it: the best
   single file that has both (`-f b`), which is often smaller. For
   `audio`, with ffmpeg the sound is taken out of a file that has both
   when there is no sound-only one (`-x`).
10. **`harness doctor`** has a line `Media`: where yt-dlp and ffmpeg
    were found, or what is missing and what that leaves out. It is ok
    either way: the tool is optional. One case is not ok: a path set in
    config.ini (`ytdlp`, `ffmpeg`) with nothing there.

### yt-dlp's arguments

Checked against yt-dlp's README on 2026-11-28; no yt-dlp was run (it is
not on the build machine).

```
yt-dlp --ignore-config --no-playlist --playlist-items 1 --no-progress
  --no-cache-dir --no-mtime --restrict-filenames --trim-filenames 120
  --max-filesize 200M -P MEDIA -o "%(extractor)s-%(id)s.%(ext)s"
  -S "res:1080,vext:mp4,aext:m4a"            (video, with ffmpeg)
  -f b -S "res:1080,vext:mp4"                (video, without ffmpeg)
  -f ba/b -S "aext:m4a" [-x]                 (audio; -x with ffmpeg)
  [--ffmpeg-location PATH] [--cookies FILE] [--cookies-from-browser NAME]
  --print "after_move:harness-media\t%(filepath)j\t%(duration)j\t%(title)j"
  --no-simulate -- URL
```

The line starting `harness-media` (tabs between its parts, each part
JSON) is how harness learns what was saved. No such line: "nothing was
saved", with the end of what yt-dlp printed. The path it names must be
inside the media folder.

## The settings

```ini
[media]
; ytdlp = /opt/homebrew/bin/yt-dlp   ; default: next to harness, then on PATH
; ffmpeg = /opt/homebrew/bin/ffmpeg  ; default: on PATH
dir = media          ; a folder in the workspace
max_mb = 200         ; per file, 1 to 4096
max_height = 1080    ; 144 to 4320
seconds = 900        ; per call, 10 to 7200
; cookies = /path/to/cookies.txt
; cookies_from_browser = firefox     ; brave, chrome, chromium, edge, firefox,
                                     ; opera, safari, vivaldi, whale
```

`dir` is one or more plain names (`a-z A-Z 0-9 . - _`, `/` between them,
no `..`, not absolute). A value out of range, a browser name not in the
list or a bad `dir` is refused when the file is read, with the reason.
yt-dlp and ffmpeg are looked for when harness starts and on `/reload`.

## Not in this

- A whole playlist or channel past `max_items` files in one call (see
  the second part for what one call takes).
- Subtitles, thumbnails, cutting, converting.
- Installing or updating yt-dlp or gallery-dl.
- Getting around a platform's copy protection (see the second part).
- Running yt-dlp or gallery-dl in the sandbox; a per-host gate for what
  they fetch.
- A cap on the media folder's total size, or cleaning it.

## Tests that must exist

With the stand-in server's pages and a stand-in yt-dlp (`harness-fake`
started with yt-dlp's arguments: it writes a file where `-P` says, prints
the line, and by the address's path fails, saves nothing, saves too much
or hangs). Never the network, never a real yt-dlp.

1. The gate: `download` is asked by default; a grant covers the host and
   no other; an address that is not http or https is refused; allow and
   deny rules by address pattern; an allow rule that is not an address
   pattern is refused when read; a member's run doesn't get the tool.
2. `[media]` parses; values out of range, a bad `dir`, an unknown browser
   are refused with a reason; the default file's text has the section.
3. A media file's address is saved under its name, the answer names path
   and size; the same address again is saved as `-2`; no extension: from
   the content type; `octet-stream` with a media extension is saved.
4. A file over `max_mb` is not saved, by its announced length and when it
   runs over, and nothing is left behind.
5. A page's address with no yt-dlp: the answer says what is missing.
6. A page's address with the stand-in: the file is in the media folder,
   the answer has path, size, title and length; the arguments it got hold
   the fixed list, the folder, the height, and the address after `--`.
7. `audio`, a lower `height`, a `height` over the setting, cookies, no
   ffmpeg: the arguments follow.
8. yt-dlp fails: its error text comes back as an error. It saves
   nothing: "nothing was saved". It saves more than `max_mb`: deleted,
   and said.
9. `/stop` ends a download under way.
10. A redirect to another host passes the gate as a download; refused,
    nothing is saved.
11. A `media` folder that is a link out of the workspace is refused.
12. `doctor`'s line with and without the programs.

## Second part: what the first left out

2026-11-28, later the same day. Asked which platforms it covers, the
builder named four things it did not: several files in one call, photo
posts and galleries, a stream while it runs, and copy-protected
services. The owner: "Try figure out those not covered". Three are built
here; the fourth is not, and 16 says why. As before the details are the
builder's calls, marked **Call**.

```
download {"url": "…", "count": 5}
download {"url": "…", "images": true, "count": 20}
download {"url": "…", "live": 120}
```

13. **Several files: `count`.** Up to `count` files of a playlist, a
    channel or a post with several videos, from the first on. yt-dlp
    gets `--yes-playlist --playlist-items 1:N` in place of
    `--no-playlist --playlist-items 1`, and prints one `harness-media`
    line per file; every line is taken, each file checked as one was
    (inside the folder, a file, not over `max_mb`). `count` is at most
    `[media] max_items` (10); more is cut to it and the answer says so.
    **Call:** a cap and no "all": a channel can be thousands of files,
    and the agent can call again. `max_mb` stays per file, `seconds`
    per call: when the time is up the files that were finished are
    kept and the answer says the rest was not reached. When yt-dlp ends
    with an error after saving some (one video of a list is private),
    the saved ones are answered, with its last lines.
    The answer for more than one file: `saved 3 files`, then a line per
    file, `media/NAME (SIZE), LENGTH, TITLE`.
14. **Photo posts and galleries: `images`.** With `images: true`, what
    is not a media file's own address goes to gallery-dl, when it is
    installed (`[media] gallerydl`, else next to harness, else on PATH).
    **Call:** the agent says which it is; harness does not guess it from
    yt-dlp's error text. When yt-dlp fails and gallery-dl is there, the
    answer adds one line saying `images: true` is the way for a photo
    post. gallery-dl is started like yt-dlp (fixed arguments, no shell,
    the address after `--`, the reduced environment, not sandboxed, its
    own configuration not read, no cache file). It writes into a new
    folder of its own inside the media folder (`.gallery-XXXXXX`);
    harness then moves each finished file into the media folder under an
    ASCII name (as for a file's own address, never over another), up to
    `count` of them (1 when not given), drops what is over `max_mb`, and
    deletes the folder. **Call:** this way nothing depends on what
    gallery-dl prints or on how it names files, and it cannot overwrite
    a file that is there. `--range 1-N` asks gallery-dl for N files; a
    platform whose posts are fetched one inside another can still give
    more, so harness counts as well and says how many it left.
    `cookies` and `cookies_from_browser` are handed on as for yt-dlp
    (gallery-dl does not know every browser name yt-dlp does; its error
    comes back).
15. **A stream while it runs: `live`.** `live: N` records N seconds from
    now, by yt-dlp with ffmpeg doing the download
    (`--downloader ffmpeg --downloader-args "ffmpeg_o:-t N -fs BYTES"`,
    BYTES a little under `max_mb`), so the recording ends as a whole
    file. It needs ffmpeg; N is 1 to `seconds` less 60. One file,
    whatever `count` says. Without `live`, yt-dlp is told to leave out
    what is live now (`--match-filters !is_live`): before this a running
    stream was recorded until the call's time was up and then thrown
    away. When that filter is why nothing was saved, the answer says to
    call again with `live`. **Call:** harness learns it from a line it
    asks yt-dlp to print, not from yt-dlp's own words: a second
    `--print "pre_process:harness-live\t%(is_live)j"`, printed before
    the filter leaves the stream out. Nothing but the hint depends on
    it. A recording can be MPEG-TS inside whatever its name says
    (yt-dlp's default for a running stream). `live` with `[media]
    seconds` at 60 or under is refused: there is no time to record in.
    This is the least certain part. The arguments are yt-dlp's
    documented ones (README: "Download Options", "Verbosity and
    Simulation Options", "Output template"), put together as its users
    do, and were never run against a stream or against a real yt-dlp:
    that `is_live` is known at `pre_process` on every platform, and that
    ffmpeg stops cleanly at `-t`/`-fs` there, are both unproven.
16. **Copy-protected services stay out.** Netflix, Disney+, Prime
    Video, Spotify, Apple Music and the like send their files encrypted
    (Widevine, FairPlay, PlayReady); saving them means breaking that
    protection. yt-dlp and gallery-dl refuse to, and so does harness:
    it is against the law in most places and against what the builder
    will build. What is left for these is what the services offer
    themselves: their own offline mode, or a purchase that comes as a
    file.

### gallery-dl's arguments

Checked against gallery-dl's docs/options.md and docs/configuration.rst
on 2026-11-28; no gallery-dl was run (it is not on the build machine).

```
gallery-dl --config-ignore --no-mtime -o cache.file=null
  -D MEDIA/.gallery-XXXXXX --range 1-N --filesize-max 200M
  [--cookies FILE] [--cookies-from-browser NAME] -- URL
```

### yt-dlp's arguments, as they are now

```
--no-playlist --playlist-items 1          (count 1)
--yes-playlist --playlist-items 1:N       (count N)
--match-filters !is_live                  (no live)
--print "pre_process:harness-live\t%(is_live)j"                   (no live)
--downloader ffmpeg --downloader-args "ffmpeg_o:-t N -fs BYTES"   (live N)
```

BYTES is `max_mb` less a sixteenth.

### The answers

```
saved media/NAME (SIZE)                       one file; then title:, length: (yt-dlp)
saved 3 files                                 then a line per file:
media/NAME (SIZE), LENGTH, TITLE              yt-dlp
media/NAME (SIZE)                             gallery-dl
not kept: NAME is SIZE, over the limit of LIMIT ([media] max_mb)[; it was deleted]
2 more files were not kept: count is 2        gallery-dl gave more than asked
yt-dlp ended with exit code 1:                some were saved, then it failed
not finished after N s ([media] seconds); the rest was not reached
count is at most N ([media] max_items)
This is a stream that is live now: call again with live (seconds, 1 to N) to record that much of it.
For a photo post or a gallery, call again with images: true.
```

When nothing was kept the answer is an error, as before.

### Settings added

```ini
[media]
; gallerydl = /opt/homebrew/bin/gallery-dl  ; default: next to harness, then on PATH
max_items = 10       ; files per call at most, 1 to 100
```

`harness doctor` has a line `Photo posts`: where gallery-dl was found,
or that it is missing and what that leaves out; not ok only for a
`gallerydl` path set in config.ini with nothing there.

### Tests added

With the stand-ins: yt-dlp's (several files by `--playlist-items`, a
list shorter than asked, one that fails partway, one that hangs after
its first file, a stream that is live) and a gallery-dl stand-in
(`harness-fake` started with gallery-dl's arguments: files into `-D`,
more than asked, one too big, an odd name, a failure, nothing, a hang).

13. `count`: the arguments, an answer line per file, `max_items` cuts
    and says so, a shorter list, a failure partway and the time limit
    keep what was saved.
14. `images`: the arguments; files end in the media folder under ASCII
    names and never over another; the folder of its own is gone; more
    than `count` and files over `max_mb` are left and said; no
    gallery-dl, a failure and nothing saved are said; the time limit
    keeps what was finished.
15. `live`: the arguments; no ffmpeg and a number out of range are
    refused; a live stream without `live` gets the hint.
16. `[media] gallerydl` and `max_items` parse and are refused out of
    range; `doctor`'s line.

## Third part: what the second left (2026-11-29)

The owner: "Build", after the second part's report listed what it left
out. Again the details are the builder's, marked **Call**.

17. **`from`.** The list's file to start at, 1 to 100000 (default 1):
    yt-dlp gets `--yes-playlist --playlist-items FROM:LAST`, gallery-dl
    `--range FROM-LAST`, LAST being FROM + count − 1. Without `count` it
    is that one file. When `count` was cut to `max_items`, the answer
    names the `from` of the next call:
    `count is at most 10 ([media] max_items); call again with from 11
    for the next ones`. **Call:** a `from` in place of an "all": the
    agent goes through a long list in calls of `max_items`.
18. **gallery-dl's folders.** What gallery-dl saves in folders it makes
    below its own is found and moved in as well (a walk of the folder,
    links not followed), under the file's own name made plain.
19. **`live` and the turn.** A recording is cut to what the turn has
    left less 60 s, and the answer says so (`live was cut to 40 s: the
    turn had 100 s left`); with 60 s or less left it is refused
    (`the turn has 50 s left: too little to record a live stream in
    (it needs over 60)`).
20. **Back to the video path.** When gallery-dl saves nothing and yt-dlp
    is there, the answer adds `For a video, call again without images.`

## With the real programs (2026-11-29)

The owner said yes to installing yt-dlp, gallery-dl and deno. Run
through `download` itself (an opt-in test, `download_with_the_real_programs`):

- a YouTube video: saved, title and length right; yt-dlp chose a file
  with picture and sound (format 18) with ffmpeg missing or not running;
- `from: 2, count: 2, audio: true` on a channel's Shorts: the 2nd and
  3rd, as m4a;
- `images: true` on a Wikimedia Commons file page: through gallery-dl's
  own folder into `media/`;
- a running YouTube stream without `live`: `is_live` is known at
  `pre_process`, the filter leaves it out, and the answer says how to
  ask. The 15's detection holds.

Found and built:

21. **An ffmpeg that does not run.** The machine's ffmpeg was there but
    could not load a library updated away under it. `live` now starts
    `ffmpeg -version` first and says `live needs ffmpeg, and PATH does
    not run (WHY). Reinstall it, or set [media] ffmpeg in config.ini`;
    `harness doctor`'s `Media` line is not ok for it. A failed `live`
    no longer points to `images`.

Found, then built on the owner's yes (22 below): a YouTube list's address is
redirected by harness's own first request to `consent.youtube.com` in
the EU. The gate asks that hop as a download, so the owner is asked
about a host they did not name, and a "no" ends a call yt-dlp would
have done. **Proposed:** for `download`, a redirect of harness's own
first request to another host is not followed and not asked; the
address goes to yt-dlp (or gallery-dl), which follows it as it follows
everything else. Without either program it is asked as now.

Then, on the owner's "Yes on everything": ffmpeg reinstalled (9.1), and
a live stream recorded through `download` (`live: 10`): ffprobe gives
10.0 s, H.264 and AAC, MPEG-TS inside the `.mp4` name.

22. **A redirect to another host goes to the program.** In `download`'s
    own first request, a redirect to another host is not followed and not
    asked when the program that takes the address is there (yt-dlp, or
    gallery-dl with `images`); the original address goes to it. A
    redirect on the same host is still the gate's; without the program a
    redirect to another host is asked as before. Seen for real: YouTube
    answers harness's request for a list (User-Agent `harness`) with a
    302 to `consent.youtube.com`; with no redirect allowed at all, the
    list's 2nd and 3rd files were saved. **Call:** a direct file behind
    such a redirect (a CDN) then goes to yt-dlp's generic extractor when
    yt-dlp is there, named `generic-…`, instead of harness saving it.
