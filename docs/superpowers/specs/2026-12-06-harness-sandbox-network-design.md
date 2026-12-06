# harness: a sandbox's network by host, and what else runs in one

Started 2026-12-06 as one build job on `build/sandbox2`, part of the
owner's "close all the gaps". Each choice made without asking is a
**Call**: what, why, and what it costs if wrong.

Read first: `harness/src/sandbox.zig` (bubblewrap, sandbox-exec,
AppContainer), `environments.zig`, `core.zig` (workers:
`startWorkerProgram`, `serveWorker`; `/env check`), `agent.zig` (the
shell tool's sandbox call), `mcp.zig` (`Server.start`), `main.zig`
(`harness mcp list`), `tools.zig` (`download`: yt-dlp and gallery-dl),
`connectors.zig`, `mcpserve.zig`, and the README's Environments, Workers,
MCP, Media and Limits.

## The gaps

1. A sandbox's network is all or nothing (`network = off | on`).
2. On macOS (and Windows) a sandboxed worker gets no MCP server from
   harness: the profile refuses this machine's addresses, so it loses
   `ask`, `note` and the owner's servers.
3. MCP servers, yt-dlp and gallery-dl run as the owner, outside any
   sandbox.
4. The macOS path of a sandboxed worker was "written and not run".
5. Windows: Node programs do not start in an AppContainer; gaps 1 to 3
   need a Windows plan.

The owner decided that locally installed agents need not be isolated by
default: `[worker] sandbox` stays off unless written.

## 1. `network = hosts`

```ini
[api]
kind = sandbox
network = hosts
hosts = api.example.com, *.example.org, git.example.net:8443
```

The box has no network of its own. Outside it, harness runs a small
forward proxy for that one sandboxed process (a **door**). The box's
programs are told about it in the variables every HTTP client reads
(`HTTP_PROXY`, `HTTPS_PROXY`, lower case too, `NO_PROXY=127.0.0.1`, where harness's own proxy is,
and `NODE_USE_ENV_PROXY=1` for Node's own fetch). The door:

- takes `CONNECT host:port` (https and anything else in a tunnel) and
  plain http requests in absolute form (`GET http://host/path`);
- allows a host the list names, connects, and passes bytes both ways;
- refuses any other with `403` and the reason in words: "harness: x.com
  is not in the hosts of environment api (environments.ini)";
- writes one log line per connection: `kind env`, `event connect`, the
  environment, the run that made it, host, port, allowed or not and why.

A program that ignores the proxy variables connects nowhere: the box
has no route out (fail closed).

- **Call: one door per sandboxed process, not one proxy for all.** Why:
  the door a connection came through says which run made it, with no
  password in a proxy URL (many clients drop or log those), and a box can
  reach only its own door. Cost if wrong: one listening socket and one
  thread per sandboxed command with `network = hosts`, for as long as it
  runs.
- **Call: how the box reaches its door.** macOS: the door listens on
  127.0.0.1 at a free port and the profile allows that one port of this
  machine (`(allow network-outbound (remote ip "localhost:PORT"))`, tried
  on this Mac before building). Linux: the box has its own network
  namespace, so the door listens on a unix socket outside, bound into the
  box, and a small relay inside (harness's own program, bound read-only,
  `harness net-relay`) listens on 127.0.0.1:3128 in the box and passes
  each connection to that socket; the command is the relay's child, and
  the relay ends with it. Why: bubblewrap shares no part of the host's
  network short of all of it; a unix socket is a file and is given like
  one. Cost if wrong: a process inside the box that kills the relay loses
  the network (it fails closed); port 3128 inside the box is taken.
- **Call: what a host entry means.** `name` is that name; `*.name` every
  name below it, not `name` itself; an IP address that address. Without
  `:port` an entry allows ports 443 and 80; with one, that port only. A
  bare `*` is refused: `network = on` says that. Names are matched
  without case and without a final dot. Cost if wrong: the owner writes
  both `example.org` and `*.example.org`.
- **Call: the addresses a listed name may lead to.** The door resolves the
  name itself and refuses loopback, unspecified, link-local (169.254/16,
  the cloud metadata address among them; fe80::/10) and multicast
  addresses, whatever the name. Addresses on the local network are
  allowed when the owner listed the name (a NAS). Why: a listed name that
  resolves to this machine would reach harness's own ports. Cost if
  wrong: a host the owner runs on this machine can't be listed; a listed
  name re-pointed at a LAN machine is reached.
- **Call: plain http is one request per connection.** The door sends the
  request line in origin form with `Connection: close` and then passes
  bytes; a second request on the same connection goes to the same host
  it was decided for. Cost if wrong: slower plain-http clients; none can
  reach a second host.
- **Call: `network = hosts` needs `hosts =`, and `hosts =` needs `network
  = hosts`.** Both are reading errors with the reason. `/env check`'s
  "outside" probe expects no for it (example.com is not on a list, and
  the probe's curl gets the door's 403).
- `describe` says "hosts api.example.com, *.example.org" in questions
  and in `/envs`.

## 2. A sandboxed worker keeps `ask` and `note`

- **Call: the box may reach harness's own proxy port.** On macOS the
  worker's profile allows 127.0.0.1 at `[proxy] listen`'s port, besides its
  door; on Linux with `network = on` it reaches it already (the host's
  network), and with `network = hosts` the relay also passes 127.0.0.1:PORT
  in the box to a second unix socket the door forwards to that port. The
  bearer token made for the attempt is what lets it in, as for a worker
  outside a sandbox. Why: the same path as gap 1, no new listener. Cost if
  wrong: a sandboxed worker can open connections to that one port (it
  learns nothing without a token).
- A worker's environment may be `network = hosts` (its model's API on
  the list); `network = off` still refuses to start it.
- Found while reading: the data folder was not refused inside a `read =`
  folder for a worker's sandbox, because the sandbox found the data folder
  only from an environment's folder (`state/env/NAME`), and a worker's is
  `state/workers/NAME`. The request now names the data folder.

## 3. MCP servers and the media programs

```ini
; mcp.ini
[weather]
command = /opt/weather-mcp/server
secret = WEATHER_KEY:weather
environment = weatherbox     ; environments.ini: kind = sandbox, network = hosts
```

- **Call: the key is `environment =`.** `env =` is taken (a program's
  plain variables). It names a sandbox in environments.ini; a remote, a
  name that isn't there and `host` are refused when mcp.ini is read
  against environments.ini (the server is not started; `/status` says
  why). A server at a url refuses the key when mcp.ini is read: harness
  makes its requests itself, there is no program to put in a box.
- **Call: what a server in a sandbox sees.** Its own folder
  (`state/mcp/NAME`) read-write as the sandbox's workspace, whatever the
  environment's `workspace` says (a server never sees the agent's
  workspace); its home is `state/mcp/NAME/home`, not the owner's; the
  environment's `network`, `hosts` and `read`; its secrets and `env =`
  lines. Its door's log lines name the run `mcp NAME`. Cost if wrong: a
  server that keeps its settings in the owner's home finds none (an
  `npx` server downloads its package again into its own home, which needs
  `registry.npmjs.org` on the list and may not fit the 20 s start the first
  time).
- Where no sandbox can be made, such a server is not started, never run
  outside instead; `/status` says why.
- **Call: servers from the connectors directory get no environment.**
  Every entry of `connectors.ini` is a server at a url: harness calls it
  over https itself and no program of the service's runs on this machine,
  so there is nothing to put in a sandbox. The owner's own programs
  (mailmcp, calmcp, callmcp, smsmcp and the rest) keep running as today
  until their section names an environment. Cost if wrong: none for url
  servers; an owner who wants a program boxed writes one line.
- **Call: yt-dlp and gallery-dl run in a sandbox by default** (`[media]
  sandbox = on`, the default; `off` runs them as before). The box: the
  media folder read-write as its workspace, a home of its own
  (`state/media/home`), the folders of yt-dlp, gallery-dl and ffmpeg (as
  found and as their links resolve, and the folder above that, where
  Homebrew and pip keep the rest of a program) and the cookies file
  read-only. Network: any outside host through a door (`hosts = *`,
  allowed only here), so every connection is logged with the run, and
  this machine, link-local addresses and, unlike a listed name, the local
  network are refused. Why: these programs fetch from whatever servers a
  platform names, which no list can foresee; what they should never reach
  is this machine, the LAN, the owner's files and secrets. Cost if wrong:
  a yt-dlp installed into the owner's home with its Python elsewhere does
  not start (the answer says so, and `sandbox = off` is the way back); a
  video on a LAN server is not fetched.
- **Call: with `cookies_from_browser` they run outside the sandbox**, as
  before: they must read the browser's cookie store and, on macOS, the
  Keychain, which the sandbox refuses. `harness doctor` says so. Where no
  sandbox can be made here (Linux without bubblewrap) they also run as
  before, and doctor says that. Why: a download is the owner asking for
  one file, and refusing it outright on such machines breaks what works
  today. Cost if wrong: on those machines the programs keep the owner's
  reach.

## 4. The macOS path of a sandboxed worker

Run on this Mac: the unit tests of sandboxed workers (the stand-in
worker, `harness-fake --acp`) and, with this build, its `ask` and `note`
through harness's proxy from inside the sandbox, and `harness worker
check` from the command line in a temporary data folder. Results are in
the ledger entry and the README sentence.

## For the Windows session

What is built here is macOS and Linux. On Windows a sandbox with
`network = hosts` is refused with "network = hosts is not built on
Windows yet" (never run with the whole network), an MCP server or a
media program whose environment would need it is not started, and
`[media] sandbox = on` runs the programs as before on Windows (doctor
says so). The parts below are what remains.

**Node in an AppContainer.** Node (libuv's `uv_fs_realpath`, and its
module loader's `realpathSync`) opens each folder from the drive's root
up; an AppContainer may not open a drive's root (`C:\`), so `node` fails
before it runs any code. The sandbox's own drive letters (`W:\`) do not
help: the program's own folder (`read = D:\tools`) is on a real drive.
Proposal, in order of preference:

1. *A local user per worker, through the Secondary Logon service harness
   already uses (`CreateProcessWithLogonW`, the `runas` path in
   proc.zig).* `harness worker setup NAME` (run once, as administrator)
   makes a local standard user `harness-w-NAME` with a random password
   kept in the Credential Manager, denies it logon rights other than batch
   (`SeDenyInteractiveLogonRight`, `SeDenyRemoteInteractiveLogonRight`),
   and gives it access only to `state/workers/NAME` and the job's copy
   (ACEs, as `applyGrants` does for an AppContainer SID). The worker then
   runs as that user, not in an AppContainer: Node can read drive roots
   (users can), and the owner's profile, the data folder and the
   Credential Manager are another user's, closed by Windows' own ACLs.
   Its job object and the logon session end everything it started.
   Network for it is the machine's (Windows Filtering Platform rules per
   user SID would limit it, a second step). Cost: an administrator step
   once per worker; a user account per worker on the machine.
2. *A Node launcher that skips realpath* (`--preserve-symlinks`,
   `--preserve-symlinks-main`): not tried here; likely not enough, since
   libuv's own realpath and Node's start-up still resolve paths from the
   root.
3. *Give the AppContainer list access to the drive root* (`icacls C:\
   /grant *S-1-15-2-…:(RD)` for the container's SID): works, needs an
   administrator, and changes the system drive's ACL; not proposed.

**Gap 1 on Windows (`network = hosts`).** An AppContainer without the
`internetClient` capability has no network, and loopback is closed to it
unless a loopback exemption names it (`NetworkIsolationSetAppContainerConfig`,
or `CheckNetIsolation LoopbackExempt -a -p=SID`, which needs an
administrator once per container). Two ways:

- *A loopback exemption per sandbox* (made at `harness env check` or the
  first command, as administrator, or by `harness env setup NAME`): the
  door listens on 127.0.0.1 at a free port, as on macOS, and the box gets
  no `internetClient`. The exemption opens all of loopback to the
  container, not one port, so the door must then also refuse connections
  that do not come from its own child (check the peer's PID with
  `GetExtendedTcpTable` and that it is in the job) and harness's other
  ports need their tokens, as they have.
- *A named pipe per door, as Linux's unix socket* (`\\.\pipe\harness-door-RANDOM`,
  with an ACE for the container's SID): an AppContainer may open a pipe
  it is given access to, with no administrator step. Programs speak TCP
  to a proxy, so a relay inside is needed as on Linux (`harness net-relay`
  started inside the container, listening on 127.0.0.1:3128, passing each
  connection to the pipe). Whether a container may connect to a listener
  of its own on loopback without an exemption is not known here: Microsoft
  documents loopback within one app package as allowed for packaged apps;
  for a container made with `CreateAppContainerProfile` it needs a try.
  If it works, this route needs no administrator at all.

Recommended: try the named pipe and relay first (no administrator); if a
container can't reach its own loopback listener, the loopback exemption,
made by one administrator step per environment, with the door's peer
check. The proxy code (`netproxy.zig`:
the door, host matching, the address policy, the log line, the relay) is
the same; the Windows parts are the pipe (or the exemption and the peer
check), the relay's start inside the container, and leaving out the
`internetClient` capability for `network = hosts`.

**Gap 2 on Windows.** With the loopback exemption above, a sandboxed
worker reaches harness's proxy at 127.0.0.1 with its token, as on macOS;
`serveWorker` then serves it on Windows too (today it gives `[]` there).
For a worker run as its own user (Node, above) loopback is open as for
any user.

**Gap 3 on Windows.** `environment =` on an MCP server and the media
sandbox use `sandbox.spawnChild` as on macOS and Linux; on Windows they
work as soon as gap 1 does for `network = hosts`, and today for
`network = off | on` environments (`spawnChild` already runs an
AppContainer). A Node-based MCP server (most `npx` servers) has the Node
problem above, so on Windows such a server should run as its own user
like a Node worker. yt-dlp's Windows build is a PyInstaller program that
unpacks into `%TEMP%`: the box's own TEMP is set, so it should start; not
tried.
