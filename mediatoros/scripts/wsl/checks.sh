#!/bin/sh
# The checks of the command (tests/NAME.cmake) against the Linux build, run
# from Windows: WSL builds the program, CMake on Windows runs the checks, and
# relay.c starts the Linux program for them. For a PC whose WSL has no CMake.
# Run in Git Bash, in the project's folder, with zig and cmake on PATH:
#
#   scripts/wsl/checks.sh ZIG_IN_LINUX WORK [NAME ...]
#
# ZIG_IN_LINUX  the zig of the WSL side, as Linux names it
# WORK          a folder on a Windows drive for the build's results and the
#               checks' files, as Windows names it with forward slashes
#               (D:/tmp/checks): one that is not there yet, an empty one, or
#               one this script made before, which it empties first. Any
#               other folder with something in it is left alone
# NAME          which checks (default: speak voice pictures finetune run wan;
#               args and daemon cannot be run this way, see relay.c)
# RELAY_DISTRO  in the environment: the WSL distribution, if not the default
set -u
zig_linux=${1:?the zig of the Linux side, e.g. /opt/zig/zig}
work=${2:?a work folder, e.g. D:/tmp/checks}
shift 2
[ $# -gt 0 ] || set -- speak voice pictures finetune run wan
case "$work" in [A-Za-z]:/*) ;; *) echo "WORK has to be like D:/tmp/checks" >&2; exit 2;; esac
# a folder is emptied below: never a drive itself, and never one that is not this script's
[ -n "$(printf %s "$work" | cut -c4- | tr -d './')" ] || { echo "WORK has to be a folder on the drive, not the drive: like D:/tmp/checks" >&2; exit 2; }
mark="$work/made-by-checks.sh"
if [ -e "$work" ] && [ ! -f "$mark" ] && { [ ! -d "$work" ] || [ -n "$(ls -A "$work" 2>/dev/null)" ]; }; then
  echo "$work is there and is not empty: name a folder that is not there yet, or empty this one yourself" >&2; exit 2
fi
drive=$(printf %s "$work" | cut -c1 | tr 'A-Z' 'a-z')
work_linux="/mnt/$drive$(printf %s "$work" | cut -c3-)"
here_win=$(pwd -W 2>/dev/null || pwd)
here_linux="/mnt/$(printf %s "$here_win" | cut -c1 | tr 'A-Z' 'a-z')$(printf %s "$here_win" | cut -c3-)"
if [ -f "$mark" ]; then rm -rf "$work"; fi
mkdir -p "$work/lin" "$work/relay" && : > "$mark" || exit 1
wsl() { if [ -n "${RELAY_DISTRO:-}" ]; then MSYS_NO_PATHCONV=1 wsl.exe -d "$RELAY_DISTRO" "$@"; else MSYS_NO_PATHCONV=1 wsl.exe "$@"; fi; }

# 1. build under Linux, in /tmp; a stand-in for cmake notes where the results are
cat > "$work/build.sh" <<'LINUX'
set -e
t=/tmp/mediatoros-checks-$$; rm -rf $t; mkdir -p $t/src
cd "$1" && tar cf - --exclude=.zig-cache --exclude=zig-out --exclude=.git --exclude=build-win . | (cd $t/src && tar xf -)
printf '#!/bin/sh\necho "$@" >> %s/args\n' $t > $t/note && chmod +x $t/note
cd $t/src && "$2" build test -j2 -Donly=cli-speak -Dcmake=$t/note --cache-dir $t/cache --prefix $t/out > $t/log 2>&1 || { tail -20 $t/log; rm -rf $t; exit 1; }
for a in $(head -1 $t/args); do case "$a" in -DMEDIATOROS=*|-DPLAIN=*|-DTRAIN=*|-DTINY=*|-DWANTOOL=*) cp "${a#*=}" "$3/lin/";; esac; done
cd /; rm -rf $t
LINUX
wsl --exec sh "$work_linux/build.sh" "$here_linux" "$zig_linux" "$work_linux" || { echo "the Linux build failed" >&2; exit 1; }
for f in mediatoros make_model wan_time libfake_llama_OK.so libfake_llama_TRAIN.so; do
  [ -f "$work/lin/$f" ] || { echo "the Linux build left no $f" >&2; exit 1; }
done

# 2. the relay, once for each program the checks start
zig cc -O1 -municode -Wno-comment scripts/wsl/relay.c -o "$work/relay/mediatoros.exe" || exit 1
cp "$work/relay/mediatoros.exe" "$work/relay/make_model.exe"
cp "$work/relay/mediatoros.exe" "$work/relay/wan_time.exe"

# 3. the checks
export RELAY_DIR="$work/lin"
failed=0
for name in "$@"; do
  mkdir -p "$work/run/$name"
  if (cd "$work/run/$name" && cmake "-DMEDIATOROS=$work/relay/mediatoros.exe" "-DSRC=$here_win" "-DPLAIN=$work/lin/libfake_llama_OK.so" \
        "-DTRAIN=$work/lin/libfake_llama_TRAIN.so" "-DTINY=$work/relay/make_model.exe" "-DWANTOOL=$work/relay/wan_time.exe" -P "$here_win/tests/$name.cmake" > "../$name.log" 2>&1); then
    echo "$name: passes against the Linux build"
  else
    echo "$name: FAILS against the Linux build:"; tail -12 "$work/run/$name.log"; failed=1
  fi
done
exit $failed
