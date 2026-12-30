#!/bin/sh
# Compile X.509 trust verification and bounded HTTPS framing for the ESP32-P4 ISA; no device execution.
set -eu
repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
zig=$(sh "$repo_root/tools/bootstrap-zig.sh")
out_dir="$repo_root/build/tls-trust-rv32"
mkdir -p "$out_dir"
"$zig" build-obj -target riscv32-freestanding-none \
    -mcpu=generic_rv32+m+a+c+zicsr+zifencei -O ReleaseSafe \
    --dep https_client \
    -Mroot="$repo_root/src/security/tls_trust_rv32_probe.zig" \
    -O ReleaseSafe \
    -Mhttps_client="$repo_root/src/net/https_client.zig" \
    -femit-bin="$out_dir/probe.o"
python3 "$repo_root/probes/pqc-ssh/measure.py" "$out_dir/probe.o"
echo 'TLS trust + HTTPS RV32 compilation passed (no device execution)'
