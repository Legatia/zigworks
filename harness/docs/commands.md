# Commands

`/stop [NAME]`, `/new`, `/status`, `/brief [NAME]`, `/topics`, `/topic add|rm`, `/tasks`,
`/task add|rm|resume`, `/memory`, `/memory ID` (one item whole), `/memory ID matter TITLE|none`,
`/memory review`, `/memory proposals`, `/memory accept N|all`, `/memory drop N|all` (the agent goes over its memory and you decide what it proposes: [Memory](memory.md)), `/remember`,
`/correct ID TEXT` (a memory says TEXT from now on), `/lesson TEXT` (how you want the agent to work: [Memory](memory.md)),
`/record` (the agent's record as harness counted it: [What the agent has earned](conversations.md#what-the-agent-has-earned-and-how-sure-it-is-experimental)),
`/order`, `/order status` (the agent goes over what is open and reports: [Putting things in order](conversations.md#putting-things-in-order-experimental)),
`/promises`, `/promise drop ID` (what the agent said it would do later: [The agent's promises](conversations.md#the-agents-promises-experimental)),
`/principles`, `/principle TEXT`, `/principle rm N` (what you stand for: [Your principles](conversations.md#your-principles)) and `/objections`, `/objection ID right|wrong`
(what the agent objected to, where you switched that on: [Talking back](conversations.md#talking-back-opt-in-experimental)),
`/forget`, `/private on|off`, `/skills`, `/skill rm`, `/logins`,
`/folders`, `/access WHO`, `/snapshots [FOLDER]`, `/snapshot FOLDER
[LABEL]`, `/changes FOLDER ID`, `/restore FOLDER ID`, `/undo [RUN]`, `/envs`, `/env
check|rm NAME`, `/quiet [on|off|HH:MM-HH:MM]`, `/say here TEXT`, `/dryrun on|off`,
`/live DESK APP [MINUTES] [dry]`, `/live stop`, `/live go` (a live session on a desktop, started at this computer: [Live sessions](desktop.md#live-sessions-experimental-macos)),
`/reload`, `/conversations`, `/conversation new|rename|rm|add`,
`/session [N]`, `/receipt [N]`, `/history WORDS`, `/people`, `/person NAME`, `/list [NAME]
[add|rm|clear|every]`, `/deliveries [rm NUMBER]`, `/cases`, `/case N|new …`, `/upkeep [add|done|rm]`,
`/away [on|until DAY|off|lights NAME…]`, `/trips`, `/inbox`, `/answer ID TEXT`, `/grants`, `/grant rm N`,
`/agents`, `/reach [NAME]`, `/connect NAME`, `/agent [NAME]`, `/agent show|rm NAME`, `/ask NAME text`,
`/changes`, `/change N`, `/change undo N` (what the agent changed about its own setup: [Self-change](self-change.md)),
`/standing` (what it may change without asking, from `standing.ini`, and today's counts),
`/goals`, `/goal NAME`, `/goal add|rm|pause|resume|run` (what you want reached over days: [Goals](self-change.md#goals)),
`/deep on|off`, `/deep QUESTION` (deep research: [Deep research](research.md)),
`/owntools`, `/owntool NAME`, `/owntool rm NAME` (the tools the agent wrote),
`/triggers`, `/trigger NAME`, `/trigger add|rm|pause|resume|run|test`,
`/apps`, `/app approve|rm|versions NAME`, `/app fork NAME NEW`, `/app revert NAME N`, `/workflows`, `/workflow NAME|NAME#N`,
`/workflow start|stop|resume|rm`, `/members`, `/member add|rm NAME`,
`/setup [home|car|calendar|mail|routines|upkeep|butler|topics|escalate]`, `/med add|rm|tell`, `/meds`,
`/bedtime [HH:MM|off]`, `/evening [HH:MM|off|now]`, `/persona [NAME|name|address|language|write|reset]`,
`/overview`, `/matters`, `/focus WORDS`, `/card`, `/work`, `/help`. `/new`, `/private`, `/agent`, `/focus`, `/card` and `/work`
act on the conversation they are sent in; `/stop` and `/dryrun` on
everything. Household members have `/help`, `/list`
and `/join CODE`; any other command of theirs is answered with a no.
A command's word may have capitals (`/Help`). `/goals`, `/tasks`,
`/triggers` and `/workflows` with something after them do what `/goal`,
`/task`, `/trigger` and `/workflow` do.

CLI: `init [--butler] [--provider NAME]`, `config set|get`, `secret add|rm|list`, `login add|list|rm`, `pair`, `run`, `chat`, `acp`, `brief [NAME]`,
`task run NAME`, `trigger list|test|run|add`, `goal list|run`, `workflow list|check|start|stop`,
`memory [list|forget ID|correct ID TEXT|lesson TEXT]`, `people list|show`,
`snapshot list|take|changes|restore`, `undo RUN`, `env list|check|rm|key`, `research "QUESTION" [--minutes N] [--pages N]`,
`agent list|show|rm`, `changes`, `tool list|show|rm`, `mcp list|login|logout|add|import`, `connect [NAME]`, `disconnect NAME`, `log verify|tail|runs|session|search`, `receipt N|verify|key`, `case N record|verify`, `inbox [--json]`,
`app list|approve|rm|fork|versions|revert`, `import hermes`, `setup export|import`, `skill add|list|show|update|rm`, `avatar check NAME`,
`stop`, `open`, `autostart on|off`, `health`, `doctor`, `report`, `ocr FILE`, `version`. `--home DIR` may come anywhere on
the line; arguments a command does not take are refused. `health` exits 0
only while `harness run` holds the folder and has ticked in the last 90 s;
`doctor` exits 0 when every piece works (Home butler).
