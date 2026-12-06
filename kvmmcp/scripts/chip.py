"""A stand-in for a CH9329 chip, on a pty. It is no chip and drives no
machine: it reads the frames kvmmcp sends, answers as the chip would, and
writes down what a target would have received, so that a test can check it.

  python3 chip.py RECORD [--usb-off] [--mute]

Prints "PORT /dev/..." first: the name to put in a machine's `port =`.
Then RECORD gets one line for everything it was sent:

  info                 it was asked what it is
  typed: hello         keys that give text on a US keyboard, one after another
  key: ctrl+alt+t      any other press; the right Alt is named altgr
  move to 514,515      the absolute pointer, in the chip's 0 to 4095
  click at 514,515     a left press there (right click at, middle click at)
  drag to 600,515      the pointer moved with a button held
  release at 700,515   the button let go after it was dragged
  shift+click at 1,2   a mouse line while modifiers are held alone
  move by -30,12       the relative pointer
  scroll -3            the wheel
  bad frame            a frame whose sum was wrong

--usb-off  says the target has not recognised it as a USB device
--mute     reads everything and answers nothing

Written from the kvm-serial project's description of the protocol
(https://sjmf.github.io/kvm-serial/CH9329_PROTO/), apart from kvmmcp's own
code. Python 3 standard library only. Not for Windows: it needs a pty.
"""
import argparse, os, select, signal, sys, tty

ap = argparse.ArgumentParser(description="A stand-in CH9329 on a pty, for kvmmcp's tests.")
ap.add_argument("record")
ap.add_argument("--usb-off", action="store_true")
ap.add_argument("--mute", action="store_true")
args = ap.parse_args()

master, slave = os.openpty()
tty.setraw(slave)
# the slave stays open here so that the pty outlives every kvmmcp that opens it
print("PORT " + os.ttyname(slave), flush=True)

LOWER = "abcdefghijklmnopqrstuvwxyz1234567890"
UPPER = "ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()"
SYM = {0x2C: "  ", 0x2D: "-_", 0x2E: "=+", 0x2F: "[{", 0x30: "]}", 0x31: "\\|",
       0x33: ";:", 0x34: "'\"", 0x35: "`~", 0x36: ",<", 0x37: ".>", 0x38: "/?"}
NAMES = {0x28: "enter", 0x29: "esc", 0x2A: "backspace", 0x2B: "tab", 0x2C: "space",
         0x39: "capslock", 0x46: "printscreen", 0x47: "scrolllock", 0x48: "pause",
         0x49: "insert", 0x4A: "home", 0x4B: "pageup", 0x4C: "delete", 0x4D: "end",
         0x4E: "pagedown", 0x4F: "right", 0x50: "left", 0x51: "down", 0x52: "up",
         0x53: "numlock", 0x65: "menu", 0x66: "power"}


def char_of(code, shift):
    if 0x04 <= code <= 0x27:
        return (UPPER if shift else LOWER)[code - 0x04]
    if code in SYM:
        return SYM[code][1 if shift else 0]
    return None


def key_name(code):
    if code in NAMES:
        return NAMES[code]
    if 0x3A <= code <= 0x45:
        return "f%d" % (code - 0x3A + 1)
    return char_of(code, False) or "0x%02x" % code


typed = []
buttons = 0
held = 0          # modifiers held with no other key
held_used = False # whether a mouse line was written while they were held
at = (0, 0)       # the absolute pointer
dragged = False
out = open(args.record, "a", encoding="ascii")


def line(text):
    out.write(text + "\n")
    out.flush()


def flush():
    if typed:
        text = "".join(typed)
        typed.clear()
        line("typed: " + text)


def signed(b):
    return b - 256 if b > 127 else b


def mod_names(mods):
    """The modifiers by name; the right Alt (AltGr) has its own."""
    names = []
    for bits, n in ((0x11, "ctrl"), (0x22, "shift"), (0x04, "alt"), (0x40, "altgr"), (0x88, "gui")):
        if mods & bits:
            names.append(n)
    return names


def prefix():
    global held_used
    if not held:
        return ""
    held_used = True
    return "+".join(mod_names(held)) + "+"


def take(cmd, data):
    global buttons, held, held_used, at, dragged
    if cmd == 0x01:
        flush()
        line("info")
    elif cmd == 0x02 and len(data) == 8:
        mods, keys = data[0], [k for k in data[2:] if k]
        if not keys:
            if mods:
                held, held_used = mods, False
                return
            if held and not held_used:
                flush()
                line("key: " + "+".join(mod_names(held)))
            held = 0
            return
        held = 0
        if (mods & ~0x22) == 0 and len(keys) == 1:
            c = char_of(keys[0], mods != 0)
            if c is not None:
                typed.append(c)
                return
        flush()
        line("key: " + "+".join(mod_names(mods) + [key_name(k) for k in keys]))
    elif cmd == 0x04 and len(data) == 7 and data[0] == 0x02:
        flush()
        b, x, y = data[1], data[2] | data[3] << 8, data[4] | data[5] << 8
        pre = prefix()
        if not b and not buttons:
            line("%smove to %d,%d" % (pre, x, y))
        elif b and not buttons:
            which = {1: "click", 2: "right click", 4: "middle click"}.get(b, "several buttons")
            line("%s%s at %d,%d" % (pre, which, x, y))
            dragged = False
        elif b and (x, y) != at:
            line("%sdrag to %d,%d" % (pre, x, y))
            dragged = True
        elif not b and dragged:
            line("%srelease at %d,%d" % (pre, x, y))
            dragged = False
        at = (x, y)
        buttons = b
        if data[6]:
            line("scroll %d" % signed(data[6]))
    elif cmd == 0x05 and len(data) == 5 and data[0] == 0x01:
        flush()
        dx, dy = signed(data[2]), signed(data[3])
        if dx or dy:
            line("move by %d,%d" % (dx, dy))
        if data[1] and data[1] != buttons:
            line("buttons %d" % data[1])
        buttons = data[1]
        if data[4]:
            line("scroll %d" % signed(data[4]))
    elif cmd in (0x02, 0x04, 0x05):
        flush()
        line("bad frame")
    else:
        flush()
        line("unknown command 0x%02x" % cmd)


def frame(cmd, data):
    body = bytes([0x57, 0xAB, 0x00, cmd, len(data)]) + bytes(data)
    return body + bytes([sum(body) & 0xFF])


def answer(cmd, data, good):
    if args.mute:
        return
    if not good:
        os.write(master, frame(cmd | 0xC0, [0xE4]))
    elif cmd == 0x01:
        os.write(master, frame(0x81, [0x30, 0x00 if args.usb_off else 0x01, 0, 0, 0, 0, 0, 0]))
    else:
        os.write(master, frame(cmd | 0x80, [0x00]))


def stop(*_):
    flush()
    sys.exit(0)


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)

buf = bytearray()
while True:
    ready, _, _ = select.select([master], [], [], 0.2)
    if not ready:
        flush()  # a pause ends a run of typed text
        continue
    try:
        got = os.read(master, 4096)
    except OSError:
        got = b""
    if not got:
        flush()
        continue
    buf += got
    while True:
        start = buf.find(b"\x57\xAB")
        if start < 0:
            del buf[:-1]
            break
        del buf[:start]
        if len(buf) < 6 or len(buf) < 6 + buf[4]:
            break
        n = 6 + buf[4]
        cmd, data = buf[3], list(buf[5:n - 1])
        good = (sum(buf[:n - 1]) & 0xFF) == buf[n - 1]
        del buf[:n]
        if good:
            take(cmd, data)
        else:
            flush()
            line("bad frame")
        answer(cmd, data, good)
