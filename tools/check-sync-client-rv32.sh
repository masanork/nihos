#!/bin/sh
# Compile RFC 1035 DNS codec and NIHOS-SYNC-1 client state machine for ESP32-P4 ISA; no device execution.
set -eu
repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
zig=$(sh "$repo_root/tools/bootstrap-zig.sh")
out_dir="$repo_root/build/sync-client-rv32"
mkdir -p "$out_dir"
"$zig" build-obj -target riscv32-freestanding-none \
    -mcpu=generic_rv32+m+a+c+zicsr+zifencei -O ReleaseSafe \
    "$repo_root/src/sync_client_rv32_probe.zig" \
    -femit-bin="$out_dir/probe.o"
python3 "$repo_root/probes/pqc-ssh/measure.py" "$out_dir/probe.o"
echo 'DNS + sync client RV32 compilation passed (no device execution)'
