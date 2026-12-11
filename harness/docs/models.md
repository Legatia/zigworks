# Models and providers

Model calls go to the provider `[model] provider` names. `harness init`
and the desk app's "Set up" write it, and offer Anthropic first; a
`config.ini` with none named means omnigate, and with no omnigate
address set, a key for Anthropic or OpenAI at hand is used instead. [A
model key](keys.md) says where a key is made. Five providers are built
in; any other gateway that speaks Anthropic Messages (`…/messages`) or
OpenAI Chat Completions (`…/chat/completions`) is a `[provider NAME]`
section in `config.ini`.

| Provider | Format | Address | Key sent as | Cache marks | Key's secret |
|---|---|---|---|---|---|
| `omnigate` | Anthropic Messages | `[model] url` (`/v1` added unless it ends in it, as in 0.3) | `x-api-key` | yes | `[model] key` |
| `anthropic` | Anthropic Messages | `https://api.anthropic.com/v1` | `x-api-key` | yes | `anthropic` |
| `openrouter` | OpenAI Chat Completions | `https://openrouter.ai/api/v1` | `Authorization: Bearer` | yes (for Anthropic's models) | `openrouter` |
| `opencode` (OpenCode Zen) | OpenAI Chat Completions | `https://opencode.ai/zen/v1` | `Authorization: Bearer` | no | `opencode` |
| `openai` | OpenAI Chat Completions | `https://api.openai.com/v1` | `Authorization: Bearer` | no (OpenAI caches by itself) | `openai` |
| `venice` | OpenAI Chat Completions | `https://api.venice.ai/api/v1` | `Authorization: Bearer` | no | `venice` |

Every request to `venice` carries `"venice_parameters":
{"include_venice_system_prompt": false}`: Venice otherwise adds a system
prompt of its own beside harness's instructions. `harness init` writes
Venice's own models (`deepseek-v4-1-flash-1017`, with
`mistral-small-3-2-24b-instruct` for helpers and memory). Venice calls
these "private" and says it keeps no prompt or answer from them. Its
other models (Claude, GPT, Gemini and more) it calls "anonymized": it
passes the request on without your account, and that provider keeps
what it keeps. Venice's model list says which is which. Venice's word is
a promise, not something harness can check, so a model there is no
`private_model` in harness's sense (one on your own computer).

A seventh preset, `gemini` (the Gemini API), is for the desk's voice only for
now (Desk, Speech): a model named on it, or on any section with `api =
gemini`, is refused with the reason.

A setup with a gateway of your own and models from several providers:

```ini
[model]
provider = omnigate              ; for models named without PROVIDER:
url = https://omnigate.example.com
model = claude-sonnet            ; an omnigate route
worker_model = openrouter:deepseek/deepseek-chat
memory_model = anthropic:claude-haiku-4-5

[provider openrouter]            ; a preset needs no section; this one adds a header
header = HTTP-Referer: https://example.org

[provider local]                 ; any other gateway
api = openai                     ; anthropic | openai (gemini: speech only)
url = http://127.0.0.1:11434/v1  ; what comes before /messages or /chat/completions
auth = none                      ; x-api-key | x-goog-api-key | bearer | none
```

A model value is `PROVIDER:MODEL`, or a model of `[model] provider`:
`model`, `worker_model`, `memory_model` and an agent definition's `model`
(its runs in conversations, its tasks, its delegated runs and a workflow's
agent steps). The part before the first `:` names a provider only when
one has that name, so `llama3.1:8b` is a model of the default provider and
`local:llama3.1:8b` is model `llama3.1:8b` at `local`.

A section with a preset's name changes only the fields it sets; any other
name is a new provider and needs `api` and `url`. A section takes `api`,
`url`, `auth` (default `x-api-key` for `anthropic`, `bearer` for
`openai`, `x-goog-api-key` for `gemini`), `key` (the secret's name; default the provider's name), `cache
= on|off` (default on for `anthropic`, off for `openai`), `files =
images, pdf | images | pdf | none` (the PDFs and images `read_file` may
send it; default both for `anthropic`, images for `openai`: see
[Documents](documents.md)) and `header =
Name: value` (up to 8; not `Authorization`, `x-api-key`, `x-goog-api-key`, `Host`,
`Connection`, `Content-Length`, `Content-Type`, `Transfer-Encoding` or
`anthropic-version`). `auth = bearer` with `api = anthropic` is for
Anthropic-compatible gateways that take a bearer token. The `openai`
preset sends `max_completion_tokens`, the others `max_tokens`
(`[model] max_tokens`, default 32000: the most one reply may be, so a long
file fits in one `write_file`).

Keys are stored like every secret: `harness secret add openrouter`. They
are masked in all output and never logged. A provider whose key is not
stored refuses its calls with one line naming the secret to add, and
commands say so at start. `/status` lists each provider in use, its format
and whether its key is stored; `harness secret list` lists their keys.

Errors read the same for every provider and name it (omnigate's as
before): 401 or 403, the provider refused the key (and which secret holds
it); 402, its credits or budget are used up (a task pauses); 408, 429,
500, 502, 503, 504 and 529 are asked again, up to 5 times, after 1, 2, 4,
8 and 16 s (a little more at random; a Retry-After is waited instead, at
most 60 s), within the turn's time, and so is a connection that failed
before anything was sent; a call cut off after it was sent (a timeout) is
never sent again, as the provider may bill it twice; 400 or 413 drops the
turn, except one that says the request is too long for the model, which
makes room and is sent once more (see Conversations, Limits); other
statuses are upstream errors. omnigate keeps its budgets; for the
others the budget is their own (their dashboard and their 402s), and the
token caps per helper and per turn apply as before. Model lines in the log
carry `provider` with their token counts; for OpenAI-format providers
`input_tokens` counts the input not read from the cache, as for Anthropic.

Logging in with a Claude Free, Pro or Max subscription is not supported:
Anthropic's terms reserve subscription (OAuth) credentials for its own
apps and forbid third-party apps from using them. Use an API key, or a
bearer token a gateway issues. Not yet: OpenAI's Responses API, AWS
Bedrock and Google Vertex sign-in, streaming, images you send the model
directly (a photo you send in Telegram is saved and read with
`read_file`: see [Documents](documents.md)).

## Private conversations

`/private on` keeps a conversation out of memory and keeps only sizes and
hashes of it in the log; its words still go to the model's provider. With
`private_model` they go to a model you name, and to no other:

```ini
[model]
private_model = local:llama3.1:8b   ; PROVIDER:MODEL; unset: the same models as elsewhere
```

While a conversation is private, every model call of a run in it is made
to `private_model`: the turns of your messages, the helpers they delegate
to (`strong` ones and ones whose definition names a model too), the
summary made when the conversation grows long, and the briefs, tasks,
triggers' `do` runs and workflow steps that report there. A trigger's
`check` reads its events, nothing of the conversation, and stays on
`check_model` (else `worker_model`). When the private model's provider
can't be reached or refuses, the turn ends with that provider's error; no
other model is tried (a brief then lists its new items unwritten). A 404
from it names the setting to change. The switch applies from the next
message: a turn already running finishes on the model it started with,
and a message that was waiting in the queue when `/private off` came is
still answered as private.

After `/private off` the turns said while it was on are left out of what
the other models are sent, with one line in their place: "(a private part
of this conversation is left out here)". They are sent again, whole, when
the conversation is private again. This holds for the turns
`private_model` answered, also if the setting is cleared later. Private
turns from before the setting existed were answered by the usual model
and stay in what it is sent.

The provider's name is required (`private_model = llama3.1:8b` is refused
when the file is read), so a mistyped name is never read as a model of the
default provider. harness does not check where the provider runs: a
machine at home, or a provider you have an agreement with, is yours to
judge. The model is sent the same tools as any other; one that can't call
tools answers in text only. `harness config set model.private_model
local:llama3.1:8b` sets it and `harness config set model.private_model ""`
clears it, at the next `/reload`. In the desk app, "Provider and key…"
has a Private model part for a server of your own that takes no key (it
writes `[provider local]` and `private_model = local:MODEL`); a provider
that takes a key is set in config.ini.

**Other runs on it too.** `private_for` names the runs besides private
conversations whose turns go to `private_model`, and to no other model:

```ini
[model]
private_model = local:llama3.1:8b
private_for = private, unattended, members   ; default: private
```

`unattended` is the runs of schedules, triggers, workflows and harness's
own jobs (and the writing of briefs, a trigger's `check` and the trips'
reading of travel mail; `outside` sends those last two there too, as
both read outside text), `members` household members' messages, `rooms`
speech in a room of the house, `owner` every run you start, `outside` the
rest of a turn from its first step after outside text (a page, a mail, a
file from elsewhere) or any text you did not type (a file read, a
command's output, a household list) is in what the model reads; a
helper that reads such text moves on its own. Private conversations
always go there. A summary of turns the private model answered is made
by it too, never by `memory_model`; if `private_model` is cleared later,
those turns are left out of the summary. A `private_for` without
`private_model` is refused when the file is read.

A job given to an outside worker program (`[worker NAME]`: Claude Code,
Codex, Gemini CLI …) is not routed: the program calls its own models with
its own settings, and neither `private_model` nor `hide` reaches it.

**Values kept from the other models.** `hide` lists values (names,
addresses) that are replaced by `[hidden-1]`, `[hidden-2]` … in every call
to a model other than `private_model`, and put back in the answer you
read and in what goes to you or is asked of you every time (`send`,
`ask_owner`, and `mail_send` of the mail server `/setup mail` writes,
`[mail]`). A command, a search, a page, a file or another server's tool,
whatever its name (another server's `mail_send` too), gets the label as
it is, so the model can't
change the value into another form and read it back (`echo [hidden-1] |
rev`);
`hide_people = on` does the same with the people file's names, mail
addresses and phone numbers (`[name-N]`, `[mail-N]`, `[phone-N]`):

```ini
[model]
hide = Jan Kowalski, ul. Polna 5   ; comma separated, each 3 bytes or more, at most 64
hide_people = on
```

A value is found as a whole word, in any case. It is string matching: a
value written another way (a nickname, a misspelling) goes as written.
While anything is hidden, a picture or PDF a tool read goes to those
models as its text only.

Not moved by it: voice notes are still transcribed by `[voice] provider`,
and replies read aloud on the desk still go to `[desk] speak`'s provider.
`/private on` names both when they are set, and without `private_model`
it names the provider the words still go to. Tools are unchanged: what the
agent fetches, sends or passes to an MCP server from a private
conversation goes where the gate lets it. Home Assistant's voice keeps its
own model.

## Settings of before: `[route]`

The router (`[route]` places and rules) is gone. What it kept on your own
model is carried over at the first start (or `/reload`) that finds an old
`[route]` section, before any run:

- its first `own` place becomes `private_model` (unless one is set);
- each rule set to `own` (`unattended`, `member`, `room`, `owner`,
  `outside`) becomes a word of `private_for`; when the first place
  written was `own`, so does each rule left on `listed` (the default:
  the places in order, so those runs went to the own place first). A rule
  set to `hosted` does not;
- its `hide` values become `[model] hide`, and `hide_people` moves to
  `[model]`.

config.ini is written once: the new lines under `[model]`, and the
`[route]` lines kept below as comments, under a line that says when they
were carried over. You are told in main what moved. If config.ini can't be
written, harness reads `[route]` that way at every start until it can. A
`[route]` with neither an own place nor hidden values is left as it is and
named as no longer used. `harness audit`'s section "Where model calls go"
names `[model] model`, the definitions' models and `private_model`.
