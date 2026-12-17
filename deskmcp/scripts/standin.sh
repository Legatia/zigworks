#!/bin/sh
# A stand-in for headdesk, headsight and limactl, for scripts/smoke.sh. It
# answers in their words from a little state in $STANDIN (a folder): a
# number that grows with every input (the hash and the picture's shade come
# from it), whether the desktop runs, and every command line it was given
# (calls.txt). Its pictures are deskmcp's own test frames ($DESKMCP).
# It reads options as headdesk 0.2.0 and headsight 0.3.0 do: after `--`
# every word is a name or a text. Files in $STANDIN change what it says:
#   version-headsight, version-headdesk   the version it prints
#   screen-off    Screen Recording is off: windows, shot and hash exit 3
#   dashes        the desktop has a button called --x
#   guard-off, guard-says                 see guard below
# It leaves `prompted` there when headsight windows was run without
# --no-prompt: the real one could then put macOS's prompt on the screen.
# Usage: standin.sh headdesk|headsight|limactl ARGS...
set -u
S=$STANDIN
AS=$1
shift
echo "$AS $*" >>"$S/calls.txt"

if [ "$AS" = limactl ]; then
	# limactl shell --workdir / VM -- PROGRAM ARGS...
	[ "$1" = list ] && { [ "$4" = testvm ] && echo Running; exit 0; }
	while [ "$1" != -- ]; do shift; done
	shift
	exec "$@"
fi

state() { cat "$S/state" 2>/dev/null || echo 1; }
bump() { echo $(($(state) + 1)) >"$S/state"; }
cmd=$1
shift
if [ "$AS" = headsight ] && [ "$cmd" = act ]; then
	cmd=$1
	shift
fi
# The words of a command that are not options: --x VALUE, switches, and
# after -- every word as it is. The first two go to P1 and P2, the value of
# --name to NAME. An option neither program knows ends it with exit 2.
words() {
	P1=
	P2=
	NP=0
	NAME=
	PROMPT=yes
	while [ $# -gt 0 ]; do
		case "$1" in
		--)
			shift
			for w; do
				NP=$((NP + 1))
				[ $NP -eq 1 ] && P1=$w
				[ $NP -eq 2 ] && P2=$w
			done
			return 0
			;;
		--name)
			NAME=$2
			shift
			;;
		--role | --nth | --app | --window | --button | --max) shift ;;
		--no-prompt) PROMPT=no ;;
		--double | --all) ;;
		--?*)
			echo "$AS: unknown option $1" >&2
			exit 2
			;;
		*)
			NP=$((NP + 1))
			[ $NP -eq 1 ] && P1=$1
			[ $NP -eq 2 ] && P2=$1
			;;
		esac
		shift
	done
}

case "$cmd" in
version)
	if [ "$AS" = headsight ]; then v=0.3.0; else v=0.2.0; fi
	[ -f "$S/version-$AS" ] && v=$(cat "$S/version-$AS")
	echo "$AS $v"
	exit 0
	;;
guard)
	# headsight guard: without the permission ($S/guard-off) it says so and
	# ends; else it says ready, then what $S/guard-says holds, and stays
	# until its input ends.
	if [ -f "$S/guard-off" ]; then
		echo 'permission: Input Monitoring is off for "Terminal". System Settings > Privacy & Security > Input Monitoring.' >&2
		exit 3
	fi
	echo ready
	[ -f "$S/guard-says" ] && cat "$S/guard-says"
	cat >/dev/null
	echo ended >"$S/guard-ended"
	exit 0
	;;
check) [ "$AS" = headdesk ] && echo "sandbox yes" || printf 'host app="Terminal"\naccessibility yes\nscreen-recording yes\ninput-monitoring yes\nscreen unlocked\n'; exit 0 ;;
box)
	case "$1" in
	diff) printf 'added   /root/note.txt\n1 changed in box %s\n' "$2" ;;
	reset) : >"$S/box-reset" ;;
	esac
	exit 0
	;;
esac
if [ "$AS" = headdesk ]; then
	name=$1
	shift
	if [ "$cmd" = start ]; then
		: >"$S/running"
		echo "started $name pid=1 size=640x400 box=$name"
		exit 0
	fi
	if [ ! -e "$S/running" ]; then
		echo "headdesk: no desktop named $name (see \`headdesk list\`)" >&2
		exit 4
	fi
fi

if [ "$AS" = headsight ]; then
	case "$cmd" in
	windows)
		words "$@"
		[ "$PROMPT" = no ] || : >"$S/prompted"
		;;
	esac
	case "$cmd" in
	windows | shot | hash)
		if [ -f "$S/screen-off" ]; then
			echo 'permission: Screen Recording is off for "Terminal". System Settings > Privacy & Security > Screen Recording.' >&2
			exit 3
		fi
		;;
	esac
fi

tree() {
	cat <<'TREE'
app "demo"
  application "Demo" at=0,0 size=640x400 window=1
    push button "Pay now" at=10,10 size=100x30 window=1
      label "Pay now" at=20,15 size=60x20 window=1
    push button "Open" at=200,10 size=100x30 window=1
    text box "Name" at=10,100 size=300x30 window=1 focused editable
TREE
	[ -e "$S/saved" ] && echo '    label "Saved" at=10,200 size=60x20 window=1'
	[ -e "$S/dashes" ] && echo '    push button "--x" at=400,10 size=100x30 window=1'
	return 0
}

case "$cmd" in
status) echo "demo size=640x400 windows=1" ;;
kill) rm -f "$S/running" ;;
windows)
	if [ "$AS" = headsight ]; then echo 'id=7 app="Demo" title="Demo" size=640x400 at=0,0'; else
		echo 'window 1 toplevel at=0,0 size=640x400 keyboard app=demo title="Demo"'
	fi
	;;
hash) printf '%016x\n' $(($(state) * 7919)) ;;
shot)
	"$DESKMCP" test-frame 640x400 $(($(state) % 200)) >"$1" || exit 2
	echo "shot file=$1 size=640x400 bytes=1"
	;;
step) echo "frames=1 quiet=yes" ;;
wait | record | focus | move | scroll | key | type) [ "$cmd" = wait ] || [ "$cmd" = record ] || bump ;;
tree) tree ;;
find)
	words "$@"
	if [ $NP -ne 1 ]; then
		echo "$AS: find takes one text" >&2
		exit 2
	fi
	found=$(tree | grep -v '^app ' | grep -v '^ *label "Pay now"' | grep -v application | grep -i -e "\"[^\"]*$P1[^\"]*\"" | sed 's/^ *//')
	if [ -z "$found" ]; then
		echo "nothing is called that"
		exit 1
	fi
	echo "$found" | sed 's/^/click=50,25 /'
	;;
click)
	words "$@"
	bump
	# a click on Open saves, after a while (two looks later)
	[ "$NAME" = Open ] && : >"$S/saved"
	echo "at=50,25 window=1"
	;;
press)
	words "$@"
	if [ $NP -ne 1 ]; then
		echo "$AS: press takes one name" >&2
		exit 2
	fi
	bump
	echo "pressed push button \"$P1\""
	;;
fill)
	words "$@"
	if [ $NP -ne 2 ]; then
		echo "$AS: fill takes a field and a text" >&2
		exit 2
	fi
	bump
	echo "filled text box \"$P1\""
	;;
*) echo "$AS: unknown command: $cmd" >&2; exit 2 ;;
esac
exit 0
