# blemcp: Bluetooth devices as tools for an agent

2026-12-01. First piece of the "Reach" line: agents that reach what is not on
the internet. Texts and calls through an old phone are a later, separate spec.

Choices I made without asking are marked **Call**.

## What it is

Nearby Bluetooth Low Energy devices as a few named, allowlisted tools for an
AI agent, over MCP on stdio. A device file lists the devices the agent may
see and, for each, which readings it gets under which names and what it may
write. The agent asks for `ble_read strap heart_rate` and gets
"heart_rate: 62 bpm". It never scans the room and never sees raw bytes unless
the file says so.

```
agent ◀─MCP, stdio─▶ blemcp ──BlueZ (D-Bus)────▶ adapter ──▶ devices
                        │   └─CoreBluetooth────▶ adapter ──▶ devices
       allowlist, named readings, limits, read-back, one log line per call
```

Same shape as homemcp and canmcp, on purpose: one binary, a file the owner
writes, a stand-in to test against, the Zig standard library and nothing
else (libc and the Objective-C runtime on macOS).

## Scope of 0.1

In:
- BLE only, as a central: connect to a listed device, read a characteristic,
  subscribe to notifications, write where the file allows.
- Devices that need no pairing, or that the operating system has already
  paired. **Call:** blemcp does not pair. Pairing with a passkey is the
  owner's act in the system's own Bluetooth settings.
- Presence: whether a listed device is in range, and roughly how near.

Out, for later:
- Classic Bluetooth (audio, serial ports, file transfer).
- Acting as a peripheral, advertising, beacons we send.
- Windows. **Call:** Linux and macOS first. Windows needs WinRT, which is a
  large job from Zig and gets its own plan. (Built on 2026-12-02; see
  "Built so far".)
- Firmware updates, bonding management, anything that changes a device's
  own settings.

## The device file

INI, like homemcp's home file. Secrets never go in it.

```ini
[strap]
address = C4:7C:8D:12:34:56        ; or, on macOS, the system's identifier
name = Polar H10                    ; shown to the agent, and a check on connect
reading.heart_rate = heart_rate     ; a standard reading, see below
reading.battery = battery
max_connect_per_hour = 30

[desk_lamp]
address = F0:99:19:AA:BB:CC
reading.level = 0000ff01-…, u8, percent
write.level = 0000ff01-…, u8, 0..100
writes_per_minute = 6

[front_door]
address = D0:03:DF:11:22:33
guarded = true                      ; every write asks a person
reading.state = 0000a001-…, map, 0=locked 1=unlocked
write.lock = 0000a002-…, const, 01, state=locked   ; what should read back
```

- Standard readings are built in by name and decode themselves: `battery`
  (0x2A19), `heart_rate` (0x2A37), `temperature` (0x2A6E), `humidity`
  (0x2A6F), `pressure` (0x2A6D), `body_temperature` (0x2A1C),
  `weight` (0x2A9D), `device_name`, `manufacturer`, `firmware`.
- Custom readings name a characteristic UUID, a format (`u8`, `u16le`,
  `s16le`, `u32le`, `f32le`, `utf8`, `map`, `hex`) and a unit or scale.
- A write names a UUID, a format and the range or fixed value allowed. A
  write outside the range is refused before anything is sent.
- **Call:** `hex` readings (raw bytes) exist but must be asked for per
  reading; nothing is raw by default.

## Tools

| Tool | What it does |
|---|---|
| `ble_devices` | The listed devices, each with its readings, what may be written, and whether it is in range now. |
| `ble_read` | One device, one or more readings, decoded. Connects, reads, disconnects unless subscribed. |
| `ble_wait` | Waits until a condition on a reading holds (`heart_rate > 150`) or a time limit passes. Uses notifications where the device offers them. |
| `ble_nearby` | Whether a listed device is in range, as `near`, `in range` or `not seen`, with when it was last seen. No distances: signal strength is too rough to promise metres. |
| `ble_write` | A listed write on a device that is not guarded. Reads the value back afterwards and says whether it took. |
| `ble_guarded` | The same for a guarded device. The tool is annotated so the client asks a person every time, as homemcp's guarded tool is. |

Changes on subscribed readings are pushed as MCP resource updates
(`ble://strap/heart_rate`), so harness can fire a trigger from them.

## Rules that hold everywhere

- **Only listed devices exist.** A scan sees every neighbour's device; the
  agent is told about none of them. `blemcp discover` on the command line
  lists everything in range, for the owner writing the file, and is not a
  tool.
- **The name is a check.** If a listed address answers with a different
  name than the file says, blemcp refuses the device and says so. It is a
  weak check (names can be copied) and the README says that.
- **Limits per device:** connects per hour, writes per minute. Past the
  limit the call is refused with when it may be tried again.
- **Read-back:** after every write, the matching reading is read and
  compared. "Sent" and "took" are reported apart.
- **One log line per call**, to a file the owner picks: time, tool, device,
  reading or write, result. Values of readings are logged; that file is the
  owner's.
- **Nothing is cached as truth.** A reading older than the call says how old
  it is.

## Platforms

- **Linux:** BlueZ over D-Bus, spoken directly on the system bus socket.
  **Call:** no libdbus; the wire format is small enough to write, and it
  keeps the "standard library only" rule. Needs the user to be allowed to
  use Bluetooth (the `bluetooth` group or a polkit rule); `blemcp check`
  says which is missing.
- **macOS:** CoreBluetooth through the Objective-C runtime, as headsight
  reaches Apple's capture APIs. macOS identifies devices by its own UUID,
  not the hardware address, so `discover` prints the identifier to put in
  the file. The first run shows the system's Bluetooth permission prompt for
  the terminal or app that started blemcp; that is the owner's click.

## Built so far

2026-12-01: the device file, the decoders, the write rules, the six tools,
limits, read-back and the log, against an in-process stand-in (`--sim`).
Then the macOS backend (CoreBluetooth through a small Objective-C file,
not the bare runtime as first planned: it is what headsight does) and
`discover`. Built, never run past the system's permission question.
Not built: the BlueZ backend, notifications, resource updates, and the
fake BlueZ for the stand-in.

2026-12-02: notifications and resource updates. The backend's contract grew
from three calls to six (`watch`, `latest`, `unwatch`); the stand-in plays
them (`notify.UUID`, `play.UUID`, `step_ms`) and the macOS backend
implements them, still never run with a device. Every reading is the
resource `ble://DEVICE/READING` with `from`, `to`, `value` and `at`, in the
shape of homemcp's so that a harness trigger can match on `to`.

- **Call:** only a reading the device sends on its own can be subscribed
  to. Polling behind a subscription would spend the device's connections an
  hour without the agent asking.
- **Call:** at most one update a second per reading (a heart-rate strap
  sends one every second, and each update makes the client read).
- **Call:** a device that leaves is subscribed to again when it is back, at
  most every 30 seconds and inside its connections an hour. The client is
  told once when it leaves and once when it is back.
- **Call:** the owner decided on 2026-12-02 that the Linux (BlueZ) and
  Windows radios are the Windows session's. The "Linux and macOS first"
  line above is superseded: macOS is mine, the other two are theirs.

2026-12-02, the Windows session: the Linux and the Windows radio. Neither
has met a device.

- **Linux** (`dbus.zig`, `bluez.zig`): D-Bus on the system bus socket, as
  planned, with no library. One thread reads the bus; a call waits for its
  answer with a time limit. The fake BlueZ of the plan exists, inside the
  unit tests: a thread that plays the bus and BlueZ on a private socket
  (three tests, Linux only). Run for real only as far as a system bus
  without BlueZ.
- **Windows** (`win.zig`): the Windows Runtime's
  `Windows.Devices.Bluetooth`, as COM from Zig.
- **Call:** no C++ and no generated bindings on Windows; each call is made
  by its place in the interface's table, with the places and interface ids
  taken from the Windows SDK's headers (10.0.22621) and named in the source.
  Why: CI's runner and anyone's machine build it with Zig alone, and "one
  binary, nothing beyond the standard library" stays true. Cost if wrong: a
  wrong place is a crash on first use rather than a compile error, and only
  the part that needs no device is covered by tests (buffers, operations,
  handlers).
- **Call:** an operation of Windows is asked for its state every 5 ms until
  it ends or its time is up, instead of being given a handler. Why: one
  kind of handler less to get wrong, and the time limit is in one place.
  Cost if wrong: up to 5 ms on each call.
- **Call:** `presenceOf`, `fresh_s` and `near_rssi` moved from `mac.zig` to
  `backend.zig`, so the three radios share one definition of `near`.
- **Call:** on Linux blemcp scans the whole time it runs (BlueZ only
  reports signal strength while something scans). BlueZ's own list of
  heard devices is BlueZ's; blemcp keeps only the listed ones.

## Testing

- **Unit tests:** the INI reader, every decoder against the Bluetooth SIG's
  example values, ranges and limits, the condition parser, the D-Bus
  message encoder and decoder against recorded messages.
- **`blemcp-sim`:** a stand-in that plays a made-up set of devices (a
  strap, a lamp, a lock, a thermometer) at the transport boundary: a fake
  BlueZ on a private D-Bus socket on Linux, and an in-process backend on
  macOS. A smoke script runs every tool against it, including refusals,
  limits, a write that does not take, and a device that answers with the
  wrong name.
- **What this does not test:** a radio. I cannot run real Bluetooth
  hardware. 0.1 will say so in its README, as homemcp does, until the owner
  has tried it with a real device.

## With harness

- Added like the other MCP servers: `harness mcp add ble -- blemcp serve
  devices.ini`. Guarded writes surface as harness's approval buttons.
- **Later, own spec:** proximity as a condition in the gate ("only while my
  phone is `near`"). It needs a decision on what counts as the owner's
  device and what happens when it is not seen, and should not be folded in
  here.
- **Later, own spec:** devices of one owner finding each other for the
  router. Different problem (both ends are ours), same radio code.

## Not decided here

- Texts and calls through an old Android phone as a gateway.
- Voice calls by the agent. The rules on automated calls, disclosure and
  recording differ by country and have not been checked.
