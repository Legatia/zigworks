#!/bin/bash
# The node on a Raspberry Pi (Raspberry Pi OS 12 or later, with
# NetworkManager), with a Wi-Fi of its own beside the one the Pi is on.
#
#   sudo ./pi-wifi.sh up [--ssid NAME] [--password TEXT] [--move-band] [--secure-only]
#   sudo ./pi-wifi.sh status
#   sudo ./pi-wifi.sh down
#
# Nothing is kept over a restart of the Pi: `down`, or a restart, and it is as
# it was. Those who join reach the node and nothing else, neither the network
# the Pi is on nor the internet.
#
# The Pi has one radio. While it stays on its own Wi-Fi, the node's Wi-Fi has
# to be on the same channel, and some 5 GHz channels (52 to 144) are ones on
# which a Pi may not open a network. --move-band then puts the Pi on the
# 2.4 GHz side of its Wi-Fi until `down` or a restart; its connection drops
# for some seconds.
#
# --secure-only: the plain page only leads to the https one, so nothing that is
# written goes over the air without encryption of its own. Every phone then
# meets the warning about the certificate, to text as well.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
BIN=${LANTERN_BIN:-$HERE/lantern}
STA=${LANTERN_STA:-wlan0}
AP=lantern0
NET=10.77.0
RUN=/run/lantern
SSID=LANTERN
PASSWORD=
MOVE=no
PLAIN=texts
DNSMASQ=/usr/sbin/dnsmasq
export PATH=$PATH:/usr/sbin:/sbin

die() { echo "pi-wifi: $*" >&2; exit 1; }
[ "$(id -u)" = 0 ] || die "run it with sudo"
cmd=${1:-help}; shift 2> /dev/null || true
while [ $# -gt 0 ]; do
    case "$1" in
    --ssid) SSID=${2:?}; shift 2 ;;
    --password) PASSWORD=${2:?}; shift 2 ;;
    --move-band) MOVE=yes; shift ;;
    --secure-only) PLAIN=link; shift ;;
    *) die "$1: not understood" ;;
    esac
done

# each rule is put in by `up` and taken out by `down`, and is marked as ours
rules() { # -I or -D
    local op=$1 mark="-m comment --comment lantern"
    # put in first, so that it comes last: the node's address is for its own
    # Wi-Fi (and the Pi itself), not for the network the Pi is on
    iptables -w "$op" INPUT -d $NET.1 $mark -j DROP
    iptables -w "$op" INPUT -i lo -d $NET.1 $mark -j ACCEPT
    # all else on the Pi (its SSH, its own web pages) is closed to those who
    # join, by any address the Pi has
    iptables -w "$op" INPUT -i $AP $mark -j DROP
    for port in 8080 8443 53; do iptables -w "$op" INPUT -i $AP -d $NET.1 -p tcp --dport $port $mark -j ACCEPT; done
    iptables -w "$op" INPUT -i $AP -d $NET.1 -p udp --dport 53 $mark -j ACCEPT
    # (a phone without an address yet asks everyone)
    iptables -w "$op" INPUT -i $AP -p udp --dport 67 $mark -j ACCEPT
    iptables -w "$op" FORWARD -i $AP $mark -j DROP
    iptables -w "$op" FORWARD -o $AP $mark -j DROP
    iptables -w -t nat "$op" PREROUTING -i $AP -p tcp --dport 80 $mark -j REDIRECT --to-ports 8080
    iptables -w -t nat "$op" PREROUTING -i $AP -p tcp --dport 443 $mark -j REDIRECT --to-ports 8443
}

freq() { iw dev "$STA" link 2> /dev/null | sed -n 's/.*freq: \([0-9]*\).*/\1/p'; }
channel_of() { if [ "$1" -lt 3000 ]; then echo $((($1 - 2407) / 5)); else echo $((($1 - 5000) / 5)); fi; }
radar() { [ "$1" -ge 5260 ] && [ "$1" -le 5720 ]; }

down() {
    systemctl stop lantern-node lantern-dns lantern-undo.timer 2> /dev/null
    systemctl reset-failed lantern-node lantern-dns 2> /dev/null
    nmcli -t -f NAME con show 2> /dev/null | grep -qx lantern-ap && nmcli con delete lantern-ap > /dev/null
    [ -e /sys/class/net/$AP ] && iw dev $AP del
    # (last, when nobody is on it any more; one that isn't there is no harm)
    if [ -e $RUN/rules ]; then rules -D 2> /dev/null; rm -f $RUN/rules; fi
    if [ -s $RUN/moved ]; then
        # its name, and the band it was set to ("": none)
        local con band; { read -r con; read -r band; } < $RUN/moved; rm -f $RUN/moved
        nmcli con modify --temporary "$con" 802-11-wireless.band "$band" && nmcli con up "$con" > /dev/null
    fi
    rm -rf $RUN
}

case "$cmd" in
up)
    [ -x "$BIN" ] || die "no lantern program at $BIN"
    [ -x $DNSMASQ ] || die "no dnsmasq (apt install dnsmasq-base)"
    command -v nmcli iw iptables > /dev/null || die "nmcli, iw and iptables are needed"
    [ -e /sys/class/net/$AP ] && die "it is up already (down first)"
    [ -z "$PASSWORD" ] || [ ${#PASSWORD} -ge 8 ] || die "a Wi-Fi password has 8 characters or more"
    # letters and digits that can't be taken for one another
    [ -n "$PASSWORD" ] || PASSWORD=$(tr -dc 'abcdefghkmnpqrstuvwxyz2345679' < /dev/urandom 2> /dev/null | head -c 10)
    mkdir -p $RUN; chmod 700 $RUN
    # (handed on in files and pipes: a program's arguments can be read by all)
    (umask 077; printf '%s\n' "$PASSWORD" > $RUN/password)
    trap 'echo "pi-wifi: stopped at: $BASH_COMMAND (line $LINENO); undoing" >&2; trap "" INT TERM HUP; trap - ERR; down; exit 1' ERR INT TERM HUP
    set -E
    f=$(freq)
    if [ -n "$f" ] && radar "$f"; then
        [ $MOVE = yes ] || { trap - ERR; rm -rf $RUN; die "the Pi is on channel $(channel_of "$f"), where it may not open a network. With --move-band it moves to the 2.4 GHz side of the same Wi-Fi meanwhile"; }
        con=$(nmcli -g GENERAL.CONNECTION device show "$STA")
        was=$(nmcli -g 802-11-wireless.band con show "$con")
        printf '%s\n' "$con" "$was" > $RUN/moved
        nmcli con modify --temporary "$con" 802-11-wireless.band bg
        nmcli con up "$con" > /dev/null
        for _ in $(seq 1 20); do f=$(freq); [ -n "$f" ] && ! radar "$f" && break; sleep 1; done
        if radar "${f:-5500}"; then false; fi
    fi
    if [ -n "$f" ]; then ch=$(channel_of "$f"); else ch=6; fi
    band=bg; [ "$ch" -gt 14 ] && band=a
    iw dev "$STA" interface add $AP type __ap
    # an address of its own: the radio's with the "made up" bit set
    mac=$(cat "/sys/class/net/$STA/address")
    ip link set $AP address "$(printf '%02x' $((0x${mac%%:*} | 2 ^ 4)))":"${mac#*:}"
    nmcli device set $AP managed yes
    nmcli con add save no type wifi con-name lantern-ap ifname $AP autoconnect no ssid "$SSID" \
        802-11-wireless.mode ap 802-11-wireless.band $band 802-11-wireless.channel "$ch" \
        802-11-wireless-security.key-mgmt wpa-psk 802-11-wireless-security.proto rsn 802-11-wireless-security.pairwise ccmp \
        802-11-wireless-security.pmf 1 \
        ipv4.method manual ipv4.addresses $NET.1/24 ipv4.never-default yes ipv6.method disabled > /dev/null
    printf 'set 802-11-wireless-security.psk %s\nsave temporary\nquit\n' "$PASSWORD" | nmcli con edit lantern-ap > /dev/null
    # (before anyone can join, and marked first: half of them are taken out too)
    touch $RUN/rules
    rules -I
    nmcli con up lantern-ap > /dev/null
    # every name leads to the node, and so does the way out that phones are
    # told of: Android takes a Wi-Fi without one for broken, and leaves it.
    # (an hour: addresses of phones that are gone are free again soon)
    systemd-run --quiet --collect --unit=lantern-dns $DNSMASQ --keep-in-foreground --conf-file=/dev/null --no-resolv --no-hosts \
        --interface=$AP --except-interface=lo --bind-interfaces --dhcp-range=$NET.10,$NET.250,255.255.255.0,1h --dhcp-authoritative \
        --dhcp-leasefile=$RUN/leases --address=/#/$NET.1
    # MemoryMax needs the kernel's memory control, which Raspberry Pi OS starts
    # without; LimitDATA holds there too (a megabyte of it is a thread's stack)
    systemd-run --quiet --collect --unit=lantern-node --description="lantern: the node" -p DynamicUser=yes -p StateDirectory=lantern -p ProtectHome=yes -p ProtectSystem=strict \
        -p PrivateTmp=yes -p NoNewPrivileges=yes -p "RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX" -p Restart=on-failure \
        -p MemoryMax=400M -p LimitDATA=1G -p LoadCredential=wifi:$RUN/password \
        "$BIN" serve --listen $NET.1 --http 8080 --https 8443 --seen-http 80 --seen-https 443 --state /var/lib/lantern --plain $PLAIN \
        --title "$SSID" --wifi "$SSID" --password-file '${CREDENTIALS_DIRECTORY}/wifi'
    sleep 2
    # (each on its own line: `a && b` with a failing sets off no trap)
    systemctl is-active --quiet lantern-node
    systemctl is-active --quiet lantern-dns
    trap - ERR INT TERM HUP
    echo "Wi-Fi:    $SSID (channel $ch)"
    echo "Password: $PASSWORD"
    if [ $PLAIN = link ]; then echo "Page:     https://$NET.1/   (http://$NET.1/ leads there)"
    else echo "Page:     http://$NET.1/   for calls: https://$NET.1/"; fi
    ;;
status)
    systemctl is-active lantern-node lantern-dns | paste -sd' '
    iw dev $AP info 2> /dev/null | grep -E 'ssid|channel' || echo "not up"
    iw dev $AP station dump 2> /dev/null | grep -c '^Station' | sed 's/$/ phone(s) on it/'
    ;;
down) down; echo "down" ;;
*) sed -n '2,20p' "$0"; exit 2 ;;
esac
