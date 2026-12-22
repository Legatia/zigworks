# The telecom robot (proposal)

2026-12-22, from the Windows session, for the Mac session to read. Nothing
here is built. In the repo so far there is only the parts side:
`shopmcp/examples/lantern.json` (what a first prototype needs) and
`lantern-guide.json` (putting it together).

Settled by the owner:

- **It is about telecom first.** Everything else serves that.
- **Hardware may be bought for it.** The Raspberry Pi 4 of those two files is
  the bench to start on, and no limit.

Everything below is a proposal.

## In one sentence

A robot that keeps a household reachable: it has every way out that a home
can have, picks the one that works, and says who can be reached and how.

**The test for every part:** does it help somebody reach somebody, or know
whether they can? If not, it stays out.

## What it does

1. **It has its own number.** It rings, answers, texts and takes messages,
   as a member of the household with a phone.
2. **It has several lines and picks one.** Home internet first, then a mobile
   operator, then a second operator, then the mesh, then a satellite text. It
   changes over by itself and says so once.
3. **It passes messages between lines.** A text from the mesh goes on as an
   SMS. An official alert that came by SMS is read aloud and sent to the
   mesh, for those whose phones are flat.
4. **It is the exchange inside the house.** Phones, rooms and the robot can
   ring each other on the home's own Wi-Fi, with no internet at all.
5. **It knows the state of the air.** Which operators' masts can still be
   heard, how strongly, and what the radio news says.
6. **It counts heads.** "Are you OK?" to each member over whatever line
   reaches them, and who has answered.

On an ordinary day that is a house phone with a mind: it takes the calls
nobody wants, rings the one who must know, and finds the person instead of
the number. In an outage it is the last thing in the house that still gets a
message through. Phone masts have batteries for some hours; ours is our own.

**Whom it serves:** the household, and above all the people the others worry
about. Neighbours come next, through the mesh.

## The lines

| Line | Hardware | Carries | State |
|---|---|---|---|
| Home internet | what is there | everything | today's harness |
| Mobile, operator A | 4G or 5G modem with a SIM | calls, texts, data | calls over 4G from such a modem in Poland are not tested |
| Mobile, operator B | a second modem and SIM | the same | operators don't all fail alike in a blackout |
| House exchange | Wi-Fi, SIP phones or apps; later SIMs of our own | calls and texts at home | SIP is known ground; own SIMs are an experiment |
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
  and its author has proven it on lab cells. It is AGPL-3.0, so it would stay a program of its own beside
  our MIT code. Only its scanner is of use to us.

## What it looks like

A lantern: a signal lamp for the house's lines. A column that stands where
the reception is best, with its antennas inside.

- **A ring of light** says how the lines are, across the room.
- **One small round screen** says it in words: which line is in use, who can
  be reached, who has answered.
- **Speaker and microphones**, for calls first and for talking to it second,
  and a real switch that cuts the microphones' power.
- **The base** holds the radios and the battery.
- **It lights the room in a power cut**, so people know where to go.

| Light | Means |
|---|---|
| Steady white, dim | All lines are well |
| Amber | On a backup line, or on battery |
| Red | No way out of the house |
| Slow blink | A message or a missed call waits |
| Fast blink, with a sound | A call, or something urgent |
| Soft pulse | A call is on, or it is listening |

The screen always says the same in words, so nothing hangs on colour alone.

### Does it move?

**Proposed: the top turns.** That has a telecom reason. A directional antenna
in it can be pointed at the strongest mast, and in a call the microphones can
face whoever speaks. Whether a turning antenna gains anything indoors, where
signals bounce, has to be measured first, by hand, with a cheap antenna.

Wheels would let it drive to where the signal is, or to someone who doesn't
answer. They bring stairs, a dock and a bigger battery, and deserve a design
of their own. Arms fail the test above. So do a face and a droid's character,
and it must not resemble a robot from a film.

## Parts

**The radios are chosen first, and the computer after them.**

- **Computer.** harness runs comfortably on a Raspberry Pi 4 with 2 GB
  (`harness/docs/benchmarks.md`, 2026-12-21), which takes 4G modems by USB. A
  Raspberry Pi 5 has PCIe, which most 5G boards for the Pi want.
- **A second, stronger board**, only if it should hold a conversation with no
  internet. A Jetson Orin Nano (8 GB) answers with a 3B model at about 43
  tokens a second, by
  [NVIDIA's figures](https://developer.nvidia.com/blog/nvidia-jetpack-6-2-brings-super-mode-to-nvidia-jetson-orin-nano-and-jetson-orin-nx-modules).
  It would sleep unless spoken to. Passing messages must never depend on it.
- **Battery** for a day. At an estimated 5 W that is about 120 Wh, or some
  ten 18650 cells.
- **Antennas** are half the result: their place and their plugs come before
  the case.

## Order of building

Steps 1 to 3 use the Pi 4 and the parts already in `lantern.json`, and show
whether it is worth buying the rest.

1. **Its own number.** A modem and a SIM; text, then ring. The first test
   decides much: does a voice call work at all from this modem on a Polish
   network? If not, calls go through callmcp's SIP side.
2. **Knowing its lines.** Which are up, which is in use, when it changed. And
   the battery, with the power gone.
3. **The mesh**, and passing messages between it and SMS.
4. **The second operator**, and changing over by itself.
5. **The house exchange:** SIP between rooms and phones.
6. **The body:** light, screen, speaker, case, the turning top if the
   measurement says yes.
7. **Beyond:** satellite text, the cell scanner, own SIMs over Wi-Fi.

## What exists, and what would be new

| Need | Today | New |
|---|---|---|
| Texts | smsmcp, through an Android phone or a Mac | a modem as a third way |
| Calls | callmcp: SIP, or a stand-in; it has never placed a real call | a modem as a carrier |
| A message that couldn't be sent | harness keeps it and sends it again (`harness/docs/conversations.md`) | trying the next line |
| Urgent things reaching someone | `[butler] escalate` | nothing |
| Who can be reached, and how | not found in the docs | **the state of the lines**, the heart of it |
| Mesh, radio, scanner | nothing | one adapter each, when its step comes |
| "Are you OK?" to each member | not found in the docs | a household check-in |
| Light and screen | the desk's state, as the floating window reads it | a small program that shows the lines' state and decides nothing |

What may be sent, to whom and by which tool stays with harness's gate. A
line is only a way out, and a new one gives nobody a new permission.

## Limits to be honest about

- **It is no phone mast.** It uses the operators' networks as a subscriber
  does. Transmitting on their frequencies without a permit is an offence in
  Poland, so it never does. A cell of one's own needs a licence.
- **112.** It never claims to replace an emergency call. With no mobile
  network in reach it says so plainly.
- **Battery.** Small battery boards give hours: one maker ran a Pi 4 with 4G
  for 4 h 35 min
  ([Sixfab](https://docs.sixfab.com/docs/sixfab-ups-hat-v1-technical-details)).
  The draw has to be measured before the base is designed.
- **The mesh is a pager.** In the EU band a node may send 10 % of the time.
- **For others than the household** the law may see a public telephone
  service, with duties to match. That is a question for a lawyer before any
  neighbour is a user.
- **A voice proves nothing.** A "yes" said aloud, in the room or on the
  phone, is only words. What needs a tap today still needs it.

## Open questions

For the owner:

1. Is it for the household first, or from the start for a street, a village
   or a volunteer team?
2. Does it stand still, turn, or drive?

For the Mac session:

3. Where does the state of the lines live: in harness, or in a small tool of
   its own that smsmcp, callmcp and the light all read?
4. The modem: one tool that both smsmcp and callmcp use, or a carrier in
   each?
5. LoRa: a radio the Pi drives (`meshtasticd`), or a node with its own
   firmware on USB, which stays on the air when the Pi is off?
   `lantern.json` asks for the first, and `lantern-guide.json` was written
   for the second.
