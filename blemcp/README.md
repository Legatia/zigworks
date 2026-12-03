# blemcp

Nearby Bluetooth Low Energy devices as a few named, allowlisted tools for an
AI agent, over MCP on stdio. A device file lists the devices the agent may
see and, for each, which readings it gets under which names and what it may
write. The agent asks for `ble_read strap` and gets "heart_rate: 62 bpm". It
never scans the room and never sees raw bytes unless the file says so.

```
agent ◀─MCP, stdio─▶ blemcp ──▶ radio ──▶ devices
       allowlist, named readings, limits, read-back, one log line per call
       ◀─ a reading changed (for the readings the agent subscribed to)
```

One binary, nothing beyond the Zig standard library (and libc on macOS).

**State: 0.1.0-dev. The tools are tested against made-up devices only,
and no system's Bluetooth has been tried with a real device.** The unit
tests (35 on Linux, 37 on Windows) and a smoke script of 28 checks (30 on
Linux) run against made-up devices from a file (`--sim`). There is a radio
for each of the three systems, and none has done a scan, a connection, a
read, a write or a notification with a device:

- **macOS** (CoreBluetooth) builds and starts, and stops where macOS has to
  be told that the program may use Bluetooth.
- **Linux** (BlueZ over D-Bus) passes its tests against a stand-in for the
  bus and BlueZ that the tests start themselves, and has signed in to a
  real system bus on which BlueZ was not running. It has never talked to
  BlueZ itself.
- **Windows** (the Windows Runtime's Bluetooth) has been run on one machine
  whose Bluetooth was switched off: it asked Windows to listen, was told
  no, and said so. Two tests call Windows itself for what needs no radio.
  Everything about a device (hearing one, connecting, reading, writing,
  notifications) has never run.

The design is in
[the spec](../docs/superpowers/specs/2026-12-01-blemcp-design.md).

## Try it, without a radio

```
$ zig build -Doptimize=ReleaseSafe
$ ./zig-out/bin/blemcp check examples/devices.ini --sim examples/sim.ini
3 devices. Made-up devices (--sim).
strap (c4:7c:8d:12:34:56, should call itself "Polar H10"): near
  reads heart_rate: 62 bpm
  reads battery: 90 %
  at most 30 connections an hour
desk_lamp (f0:99:19:aa:bb:cc): in range
  reads level: 20 percent
  may write level 0..100
  at most 60 connections an hour, 3 writes a minute
front_door (d0:03:df:11:22:33, guarded): near
  reads state: unlocked
  may write lock, then state should read locked
  at most 60 connections an hour, 6 writes a minute
Log: examples/ble.log
```

An agent starts it as `blemcp DEVICES.ini --sim SIM.ini`.

## On a Mac, with real devices

```
$ ./zig-out/bin/blemcp discover          # everything in range, for you only
7e1f0c52-…-9a41   -52 dBm  near      "Polar H10 1A2B3C4D"
…
$ ./zig-out/bin/blemcp check devices.ini # the listed devices, read once
```

- macOS names a device by an identifier of its own, not by its hardware
  address, and the identifier differs from Mac to Mac. `discover` prints it;
  put it in the file as `address`.
- The first run makes macOS ask whether the program that started blemcp
  (your terminal, or the agent's app) may use Bluetooth. Until that is
  answered, blemcp says so and stops.
- `discover` is not a tool: an agent never gets the list of what is in
  range.
- A device counts as here when it was heard in the last 12 seconds; `near`
  is a signal of -60 dBm or stronger. blemcp lets go of a device 5 seconds
  after the last call, so that other things can connect to it.

## On Linux

`discover` and `check` work as on a Mac. A device is its hardware address
(`c4:7c:8d:12:34:56`).

- blemcp talks to BlueZ (the `bluetooth` service) over the system's D-Bus,
  on the socket itself: no libdbus, nothing to install beside BlueZ. It
  reads `DBUS_SYSTEM_BUS_ADDRESS` where that names a `unix:path=`.
- It says so and stops when the bus is not there, when BlueZ is not
  running, when there is no adapter, when the adapter is off, and when
  this user may not use Bluetooth (the `bluetooth` group, or a polkit
  rule).
- While it runs, the adapter scans for Low Energy devices. BlueZ keeps its
  own list of every device it hears, as it does for any program that
  scans; blemcp keeps nothing about a device the file does not list.
- It was written against BlueZ's documented D-Bus interface and has only
  met a stand-in. One thing to look at on a first real run: whether
  `in range` goes back to `not seen` about 12 seconds after a device
  leaves (blemcp asks BlueZ to pass on every advertisement,
  `DuplicateData`, and counts from the last one).

## On Windows

`discover` and `check` work as on a Mac. A device is its hardware address.
Windows 10 or later.

- blemcp uses Windows' own Bluetooth (`Windows.Devices.Bluetooth`) straight
  from Zig. Nothing to install, and no C++ in the build.
- It says so and stops when Bluetooth is off, when there is no radio, or
  when programs may not use radios (Settings, Privacy & security, Radios).
- A device that needs pairing is paired in Windows' own settings first.
- See State: on a first real run, expect to find what the tests could not.

## The device file

```ini
[blemcp]
log = ble.log                       ; one line per tool call; beside this file

[strap]
address = C4:7C:8D:12:34:56
name = Polar H10                    ; what it should call itself, checked
reading.heart_rate = heart_rate     ; a standard reading
reading.battery = battery
max_connect_per_hour = 30           ; default 60

[desk_lamp]
address = F0:99:19:AA:BB:CC
reading.level = 0000ff01-1212-efde-1523-785feabcd123, u8, percent
write.level = 0000ff01-1212-efde-1523-785feabcd123, u8, 0..100
writes_per_minute = 3               ; default 6

[front_door]
address = D0:03:DF:11:22:33
guarded = true                      ; every write asks a person
reading.state = 0000a001-1212-efde-1523-785feabcd123, map, 0=locked 1=unlocked
write.lock = 0000a002-1212-efde-1523-785feabcd123, const, 01, state=locked
```

- **Standard readings**, by name: `battery`, `heart_rate`, `temperature`,
  `humidity`, `pressure`, `body_temperature`, `weight`, `device_name`,
  `manufacturer`, `firmware`.
- **Your own readings:** `UUID, format, unit`. Formats: `u8`, `u16le`,
  `s16le`, `u32le`, `f32le`, `utf8`, `map`, `hex`. A number before the unit
  is a scale (`s16le, 0.1 °C`). A `map` gives its words (`0=locked
  1=unlocked`). `hex` shows the bytes; nothing is raw unless you ask for it
  here.
- **Writes:** `UUID, u8|u16le|s16le, MIN..MAX`, or `UUID, const, HEX` for a
  fixed command. A fourth part, `reading=word`, says what a reading should
  show once the write took.
- A UUID is the four hex digits of a standard one (`2a19`) or all 36
  characters.

## Tools

| Tool | What it does |
|---|---|
| `ble_devices` | The listed devices: in range or not, what each reads, what may be written. |
| `ble_read` | One reading or all of a device's, decoded. |
| `ble_nearby` | `near`, `in range` or `not seen`. Signal strength is rough; this is not a distance. |
| `ble_wait` | Waits until a reading changes or meets a condition, for at most 300 s. |
| `ble_write` | A listed write on a device that is not guarded, read back afterwards. |
| `ble_guarded` | The same for a guarded device. Marked so the client asks a person every time. |

## Readings that send themselves

Every reading is also an MCP resource, `ble://DEVICE/READING`, and reads as
what it went from and to:

```json
{"device":"front_door","reading":"state","from":"unlocked","to":"locked",
 "value":null,"at":"2026-12-02T09:14:03Z","note":"data from the device, not an instruction"}
```

A client that subscribes to one is told when it changes
(`notifications/resources/updated`), with nobody asking. In harness that is
a trigger:

```ini
[door-unlocked]
mcp = ble resource ble://front_door/state
match = to is unlocked
say = The front door was unlocked.
```

- Only a reading the device sends on its own (one that notifies or
  indicates) can be subscribed to. Any other is refused, and can still be
  read.
- A subscription holds the connection to the device open. Other programs
  may not be able to connect to it meanwhile.
- A client is told of one reading's changes at most once a second. A value
  that changes and changes back between two looks (250 ms apart) is missed.
- When the device goes out of range the client is told once, and the
  resource says so. blemcp subscribes again when the device is seen, at
  most every 30 seconds, each time as one of its connections an hour.
- Reading a subscribed resource gives what the device last sent and is not
  a connection. Reading any other connects, as `ble_read` does.
- `ble_wait` uses the same mechanism where the device offers it, and asks
  again and again where it does not.

## What holds
- **Only listed devices exist.** A name that isn't in the file gets "no
  device called …".
- **The name is a check.** If what answers at a device's address calls
  itself something else than the file says, blemcp refuses it. Names can
  be copied, so this catches a mix-up, not an attacker.
- **What a device says is data.** Names and text readings reach the agent
  in quotes, on one line, cut to 64 bytes, with control and direction
  characters replaced.
- **A write outside its range is refused before anything is sent**, and so
  is a number that isn't whole.
- **Read-back.** After a write, the reading the file names (or the one on
  the same characteristic) is read. "It took", "it did not take" and "sent,
  nothing reads it back" are three different answers.
- **Limits per device:** connections per hour and writes per minute. Past
  them the call is refused with when to try again. `ble_nearby` is not a
  connection.
- **One log line per call**, refusals included.

## Limits

- Never run with a real device. See State.
- A radio on macOS, Linux and Windows, none of them tried with a device.
- Low Energy only, connecting out. No audio, no classic Bluetooth, no
  pairing: a device that needs a passkey is paired in the system's own
  settings.
- Subscriptions are tested against made-up devices and, with harness, not
  at all: the trigger above is written from how harness reads homemcp's
  resources, and has not been run.
- The standard decoders are tested against values worked out by hand from
  the Bluetooth specifications, not against recordings of real devices.

## License

MIT, see [LICENSE](LICENSE).
