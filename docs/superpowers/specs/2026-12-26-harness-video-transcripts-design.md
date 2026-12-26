# harness: transcripts of videos (design)

2026-12-26. The owner said yes to "Should I add transcripts after round
17?". The idea came from a look at Agent-Reach (MIT); its code is not
used. The choices below are the Mac session's calls.

## Why

"What does this talk say about X?" can't be answered today without
saving the whole video: `download` keeps the file, and harness has no
way from there to its words. Most platforms have the words as subtitles
already, and yt-dlp, which `download` drives, can fetch them without the
video.

## What it is

Two new inputs of `download`:

- `transcript: true`: the words of the video, not the video.
- `language`: a language code (`de`, `pt-BR`); without it, the video's own.

`{"url": "https://…", "transcript": true}` saves
`media/EXTRACTOR-ID.LANGUAGE.transcript.txt` and answers:

    saved media/youtube-abc.de.transcript.txt (18 KB)
    title: Ein Test
    length: 21:04
    subtitles: de, automatic
    also there: fr; automatic: en and 156 more

    [0:00] Guten Tag zusammen …
    [0:31] …
    [continue with read_file, offset 42]

The answer has as much of the text as a tool's answer may hold, cut at a
whole line; `read_file` reads on from there.

## Not in it

- Speech to text for a video without subtitles. `[voice]` has a
  transcriber, but an hour of sound costs time or money: a step of its
  own, if it is wanted.
- Translation (the model can do that), playlists, chat replays.
- A tool or a gate name of its own: it goes to the same host for the same
  video, so `download`'s rules, its question and "Allow 24 h" hold as
  they are. Household members' runs still don't have it.

## Which subtitles

yt-dlp's names for each list are read first. `live_chat`, `danmaku`,
`rechat`, `comments` and `cues` are not subtitles and are left out.

With `language`, in this order: a person's in that language; the
automatic ones in it. "In that language" is the same code, else the same
first part (`de` takes `de-AT` and `de-orig`; `de-AT` takes `de`).

Without it: a person's in the video's language; the automatic ones of
the original (`X-orig`, else the video's language); the first of a
person's; the only automatic one. Otherwise nothing is fetched and the
answer lists what there is, to be asked for with `language`.

Automatic ones in another language than the video's are a machine's
translation: the answer says "automatic, translated". Nothing found is an
error that says so and names the languages there are (10, then "and N
more").

## How it is fetched

Tried with yt-dlp 2026.11.23 on a made-up record and a local server: the
names print with `%(subtitles)l`, and `--load-info-json` saves the one
track without a second look at the page.

1. A folder of its own, `.subtitles-RANDOM`, in the media folder (as `.gallery-RANDOM` now);
   deleted at the end, however the call ends.
2. yt-dlp with `--skip-download --write-info-json` and a `--print` of
   language, names, length, title and whether it is live.
3. harness picks. yt-dlp again with `--load-info-json`, `--write-subs` or
   `--write-auto-subs`, `--sub-langs ^CODE$` (the code escaped: it is a
   regular expression there) and `--sub-format vtt/srt`.
4. harness reads the one `.vtt` or `.srt` in the folder. `after_move`
   prints nothing without a video, so the folder is looked at, not
   yt-dlp's output. Links and anything but a plain file are refused.

Both calls go through `runMedia` as `download`'s do: the media sandbox,
the door that logs each connection, cookies as set, Stop, and `[media]
seconds` for the two together, never past the turn's end. `download`'s
own first request is left out: it would fetch a media file's address
whole, and with yt-dlp there its redirects are handed on anyway.

A stream that is live now: "This is a stream that is live now: its
transcript is there once it has ended."

`transcript` with `audio`, `height`, `count`, `from`, `images` or `live`
is an error that says it goes with `url` and `language` alone.

## From subtitles to text

A file of its own, `harness/src/subtitles.zig`: bytes in, text out, no
I/O, linear in the input.

- WebVTT and SRT; CRLF, a byte order mark, hours left out, cue settings,
  cue names, `NOTE`, `STYLE` and `REGION` blocks.
- Tags out (`<c>`, `<00:00:01.000>`, `<v Name>`, `<i>`, `{\an8}`),
  entities to letters (`&amp; &lt; &gt; &nbsp; &lrm; &rlm;`, numbers).
  Control characters and invalid UTF-8 don't get through.
- Automatic ones roll: each cue repeats the line before. The lines at a
  cue's start that are the last ones written are left out. Only for
  automatic ones: what a person wrote twice was said twice.
- A new line at the first cue 30 s or more after the line's start, with
  its time (`[1:02:03]` from an hour on).
- Limits: 8 MB of subtitles, just under 1 MB of text (what `read_file`
  can read); past that the text ends with a
  line that says it was cut. A file without a single cue is an error, not
  an empty transcript.

## Outside text

The words are a stranger's. The answer counts as outside text as
`download`'s does now (`outside.zig`), so what follows in that run is
asked as after a web page.

Later runs: a file that an earlier run saved carries no mark today.
Transcripts get one: `read_file` of a `*.transcript.txt` in the media
folder counts as `document NAME`, as a file in the received folder does.

## Tests, first

- `subtitles.zig`: each point above on made-up text; rolling captions; a
  person's repeated line kept; 8 MB in linear time; cut-off files.
- The choice: a table of language, names of both lists and the wanted
  language, to the track or none. Codes with `.`, `*`, `|` or `$` reach
  yt-dlp escaped; one with a blank, a `/` or a leading `-` is refused.
- The tool, with the stand-in for yt-dlp: the arguments of both calls;
  time shared by the two; Stop between them; nothing left in the media
  folder after an error; a link in place of the file; a name already
  taken; live; no subtitles; no yt-dlp.
- The gate: a transcript asks by host as a download does; a later run's
  `read_file` of it is marked.
- With `HARNESS_NET_TESTS=1` only: one real video with a person's
  subtitles, one with automatic ones.

## Also

`harness/docs/tools.md` (Media; its "Not in it either" names subtitles),
the security page's line about files of earlier runs, CHANGELOG. The site
only on the owner's word.
