#!/bin/sh
# Build the standalone CPU0 Tab5 USB-Serial/JTAG microSD maintenance probe.
# Never opens a serial port or flashes.
set -eu
repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
build_dir="$repo_root/build/sd-maint-probe"
mkdir -p "$build_dir"

zig=$(sh "$repo_root/tools/bootstrap-zig.sh")
c6_sdk=${NIHOS_IDF_PATH:-"$HOME/esp32/esp-idf-v5.4.4"}
py=${NIHOS_IDF_PYTHON:-"$HOME/.espressif/python_env/idf5.4_py3.9_env/bin/python"}
if [ ! -x "$py" ]; then
    py=python3
fi

loader_cfg="$repo_root/build/native-device-network-devices-camera-sqld/loader/config"
if [ ! -d "$loader_cfg" ]; then
    # shellcheck disable=SC1091
    . "$c6_sdk/export.sh" >/dev/null
    idf.py -C "$repo_root/ports/esp32p4-native" -B "$build_dir/loader" \
        -D IDF_TARGET=esp32p4 -D "SDKCONFIG=$build_dir/loader/sdkconfig" \
        -D "SDKCONFIG_DEFAULTS=$repo_root/ports/esp32p4-native/sdkconfig.defaults" \
        bootloader partition-table > "$build_dir/loader-build.log" 2>&1
    loader_cfg="$build_dir/loader/config"
fi

cpu=generic_rv32+m+a+c+zicsr+zifencei
headers="$repo_root/.tools/zig-0.17.0/lib/libc/include"
"$zig" cc -c -target riscv32-freestanding-none -mcpu="$cpu" -mabi=ilp32 \
    -O2 -std=gnu17 -ffreestanding -fno-builtin -fno-pic \
    -isystem "$headers/riscv32-linux-musl" -isystem "$headers/generic-musl" \
    -isystem "$headers/riscv-linux-any" -I "$loader_cfg" \
    -I "$c6_sdk/components/hal/include" -I "$c6_sdk/components/hal/platform_port/include" \
    -I "$c6_sdk/components/hal/esp32p4/include" -I "$c6_sdk/components/soc/include" \
    -I "$c6_sdk/components/soc/esp32p4/include" -I "$c6_sdk/components/soc/esp32p4/register/hw_ver1" \
    -I "$c6_sdk/components/esp_common/include" -I "$c6_sdk/components/esp_hw_support/include" \
    -I "$c6_sdk/components/esp_rom/include" -I "$c6_sdk/components/esp_rom/esp32p4/include" \
    -I "$c6_sdk/components/esp_rom/esp32p4" \
    -o "$build_dir/pads.o" "$repo_root/probes/sdmmc/pads.c"

"$zig" build-exe -target riscv32-freestanding-none -mcpu="$cpu" -O safe -fllvm -fno-strip \
    -fno-stack-check -fno-stack-protector -fno-unwind-tables \
    -fentry=nih_native_start -T "$repo_root/probes/sd-maint/esp32p4.ld" --gc-sections \
    "$repo_root/probes/sd-maint/start.S" "$build_dir/pads.o" \
    --dep timer_group --dep cpu_clock --dep sdmmc \
    -Mroot="$repo_root/probes/sd-maint/main.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Mtimer_group="$repo_root/src/soc/esp32p4/timer_group.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Mcpu_clock="$repo_root/src/soc/esp32p4/cpu_clock.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Msdmmc="$repo_root/src/soc/esp32p4/sdmmc.zig" \
    -femit-bin="$build_dir/nihos-sd-maint-probe.elf"

"$py" -m esptool --chip esp32p4 elf2image \
    --flash_mode dio --flash_freq 80m --flash_size 16MB \
    --min-rev-full 100 --max-rev-full 299 --elf-sha256-offset 0xb0 \
    -o "$build_dir/nihos-sd-maint-probe.bin" "$build_dir/nihos-sd-maint-probe.elf"

"$py" "$repo_root/probes/pqc-ssh/measure.py" "$build_dir/nihos-sd-maint-probe.elf"
shasum -a 256 "$build_dir/nihos-sd-maint-probe.elf" "$build_dir/nihos-sd-maint-probe.bin"
