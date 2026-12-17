#!/bin/sh
# SPDX-License-Identifier: GPL-3.0-only
# Copyright (C) 2026 Igor Toledo. No warranty, see LICENSE.md.
#
# pq-upgrade.sh <wgX> <instance uuid>
#
# The instance uuid is no longer used (the script does not restart the
# instance any more); the argument is kept so that existing wrappers and
# cron entries keep working.
#
# Post-quantum PSK for a Mullvad WireGuard tunnel on OPNsense: replaces the
# interface key with an ephemeral peer registered on the relay, with a PSK
# negotiated through KEMs (Classic McEliece + ML-KEM-1024, falling back to
# ML-KEM-1024 alone). Needs the pqpsk helper next to this script.
#
# Meant to run from cron every minute (see pq-mullvad.cron.example):
#  - tunnel without PSK and with a recent handshake: negotiate and apply.
#    OPNsense puts the key from config.xml back on every restart or WAN
#    failover, so this repeats;
#  - tunnel with PSK and no handshake for more than PQ_STALE seconds
#    (default 300): recreate the peer from the configuration OPNsense
#    generated (back to classical), the next pass negotiates again. The
#    interface itself is never destroyed;
#  - negotiation failed: the tunnel stays classical, next try in 10 minutes.
# The relay API has the same in-tunnel address in every Mullvad tunnel (set it
# in PQ_API, see the README). While negotiating, the host route to that address
# is pointed at this interface and then restored (or added and then removed
# when there was none).
# The tunnel needs persistent keepalive or gateway monitoring, so that a new
# handshake happens without user traffic.
#
# Nothing here is stored in config.xml: a firmware update may remove it.
# To disable: remove the cron file and run `configctl wireguard restart <uuid>`
# by hand, preferably with no traffic on the tunnel (see classical() below).
set -u
IF=${1:?interface}; : "${2:?instance uuid}"
DIR=$(dirname "$0")
BIN=$DIR/pqpsk
API=${PQ_API:-}
PORT=${PQ_API_PORT:-1337}
# Seconds without a handshake before a tunnel with PSK is put back to
# classical. 300 is the tested value; 180 is WireGuard's own limit for a
# session without a new handshake.
STALE=${PQ_STALE:-300}
case $STALE in ''|*[!0-9]*) STALE=300 ;; esac
STATE=/var/run/pq-mullvad.$IF.fail
PATH=/sbin:/bin:/usr/sbin:/usr/bin:/usr/local/bin:/usr/local/sbin
log() { logger -t pq-mullvad "$IF: $*"; }
now=$(date +%s)
backoff() { echo "$now" > "$STATE"; }

# Back to the key and peer in the OPNsense config file WITHOUT destroying the
# interface: destroying it while it forwards traffic can panic the kernel.
# Removes the peer, clears the pf states of the listen port (a stale state can
# keep the handshake going out through the wrong WAN) and loads the file
# OPNsense generated for the instance.
classical() {
	port=$(wg show "$IF" listen-port)
	for p in $(wg show "$IF" peers); do wg set "$IF" peer "$p" remove; done
	pfctl -vvss 2>/dev/null | awk -v p="$port" '/^[a-z]/ {h = ($2 == "udp" && $0 ~ ("^[^>]*:" p "[ )]"))}
		h && /id:/ {for (i = 1; i <= NF; i++) {if ($i == "id:") a = $(i+1); if ($i == "creatorid:") print a "/" $(i+1)}}' |
		while read -r id; do pfctl -k id -k "$id" >/dev/null 2>&1; done
	wg syncconf "$IF" "/usr/local/etc/wireguard/$IF.conf" || log "wg syncconf failed"
}

[ -n "$API" ] || { log "PQ_API is not set (in-tunnel address of the relay API)"; exit 1; }
ifconfig "$IF" >/dev/null 2>&1 || exit 0
PEER=$(wg show "$IF" peers)
[ "$(echo "$PEER" | wc -l | tr -d ' ')" = 1 ] && [ -n "$PEER" ] || { log "expected exactly one peer"; exit 1; }
hs=$(wg show "$IF" latest-handshakes | awk '{print $2}')
hs=${hs:-0}
age=$((now - hs))

if [ "$(wg show "$IF" preshared-keys | awk '{print $2}')" != "(none)" ]; then
	if [ "$hs" -gt 0 ] && [ "$age" -le "$STALE" ]; then
		exit 0
	fi
	log "PSK set and no handshake for ${age}s: recreating the peer (back to classical)"
	classical
	exit 0
fi

# No PSK: only negotiate over a working classical tunnel, outside the back-off.
[ "$hs" -gt 0 ] && [ "$age" -le 180 ] || exit 0
last=$(cat "$STATE" 2>/dev/null); last=${last:-0}
if [ $((now - last)) -lt 600 ]; then exit 0; fi

SRC=$(ifconfig "$IF" | awk '/inet /{print $2; exit}')
PARENT=$(wg show "$IF" public-key)
# Only an existing host route is changed and restored; otherwise one is added
# for the negotiation and deleted afterwards.
ORIG=$(route -n get "$API" 2>/dev/null | awk '/interface:/{i=$2} /flags:/{if ($0 ~ /HOST/) h=1} END{if (h) print i}')
ADDED=
T=$(mktemp -d /tmp/pq-mullvad.XXXXXX)
restore() {
	rm -rf "$T"
	if [ -n "$ADDED" ]; then
		route -q delete -host "$API" >/dev/null 2>&1
	elif [ -n "$ORIG" ] && [ "$ORIG" != "$IF" ]; then
		route -q change -host "$API" -iface "$ORIG" >/dev/null 2>&1
	fi
}
trap restore EXIT
trap 'exit 1' INT TERM
if [ -z "$ORIG" ]; then
	route -q add -host "$API" -iface "$IF" >/dev/null 2>&1 || { log "could not add a host route to the API"; backoff; exit 1; }
	ADDED=1
elif [ "$ORIG" != "$IF" ]; then
	route -q change -host "$API" -iface "$IF" >/dev/null 2>&1 || { log "could not point the API route at this tunnel"; backoff; exit 1; }
fi

KEM=cme-mlkem
OUT=$("$BIN" -parent-pubkey "$PARENT" -api "$API:$PORT" -bind "$SRC" -kem "$KEM" 2>"$T/err") || {
	log "cme-mlkem failed ($(cat "$T/err")); trying mlkem"
	KEM=mlkem
	OUT=$("$BIN" -parent-pubkey "$PARENT" -api "$API:$PORT" -bind "$SRC" -kem "$KEM" 2>"$T/err")
} || { log "negotiation failed ($(cat "$T/err")): tunnel stays classical, next try in 10 min"; backoff; exit 1; }
restore; ADDED=; ORIG=; T=$(mktemp -d /tmp/pq-mullvad.XXXXXX)

umask 077
echo "$OUT" | sed -n 1p > "$T/k"
echo "$OUT" | sed -n 2p > "$T/p"
t0=$(date +%s)
wg set "$IF" private-key "$T/k" peer "$PEER" preshared-key "$T/p" || { log "wg set failed: back to classical, next try in 10 min"; backoff; classical; exit 1; }
rm -rf "$T"
# Gateway monitoring and the keepalive trigger the handshake; check for up to 40 s.
i=0
while [ $i -lt 40 ]; do
	h=$(wg show "$IF" latest-handshakes | awk '{print $2}')
	if [ "${h:-0}" -ge "$t0" ]; then
		rm -f "$STATE"
		log "post-quantum PSK active ($KEM), new handshake after $(( $(date +%s) - t0 ))s"
		exit 0
	fi
	sleep 1; i=$((i + 1))
done
log "no handshake after applying the PSK: back to classical, next try in 10 min"
backoff
classical
exit 1
