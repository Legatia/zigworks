# lantern

A local network's node: phones that join its Wi-Fi open its page, and text
and call each other through it, with no internet, no SIM and nothing to
install. The first step of the
[telecom robot](https://github.com/Legatia/zigworks/blob/telecom-robot-proposal/docs/superpowers/specs/2026-12-22-telecom-robot-proposal.md).

```
phone ──Wi-Fi──┐                          texts, who is here, who is OK
phone ──Wi-Fi──┼── lantern (a Raspberry Pi)
phone ──Wi-Fi──┘
   └───────────── calls go from phone to phone, over the same Wi-Fi
```

One binary of about half a megabyte, Zig's standard library only.

**State: 0.1.0-dev, an experiment.** What was run is under
[What was run](#what-was-run). No real phone has joined it yet.

## What it does

- **Join** with a name. The phone keeps a secret and is known again later.
- **Texts** to everyone or to one person, kept for who is out of reach. A
  text written while the network is out of reach waits on the phone and goes
  once, when it is back. Is it another node by then, or one set up anew, the
  phone asks who should get it: the same number may be somebody else there. It
  asks as well when the phone has become somebody else meanwhile. All tabs of
  a browser share one list of what waits.
- **"Are you OK?"** to everyone, with "I'm OK" and "I need help" to tap. A
  call for help comes first in everyone's list and stays, over a restart
  too, until its own person changes it (one exception is under the limits).
  Tapped while the network is out of reach, it goes out when that is back, and
  the page says so meanwhile. At a node set up anew it goes out if the same
  name is given within ten minutes, and the page says until when ("ann" counts
  as "Ann", and so does the "Ann 2" that the node makes of a second one). It
  never goes out under another name: then the page asks for a new tap. A link
  that makes the phone somebody else says first whose call for help waits; a
  "Yes" ends that call, in every tab. An "I'm OK" that was tapped before the
  last question to everyone doesn't count as an answer to it, and one that
  was tapped before the node's last start answers no question from before it:
  nobody can tell which came first.
- **Calls** between two phones whose page is open. The sound goes straight
  from phone to phone; the node only carries the first steps.
- In English and Polish, bright and dark.

## On a Raspberry Pi

Raspberry Pi OS 12 or later. From a computer with Zig 0.17.1:

```
zig build -Dtarget=aarch64-linux-musl -Doptimize=ReleaseSafe -Dstrip=true --prefix zig-out/pi
scp zig-out/pi/bin/lantern scripts/pi-wifi.sh PI:
```

On the Pi, from a folder that isn't under `/home` (its service can't read
there):

```
sudo install -d /opt/lantern && sudo install -m 755 lantern pi-wifi.sh /opt/lantern/
sudo /opt/lantern/pi-wifi.sh up        # its own Wi-Fi, the page, the firewall's rules
sudo /opt/lantern/pi-wifi.sh status
sudo /opt/lantern/pi-wifi.sh down
```

`up` prints the Wi-Fi's name and password (`--ssid`, `--password` choose
them). A Pi that is on a Wi-Fi itself stays on it. Its one radio then serves
both on one channel, and `up` says so when that channel is one it may not
use, and what `--move-band` does about it. Nothing outlives a restart of the
Pi but the people and texts in `/var/lib/lantern`. Those who join reach the
node and each other: not the Pi's other services, its network or the internet.

A router with one name on both bands may push the Pi off the 2.4 GHz one now
and then (seen here once, reason 12): the Pi's own connection was then gone
for 45 s. The node's Wi-Fi stays up meanwhile, and a Pi that is on no other
Wi-Fi has none of this.

Then on a phone: join the Wi-Fi, open `http://10.77.0.1`, give a name.
`http://10.77.0.1/sign` is a page to print and hang up.

**For calls, `https://10.77.0.1`.** A browser gives a page the microphone
only over https, and this certificate is one the node made itself, so the
phone warns once. On one's own network, with one's own robot, that can be
passed (Advanced or Details, then continue). It is no habit to teach anyone:
before strangers use it, each node needs a real certificate for a name of
its own, fetched while the internet is up.

## What it doesn't do

- **Ring a phone that is asleep.** The page has to be open. "Keep the screen
  on" is there for that, and costs battery.
- **Reach far.** It is Wi-Fi: a house, a floor, a yard.
- **Encrypt texts on the plain page.** They are as safe as the Wi-Fi's
  password. On the https page they are encrypted up to the node, and the node
  can read them. It sends them on to each reader's page as that page is: a
  text to everyone goes over the air in the clear as soon as one of them is on
  the plain page. Where that must not be, `serve --plain link` (on the Pi:
  `pi-wifi.sh up --secure-only`) leaves the plain page nothing but the way to
  the https one. A plain page that is open already leads there too, and takes
  along a call for help that hasn't gone out. The link it leads with has the
  phone's secret in it, and the browser's history keeps that: after "Yes, that's
  me" it opens nothing any more, after a "No" it still does. Every phone then meets the warning,
  to text as well. Calls are encrypted between the two phones (WebRTC).
- **Prove that it is the node.** No phone can check a certificate the node
  made itself. So https protects from who listens, not from a guest who gets
  in between and shows one of their own.
- **Prove who is who.** A name is what somebody typed. Two that look the same
  are told apart ("Marek 2"), but not when it is letters of another alphabet
  that look the same, or an accent sent apart from its letter.
- **Keep the node from its owner.** Who has the Pi has the texts.
- **112.** It is no way to an emergency service.

**Recorded today, read later.** Radio can be recorded and kept until a
quantum computer opens it. So the https page takes its keys from X25519 and
ML-KEM-768 together (X25519MLKEM768, RFC 10024) with every browser that offers
that: Chrome from 131, Firefox from 132 and on Android from 145, iPhones from
iOS 26. Others get in with X25519 alone. `https://ADDRESS/api/about` says which
of the two a phone has, under `keys`. This covers what goes between that phone and
the node: its texts, the names and how a call is set up. The plain page has
none of it, and who starts there has a secret that went over the air, so the
https page changes it for a new one, and the old one opens nothing any more
(but who overheard it could read along until then, or be the first to change
it). When the node can't write the new one down, its disk full, the old one
stays in use, and the page says so. The sound of a call has the keys the two browsers make: post-quantum
between two Chromes (seen in the packets, 159), not yet on a released iPhone
or from Firefox.

Its https is a small TLS 1.3 server of ours (`src/tls.zig`) that nobody else
has reviewed: good for a try on one's own network.

Limits: 250 people (who is gone for longest makes room), 2,000 texts of up
to 1,000 bytes (the oldest go first). So one guest who writes without a pause
has pushed out all the others' kept texts after about 8 minutes; a phone whose
page stays open still shows those it had. Someone who called for help and is
gone makes room only when nobody else can and more than half of the room is
such calls. Then the one who called last goes first, at the address with the
most such calls: so a call is lost only by those who called after others had.
After a restart the node doesn't know which address a call came from, so in a
full room two calls made since from one address go before those it kept.
From one address: 8 names, 24 connections at a time, 40 posts at once and then
4 a second (a call for help goes out all the same), 128 steps of calls in 45 s,
120 https connections at once and then 20 a second. Plain ones have no limit a
second, only that of 24 at a time.
One name rings a phone five times a minute at most, and not for a minute after
being declined.
"Are you OK?" takes back the answers that were given, and asked again within a
minute it is the same question still. An address is what the Wi-Fi gives a
phone, so this keeps one phone from taking all the room by accident or by a
simple trick; one that keeps changing its address still can, and so can one
that jams the radio. The service may use 400 MB
where the kernel counts memory, and 1 GB of data where it doesn't (Raspberry
Pi OS).

## What was run

- `zig build test`: the unit tests (more than 20,000 broken requests among
  them) and `scripts/smoke.sh` (23 checks with curl), on Windows and Linux.
- `node scripts/two-phones.mjs zig-out/bin/lantern`: 144 checks with separate
  sessions of a real Chrome, calls with sound in both directions among them
  (Chrome's test tone as the microphone), losing the node and finding it
  again, and finding another in its place. On Windows, 2026-12-23.
- Firefox 162 with Firefox, on Windows: joining, a text, a call with sound in
  both directions, and post-quantum keys for the page. 2026-12-22, by hand.
- 46 of these checks against the node on a Raspberry Pi 4, through a tunnel,
  the calls set up by the Pi: all but the ones that lose the node or change it.
  2026-12-23.
- On that Pi, with its own Wi-Fi beside the one it was on: 100 phones played
  by a program on the Pi itself, so not over the air, 20 texts to all: 2,000 of 2,000 seen, half of them within
  0.06 s and 95 % within 0.12 s, the node at 25 MB.
- On that Pi, over real connections: 33,000 broken requests in 20 s; 200
  connections that ask for 2,000 long texts and never read (83 MB, let go
  after a minute); one address that wants everything.
- On that Pi, one address that opens https connections as fast as it can for
  11 s: without the limit 640 a second, which kept 1.7 of the Pi's 4 cores
  busy; with it 9 a second, and 0.08 of a core. The others waited no longer
  either way. That was with 60 at once and then 4 a second.
- On a Mac, with a program that opened eight https connections a second from the
  same address: Chrome didn't get in then. So the limit is five times as high
  now, and with that it gets in at 15 a second too. It hasn't run on a Pi yet.
- The firewall's rules, on that Pi in a network of their own: a guest reaches
  the node's page and its names and no other service of the Pi by any of its
  addresses, and the network the Pi is on doesn't reach the node.
- Reviewed four times by someone who hadn't seen it written, on a Mac too;
  what they found is fixed, with a test where one can show it, or is said
  above.

**Not run:** a real phone, iPhone or Android; a real microphone; how far it
reaches and how many calls one Pi's Wi-Fi carries; a day on a battery.

## Layout

```
src/node.zig      people, texts, "are you OK", a call's first steps; no network
src/web.zig       the pages and the calls the phones make
src/store.zig     what outlives a restart
src/tls.zig       https (a copy of keygate's tests' server, with a kept certificate)
src/sock.zig      sockets with time limits (a copy of harness's)
src/httpguard.zig what broken requests may not do (a copy of harness's)
src/page/         the page: index.html, style.css, app.js, words.js (EN, PL)
scripts/          pi-wifi.sh, smoke.sh, two-phones.mjs
```
