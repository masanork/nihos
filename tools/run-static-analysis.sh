#!/bin/sh
set -eu

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
zig=$(sh "$repo_root/tools/bootstrap-zig.sh")
zlint=$(sh "$repo_root/tools/bootstrap-zlint.sh")

cd "$repo_root"
"$zig" fmt --check build.zig src probes/allocator/host.zig probes/fatfs-disk/*.zig formal/scheduler/replay.zig tools/probes probes/c6-sdio probes/device-key probes/bunsen-font probes/https-tls probes/sync-client probes/live-net-tls probes/rng-entropy probes/sd-maint
"$zlint" --config zlint.json --deny-warnings src build.zig probes/card_crypto/link.zig probes/card_ui/preview.zig probes/allocator/host.zig probes/fatfs-disk/*.zig formal/scheduler/replay.zig tools/probes probes/c6-sdio probes/device-key probes/bunsen-font probes/https-tls probes/sync-client probes/live-net-tls probes/rng-entropy probes/sd-maint
shellcheck tools/*.sh
sh "$repo_root/tools/check-memory-broker.sh"
sh "$repo_root/tools/check-checkpoint-rv32.sh"
sh "$repo_root/tools/check-checkpoint-service-rv32.sh"
sh "$repo_root/tools/check-riscv32-arch.sh"
sh "$repo_root/tools/check-udp-ipv4-rv32.sh"
sh "$repo_root/tools/check-device-key-rv32.sh"
sh "$repo_root/tools/check-tls-trust-rv32.sh"
sh "$repo_root/tools/check-sync-client-rv32.sh"
