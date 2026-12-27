# Desk apps

## Desk app (macOS)

`harness-desk` shows the desk in a window of its own: "Gweyn Harness" in
the Dock, with a badge counting what needs you. It needs macOS 12 or later. It
connects to the harness running on this Mac and can start it, but doesn't
own it: closing the window or quitting the app leaves harness running.

**Install.** Download `harness-desk-VERSION-macos.zip` from the release,
open it, and move `harness-desk.app` to Applications (it shows as "Gweyn
Harness" in the Dock). One bundle runs on Apple Silicon and Intel Macs. It carries
harness itself (`Contents/MacOS/harness`) and the fit files
(`Contents/Resources/desk-assets/`): nothing else to install.

**The first run.** The app is signed ad hoc, not with an Apple developer
account, so macOS stops it the first time (it says the app can't be
opened). Open System Settings › Privacy & Security, click Open Anyway next
to the line about the app, and confirm; after that it opens normally. (On macOS
14 and earlier, Control-click the app › Open does the same.) The first
time you talk to the desk, macOS asks to let the app use the microphone.

**The talk key (macOS).** While a [live session](desktop.md#live-sessions-experimental-macos)
runs and `[voice]` is set, the app takes control+option+space for the
whole system: hold it in any app and talk, let go to send. Outside a
session the app does not hold the key. If another program has that key
already, holding it does nothing here: `[desk] hold_to_talk` in config.ini
names another (`hold_to_talk = command+shift+f5`; modifiers and space or f1
to f19). Not yet tried on a Mac.

**Closing the window (macOS)** leaves the app running. A live session
started in that window ends when it closes.

**Opening it.** `harness open` starts it, or brings its window to the
front, on your data folder. Opened from the Dock or Launchpad it uses the
default one (`~/.local/share/harness`, or `$XDG_DATA_HOME/harness`). One
window a data folder: a second start shows the first, and a start on
another folder (`harness --home DIR open`) is a window of its own, with
its own Dock icon. It reads
`state/desk.json`, which harness writes at each start, for harness's
port, and runs its own copy of harness:

- no `config.ini` in the data folder: "Set up" (below);
- while nothing answers on harness's port: the page "harness isn't
  running", with its button [Start harness];
- then "Connecting…", and the desk.

**Set up.** Provider (Anthropic, OpenAI, OpenRouter, opencode, Venice,
omnigate, or Other: an address that speaks OpenAI's or Anthropic's format), Model
(filled in with the one harness's docs use for that provider; none for
opencode and Other), Address (omnigate and Other only) and, for Other,
Format. [Continue] first asks for the key, in a field of the app's own (not
the page); Cancel there changes nothing. Then it runs, with the data
folder:

1. `harness init` (only when there is no `config.ini` yet);
2. `harness config set` with every setting in one call: `[model] provider`
   and `model`, omnigate's `url`, or a `[provider other]` section's `api`
   and `url`; `memory_model` and `worker_model` too when the provider is
   new;
3. `harness secret add NAME --stdin`, the key on its input: harness keeps
   it in this computer's key store, and the app keeps no copy;
4. `harness run`, and the desk.

For Other the key may be left empty (a server that takes none): its
section gets `auth = none` and nothing is stored. A step that fails shows
its own line and what was typed stays; [Continue] runs the steps again
(not `harness init` once it has run) and asks for the key again. A first
setup that stopped after `harness init` is marked by
`state/setup-unfinished`, so the next start shows "Set up" again. Telegram
stays optional and is set up in Terminal (`harness secret add telegram`,
`harness pair`).

It checks every 5 seconds, so a harness started in Terminal is found on
its own.

**Getting in.** The app writes `state/open-request`; harness answers with
a one-time code in `state/desk-code` (used once, valid 60 s); the app reads
and deletes it and trades it for a session cookie. The window keeps
nothing on disk: no cookie, cache or storage outlives the app. When harness
restarts, the app enters again by itself.

**The window.** Links on harness's own address (`http://127.0.0.1:PORT`)
open in the window; a link to anywhere else opens in your browser when
you click it, and a page can't send the window or your browser elsewhere
by itself. Sound and speech
play without a click. Only the desk page itself may use the microphone,
not an app shown inside it; the camera is never allowed. The window
remembers its size and place: macOS keeps them in the app's preferences,
outside the data folder
(`~/Library/Preferences/io.github.legatia.harness-desk.plist`; `defaults
delete io.github.legatia.harness-desk` removes them). Closing it keeps the app running with its
badge; click the Dock icon to bring the window back.

**The menu** (Gweyn Harness, in the menu bar):

| Item | What it does |
|---|---|
| Start Gweyn Harness | runs `harness run` in the background; it keeps running after you quit the app |
| Stop Gweyn Harness | runs `harness stop`: harness exits cleanly on its next tick |
| Open at login | runs `harness autostart on` or `off`; checked when harness starts at login (the app itself doesn't) |
| Provider and key… | the Set up screen with the values in use (`harness config get`); the key is asked for again only when you tick Replace the key, pick a provider whose key is stored under another name, or change the Address to another host (a new port or path on the same host doesn't ask). Under them, Private model: the model, address and format of a keyless server of your own for the conversations set to `/private on` (see Private conversations); shown and not changeable when config.ini's private model is another provider's. While harness runs, it shows `harness config set`'s own line ("send /reload to use it") and goes back to the desk; you send `/reload` in the chat. A key stored in place of another is used after a restart, and it says so instead |
| Reload (⌘R) | loads the desk again |
| Quit Gweyn Harness (⌘Q) | quits the app; harness keeps running |

The commands run the app's own copy of harness, with `--home` set to the
data folder and the PATH harness itself started with. (An app built
without a harness inside runs the one `state/desk.json` names.)

**Building it.** It's built apart from harness, in `desk-app/`, with Xcode's
command line tools, since it links Cocoa and WebKit and harness links
nothing:

```
zig build                     # zig-out/harness-desk.app, for this Mac
zig build test --summary all  # unit tests
zig build smoke               # the app in a window against a stand-in harness (test/fake_harness.py);
                              # DESK_SMOKE_HARNESS=PATH sets up a real harness once more
scripts/package-macos.sh 0.5.1 harness-desk-0.5.1-macos.zip   # both kinds of Mac, with harness and the fit files, signed ad hoc
```

The package needs the fit files: `harness/scripts/pack-desk-assets.sh`
fetches MediaPipe's at their pinned hashes and takes the base head from
the repository, and a missing file stops it with one line.
`DESK_ASSETS=DIR` takes them from a desk-assets folder made already,
by name (`harness/scripts/copy-desk-assets.sh`: the fit files and the
licence and notice files, nothing else the folder holds);
`DESK_ASSETS=none` leaves them out and says so. CI packs them as a release
does and packages from that folder; `sh scripts/test-desk-assets.sh`
checks the two scripts with no network.

```
DESK_ASSETS=none scripts/package-macos.sh 0.0.0 test.zip
```

## Desk app (Windows)

`harness-desk.exe` is the same window on Windows 10 and 11: "Gweyn
Harness" on the taskbar, with the count of what needs you in its title
("Gweyn Harness (2)") and a red dot on its taskbar icon. It behaves as the macOS app
does (what it says before harness runs, getting in by a one-time code,
the menu, what the window may open); what differs:

**Install.** Download `harness-desk-VERSION-windows.zip` from the release
and unpack it anywhere. It is the one download: `harness.exe` is in it,
beside `harness-desk.exe`, with the avatar's fit files in `desk-assets\`,
and the app sets harness up and starts it ("Set up", as on macOS). Keep
the files together. `WebView2Loader.dll` is Microsoft's, passed on under
its licence (`WebView2Loader-LICENSE.txt`), and finds the web view. The
web view itself is Microsoft's WebView2 Runtime, which Windows 11 has and
most Windows 10 machines too; where it is missing the app says so and
offers Microsoft's page to install it. It does the same with a runtime
too old to refuse a download or to tell a page shown inside the desk
from the desk itself: the app doesn't run on one (part of that shows only
when the desk first frames an app: the app says it then, and ends).

**The key.** [Continue] asks for it in a small window of Windows' own,
over the app's: a password field, Save and Cancel. It is not in the web
view. From there it goes through a pipe to `harness secret add NAME
--stdin`, which keeps it in the Credential Manager.

**The first run.** The program is not signed with a certificate, so
Windows asks first ("Windows protected your PC"): More info › Run anyway.

**Opening it.** `harness open` starts it, or brings its window to the
front, on your data folder; started by itself it uses the default one
(`%LOCALAPPDATA%\harness`). One window a data folder: a second start
shows the first.

**The window.** Closing it sends it to the taskbar, with its badge; the
taskbar button brings it back. Quit Gweyn Harness (Ctrl+Q) in the Gweyn
Harness menu ends the app, and harness keeps running. Reload is Ctrl+R or F5. The web
view runs InPrivate, so no cookie or storage outlives the app; its own
working folder is `desk-webview` in the data folder, which also holds the
window's place. An urgent item flashes the taskbar button.

**The floating window.** The button beside the sound button in the desk's
top bar opens a small window that stays on top of the others, out of the
taskbar and Alt+Tab: the portrait, the state ("Resting", "Working",
"Live session", "Needs you", "Urgent", "Quiet hours"; "Not connected" when
harness isn't answering, "Signed out" when the session has ended) and its
line, a new reply for 20 seconds, and under it the first open item (urgent
ones first) whole, with its choices. An urgent item that comes while the
pointer or the keyboard is on those choices waits until it has left them;
the line says "Urgent: 1 more". An item that closes while the pointer is on
its choices or the keyboard in its box keeps its box, without them: how it
closed stands in their place, in the desk's words ("Answered elsewhere.",
"Withdrawn: its run stopped.", "It is closed."), until the pointer has left
the box, or until "Dismiss". The next item's choices take no press in their
first half second. A press counts by when and where it began: held
until after that half second, or until its text or its choice has come into
view, it gives nothing, whatever other key is pressed meanwhile. A key
held down presses once, a choice or a link. Another item that comes or goes
behind the one shown takes no press away; where it moves the choices, the
press gives nothing and the line under them says "The answers moved. Press
again." A live session's line names its app and its end,
and opens the desk, where it is stopped. When harness was updated while the
window was open, the window loads its new page by itself, but only when it has
nothing open: no item, no answer on its way, no reply or outcome still to
read. Otherwise the line says "harness was updated." with "Reload", and the
window loads the page once the item is closed. The item's title is shown whole
(one harness cut goes on in the text under it, as on the desk),
and without one its kind stands there ("Approval"); its text, and the
draft an answer would send, show eight lines and scroll in themselves past
that. While any of it is out of view, "Show all" stands over the choices
and opens the desk. As on the desk, nothing is allowed on a text that
wasn't in view: the choices that allow something take no press until the
title, the text and the draft have each been in view from the first line
to the last, and half a second longer; they are dimmed, and a press says
"Its text isn't in view." The first and the last line of each must have been
in view themselves; what you scroll over between them counts, however fast
(End too). A text that one turn carries past with nothing of it in view
wasn't read, nor what the Tab key or another size of the window scrolls over.
Which letters were in view is kept, so the same words stay read when their
lines break elsewhere. A line is in view in a frame that was drawn and in
the part of the window the owner sees (zoomed with two fingers, a part of
the page; sideways the letter a text begins and ends with counts); blanks and
characters that aren't drawn are no letters. Such a choice is also itself in view when it is
pressed, at least half of it: else it is brought there first and nothing
is sent. "Deny", "Drop" and the like are always on. What was read of an
item, and where its texts stand, is kept while others have the box, as
long as harness lists it; another draft under the same item is read anew.
The code of a character that hides or
reorders text (`\u{202E}`) stands in a box of its own, in the choices
too. The portrait opens the
desk; written answers and the rest of the items are on the desk ("Answer
in words on the desk · 1 more"). Drag it by its top; it keeps its place
(`desk-webview\float-frame`) and grows with what it shows (up to 640 px,
then what is over the choices scrolls), its lower edge staying put: a
reply moves no choice on the screen, and one that leaves the item no room
goes (it is on the desk). Where it would grow over the top of the screen it
stands lower for as long as it is that high, and goes back after; a press
under way as it moves counts for nothing, and the item says so. Its × (or Alt+F4) closes it. The
choice is `[desk] float` in config.ini, so it opens again at the next
start. It is a web view of its own in the desk's InPrivate
session, loads harness's `/desk/float` and nothing else, gets no
microphone, and is let go when closed. It draws the photo, never the 3D
head; with reduced motion it doesn't move at all. Windows only so far.

**What a page may put on screen.** The desk page's `alert` and `confirm`
come in a box of Windows' own, headed "Message from the page" or
"Question from the page". An app shown inside the desk gets no box: its
`alert` returns and its `confirm` answers no. `prompt` answers nothing,
and a page can't hold you with a "leave this page?" question. The web
view's own right-click menu (Print, Save as) is off. The file chooser is
the web view's own: WebView2 gives the app no say in it, so it carries
no line of the app's, where macOS and Linux say that the page can read
the file you choose.

**Building it.** In `desk-app/`, with Microsoft's NuGet package
Microsoft.Web.WebView2 for the header and the loader (pinned by version
and SHA-256 in the script, which downloads and checks it):

    scripts/fetch-webview2.sh ../../webview2   # the pinned package, unpacked
    zig build test                             # the decisions: no window needed
    zig build app -Dwebview2=../../webview2    # zig-out/harness-desk/
    zig build smoke -Dwebview2=../../webview2  # in a window, against a stand-in harness (Git Bash, python)
    scripts/package-windows.sh 0.5.1 harness-desk-0.5.1-windows.zip ../../webview2   # with harness.exe and the fit files

`DESK_SMOKE_HARNESS=PATH\harness.exe` adds the setup once more against
that real harness (a data folder and a file store of the smoke's own, a
provider on a dead local address). `DESK_ASSETS=none` packages without
the fit files.

## Desk app (Linux)

`harness-desk` is the same window on Linux (x86_64), with GTK 3 and
WebKitGTK 4.1. It needs `libgtk-3-0` and `libwebkit2gtk-4.1-0`
installed, on a system at least as new as Ubuntu 24.04 (the release is
built there, against its C library), and behaves as the macOS app does;
what differs:

**Install.** Download `harness-desk-VERSION-linux-x86_64.tar.gz` from the
release and unpack it. It is the one download: `harness` is in it, beside
`harness-desk`, with the avatar's fit files in `desk-assets/`, and the app
sets harness up and starts it ("Set up", as on macOS). Keep them together,
or put the folder on your PATH, where `harness open` finds the app.

**The key.** [Continue] asks for it in a dialog of GTK's own, with an
entry that doesn't show what is typed. It is not in the web view. harness
has no key store on Linux: `harness secret add` keeps it in `secrets/` in
the data folder, in a file only you can read, and the dialog says that
instead of "this computer's key store".

**The window.** The count of what needs you is in the title ("Gweyn
Harness (2)"); an urgent item sets the window's urgency hint, which most desktops
show on the taskbar. Closing the window minimizes it; Quit Gweyn Harness
(Ctrl+Q) ends the app. Nothing of the web view reaches disk. A second
start shows the first window where your session has a D-Bus session bus,
and ends quietly where it has none.

**The pages' sandbox.** The app asks WebKitGTK to run the process that
shows the pages in its sandbox (bubblewrap) wherever bubblewrap can make
a user namespace. Where it can't, the app starts all the same and its
pages run without that sandbox. Ubuntu 24.04 restricts user namespaces
as installed, so this may be your case: `bwrap --unshare-user
--unshare-pid --ro-bind / / true` says (no output: it can). To allow it
until the next restart: `sudo sysctl -w
kernel.apparmor_restrict_unprivileged_userns=0`.

**The microphone.** Recording a message needs GStreamer's "bad" plugin
set, which Ubuntu's WebKitGTK package only suggests: `sudo apt install
gstreamer1.0-plugins-bad`. Without it the web view has no recorder, and
the microphone button says "The microphone isn't available." Hearing
replies needs nothing more than WebKitGTK brings.

**What Linux doesn't have.** WebKitGTK has no speech synthesis, so the
desk speaks only through a provider (`speak =` a provider, or off),
never the browser's own voice. And WebKitGTK doesn't tell the app which
frame of a page is navigating: a link you click to another site opens in
your browser from an app shown inside the desk too, where on macOS and
Windows it goes nowhere; what a script does by itself goes nowhere, as
everywhere. Nor does it say which frame shows a message or asks for a
file. So `alert` and `confirm` come under "Message from the page" or
"Question from the page" whoever asked (the desk frames its apps so that
theirs are not shown at all), `prompt` answers nothing, and the file
chooser says "A page on the desk asks for a file. It can read the file
you choose." for the desk page too. The web view's own right-click menu
is off. On Wayland the window's size is remembered and its place is the
desktop's to choose.

**Building it.** In `desk-app/`, with `libgtk-3-dev` and
`libwebkit2gtk-4.1-dev` (found through pkg-config):

    zig build test     # the decisions: no window needed
    zig build app      # zig-out/harness-desk/harness-desk
    zig build smoke    # in a window (under xvfb-run where there is no display), against a stand-in harness
    scripts/package-linux.sh 0.5.1 harness-desk-0.5.1-linux-x86_64.tar.gz   # with harness and the fit files

`DESK_SMOKE_HARNESS=PATH/harness` and `DESK_ASSETS=none` as on Windows.
