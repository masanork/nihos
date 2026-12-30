#!/bin/sh
# Compile P-256 device key operations for the ESP32-P4 ISA; no device execution.
set -eu
repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
zig=$(sh "$repo_root/tools/bootstrap-zig.sh")
out_dir="$repo_root/build/device-key-rv32"
mkdir -p "$out_dir"
"$zig" build-obj -target riscv32-freestanding-none \
    -mcpu=generic_rv32+m+a+c+zicsr+zifencei -O ReleaseSafe \
    "$repo_root/src/security/device_key_rv32_probe.zig" \
    -femit-bin="$out_dir/probe.o"
python3 "$repo_root/probes/pqc-ssh/measure.py" "$out_dir/probe.o"
echo 'Device key P-256 RV32 compilation passed (no device execution)'
