# headdesk input: any text, keyboard layouts, clipboard, drag and drop

2026-12-06. Closes three gaps in headdesk's Limits: `type` typed ASCII only
on a US layout, there was no clipboard, and no drag and drop (the
data-device interface was offered but did nothing). Choices made without
asking are marked **Call**, each with why and what it costs if wrong.

## Text and layouts

headdesk is the compositor: it writes the XKB keymap that every app gets
with `wl_keyboard.keymap`. Apps (GTK, Qt, Chrome, Firefox, Xwayland) compile
that text with libxkbcommon and turn key codes into characters with it. So
headdesk can type any character by giving it a key.

### The keymap

- **Call: headdesk writes the whole keymap itself, also for other layouts;
  it never sends `include` statements.** For `--layout de` it reads
  `/usr/share/X11/xkb/symbols/de` (and what that includes, e.g.
  `latin(type4)`), takes group 1, levels 1 to 4 of the 49 keys of the main
  block (`TLDE`, `AE01`..`AE12`, `AD01`..`AD12`, `AC01`..`AC11`, `BKSL`,
  `LSGT`, `AB01`..`AB10`, `SPCE`), and writes them into its own keymap with
  its own key types. Why: headdesk must know exactly which key gives which
  character, and the app must see the same thing; a keymap the app compiles
  from includes could differ from headdesk's reading of the same files, and
  an app in a container without XKB data could not compile it at all. Cost
  if wrong: the files use XKB features this small reader skips (actions in
  keys, more than one group, key types with levels past 4); those keys lose
  their extra levels. What a key types is never guessed: characters headdesk
  cannot place on the layout go to spare keys (below), so `type` stays right
  even then. The us layout is built in and reads no files.
- **Call: four levels, standard modifiers.** Level 2 is Shift, level 3 is
  Mod5 (the right Alt key, `ISO_Level3_Shift`, when the layout has a third
  level), level 4 both. Caps Lock works on letters only. Cost if wrong: a
  layout whose level 3 is on another key (e.g. `lv3:caps_switch` options)
  still gets it on right Alt; options are not supported.
- **Call: keysym names are mapped to characters by a table generated from
  X11's `keysymdef.h`** (`scripts/keysyms.sh`, 862 names: those the layouts
  in xkb-data use, and Latin-1). A name not in it (dead keys, `Multi_key`,
  function keysyms) types no character as far as headdesk knows; it is still
  written into the keymap as named, so the app gets the layout's dead keys.

### Spare keys

- **Call: characters the layout does not have are typed on 32 spare key
  codes** (F13 to F24, the Japanese `RO` and `YEN` keys, and 18 keypad keys
  other than Enter), each given that one character (`U00E9`) at level 1.
  Before keys that need a spare key that holds something else, headdesk
  sends every app the new keymap, then the keys. A text with more than 32
  such characters goes in parts, a keymap before each. Why these codes:
  Chrome turns a key code into a DOM code before it asks the keymap, and
  drops key codes without one; these have DOM codes and do nothing on their
  own in common apps. Cost if wrong: an app that reacts to F13 or keypad key
  codes regardless of the keymap would see those keys; a web page sees
  `code: "F13"` or `"Numpad7"` with the right `key`. Not used: keypad Enter
  (Chrome treats it as Return).
- **Call: the keymap goes to every app, not only the one with the keyboard.**
  It is the one keyboard of the desktop. Cost: a little traffic.
- **Call: `type` prefers the layout's own keys** (level 1, then 2, 3, 4),
  and spare keys only for the rest, so an app sees what a person on that
  layout would press. Dead keys are never used to compose.
- Text is UTF-8; a byte sequence that is not UTF-8 is refused. A line break
  is Return, a tab is Tab; other control characters are refused.

### `--layout` and `key`

- `start NAME --layout de` (an XKB layout name, `de(nodeadkeys)` for a
  variant). Unknown names are refused at `start`. `status` says
  `layout=de`. Recordings keep the layout and `replay` refuses a desktop
  with another one.
- `key` keeps working by key name: `Return`, `F5`, `ctrl`, ... are the same
  keys on every layout. A character (`key de ctrl+z`) or a keysym name
  (`key adiaeresis`, `key slash`) is the key that types it on this layout,
  with the modifiers its level needs (Shift, right Alt); on de, `ctrl+z` is
  the key US calls Y. A character the layout lacks gets a spare key.

## Clipboard

- `wl_data_device_manager` v3 is implemented for the selection: an app's
  `set_selection` makes its data source the clipboard; the app with the
  keyboard gets the clipboard as a `wl_data_offer` when it gets the keyboard
  and whenever the clipboard changes; `receive` on an offer is passed to the
  source as `send` with the app's pipe.
- `headdesk copy NAME TEXT [--mime TYPE] [--primary]`: headdesk itself owns
  the clipboard and offers `TEXT` as `text/plain;charset=utf-8`,
  `text/plain`, `UTF8_STRING`, `STRING` and `TEXT` (or as `TYPE` alone). It
  writes the bytes into the pipe an app gives it without blocking its loop.
- `headdesk paste NAME [--mime TYPE] [--primary] [--types]`: prints the
  clipboard. From an app: headdesk asks the source for
  `text/plain;charset=utf-8` (then `UTF8_STRING`, `text/plain`, `STRING`,
  `TEXT`, then the first type offered) and prints what arrives until the app
  closes the pipe, 5 s at most. `--types` lists what is offered. Exit 1 when
  the clipboard is empty.
- **Call: primary selection is implemented** (`zwp_primary_selection_device_
  manager_v1`, `--primary`). Why: it shares all of the code with the
  clipboard, and GTK and Qt use it for middle-click paste. Cost if wrong: one
  more global an app may use wrongly; `status` lists anything unknown.
- **Call: `copy` is an input** (recorded, replayed); `paste` only reads and
  is not recorded.

## Drag and drop

- `headdesk drag NAME X1 Y1 X2 Y2 [--window N] [--steps K]`: the pointer
  goes to X1,Y1, the left button goes down, the pointer moves to X2,Y2 in K
  steps (10), and the button goes up.
- **Call: the steps are paced by real time** (80 ms after the press, then
  30 ms per step, 120 ms before the release), and the command answers after
  the release. Why: an app starts a drag only after it has seen the press
  and enough motion, and it must be read between the steps; one command
  that did everything at once would give it no chance. Cost if wrong: an
  app slower than that misses the drag; `--steps` makes it slower. A frozen
  desktop gives apps no frames during the drag, so apps that wait for one
  (GTK 4 does) may not start it.
- When the app calls `wl_data_device.start_drag`, the pointer leaves it and
  the drag follows the pointer: `enter` with an offer of the source's types
  and actions, `motion`, `leave` to the surface under the pointer, in any
  window of the desktop, the source's own included. The target's `accept`
  and `set_actions` go back to the source as `target` and `action`
  (copy, move, ask: the target's preferred one if the source allows it,
  else the first both allow). At the release: if the target accepted a type
  and an action was agreed, `drop` to the target and `dnd_drop_performed` to
  the source; the target reads the data through the offer, and its `finish`
  becomes the source's `dnd_finished`. Otherwise `leave` and `cancelled`.
  Drags without a source (inside one app) go only to that app's surfaces.
- The drag icon surface is not drawn (as a cursor is not).
- The answer says what happened: `drag=dropped window=M type=... action=copy`,
  `drag=cancelled`, or `drag=none` (the app started no drag: then it was a
  press, moves and a release, as for selecting text or moving a slider).
- `drag` is an input: recorded and replayed as one line.

## Tests

- Unit: the XKB symbols reader on text (includes, overrides, variants,
  partial levels), the keymap text (every key once, slots, it ends with a
  zero), typing plans (the layout's keys first, spare keys, more than 32 in
  parts with a keymap before each part), `key` names on de, the keysym
  table's order.
- `headdesk-testclient` reads the keymap it gets and prints the characters
  its keys type, copies and pastes on ctrl+c and ctrl+v, is a drag source on
  a square and a drop target, and can keep its own size (`--size`) so that
  two windows are side by side.
- `scripts/smoke.sh`: Unicode text on us and de, `key` on de, copy into the
  app and paste out of it, primary, a drag between two apps with text and
  with a uri-list, a drag nobody accepts, record and replay with the new
  inputs; where `xkbcli` exists, the keymaps for us, de, fr and si compile.
- By hand: gtk4-widget-factory (text fields), gtk4-demo's clipboard demo
  (copy, paste, drag), wl-copy and wl-paste.
