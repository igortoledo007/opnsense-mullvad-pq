# opnsense-mullvad-pq

[![Quality Gate Status](https://sonarcloud.io/api/project_badges/measure?project=igortoledo007_opnsense-mullvad-pq&metric=alert_status)](https://sonarcloud.io/summary/new_code?id=igortoledo007_opnsense-mullvad-pq) [![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/igortoledo007/opnsense-mullvad-pq/badge)](https://scorecard.dev/viewer/?uri=github.com/igortoledo007/opnsense-mullvad-pq)

Post-quantum pre-shared keys for Mullvad WireGuard tunnels on OPNsense (FreeBSD).

> Independent project, not affiliated with or supported by Mullvad VPN AB, the OPNsense project or Deciso B.V.
> Experimental: read the caveats before using it on a firewall you depend on.

## Why

The WireGuard handshake uses X25519 only, so recorded traffic could be decrypted by a future quantum computer
("harvest now, decrypt later"). The protocol's answer is the optional pre-shared key. Mullvad negotiates such a key
through post-quantum KEMs over a gRPC API inside the tunnel and installs it on an *ephemeral peer*. Their tool for
static configurations, [`mullvad-upgrade-tunnel`](https://github.com/mullvad/wgephemeralpeer), does not fit OPNsense:

- it does not build for FreeBSD without cgo (the `wgctrl` FreeBSD backend needs `libnv`);
- it rewrites the interface itself and expects `wg-quick` with `PostUp`, while on OPNsense the interface is owned by
  `config.xml` and every restart or WAN failover puts the original key back.

## What is here

| Path | What it does |
|---|---|
| `pqpsk/` | Small pure-Go helper. Registers the ephemeral peer on the relay (same protobuf API as the Mullvad tool) and prints the ephemeral private key and the PSK. Never touches the interface. |
| `scripts/pq-upgrade.sh` | Idempotent script for one tunnel: negotiates when the peer has no PSK, applies with `wg set`, verifies the new handshake, falls back to the classical tunnel on failure without restarting the instance. |
| `scripts/pq-all.sh.example` | Wrapper that runs the tunnels one at a time. |
| `scripts/pq-mullvad.cron.example` | Cron entry, every minute, under `lockf`. |
| `patches/wireguard-status-instance-name.diff` | Optional patch for the OPNsense status page, see [Status page](#status-page). |

The PSK is the XOR of the shared secrets of Classic McEliece 460896 and ML-KEM-1024 (`-kem cme-mlkem`, the default),
or ML-KEM-1024 alone (`-kem mlkem`). The script tries `cme-mlkem` first and falls back to `mlkem` when that fails
for any reason, a timeout included; the log line says which one is active. It is mixed into the normal WireGuard handshake, so the session is never weaker
than the classical one.

## Build

Go 1.26 or newer, on any OS:

```sh
cd pqpsk
CGO_ENABLED=0 GOOS=freebsd GOARCH=amd64 go build -trimpath -buildvcs=false -ldflags "-s -w -buildid=" -o pqpsk .
```

## Install on OPNsense

```sh
mkdir -p /usr/local/opnsense/scripts/pq-mullvad
# copy pqpsk, pq-upgrade.sh and pq-all.sh (from the example, with PQ_API, your interfaces and instance UUIDs)
chmod 755 /usr/local/opnsense/scripts/pq-mullvad/*
# try one tunnel by hand first
PQ_API=<relay API address> /usr/local/opnsense/scripts/pq-mullvad/pq-upgrade.sh wg0 <instance uuid>
wg show wg0 preshared-keys          # must not say (none)
grep pq-mullvad /var/log/system/latest.log
# then enable the cron job
cp scripts/pq-mullvad.cron.example /usr/local/etc/cron.d/pq-mullvad.cron   # from this repository
```

`PQ_API` is the in-tunnel address of the relay API, without the port (`PQ_API_PORT`, default 1337): the default of
the `-api-address` flag of `mullvad-upgrade-tunnel` (`DefaultAPIAddress` in `ephemeralpeer.go` of
[mullvad/wgephemeralpeer](https://github.com/mullvad/wgephemeralpeer)). It is deliberately not hardcoded here.

The tunnel needs persistent keepalive or gateway monitoring: the script waits for a new handshake after applying
the PSK, and a tunnel with a PSK and no handshake for 5 minutes is put back to classical (see below).

The instance UUID is still a required argument, for compatibility with existing wrappers, but it is no longer used.

To undo: remove the cron file and run `configctl wireguard restart <instance uuid>` by hand, preferably with no
traffic on the tunnel. Nothing is written to `config.xml`.

## Back to classical

When a tunnel with a PSK has no handshake for `PQ_STALE` seconds, or when a step after the negotiation fails, the
script goes back to the key and peer of the OPNsense configuration. It does not restart the instance:

1. the peer is removed with `wg set <wgX> peer <key> remove`;
2. the pf states of the listen port of the interface are cleared, because a stale state can keep the handshake going
   out through the wrong WAN;
3. `wg syncconf <wgX> /usr/local/etc/wireguard/<wgX>.conf` loads the file OPNsense generated for the instance.

The next cron run negotiates a new PSK. The first published version of the script ran
`configctl wireguard restart` here, which destroys and recreates the interface. On the firewall this was developed
on, destroying a WireGuard interface while it was forwarding traffic ended in a kernel panic once, on 2026-12-13 (the
restart came from a local gateway hook, not from this script, but it was the same operation), and in a lab VM the
same `ifconfig destroy` under traffic was still hanging after almost two minutes. Recreating only the peer avoids
the operation altogether: the interface itself is not touched.

`PQ_STALE` (seconds, default 300) is the time without a handshake that triggers this. 300 is the value in use and
tested. WireGuard itself gives up on a session after 180 seconds without a new handshake, so 180 is the lowest value
that makes sense; it shortens the outage by about two minutes but has not been tested in production, and a lower
threshold recreates the peer sooner during a burst of packet loss on the WAN.

## Status page

After the upgrade, VPN > WireGuard > Status shows the interface row of the tunnel with an empty name. The upgrade
replaces the private key of the interface with an ephemeral one, and the page looks the name up by device and
configured public key. Nothing is wrong with the tunnel, and the Device column still identifies the instance.

`patches/wireguard-status-instance-name.diff` is an optional four-line change to an OPNsense core file
(`ServiceController.php` of the WireGuard API, 2-Clause BSD): when that lookup fails for an interface row, the
instance name of the device is used. Peer rows are not touched.

```sh
cd /usr/local
cp opnsense/mvc/app/controllers/OPNsense/Wireguard/Api/ServiceController.php /root/ServiceController.php.orig
patch -C -p2 < /path/to/wireguard-status-instance-name.diff   # dry run
patch -p2 < /path/to/wireguard-status-instance-name.diff
```

Reload the status page afterwards. To undo, run the same `patch` command with `-R`, or copy the saved file back. It
is a local change to a file owned by the `opnsense` package: a firmware update overwrites it. Made against 26.7.11.

## Tested versions

| OPNsense | Result |
|---|---|
| 26.7.10p2 (amd64) | Installed and measured here (see below). |
| 26.7.11 (amd64) | Kept working across the update: after the reboot both tunnels had the PSK back in about 3 minutes, with no manual step. In daily use since, including everything under [In operation](#in-operation). |

Not tested on any other version or architecture.

`pqpsk` follows the dependencies of `wgephemeralpeer` 1.0.7 (`x/net` 0.64.0, `x/crypto` 0.60.0, `x/sys` 0.50.0,
`x/text` 0.44.0 and the CIRCL fork), except gRPC, which is at 1.86.0 (1.0.7 uses 1.83.2). The release binary is
built with Go 1.27.5 and `govulncheck` reports nothing reachable in it. The previous build had four reachable findings in `x/net`, all denial
of service in HTTP/2 (GO-2026-6617, GO-2026-6612, GO-2026-6611, GO-2026-6603).

## Measured

OPNsense 26.7.10p2, two Mullvad tunnels, `cme-mlkem`:

| | 7 ms tunnel | 240 ms tunnel |
|---|---|---|
| Full negotiation against the real relay | 1.5 s | 3.5 s |
| Handshake after applying the PSK | 1 s | 1 s |
| Rekeys (every 2 min) with the PSK | working, 0% loss | working, 0% loss |

After a deliberate restart of one instance the PSK was back in about 15 seconds.

### Simulated WAN failover

Measured on 2026-12-07 with the first published version of the script. The primary WAN gateway was forced down in
the OPNsense configuration (the link itself stayed up), so the firewall moved to the second WAN, and then it was
brought back. Same two tunnels, 26.7.10p2:

| | Primary to backup | Back to primary |
|---|---|---|
| Default route on the other WAN | under 25 s | under 20 s |
| Tunnels up again after the WireGuard restart (without PSK) | about 10 s | about 10 s |
| PSK negotiated again on both tunnels | about 60 s after the restart | about 60 s after the restart |

So each switch leaves a window of about one minute in which the tunnels run with the classic handshake only, until
the next cron run. No negotiation failed.

### In operation

OPNsense 26.7.11, the same two tunnels, with the peer recreation described above (14 to 16 December 2026):

| Event | Result |
|---|---|
| Session with PSK lost on its own, both tunnels on the same morning | Detected after 329 s and 338 s (the 300 s threshold plus the cron interval), peer recreated, PSK back about 1 minute later. No manual step. |
| WAN failover in normal operation, outside any test: primary WAN gateway alarm, default route on the backup WAN for 9 minutes and back | PSK negotiated again on both tunnels about 1 minute after each switch, with `cme-mlkem`. |
| WAN failover test with about 530 Mbit/s leaving through one of the tunnels (about 50 Mbit/s on the way back, the limit of the backup WAN) | Both switches done, interfaces not destroyed (same interface index), no panic, PSK back after each switch. |
| Peers recreated by hand, one tunnel at a time | New handshake in 2 s, PSK back in under a minute, first negotiation of the new `pqpsk` build against the real relay. |

On this firewall a separate local gateway hook, which is not part of this repository, moves the tunnels to the other
WAN in a failover, also by recreating the peer. This repository only covers what happens next: the tunnel comes back
without the PSK and the script negotiates it again.

## Caveats

- In use since 2026-12-07 on one firewall: days, not months.
- Mullvad does not document how long an ephemeral peer stays valid. Here the session with PSK was lost three times,
  about 65, 30 and 30 hours after the negotiation, and one ran for at least 131 hours: no fixed lifetime, from very
  few samples. The script recreates the peer when a tunnel with PSK has no handshake for `PQ_STALE` seconds (default
  300) and negotiates again, so each loss is an outage of 5 to 6 minutes on that tunnel.
- After every WireGuard restart, peer recreation or WAN failover the tunnel is classical for up to about a minute,
  until cron runs.
- The script never destroys the interface, but OPNsense itself still does when the instance or the WireGuard service
  is restarted (from the GUI, `configctl` or a gateway hook). See [Back to classical](#back-to-classical).
- If `wg syncconf` fails while going back to classical, the interface is left without a peer and the script only logs
  `expected exactly one peer` from then on; the instance has to be restarted by hand. Not seen so far.
- If the negotiation or any later step fails the tunnel stays up without the PSK (fail open) and the script retries
  after 10 minutes.
  Check the `pq-mullvad` tag in the system log.
- The files live outside `config.xml`: a firmware update may remove them and they are not in the configuration backup.
- Each tunnel must have exactly one peer.
- VPN > WireGuard > Status shows the interface row of an upgraded tunnel without a name. It is cosmetic, see
  [Status page](#status-page).
- With more than one Mullvad tunnel, the in-tunnel API address is the same in all of them; the script points the
  host route at the tunnel being upgraded for a few seconds (up to about 20 s when the relay does not answer). When
  there is no host route it adds one and removes it afterwards; that path has not been tested on a live firewall.
- Mullvad's blog mentions ML-KEM-1024 + HQC-256; the public `wgephemeralpeer` code only has Classic McEliece, Kyber
  and ML-KEM. This helper supports Classic McEliece and ML-KEM.

## License and credits

GPL-3.0-only, see `LICENSE.md`. No warranty. `pqpsk` is derived from
[mullvad/wgephemeralpeer](https://github.com/mullvad/wgephemeralpeer) (GPL-3.0) and uses
[mullvad/rsw-proto](https://github.com/mullvad/rsw-proto) and Mullvad's fork of
[CIRCL](https://github.com/cloudflare/circl).

Written and tested with the help of Claude (Anthropic), a mix of the Fable 5.2 and Opus 5.5 models.

## Signature

Every release file has a detached Ed25519 signature beside it (`<file>.sig`), made with the key in
[igortoledo-pkg.pub](igortoledo-pkg.pub). SHA-256 of the public key (DER):
`f4b8106502ac77152453e15664e876e3e3490d6225cbb8d5ab3df3dc4b52c521`. To check it, with the OpenSSL that ships with
OPNsense:

```sh
openssl pkeyutl -verify -rawin -pubin -inkey igortoledo-pkg.pub -in <file> -sigfile <file>.sig
```
