#!/bin/sh
# Build the standalone CPU0 Tab5 live DNS-over-UDP + TLS 1.3 + NIHOS-SYNC-1 probe.
# Never embeds Wi-Fi credentials, never opens a serial port, never flashes.
set -eu
repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
build_dir="$repo_root/build/live-net-tls-probe"
mkdir -p "$build_dir"

server_ip="127.0.0.1"
server_port="443"
server_host="sync.nihos.local"
ca_der=""
rogue_ca_der=""

while [ $# -gt 0 ]; do
    case "$1" in
        --server-ip) server_ip="$2"; shift 2 ;;
        --server-port) server_port="$2"; shift 2 ;;
        --server-host) server_host="$2"; shift 2 ;;
        --ca-der) ca_der="$2"; shift 2 ;;
        --rogue-ca-der) rogue_ca_der="$2"; shift 2 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done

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

"$py" - "$build_dir/probe-config.zig" "$server_ip" "$server_port" "$server_host" "$ca_der" "$rogue_ca_der" <<'PY'
import ipaddress, sys
from pathlib import Path

out_path, ip_str, port_str, host, ca_path, rogue_path = sys.argv[1:7]
ip_bytes = bytes(ipaddress.IPv4Address(ip_str).packed)
port = int(port_str)
ca = Path(ca_path).read_bytes() if ca_path else b"\x30\x00"
rogue = Path(rogue_path).read_bytes() if rogue_path else b"\x30\x00"

def fmt_bytes(data: bytes) -> str:
    return "&[_]u8{" + ",".join(str(b) for b in data) + "}"

text = (
    f"pub const server_ip = [4]u8{{{ip_bytes[0]}, {ip_bytes[1]}, {ip_bytes[2]}, {ip_bytes[3]}}};\n"
    f"pub const server_port: u16 = {port};\n"
    f'pub const server_host: []const u8 = "{host}";\n'
    f"pub const ca_der: []const u8 = {fmt_bytes(ca)};\n"
    f"pub const rogue_ca_der: []const u8 = {fmt_bytes(rogue)};\n"
)
Path(out_path).write_text(text)
PY

cpu=generic_rv32+m+a+c+zicsr+zifencei
headers="$repo_root/.tools/zig-0.17.0/lib/libc/include"
"$zig" cc -c -target riscv32-freestanding-none -mcpu="$cpu" -mabi=ilp32 \
    -O2 -std=gnu17 -ffreestanding -fno-builtin -fno-pic \
    -DNIH_NATIVE_SHARED_SDMMC=0 \
    -isystem "$headers/riscv32-linux-musl" -isystem "$headers/generic-musl" \
    -isystem "$headers/riscv-linux-any" -I "$loader_cfg" \
    -I "$c6_sdk/components/hal/include" -I "$c6_sdk/components/hal/platform_port/include" \
    -I "$c6_sdk/components/hal/esp32p4/include" -I "$c6_sdk/components/soc/include" \
    -I "$c6_sdk/components/soc/esp32p4/include" -I "$c6_sdk/components/soc/esp32p4/register/hw_ver1" \
    -I "$c6_sdk/components/esp_common/include" -I "$c6_sdk/components/esp_hw_support/include" \
    -I "$c6_sdk/components/esp_rom/include" -I "$c6_sdk/components/esp_rom/esp32p4/include" \
    -I "$c6_sdk/components/esp_rom/esp32p4" \
    -o "$build_dir/pads.o" "$repo_root/probes/c6-sdio/pads.c"

"$zig" build-exe -target riscv32-freestanding-none -mcpu="$cpu" -O safe -fllvm -fno-strip \
    -fno-stack-check -fno-stack-protector -fno-unwind-tables \
    -fentry=nih_native_start -T "$repo_root/probes/live-net-tls/esp32p4.ld" --gc-sections \
    "$repo_root/probes/live-net-tls/start.S" "$build_dir/pads.o" \
    --dep timer_group --dep cpu_clock --dep sdio --dep sync_pkg --dep probe_config \
    -Mroot="$repo_root/probes/live-net-tls/main.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Mtimer_group="$repo_root/src/soc/esp32p4/timer_group.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Mcpu_clock="$repo_root/src/soc/esp32p4/cpu_clock.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Msdio="$repo_root/src/soc/esp32p4/sdio.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Msync_pkg="$repo_root/src/sync_client_rv32_probe.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Mprobe_config="$build_dir/probe-config.zig" \
    -femit-bin="$build_dir/nihos-live-net-tls-probe.elf"

"$py" -m esptool --chip esp32p4 elf2image --use_segments \
    --flash_mode dio --flash_freq 80m --flash_size 16MB \
    --min-rev-full 100 --max-rev-full 299 --elf-sha256-offset 0xb0 \
    -o "$build_dir/nihos-live-net-tls-probe.bin" "$build_dir/nihos-live-net-tls-probe.elf"

"$py" "$repo_root/probes/pqc-ssh/measure.py" "$build_dir/nihos-live-net-tls-probe.elf"
shasum -a 256 "$build_dir/nihos-live-net-tls-probe.elf" "$build_dir/nihos-live-net-tls-probe.bin"
