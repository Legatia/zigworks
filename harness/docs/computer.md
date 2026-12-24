# This computer

harness reads the computer it runs on, keeps it awake while the agent
works, and can wake it for a set time. It changes no setting of the
computer and says nothing of the network's name or of any address.

### The reading

`computer` is an MCP server inside harness (like `documents`): its tools
are `computer/state` and `computer/attention` to the gate. Both only read,
so neither asks. A server called `computer` in mcp.ini keeps the name.

| Tool | Gives |
|---|---|
| `state` | Lines for a person: each disk's free space, free memory, the Wi-Fi signal, the temperature where it can be read, how long the computer has run, and what needs attention. |
| `attention {disk_gb}` | What needs attention, as a JSON list of `{id, text}`; `[]` when nothing does. Made for a trigger. |

```
Disk C: 21 GB free of 237 GB (9 %)
Disk D: 410 GB free of 931 GB (44 %)
Memory: 19 GB free of 32 GB
Wi-Fi signal: 93 %
Running for 3 days 4 hours
Needs attention: Disk C: is nearly full: 21 GB free of 237 GB.
```

What needs attention:

- **A disk nearly full**: under a tenth of it free and under 50 GB. With
  `disk_gb` the line is yours: under that many GB free. Under half a GB,
  or under a hundredth of it and under 5 GB, it is "almost full", said
  even after "nearly full" was.
- **A restart that waits**: Windows Update or Windows's servicing asks for
  one; on Linux `/var/run/reboot-required` is there. A computer that
  restarts by itself in the night takes harness down with it.
- **Too much heat**: 85 °C and above, or a Raspberry Pi that says it has
  slowed itself down.
- **A power supply too weak** (a Raspberry Pi): under-voltage now, or at
  some time since it started.
- **Disks that could not be read**: said as well, so that a read that
  fails never passes for "all is well".

A disk is named by its letter on Windows and by where it is mounted
elsewhere. Such a name can hold your user name (`/media/anna/stick`), and
it goes where the reading goes: to you, and to the model when it asks.

What is read where:

| | Windows | Linux | macOS |
|---|---|---|---|
| Disks | every fixed disk (no stick, network folder or disc) | the disks of `/`, the data folder and the workspace (`/bin/df -Pk`) | the same as Linux; volumes that share one space are told once |
| Memory, running time | yes | `/proc` | not yet |
| Wi-Fi signal | the link in use (`wlanapi.dll`, when Windows has it) | `/proc/net/wireless` | not yet |
| Temperature | no: Windows gives none without administrator rights or the maker's own interface | `/sys/class/thermal/thermal_zone0` | not yet |
| Power and heat of a Raspberry Pi | | its firmware's `get_throttled` | |
| A restart that waits | yes | Debian's and Ubuntu's mark | not yet |

What can't be read is left out, never guessed. Checked on Windows 11 and
on Ubuntu under WSL 2; the Raspberry Pi's two readings are written from
its documents and not yet tried on one.

### A trigger for it

```
[computer]
mcp = computer/attention
say = {text}
```

Every 15 minutes (`every =` changes it) harness asks, with no model call,
and tells you each thing once: "Disk C: is nearly full: 21 GB free of 237
GB." A thing that stays as it is, or comes back, is said again the next
month and not before: its id holds the month. As with every trigger, the
first poll only marks what is there, so a disk that is nearly full on the
day you add the trigger shows in `harness doctor` and is said from the
next month on.

Your own line, here 30 GB: `mcp = computer/attention {"disk_gb": 30}`.

A polled MCP tool usually needs an allow rule or a grant, since harness
can't know that it only reads ([Triggers](triggers-and-workflows.md), The
gate). `computer`'s tools are harness's own and only read: listed in
triggers.ini, they are allowed as a resource is. A `deny` rule still wins.

### Staying awake

A computer that falls asleep in the middle of a run leaves it half done.
With `[computer] awake = on` (the default) `harness run` asks the system
not to go to sleep by itself from the start of a run of the agent to its
end: your message, a schedule, a trigger's run, a job, a workflow's agent
step, a deep research. A brief holds it from its first feed to its last
line. Between runs nothing is asked, and a read of a trigger (a poll)
asks for nothing either: a computer set to sleep after a while still does.

- The screen may still go dark. Putting the computer to sleep yourself, or
  closing a laptop's lid, still works: that is yours.
- Windows: a power request with the reason "harness is working"
  (`powercfg /requests`, run as administrator, is where Windows lists
  such requests). Checked on Windows 11, on a PC with modern standby:
  Windows counts the system as needed while a run goes and no longer
  after it. Not checked: a real time-out held off for hours; the PC it
  was built on never goes to sleep by itself.
- macOS: a power assertion with the same words, as `caffeinate -i` makes
  (`pmset -g assertions` lists it). Checked on macOS 15: it is listed
  while it is held, gone when it is let go, and gone when the program ends
  without letting go. Not checked: a Mac's own time-out held off by it.
- Linux: nothing is asked. A Raspberry Pi or a server does not go to sleep
  by itself.
- `harness chat`, `harness task run` and the other commands that run once
  ask for nothing.

### Waking for a set time

A computer that is asleep runs no schedule: a brief or a schedule whose
time passed runs when the computer is next awake, within its `late`
([Triggers](triggers-and-workflows.md), Schedules). With

```
[computer]
wake = on
```

`harness run` sets a timer that wakes the computer a minute before the
next set time (`at =`) of a brief, a schedule or a read in triggers.ini.
The run then keeps it awake, and afterwards the system goes back to sleep
by itself. Off by default: a computer that wakes in the night is not what
everyone wants.

- Paused triggers are left out; a schedule's `days` and `on` are kept to.
- The night the clocks change is kept to as well: with `utc_offset = auto`
  a brief's or a schedule's time is worked out by the zone's offset on its
  own day.
- The log has a line each time the wake time changes: `wake timer set`
  with the time (UTC), `wake timer off`, or `wake timer refused` when
  Windows says the computer can't be woken.
- Windows puts a computer that was woken with nobody at it back to sleep
  after a short while without work (the power plan's "System unattended
  sleep timeout"; two minutes on the PC this was built on). A run or a
  brief holds it for as long as it goes; a `say` line is out long before.
- Not covered: goals, reminders, the diary and the other things harness
  does at a time of its own. They run when the computer is awake.
- Windows only. macOS takes a wake time from an administrator only
  (`pmset schedule`), and harness doesn't ask for that. On Linux nothing
  is built. The Windows power plan's "Allow wake timers" must be on;
  that setting is Windows's and yours. harness asks Windows whether the
  timer was taken, and `harness doctor` says when it was not.
- Checked on Windows 11: the timer is set for the right minute, moved
  when a schedule moves and taken away when it is paused, and Windows
  takes it. Not checked: a computer that is really asleep being woken by
  it.
- A computer with modern standby (most Windows 11 computers; `powercfg /a`
  names it "S0 Low Power Idle"): Microsoft describes this timer for the
  older sleep and for hibernate, and does not say that it wakes a program
  on such a computer. Windows takes the timer there all the same. Until
  it is tried, `harness doctor` says so on such a computer and promises
  no waking.

### What `harness doctor` says

```
Computer: disk C: 21 GB free of 237 GB (nearly full), D: 410 GB free of 931 GB; memory 19 GB free of 32 GB; Wi-Fi signal 93 %
Sleep: this computer goes to sleep after 30 minutes without use; harness run keeps it awake while the agent works; a trigger's set time waits until it is awake ([computer] wake = on wakes it)
```

`Computer` never counts as a piece that doesn't work: what it says is
yours to act on. `Sleep` comes on Windows, where the power plan is read,
and on macOS, where `pmset -g` is; on Linux it comes only to say that
`wake = on` does nothing there.
