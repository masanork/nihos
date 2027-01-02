#!/bin/sh
# Build the standalone ESP32-P4 DNS / X.509 / NIHOS-SYNC-1 qualification probe.
# Supports `--target device` (default, rev 100..299) and `--target emulator`
# (rev 300..399, merged flash image for esp-emu). Never opens a serial port or flashes.
set -eu
repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
target="device"

while [ $# -gt 0 ]; do
    case "$1" in
        --target) target="$2"; shift 2 ;;
        *) echo "usage: $0 [--target device|emulator]" >&2; exit 2 ;;
    esac
done

case "$target" in
    device)
        out_dir="$repo_root/build/sync-client-probe"
        min_rev=100
        max_rev=299
        ;;
    emulator)
        out_dir="$repo_root/build/sync-client-probe-emu"
        min_rev=300
        max_rev=399
        ;;
    *)
        echo "invalid target: $target (expected device or emulator)" >&2
        exit 2
        ;;
esac

zig=$(sh "$repo_root/tools/bootstrap-zig.sh")
if [ -n "${NIHOS_IDF_PYTHON:-}" ]; then
    python=$NIHOS_IDF_PYTHON
elif [ -x "$HOME/.espressif/python_env/idf5.4_py3.9_env/bin/python" ]; then
    python="$HOME/.espressif/python_env/idf5.4_py3.9_env/bin/python"
else
    python=python3
fi
mkdir -p "$out_dir"
cpu=generic_rv32+m+a+c+zicsr+zifencei

"$zig" build-exe -target riscv32-freestanding-none -mcpu="$cpu" -O ReleaseSafe -fllvm -fno-strip \
    -fno-stack-check -fno-stack-protector -fno-unwind-tables \
    -fentry=nih_native_start -T "$repo_root/probes/sync-client/esp32p4.ld" --gc-sections \
    "$repo_root/probes/sync-client/start.S" \
    --dep timer_group --dep sync_pkg --dep reader_pkg --dep kusa_excerpt -Mroot="$repo_root/probes/sync-client/main.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O ReleaseSafe \
    -Mtimer_group="$repo_root/src/soc/esp32p4/timer_group.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O ReleaseSafe \
    -Msync_pkg="$repo_root/src/sync_client_rv32_probe.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O ReleaseSafe \
    -Mreader_pkg="$repo_root/src/xy/reader.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O ReleaseSafe \
    --dep reader_pkg -Mkusa_excerpt="$repo_root/probes/sync-client/kusamakura_excerpt.zig" \
    -femit-bin="$out_dir/nihos-sync-client-probe.elf"

"$python" -m esptool --chip esp32p4 elf2image \
    --flash_mode dio --flash_freq 80m --flash_size 16MB \
    --min-rev-full "$min_rev" --max-rev-full "$max_rev" --elf-sha256-offset 0xb0 \
    -o "$out_dir/nihos-sync-client-probe.bin" "$out_dir/nihos-sync-client-probe.elf"

if [ "$target" = "emulator" ]; then
    loader_dir="$repo_root/build/native-emulator/loader"
    if [ ! -f "$loader_dir/bootloader/bootloader.bin" ] || [ ! -f "$loader_dir/partition_table/partition-table.bin" ]; then
        idf_path=${NIHOS_IDF_PATH:-${IDF_PATH:-"$HOME/esp32/esp-idf-v5.4.4"}}
        # shellcheck disable=SC1091
        . "$idf_path/export.sh" >/dev/null
        loader_dir="$out_dir/loader"
        idf.py -C "$repo_root/ports/esp32p4-native" -B "$loader_dir" \
            -D IDF_TARGET=esp32p4 -D "SDKCONFIG=$loader_dir/sdkconfig" \
            -D "SDKCONFIG_DEFAULTS=$repo_root/ports/esp32p4-native/sdkconfig.defaults;$repo_root/sdkconfig.emulator.defaults" \
            bootloader partition-table > "$out_dir/loader-build.log" 2>&1
    fi
    "$python" -m esptool --chip esp32p4 merge_bin \
        --flash_mode dio --flash_freq 80m --flash_size 16MB \
        -o "$out_dir/nihos-sync-client-flash.bin" \
        0x2000 "$loader_dir/bootloader/bootloader.bin" \
        0x8000 "$loader_dir/partition_table/partition-table.bin" \
        0x10000 "$out_dir/nihos-sync-client-probe.bin"
fi

python3 "$repo_root/probes/pqc-ssh/measure.py" "$out_dir/nihos-sync-client-probe.elf"
"$python" - "$out_dir" "$target" <<'PY'
import hashlib, pathlib, sys
out = pathlib.Path(sys.argv[1])
names = ['nihos-sync-client-probe.elf', 'nihos-sync-client-probe.bin']
if sys.argv[2] == 'emulator':
    names.append('nihos-sync-client-flash.bin')
for name in names:
    p = out / name
    print(f'{name}: bytes={p.stat().st_size} sha256={hashlib.sha256(p.read_bytes()).hexdigest()}')
PY
