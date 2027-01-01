#!/usr/bin/env python3
"""Run the RV32 NIHOS-SYNC-1 / DNS / X.509 probe inside ESP-EMU (target emulator).

Scope: target emulator evidence only. Does NOT constitute physical Tab5 hardware qualification.
"""
from __future__ import annotations

import hashlib
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
OUT_DIR = ROOT / "build/sync-client-probe-emu"
MARKER = "NIHOS_SYNC_DONE pass=1"


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main() -> int:
    subprocess.run(["sh", str(ROOT / "tools/build-sync-client-probe.sh"), "--target", "emulator"], check=True)
    emu = subprocess.check_output(["sh", str(ROOT / "tools/bootstrap-esp-emu.sh")], text=True).strip().splitlines()[-1]

    elf = OUT_DIR / "nihos-sync-client-probe.elf"
    bin_path = OUT_DIR / "nihos-sync-client-probe.bin"
    flash = OUT_DIR / "nihos-sync-client-flash.bin"

    cmd = [
        emu,
        "--chip", "esp32p4",
        "--firmware", str(flash),
        "--elf", str(elf),
        "--psram-size", "32M",
        "--timeout", "30s",
        "--exit-on", MARKER,
    ]
    res = subprocess.run(cmd, capture_output=True, text=True, timeout=45, check=False)
    combined = (res.stdout or "") + (res.stderr or "")
    print(combined)
    print(f"EMU_ELF sha256={sha256(elf)} bytes={elf.stat().st_size}")
    print(f"EMU_BIN sha256={sha256(bin_path)} bytes={bin_path.stat().st_size}")
    print(f"EMU_FLASH sha256={sha256(flash)} bytes={flash.stat().st_size}")
    if res.returncode != 0 or MARKER not in combined:
        print(f"EMU_SYNC_CLIENT_FAIL rc={res.returncode}", file=sys.stderr)
        return 1
    print("EMU_SYNC_CLIENT_PASS scope=target-emulator-only")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
