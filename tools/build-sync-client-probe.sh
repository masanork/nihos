#!/bin/sh
# Build the standalone ESP32-P4 Tab5 DNS / X.509 / NIHOS-SYNC-1 qualification probe.
# Never opens a serial port or flashes hardware.
set -eu
repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
zig=$(sh "$repo_root/tools/bootstrap-zig.sh")
if [ -n "${NIHOS_IDF_PYTHON:-}" ]; then
    python=$NIHOS_IDF_PYTHON
elif [ -x "$HOME/.espressif/python_env/idf5.4_py3.9_env/bin/python" ]; then
    python="$HOME/.espressif/python_env/idf5.4_py3.9_env/bin/python"
else
    python=python3
fi
out_dir="$repo_root/build/sync-client-probe"
mkdir -p "$out_dir"
cpu=generic_rv32+m+a+c+zicsr+zifencei

"$zig" build-exe -target riscv32-freestanding-none -mcpu="$cpu" -O ReleaseSafe -fllvm -fno-strip \
    -fno-stack-check -fno-stack-protector -fno-unwind-tables \
    -fentry=nih_native_start -T "$repo_root/probes/sync-client/esp32p4.ld" --gc-sections \
    "$repo_root/probes/sync-client/start.S" \
    --dep timer_group --dep sync_pkg -Mroot="$repo_root/probes/sync-client/main.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O ReleaseSafe \
    -Mtimer_group="$repo_root/src/soc/esp32p4/timer_group.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O ReleaseSafe \
    -Msync_pkg="$repo_root/src/sync_client_rv32_probe.zig" \
    -femit-bin="$out_dir/nihos-sync-client-probe.elf"

"$python" -m esptool --chip esp32p4 elf2image \
    --flash_mode dio --flash_freq 80m --flash_size 16MB \
    --min-rev-full 100 --max-rev-full 299 --elf-sha256-offset 0xb0 \
    -o "$out_dir/nihos-sync-client-probe.bin" "$out_dir/nihos-sync-client-probe.elf"

python3 "$repo_root/probes/pqc-ssh/measure.py" "$out_dir/nihos-sync-client-probe.elf"
"$python" - "$out_dir" <<'PY'
import hashlib, pathlib, sys
out = pathlib.Path(sys.argv[1])
for name in ('nihos-sync-client-probe.elf', 'nihos-sync-client-probe.bin'):
    p = out / name
    print(f'{name}: bytes={p.stat().st_size} sha256={hashlib.sha256(p.read_bytes()).hexdigest()}')
PY
