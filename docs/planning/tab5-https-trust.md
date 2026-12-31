# Tab5 HTTPS / X.509 Trust Verification Plan (Issue #112 Step 2)

## Scope

This step provides the freestanding, allocation-free trust verification and
HTTP/1.1 framing foundations required before enabling authenticated cloud sync
([#113](https://github.com/masanork/nihos/issues/113)) over ESP32-C6 Network Split TCP:

- [`src/security/tls_trust.zig`](../../src/security/tls_trust.zig):
  - `TrustedClock` (`ClockSource`: `none`, `sntp`, `rtc_verified`, `host_test`):
    fails closed (`error.ClockNotQualified`) whenever `valid == false`,
    `source == .none`, or `unix_sec < 1735689600` (2025-01-01T00:00:00Z),
    aligned with ADR 0053 (never silently trusts an unverified RTC).
  - `TrustStore` (bounded, no allocator: `max_anchors = 16`, `max_der_bytes = 24576`,
    `max_revoked = 16`, `max_chain_depth = 4`):
    uses `std.crypto.Certificate` for DER X.509 parsing, RFC 6125 hostname /
    single-label wildcard matching, intermediate chain walking, signature and
    validity-window checks, and SHA-256 leaf/intermediate/root revocation.
  - `NIHOS-TRUST-1` durable ASCII-hex record with CRC32 integrity verification
    and duck-typed `saveToStorage` / `loadFromStorage` helpers for `sqld`.
- [`src/net/https_client.zig`](../../src/net/https_client.zig):
  - Bounded HTTP/1.1 request builder rejecting CR/LF/control-character injection
    and emitting `NIHOS-AUTH-V1` headers (`X-Nihos-Key-Id`, `X-Nihos-Timestamp`,
    `X-Nihos-Nonce`, `X-Nihos-Signature`).
  - Bounded HTTP/1.1 response head parser rejecting incomplete headers,
    malformed status lines, duplicate conflicting `Content-Length`, and bodies
    exceeding caller-supplied `max_body_bytes`.
- [`src/security/tls_trust_rv32_probe.zig`](../../src/security/tls_trust_rv32_probe.zig)
  and [`tools/check-tls-trust-rv32.sh`](../../tools/check-tls-trust-rv32.sh):
  RV32 freestanding compilation and zero-`.data`/`.bss` static-RAM gate wired
  into `tools/run-static-analysis.sh`.

## Evidence Boundary

- **Verified here (host + RV32 codegen)**:
  - Deterministic real P-256 DER X.509 v3 3-tier chain verification
    (Root CA → Intermediate CA → Leaf with `*.nihos.example` SAN)
  - Negative cases: unqualified/stale clock, empty/invalid hostname, wrong
    hostname, multi-label wildcard violation, expired/future certificates,
    untrusted root, tampered signature/TBS, revoked intermediate, revoked root,
    `NIHOS-TRUST-1` encode/decode round-trip and CRC32 tamper detection
  - `https_client` request framing, `NIHOS-AUTH-V1` signature integration test,
    CRLF injection rejection, and conflicting/oversized `Content-Length` rejection
  - RV32 freestanding compilation (`riscv32-freestanding-none`, `generic_rv32+m+a+c+zicsr+zifencei`):
    `executable_bytes = 603,140`, `readonly_bytes = 29,397`, `writable_bytes = 0`, `nobits_bytes = 0`
    (includes `std.crypto.Certificate` multi-algorithm verifiers; zero static RAM).
- **NOT yet qualified on Tab5 hardware**:
  - Live TLS 1.3 handshake (`std.crypto.tls.Client`) over ESP32-C6 Network Split TCP
  - DNS resolution & SNTP/RTC trusted-time qualification end-to-end on device
  - Qualified hardware RNG entropy for ephemeral ECDHE keys (tracked separately in #112)
