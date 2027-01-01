#!/bin/sh
# Build the standalone CPU0 Tab5 ESP32-P4 SAR-ADC RNG entropy probe.
# Never opens a serial port or flashes.
set -eu
repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
build_dir="$repo_root/build/rng-entropy-probe"
mkdir -p "$build_dir"

zig=$(sh "$repo_root/tools/bootstrap-zig.sh")
py=${NIHOS_IDF_PYTHON:-"$HOME/.espressif/python_env/idf5.4_py3.9_env/bin/python"}
if [ ! -x "$py" ]; then
    py=python3
fi

cpu=generic_rv32+m+a+c+zicsr+zifencei
"$zig" build-exe -target riscv32-freestanding-none -mcpu="$cpu" -O safe -fllvm -fno-strip \
    -fno-stack-check -fno-stack-protector -fno-unwind-tables \
    -fentry=nih_native_start -T "$repo_root/probes/rng-entropy/esp32p4.ld" --gc-sections \
    "$repo_root/probes/rng-entropy/start.S" \
    --dep timer_group --dep cpu_clock --dep rng_noise --dep p4_entropy_clock --dep p4_entropy_hardware --dep ssh_p4_sampler --dep device_key \
    -Mroot="$repo_root/probes/rng-entropy/main.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Mtimer_group="$repo_root/src/soc/esp32p4/timer_group.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Mcpu_clock="$repo_root/src/soc/esp32p4/cpu_clock.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Mrng_noise="$repo_root/src/soc/esp32p4/rng_noise.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Mp4_entropy_clock="$repo_root/src/platform/native/p4_entropy_clock.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Mp4_entropy_hardware="$repo_root/src/platform/native/p4_entropy_hardware.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Mssh_p4_sampler="$repo_root/src/xy/ssh_p4_sampler.zig" \
    -target riscv32-freestanding-none -mcpu="$cpu" -O safe \
    -Mdevice_key="$repo_root/src/security/device_key.zig" \
    -femit-bin="$build_dir/nihos-rng-entropy-probe.elf"

"$py" -m esptool --chip esp32p4 elf2image \
    --flash_mode dio --flash_freq 80m --flash_size 16MB \
    --min-rev-full 100 --max-rev-full 299 --elf-sha256-offset 0xb0 \
    -o "$build_dir/nihos-rng-entropy-probe.bin" "$build_dir/nihos-rng-entropy-probe.elf"

"$py" "$repo_root/probes/pqc-ssh/measure.py" "$build_dir/nihos-rng-entropy-probe.elf"
shasum -a 256 "$build_dir/nihos-rng-entropy-probe.elf" "$build_dir/nihos-rng-entropy-probe.bin"
