# Tab5 DNS-over-UDP & Versioned Sync Client Plan (Issue #112 / #113)

## Scope

While physical Tab5 hardware is disconnected, this change advances #112 and
prepares the shared client state machine for #113 with allocation-free,
RV32-freestanding-compatible Zig modules and live host TLS 1.3 loopback
interoperability testing:

- [`src/net/dns_client.zig`](../../src/net/dns_client.zig):
  - RFC 1035 DNS-over-UDP (`A` record) codec pairing directly with `udp_ipv4.zig`
    and `hosted_network_split.Address.dns`.
  - Strict hostname validation (rejects empty/overlong labels, leading/trailing
    hyphens, IPv4 literals, control chars), backward-only compression pointer
    loop protection (`max_compression_jumps = 8`), `TXID`/question matching,
    `TC=1`/RCODE error rejection, martian/unspecified `0.0.0.0` filtering, and
    TTL clamping (`30..86400s`).
- [`src/sync/client.zig`](../../src/sync/client.zig):
  - Durable `NIHOS-SYNC-1` checkpoint (`144 B` binary / lowercase ASCII-hex +
    CRC32, `sync-state.v1`).
  - Fail-closed state machine (`need_key` → `need_registration` → `ready` →
    `revoked` / `faulted`) composing `device_key.zig`, `tls_trust.zig`, and
    `https_client.zig`.
  - Atomic persist-before-commit transitions so simulated power loss mid-write
    preserves the prior durable checkpoint; key loss (`registered=true` with
    missing `device-key.v1`) and epoch mismatch transition to `.faulted`;
    server `401`/`403` and explicit `revokeDevice` wipe secret key material and
    persist `revoked=true` across reboots.
- [`src/sync_client_rv32_probe.zig`](../../src/sync_client_rv32_probe.zig) &
  [`tools/check-sync-client-rv32.sh`](../../tools/check-sync-client-rv32.sh):
  RV32 freestanding compilation and zero-`.data`/`.bss` static-RAM gate wired
  into `tools/run-static-analysis.sh`.
- [`probes/https-tls/interop.zig`](../../probes/https-tls/interop.zig) &
  [`tools/test-https-tls-interop.sh`](../../tools/test-https-tls-interop.sh):
  Live host TLS 1.3 loopback interoperability harness (`openssl` ephemeral P-256
  CA/leaf + Python `ssl` TLS 1.3 server + Zig `std.crypto.tls.Client`).

## Evidence Boundary

- **Verified (host + RV32 codegen)**:
  - Unit & fault-injection tests for DNS codec and `NIHOS-SYNC-1` lifecycle
    (fresh boot, weak-entropy rejection, unverified TLS guard, unqualified clock
    guard, power-loss rollback, digest mismatch, idempotent 304, key loss,
    revocation across reboot)
  - Live host TLS 1.3 loopback interop: positive registration + manifest sync
    with SHA-256 verification, wrong-hostname rejection, untrusted-CA rejection,
    and HTTP 401 key wipe + revocation
  - RV32 freestanding compilation (`riscv32-freestanding-none`, `generic_rv32+m+a+c+zicsr+zifencei`):
    `executable_bytes = 620,140`, `readonly_bytes = 30,657`, `writable_bytes = 0`, `nobits_bytes = 0`
- **Pending physical Tab5 hardware qualification (#112 / #113)**:
  - Running DNS-over-UDP + TLS 1.3 over ESP32-C6 Network Split on device
  - Qualified hardware RNG entropy for ephemeral ECDHE keys
  - Physical power-interruption / `sqld` recovery testing
