# The telecom robot (proposal)

2026-12-22, last changed 2026-12-23, from the Windows session, for the Mac
session to read. **For gweyn.si:** go to
[For the website](#for-the-website). Of all this only the node's program
exists: `lantern/`, on main since
[pull request 68](https://github.com/Legatia/zigworks/pull/68). Post-quantum
keys and the fixes of two more reviews are in
[71](https://github.com/Legatia/zigworks/pull/71), not merged yet. It was tried
on a Raspberry Pi 4 with Chrome and Firefox in place of phones, and with no
real phone yet. The parts side is in the repo: `shopmcp/examples/lantern.json`
(what a first prototype needs) and `lantern-guide.json` (putting it together).

Settled by the owner:

- **It is about telecom first.** Everything else serves that.
- **It is a local network.** The robot is the node between different phones
  when the public network is down.
- **Hardware may be bought for it.** The Raspberry Pi 4 of those two files is
  the bench to start on, and no limit.
- **The household comes first.** An office comes next, where a business needs
  confidential communication.
- **It gets a distance sensor** (2026-12-23), to know the space around it.
  Sensing a room by Wi-Fi was looked at and is out.

Everything below is a proposal.

## In one sentence

A robot that is the network when the public one is gone: phones near it
connect to it, and through it to each other.

**The test for every part:** does it help somebody reach somebody, or know
whether they can? If not, it stays out.

## For the website

The section "Research interest: a telecom robot" on gweyn.si is from the first
draft of this proposal: a robot with its own number that moves messages between
several phone lines. Since then the owner has settled that it is a local
network, and its first part runs. Words to start from:

> **Research interest: a telecom robot**
>
> A robot that is the network when the public one is gone: phones near it
> connect to it, and through it to each other. For a household first. The
> program that does this runs; no robot is built, and nothing here is offered.
>
> **What it would do.** Make a Wi-Fi of its own, with no internet behind it.
> Any phone in reach joins, opens a page and gives a name, with no SIM and no
> app. People text and call each other, ask everyone "Are you OK?", and see who
> needs help first. A message for someone out of reach waits until they are
> back. While some public line is still up, it would share that line too.
>
> **What exists.** lantern, the node's program: one file of about half a
> megabyte that runs on a Raspberry Pi 4 and makes a Wi-Fi of its own there.
> Texts and calls with sound were tried between browsers on a computer. No real
> phone has joined it yet.
>
> **What is open.** Real phones, and how far its Wi-Fi carries them. A day on a
> battery. Two robots that link up. A certificate of its own for each robot, so
> that phones open its page for calls without a warning. Then an office that
> needs its talk kept to itself, which asks for stricter rules and a test by
> someone independent.
>
> *It is a Wi-Fi network and no phone mast: phones have to join it. It does not
> replace emergency services.*

- **Link:** `https://github.com/Legatia/zigworks/tree/main/lantern`. smsmcp and
  callmcp are for the outside lines and come later: they can go from "What
  exists".
- **The Iberian blackout** and its source still fit as the reason why.
- **Pictures** of the real page, with made-up names: from `lantern/`,
  `node scripts/two-phones.mjs zig-out/bin/lantern FOLDER` writes them (the list
  of people, a call, dark and light, English and Polish).
- **Once 71 is merged**, this can be added to "What exists": "Its secure page
  takes post-quantum keys with every browser that offers them, against
  recordings made today and opened later." No more than that: the plain page has
  no such keys, and a text to everyone goes to its readers in the clear. The
  sound of a call has the keys the two browsers make.
- **The 100 phones in lantern's README** were played by a program on the Pi
  itself. They say how many the program can serve, and nothing about the radio.
- **Not to be said yet:** confidential, secure or private of the whole; that it
  works with iPhones or Android phones; how far it reaches; how long a battery
  lasts; a price or a date; that it calls 112.

## What it does

1. **It is the node.** Any phone in reach joins it, with no SIM of ours and
   nothing installed beforehand, and can text and call the others there.
2. **It knows who is there.** A list of the people joined, by the name they
   gave. "Are you OK?" to all of them, and who has answered.
3. **It keeps messages.** For someone who is out of reach now, until they are
   back in reach.
4. **It reaches further than its own Wi-Fi.** Several robots link up, and a
   text goes on by LoRa mesh to nodes a few kilometres away.
5. **It uses a public line while there is one.** When some operator or a
   satellite is still up, it takes that in through its modem and gives it out
   as Wi-Fi. A phone with Wi-Fi Calling then has its own number back. It
   passes SMS and official alerts on to those who joined.
6. **On an ordinary day it is the house's phone.** It has its own number,
   takes messages, rings the one who must know, and connects rooms and
   phones. What is used every day works on the bad day.

**Whom it serves:** the household first, and above all the people the others
worry about. Then an office that needs its talk kept to itself: the same
robot with stricter rules (below).

## How a phone joins

| Way | What a person does | What it carries | Its limits |
|---|---|---|---|
| **Wi-Fi and a page** | joins the robot's Wi-Fi, opens its page, gives a name | texts, pictures, a group for all; calls | the page has to be open: it can't ring a phone that is asleep |
| An app put on before | nothing: it signs in when the robot is near | calls that ring, texts | somebody has to have installed it in time. An ordinary SIP app would do |
| A SIM of ours, over Wi-Fi Calling | nothing: the phone's own dialler | calls and texts | only phones we gave a SIM; an experiment |
| A mobile cell of our own | nothing | calls, texts, data, further than Wi-Fi | only with a licence, and only phones with our SIM. For an office site, if ever. One chip can be such a cell since this month ([ChipCell](https://github.com/whstudio123/ChipCell)), for one phone with a test SIM, with data only, in a shielded lab |

**The first way is the one to build first**: it works with every phone and
with strangers. Two things have to be right in it:

- **Calls need a certificate.** A browser gives a page the microphone only
  over https ([MDN](https://developer.mozilla.org/en-US/docs/Web/API/MediaDevices/getUserMedia)).
  So each robot has a name and a key of its own, and renews its certificate
  while the internet is up. Let's Encrypt's last 90 days today, and
  [45 by 2028](https://letsencrypt.org/2025/12/02/from-90-to-45.html). After
  that, with still no internet, texts go on and calls in the browser stop.
- **A phone that finds no internet may leave the Wi-Fi** or ask whether to
  stay. The robot's sign says so in one line, and its page has to come up by
  itself where the phone allows it. To be tried on real phones, old ones too.

**How far:** a house or an office floor, or a yard. That is Wi-Fi's reach,
and it has to be measured with real phones, since a phone's own transmitter
is the weaker side. More robots reach further. A whole village needs the
LoRa mesh (texts only) or a licensed cell.

## The lines to the outside

The node works with none of these. Each one that is up adds something.

| Line | Hardware | Carries | State |
|---|---|---|---|
| Home internet | what is there | everything | today's harness |
| Mobile, operator A | 4G or 5G modem with a SIM | calls, texts, data | calls over 4G from such a modem in Poland are not tested |
| Mobile, operator B | a second modem and SIM | the same | operators don't all fail alike in a blackout |
| Mesh | LoRa radio, 868 MHz (Meshtastic) | texts of about 200 bytes, a few km at best | needs others with nodes |
| Satellite text | an Iridium-class modem | a few words, anywhere | the last resort, paid by the message |
| Receive only | FM/DAB receiver; a mobile cell scanner | news; which masts are on the air | needs no permit |

- **Own SIMs.** [easyims](https://github.com/cyyself/easyims) gives phones
  with a SIM you issued calls and texts over Wi-Fi, in the phone's own
  dialler. They reach each other only, no real number. It is one author's
  work, tried on iPhone and Xiaomi phones, and it says itself that it is not
  for emergency calls.
- **The scanner.** [NoModem](https://github.com/jonathanmuller/NoModem) lists
  the LTE cells an ESP32-S3 board can hear, with band and strength, and that
  program has no code to transmit. It names the operator only for some cells,
  and its author has proven it on lab cells. It is AGPL-3.0, so it would stay
  a program of its own beside our MIT code. Only its scanner is of use to us.

  **Finding nothing proves nothing.** It hears only parts of the bands from
  1840 to 2690 MHz. The masts that reach furthest send on 700 to 900 MHz,
  which its radio can't tune to, and a full scan takes about 7 minutes. So
  "a mast is on the air" can be shown, and "the network is down" can't. The
  modem of step 4 can list the networks in reach too, on the low bands as
  well, so the scanner is worth adding only if that proves too little.

## In an office: confidential lines

Most of the robot stays the same. One thing turns round. At home a message
should get through by any line. In an office some messages should rather wait
than go out on a line that others can read.

**The rule: a confidential message or call never moves to an open line by
itself.** It waits, and the robot says why. Only a person can send it another
way, one message at a time.

| Line | Who else can read or hear it | Confidential? |
|---|---|---|
| The robot's own network, encrypted | nobody outside | yes, once it is built so |
| Between two sites, through a tunnel of one's own | the internet provider sees that the two sites talk, and when | yes |
| Signal, through smsmcp | nobody between its two ends, and the robot is one of them | texts, yes |
| The mesh, with a key of one's own | nobody reads the text. Anyone near hears that a message was sent and how long it is, and whoever records it can read it later if the key leaks ([Meshtastic](https://meshtastic.org/docs/about/overview/encryption/limitations/)) | short notes only |
| The mesh with its default key | everybody: that key is published | no |
| A phone call, an SMS | the operator | no |

What that asks for, beyond the household's robot:

- **Encrypted calls.** callmcp can't do them today: it speaks plain SIP and
  RTP, and its README says that TLS and SRTP are missing. A confidential call
  needs both, or a tunnel around them.
- **No hosted model.** A model in the cloud reads whatever it is told. An
  office's robot works with a model of its own (the stronger board under
  Parts), or without one. harness's private conversations (`/private on`,
  `[model] private_model`) are the start of that.
- **Nothing kept by default.** No recording and no transcript, unless
  everyone on the call knows. The log says that a call took place, and
  nothing of what was said.
- **An encrypted disk.** harness encrypts nothing itself
  (`harness/docs/privacy.md`), and an office box can be carried off.
- **A quiet screen.** No names or numbers that a visitor could read.
- **The microphone switch matters most here.** A box that listens in a
  meeting room is itself the risk.

What it can't promise: that nobody learns who talked to whom and when; that a
phone with spyware on it is safe; or that a lawful order can be refused. The
word "confidential" should be on nothing we hand out before someone
independent has tested it.

## Recorded today, read later

Radio can be recorded by anyone near, and kept. A quantum computer that breaks
today's key exchanges (X25519 and its kind) doesn't exist yet. When one does,
it opens recordings made now. So the key exchange is what has to change early,
and only where something confidential goes over the air. Ciphers with a shared
key (AES-256, ChaCha20) are not broken by it.

| Line | Post-quantum today? |
|---|---|
| The node's https page: names, texts, how a call is set up | Built, in lantern (pull request 71): X25519 and ML-KEM together ([RFC 10024](https://www.rfc-editor.org/rfc/rfc10024.html)). Phones with [iOS 26](https://support.apple.com/en-us/122756), Chrome 131 or Firefox 145 and later [offer it](https://developers.cloudflare.com/ssl/post-quantum-cryptography/pqc-support/) by themselves. Older ones get in with X25519 alone |
| The node's plain page | No. It has no encryption of its own, only the Wi-Fi's, and everyone who has joined knows that password |
| A call between two phones | The browsers decide, not we. Chrome with Chrome: yes, seen in the packets (version 159). Safari: [switched on in its source on 2026-12-16](https://github.com/WebKit/WebKit/commit/d748f10dcc253b7a695e8b2c12b5e6ad0acf5e8b), so in no released iPhone yet. Firefox (162) takes it when it is offered and doesn't offer it itself, by its source |
| Signal, through smsmcp | Yes: the first keys since [PQXDH](https://signal.org/blog/pqxdh/), the later ones with [SPQR](https://signal.org/blog/spqr/) |
| Between two sites | WireGuard's own key exchange isn't. A [pre-shared key](https://www.wireguard.com/protocol/), put on both ends by hand, makes up for it |
| The mesh | A channel with a 32-byte key of one's own: yes, there is no key exchange in it. [Direct messages](https://meshtastic.org/docs/overview/encryption/) go by X25519: no. So private notes go by a channel of one's own |
| harness and the tools, out to the internet | Yes where the service can: Zig's TLS offers X25519 with ML-KEM first (tried against Cloudflare) |

**This is against who listens.** Who gets in between the phone and the node can
do that today, without any such machine: the node's certificate is one it made
itself, and no phone can check it. For a household that is a risk to know of.
An office needs a real certificate, for a name of its own, before anything on
the https page counts as confidential. It also needs the plain page switched
off for its people: a text to everyone goes over the air in the clear as soon
as one of its readers is there. lantern has a switch for that, off unless asked
for, in [pull request 72](https://github.com/Legatia/zigworks/pull/72).

**For an office, one rule more:** a call counts as confidential for years only
when both browsers have made post-quantum keys. What Chrome tells a page about
its call leaves out which keys it has. So until iPhones do it too, such a call
needs the robot's own app or a second lock on the sound. That second lock is
possible in today's browsers, with a key sent through the https page. It isn't
built: it can't be tried here on an iPhone, and a mistake in it would be a
call without sound.

**Signatures can wait.** Nobody can use a forged signature before the machine
exists, so nothing recorded today is lost. What we sign now is harness's
receipts and case records, and what guests answer (Ed25519). They should move
to ML-DSA, which Zig's library has, before the machine comes; NIST means to
have the old ones [out of use after 2035](https://csrc.nist.gov/pubs/ir/8547/ipd). A Solana wallet's signatures
are the chain's to change.

## What it looks like

A lantern: a signal lamp. In an outage people have to see from afar where the
network is, so the lamp is the sign. A column with its antennas inside.

- **A ring of light** says how things are, across the room or the yard.
- **One small round screen** says it in words: how to join, who is here, which
  line to the outside is up.
- **Speaker and microphones**, for calls first and for talking to it second,
  and a real switch that cuts the microphones' power.
- **The base** holds the radios and the battery.
- **It lights the room in a power cut**, so people know where to go.

| Light | Means |
|---|---|
| Steady white, dim | The public lines are well |
| Amber | The public network is gone: phones near here reach each other through me |
| Red | My battery is nearly empty |
| Slow blink | A message or a missed call waits |
| Fast blink, with a sound | A call, or something urgent |
| Soft pulse | A call is on, or it is listening |

The screen always says the same in words, so nothing hangs on colour alone.

### Does it move?

As a node it has a reason to: it can go where the people are who can't be
reached, or stand halfway between two groups.

**Proposed: first one that can be carried**, with a handle and its battery,
put down where it is needed. That does the same on the first day. Then a top
that turns, if a measurement shows that pointing an antenna gains anything.
Then wheels, for a yard, a hall or an office floor. They bring stairs, a dock
and a bigger battery, and deserve a design of their own. Arms fail the test above. So do a face
and a droid's character, and it must not resemble a robot from a film.

### What it sees

Distances, and no picture: no camera is planned. Nothing of this is bought or
tried yet.

| | Sensor | What for |
|---|---|---|
| **Carried** | one [VL53L8CX](https://www.st.com/en/imaging-and-photonics-solutions/vl53l8cx.html) in front: 64 distances at once, up to 4 m. ST has a [Linux driver](https://www.st.com/en/embedded-software/stsw-img042.html) tried on a Raspberry Pi 3 | somebody comes near: the screen wakes and shows how to join. Nobody there: it stays dark and saves the battery |
| **On wheels** | besides that, a turning laser scanner such as the [RPLIDAR C1](https://www.slamtec.com/en/c1/spec): all round, 12 m to light walls and 6 m to dark ones | a map of the rooms, where it is in it, and the way to where it is needed |
| **On wheels** | more of the small ones, looking down | stairs and edges, which the scanner can't see |

- **Glass and table tops.** The scanner sees one flat slice of the room, and
  its light goes through glass. So wheels need a bumper too, and the motors
  stop by a circuit or a small program of their own that no model can overrule.
- **Power.** The scanner draws [about 1 W](https://www.waveshare.com/wiki/RPLIDAR_C1),
  against an estimated 5 W for the rest. It turns only while the robot drives.
- **It counts nobody.** A distance shows that something is there, and neither
  who nor whether anyone needs help. "Nobody is here" is never concluded from
  it.
- **A map of a home or an office is private.** It stays in the robot, goes into
  no message and to no model outside, and can be deleted.

## Parts

**The radios are chosen first, and the computer after them.**

- **A router in place of a Pi.** The
  [OpenWrt One](https://docs.banana-pi.org/en/OpenWRT-One/BananaPi_OpenWRT-One) is a candidate for the
  node, and for a second one first of all. It has what the Pi lacks: Wi-Fi 6
  on both bands with three antenna plugs, where the Pi has one small radio for
  everything. It has 1 GB of memory, two Cortex-A53 cores, USB 2.0 for a
  modem, an M.2 slot, a mikroBUS slot for small boards, and takes its power by
  USB-C or, with an extra part, over the network cable. lantern is one static
  file for the same kind of processor and should run on it as it is. That,
  the number of phones it carries and what it draws from a battery have to be
  tried. harness would stay on the Pi or a stronger board beside it.

- **Computer.** harness runs comfortably on a Raspberry Pi 4 with 2 GB
  (`harness/docs/benchmarks.md`, 2026-12-21), which takes 4G modems by USB. A
  Raspberry Pi 5 has PCIe, which most 5G boards for the Pi want.
- **A second, stronger board**, only if it should hold a conversation with no
  internet, or in an office, where no hosted model may listen. A Jetson Orin Nano (8 GB) answers with a 3B model at about 43
  tokens a second, by
  [NVIDIA's figures](https://developer.nvidia.com/blog/nvidia-jetpack-6-2-brings-super-mode-to-nvidia-jetson-orin-nano-and-jetson-orin-nx-modules).
  It would sleep unless spoken to. Passing messages must never depend on it.
- **Battery** for a day. At an estimated 5 W that is about 120 Wh, or some
  ten 18650 cells.
- **Antennas** are half the result: their place and their plugs come before
  the case.

## Order of building

Step 1 needs nothing bought: the Pi 4 has Wi-Fi of its own.

1. **The node.** The Pi makes its own Wi-Fi with no internet behind it. Two
   phones of different makes join, open the page, text each other, and call.
   Then five phones. Then through walls, with the distance written down.
   (The program is there, `lantern/`. Real phones are what is missing.)
2. **The battery**, and the same with the house's power off. How many hours.
3. **Two nodes** that link up, the second an OpenWrt One if one is bought;
   then LoRa for texts between houses.
4. **A public line, when there is one:** a modem and a SIM, given out as
   Wi-Fi. First test: does a phone in airplane mode call its family over it,
   with Wi-Fi Calling?
5. **Its own number**, for the ordinary day. First test: does a voice call
   work from this modem on a Polish network? If not, by callmcp's SIP side.
6. **The body:** light, screen, speaker, case, handle, and the small distance
   sensor in front.
7. **Beyond:** a second operator, satellite text, the cell scanner, own SIMs
   over Wi-Fi.

An office would start with steps 1 to 3 and might never need a SIM.

## What exists, and what would be new

| Need | Today | New |
|---|---|---|
| Texts | smsmcp, through an Android phone or a Mac | a modem as a third way |
| Calls | callmcp: SIP, or a stand-in; it has never placed a real call | a modem as a carrier |
| A message that couldn't be sent | harness keeps it and sends it again (`harness/docs/conversations.md`) | trying the next line |
| Urgent things reaching someone | `[butler] escalate` | nothing |
| **The node:** Wi-Fi of its own, the page, texts, calls, who is there | `lantern/`, on main; pull request 71 for the newer keys | real phones; several nodes; a real certificate |
| Who can be reached outside, and how | not found in the docs | the state of the lines |
| Confidential calls | not possible: callmcp has no TLS or SRTP | encryption, and the rule that such a call never changes to an open line |
| Mesh, radio, scanner | nothing | one adapter each, when its step comes |
| "Are you OK?" to each member | not found in the docs | a household check-in |
| Light and screen | the desk's state, as the floating window reads it | a small program that shows the lines' state and decides nothing |
| Distance sensor | nothing | a small program that wakes the screen; the map and the driving only with wheels |

What may be sent, to whom and by which tool stays with harness's gate. A
line is only a way out, and a new one gives nobody a new permission.

## Limits to be honest about

- **It is no phone mast.** Phones don't find it by themselves as they find a
  mast: they join its Wi-Fi. It uses the operators' networks as a subscriber
  does. Transmitting on their frequencies without a permit is an offence in
  Poland, so it never does. A cell of one's own needs a licence.
- **112.** It never claims to replace an emergency call. With no mobile
  network in reach it says so plainly.
- **Battery.** Small battery boards give hours: one maker ran a Pi 4 with 4G
  for 4 h 35 min
  ([Sixfab](https://docs.sixfab.com/docs/sixfab-ups-hat-v1-technical-details)).
  The draw has to be measured before the base is designed.
- **The mesh is a pager.** In the EU band a node may send 10 % of the time.
- **Strangers on the node.** They see only what is sent to all or to them,
  and never the household's own data: harness and the node are two programs,
  and a guest's words are outside text to harness. For others than the
  household the law may see a public telephone service, with duties to match.
  That is a question for a lawyer before it is offered to neighbours.
- **It can't reach a phone that hasn't joined.** Somebody has to know that it
  is there: the light, a sign, a word from the neighbour.
- **A voice proves nothing.** A "yes" said aloud, in the room or on the
  phone, is only words. What needs a tap today still needs it.

## Open questions

For the owner:

1. Carried first and wheels later, or wheels from the start?
2. Should strangers be able to join in an outage, or only people who were
   invited before?

For the Mac session:

3. Where does the state of the lines live: in harness, or in a small tool of
   its own that smsmcp, callmcp and the light all read?
4. The modem: one tool that both smsmcp and callmcp use, or a carrier in
   each?
5. LoRa: a radio the Pi drives (`meshtasticd`), or a node with its own
   firmware on USB, which stays on the air when the Pi is off?
   `lantern.json` asks for the first, and `lantern-guide.json` was written
   for the second.
6. Who marks a message or a conversation as confidential, and where is the
   rule kept? It should be in code beside the gate, so that no model can
   talk its way past it.
7. Encrypted calls: TLS and SRTP in callmcp, or a tunnel (WireGuard, with a
   pre-shared key as well) under it?
