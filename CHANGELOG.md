# Changelog

## 1.1.1 - 2026-12-22

- `pqpsk`: gRPC 1.86.0 (was 1.83.2), with `protobuf` 1.36.12 and the matching `genproto`. A dependency update: no
  change to the code or to the protocol, and `govulncheck` reported nothing reachable before or after.
- The release binary is now built without a build id or version control data
  (`-trimpath -buildvcs=false -ldflags "-s -w -buildid="`, Go 1.27.5), so the same source gives the same bytes.
- OpenSSF Scorecard, `govulncheck` and Dependabot run on the repository; GitHub Actions are pinned by commit.
- `SECURITY.md`: how to report a vulnerability.

## 1.1.0 - 2026-12-16

- `pq-upgrade.sh` no longer restarts the WireGuard instance to go back to the classical tunnel. The three calls to
  `configctl wireguard restart` were replaced by a peer recreation: the peer is removed with `wg set`, the pf states
  of the listen port are cleared and `wg syncconf` loads the configuration OPNsense generated. Destroying a WireGuard
  interface while it forwards traffic can panic the kernel; the interface is now never destroyed by the script.
- The instance UUID argument is still required, for compatibility, but is no longer used.
- New `PQ_STALE` variable: seconds without a handshake before a tunnel with PSK is put back to classical. The default
  stays at 300.
- `pqpsk`: dependencies of `wgephemeralpeer` 1.0.7 (`x/net` 0.64.0, `x/crypto` 0.60.0, `x/sys` 0.50.0, `x/text`
  0.44.0). This removes four reachable `govulncheck` findings in `x/net` (GO-2026-6617, GO-2026-6612, GO-2026-6611,
  GO-2026-6603, denial of service in HTTP/2). No change to the protocol or to the code.
- README: how the return to classical works, `PQ_STALE`, results from operation (WAN failover, sessions lost and
  recovered).

## Initial publication - 2026-12-07 to 2026-12-14

- 2026-12-07: `pqpsk` helper, `pq-upgrade.sh`, wrapper and cron examples.
- 2026-12-08: README with the tested OPNsense versions (26.7.10p2, 26.7.11) and the simulated WAN failover results.
- 2026-12-14: optional patch for the instance name on the WireGuard status page, and the matching caveat.
