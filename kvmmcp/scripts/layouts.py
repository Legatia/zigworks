"""Writes src/layout_tables.zig: for each keyboard layout kvmmcp knows,
which key (a USB HID usage) and which modifiers give each character.

  python3 scripts/layouts.py > src/layout_tables.zig

It reads the layouts' published definitions as a Linux machine has them,
through the library that machines use to read them, and asks that library
what each key gives:

  - the layouts: xkeyboard-config (Debian/Ubuntu package xkb-data),
  - the dead keys' results: libX11's Compose table for en_US.UTF-8,
  - libxkbcommon (libxkbcommon0), loaded with ctypes.

For every key of the main block and every mix of Shift and AltGr (the
right Alt, which these layouts read as ISO_Level3_Shift), it presses the
keys in an xkb state, as a target does when the chip's report arrives,
and reads the character. A dead key is followed by a letter or a space
through the Compose table, as a Linux input method does.

Written for and run on Ubuntu 24.04 (xkb-data 2.41, libxkbcommon 1.6.0).
Python 3 standard library only.
"""
import ctypes, ctypes.util, subprocess, sys, unicodedata

# kvmmcp's name, xkb layout, xkb variant, whether the keyboard has the key
# between left Shift and Z (ISO, 105 keys); us and pl are typed on ANSI
# keyboards, which do not have it.
LAYOUTS = [
    ("us", "us", "", False),
    ("uk", "gb", "", True),
    ("de", "de", "", True),
    ("fr", "fr", "", True),
    ("it", "it", "", True),
    ("es", "es", "", True),
    ("si", "si", "", True),
    ("hr", "hr", "", True),
    ("ba", "ba", "", True),
    ("cz", "cz", "", True),
    ("pl", "pl", "", False),
    ("se", "se", "", True),
    ("no", "no", "", True),
    ("dk", "dk", "", True),
    ("fi", "fi", "", True),
    ("ch-de", "ch", "", True),
    ("ch-fr", "ch", "fr", True),
]

# xkb's name of each key of the main block and the USB HID usage the chip
# sends for it. The key beside Enter is sent as 0x31 on ANSI and ISO
# keyboards alike: Linux and Windows read 0x31 and 0x32 as the same key.
def letter(c):
    """The HID usage of the key a US keyboard labels with letter c: a is 0x04."""
    return 0x04 + ord(c) - ord("a")


KEYS = [("TLDE", 0x35)]
KEYS += [("AE%02d" % (i + 1), 0x1E + i) for i in range(10)]
KEYS += [("AE11", 0x2D), ("AE12", 0x2E)]
KEYS += [("AD%02d" % (i + 1), letter(c)) for i, c in enumerate("qwertyuiop")]
KEYS += [("AD11", 0x2F), ("AD12", 0x30)]
KEYS += [("AC%02d" % (i + 1), letter(c)) for i, c in enumerate("asdfghjkl")]
KEYS += [("AC10", 0x33), ("AC11", 0x34), ("BKSL", 0x31)]
KEYS += [("AB%02d" % (i + 1), letter(c)) for i, c in enumerate("zxcvbnm")]
KEYS += [("AB08", 0x36), ("AB09", 0x37), ("AB10", 0x38)]
KEYS += [("LSGT", 0x64), ("SPCE", 0x2C)]
LSGT = 0x64

SHIFT, ALTGR = 0x02, 0x40  # the chip's modifier bits: left Shift, right Alt
LEVELS = [0, SHIFT, ALTGR, SHIFT | ALTGR]

KEY_DOWN, KEY_UP = 1, 0
COMPOSE_COMPOSED = 2


class RuleNames(ctypes.Structure):
    _fields_ = [(f, ctypes.c_char_p) for f in ("rules", "model", "layout", "variant", "options")]


lib = ctypes.CDLL(ctypes.util.find_library("xkbcommon") or "libxkbcommon.so.0")
lib.xkb_context_new.restype = ctypes.c_void_p
lib.xkb_keymap_new_from_names.restype = ctypes.c_void_p
lib.xkb_keymap_new_from_names.argtypes = [ctypes.c_void_p, ctypes.POINTER(RuleNames), ctypes.c_int]
lib.xkb_keymap_key_by_name.restype = ctypes.c_uint32
lib.xkb_keymap_key_by_name.argtypes = [ctypes.c_void_p, ctypes.c_char_p]
lib.xkb_state_new.restype = ctypes.c_void_p
lib.xkb_state_new.argtypes = [ctypes.c_void_p]
lib.xkb_state_unref.argtypes = [ctypes.c_void_p]
lib.xkb_state_update_key.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_int]
lib.xkb_state_key_get_one_sym.restype = ctypes.c_uint32
lib.xkb_state_key_get_one_sym.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
lib.xkb_keysym_to_utf32.restype = ctypes.c_uint32
lib.xkb_keysym_to_utf32.argtypes = [ctypes.c_uint32]
lib.xkb_keysym_get_name.argtypes = [ctypes.c_uint32, ctypes.c_char_p, ctypes.c_size_t]
lib.xkb_compose_table_new_from_locale.restype = ctypes.c_void_p
lib.xkb_compose_table_new_from_locale.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
lib.xkb_compose_state_new.restype = ctypes.c_void_p
lib.xkb_compose_state_new.argtypes = [ctypes.c_void_p, ctypes.c_int]
lib.xkb_compose_state_feed.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
lib.xkb_compose_state_get_status.argtypes = [ctypes.c_void_p]
lib.xkb_compose_state_get_utf8.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_size_t]
lib.xkb_compose_state_reset.argtypes = [ctypes.c_void_p]

ctx = lib.xkb_context_new(0)
compose = lib.xkb_compose_table_new_from_locale(ctx, b"en_US.UTF-8", 0)
if not compose:
    sys.exit("no Compose table for en_US.UTF-8 (package libx11-data)")
cstate = lib.xkb_compose_state_new(compose, 0)


def sym_name(sym):
    buf = ctypes.create_string_buffer(64)
    lib.xkb_keysym_get_name(sym, buf, 64)
    return buf.value.decode()


def composed(dead, base):
    lib.xkb_compose_state_reset(cstate)
    lib.xkb_compose_state_feed(cstate, dead)
    lib.xkb_compose_state_feed(cstate, base)
    if lib.xkb_compose_state_get_status(cstate) != COMPOSE_COMPOSED:
        return None
    buf = ctypes.create_string_buffer(64)
    lib.xkb_compose_state_get_utf8(cstate, buf, 64)
    s = buf.value.decode()
    return s if len(s) == 1 else None


def typeable(cp):
    """A character text may hold: not a control character."""
    return cp >= 0x20 and unicodedata.category(chr(cp)) not in ("Cc", "Cf", "Cs", "Co", "Cn")


def read_layout(layout, variant, iso):
    names = RuleNames(b"evdev", b"pc105", layout.encode(), variant.encode(), None)
    km = lib.xkb_keymap_new_from_names(ctx, ctypes.byref(names), 0)
    if not km:
        sys.exit("xkb does not know the layout %s(%s)" % (layout, variant))
    lfsh = lib.xkb_keymap_key_by_name(km, b"LFSH")
    ralt = lib.xkb_keymap_key_by_name(km, b"RALT")
    direct = {}  # character: (key, mods); the first found is kept
    dead = []    # (keysym, key, mods)
    base = {}    # character: keysym, for the letters and space a dead key is followed by
    for want_mods_rank, mods in enumerate(LEVELS):
        for keyname, hid in KEYS:
            if hid == LSGT and not iso:
                continue
            kc = lib.xkb_keymap_key_by_name(km, keyname.encode())
            if not kc:
                sys.exit("no key %s" % keyname)
            st = lib.xkb_state_new(km)
            if mods & SHIFT:
                lib.xkb_state_update_key(st, lfsh, KEY_DOWN)
            if mods & ALTGR:
                lib.xkb_state_update_key(st, ralt, KEY_DOWN)
            sym = lib.xkb_state_key_get_one_sym(st, kc)
            lib.xkb_state_unref(st)
            if sym == 0:
                continue
            name = sym_name(sym)
            if name.startswith("dead_"):
                dead.append((sym, hid, mods, name))
                continue
            cp = lib.xkb_keysym_to_utf32(sym)
            if not cp or not typeable(cp):
                continue
            ch = chr(cp)
            if (ch.isascii() and ch.isalpha()) or ch == " ":
                base.setdefault(ch, sym)
            if ch not in direct:
                direct[ch] = (hid, mods)
    return direct, dead, base


def rank(entry):
    """Which way of typing a character is kept: no dead key before one,
    a main key before the key beside left Shift, fewer modifiers first."""
    key, mods, dkey, dmods = entry
    return (dkey != 0, key == LSGT or dkey == LSGT, bin(mods).count("1") + bin(dmods).count("1"), mods, key)


def build(name, layout, variant, iso):
    direct, dead, base = read_layout(layout, variant, iso)
    best = {}
    for ch, (key, mods) in direct.items():
        best[ch] = (key, mods, 0, 0)
    deads = []
    for sym, dkey, dmods, dname in dead:
        deads.append(dname)
        for b, bsym in sorted(base.items()):
            got = composed(sym, bsym)
            if got is None:
                continue
            cp = ord(got)
            # Latin letters with marks and the dead key's own character, no further
            if cp > 0x17F or not typeable(cp):
                continue
            if b != " " and not got.isalpha():
                continue
            key, mods = direct[b]
            e = (key, mods, dkey, dmods)
            if got not in best or rank(e) < rank(best[got]):
                best[got] = e
    # a direct key is kept first, then the dead key with the best rank
    for ch, (key, mods) in direct.items():
        e = (key, mods, 0, 0)
        if rank(e) < rank(best[ch]):
            best[ch] = e
    return best, sorted(set(deads))


def zig_char(ch):
    cp = ord(ch)
    if 0x20 < cp < 0x7F and ch not in "\\'":
        return "'%s'" % ch
    return "0x%04X" % cp


def main():
    xkb = subprocess.run(["dpkg-query", "-W", "-f", "${Version}", "xkb-data"], capture_output=True, text=True).stdout
    xkbcommon = subprocess.run(["dpkg-query", "-W", "-f", "${Version}", "libxkbcommon0"], capture_output=True, text=True).stdout
    x11 = subprocess.run(["dpkg-query", "-W", "-f", "${Version}", "libx11-data"], capture_output=True, text=True).stdout
    out = []
    out.append("//! Generated by scripts/layouts.py; do not edit. From the published")
    out.append("//! definitions as a Linux machine reads them: xkeyboard-config (xkb-data")
    out.append("//! %s), libX11's Compose table for en_US.UTF-8 (libx11-data %s)," % (xkb, x11))
    out.append("//! read through libxkbcommon %s." % xkbcommon)
    out.append("//!")
    out.append("//! One entry per character: the key (USB HID usage) and modifiers that")
    out.append("//! give it, after a dead key and its modifiers where one is needed.")
    out.append("//! Modifiers are the chip's bits: 0x02 left Shift, 0x40 right Alt (AltGr).")
    out.append("")
    out.append("pub const Entry = struct { cp: u21, key: u8, mods: u8 = 0, dead: u8 = 0, dead_mods: u8 = 0 };")
    out.append("pub const Table = struct { name: []const u8, xkb: []const u8, iso: bool, dead_keys: []const []const u8, entries: []const Entry };")
    out.append("")
    out.append("pub const all = [_]Table{")
    for name, layout, variant, iso in LAYOUTS:
        best, deads = build(name, layout, variant, iso)
        xkbname = layout + ("(%s)" % variant if variant else "")
        out.append("    .{ .name = \"%s\", .xkb = \"%s\", .iso = %s, .dead_keys = &.{%s}, .entries = &.{" % (
            name, xkbname, "true" if iso else "false", ", ".join('"%s"' % d[5:] for d in deads)))
        for ch in sorted(best, key=ord):
            key, mods, dkey, dmods = best[ch]
            fields = [".cp = %s" % zig_char(ch), ".key = 0x%02X" % key]
            if mods:
                fields.append(".mods = 0x%02X" % mods)
            if dkey:
                fields.append(".dead = 0x%02X" % dkey)
                if dmods:
                    fields.append(".dead_mods = 0x%02X" % dmods)
            out.append("        .{ %s }," % ", ".join(fields))
        out.append("    } },")
    out.append("};")
    print("\n".join(out))


main()
