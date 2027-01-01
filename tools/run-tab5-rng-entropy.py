#!/usr/bin/env python3
"""Host runner for two-boot Tab5 ESP32-P4 SAR-ADC hardware RNG qualification.

Flashes ONLY 0x10000 (preserving bootloader, partition table, NVS, PHY).
Always closes serial port and restores normal `xy` firmware in finally:.
"""
import argparse
from collections import Counter
import hashlib
import math
from pathlib import Path
import re
import subprocess
import time

ROOT = Path(__file__).resolve().parents[1]
IDF_PY = Path.home() / ".espressif/python_env/idf5.4_py3.9_env/bin/python"
NORMAL_BIN = ROOT / "build/native-device-network-devices-camera-sqld/nihos-native.bin"
PROBE_BIN = ROOT / "build/rng-entropy-probe/nihos-rng-entropy-probe.bin"


def flash_0x10000(port: str, bin_path: Path, verify: bool = False):
    subprocess.run([
        str(IDF_PY), "-m", "esptool", "--chip", "esp32p4", "--port", port, "--baud", "921600",
        "write_flash", "--flash_mode", "dio", "--flash_freq", "80m", "--flash_size", "16MB",
        "0x10000", str(bin_path),
    ], check=True)
    if verify:
        subprocess.run([
            str(IDF_PY), "-m", "esptool", "--chip", "esp32p4", "--port", port, "--baud", "921600",
            "verify_flash", "0x10000", str(bin_path),
        ], check=True)


def capture_boot(port: str, done_markers: tuple[str, ...], timeout_s: float) -> str:
    import serial  # type: ignore
    lines: list[str] = []
    with serial.Serial(port, 115200, timeout=0.2, exclusive=True) as ser:
        ser.dtr = False
        ser.rts = True
        time.sleep(0.1)
        ser.rts = False
        deadline = time.time() + timeout_s
        buf = b""
        while time.time() < deadline:
            chunk = ser.read(4096)
            if chunk:
                buf += chunk
                while b"\n" in buf:
                    raw, buf = buf.split(b"\n", 1)
                    line = raw.decode("utf-8", errors="replace").rstrip("\r")
                    print(line, flush=True)
                    lines.append(line)
                    if any(m in line for m in done_markers):
                        return "\n".join(lines)
    return "\n".join(lines)


def analyze(data: bytes) -> dict:
    n = len(data)
    counts = Counter(data)
    shannon = -sum((c / n) * math.log2(c / n) for c in counts.values())
    ones = sum(bin(b).count("1") for b in data)
    monobit = ones / (n * 8)
    expected = n / 256.0
    chi2 = sum(((counts.get(i, 0) - expected) ** 2) / expected for i in range(256))
    mean = sum(data) / n
    num = sum((data[i] - mean) * (data[i + 1] - mean) for i in range(n - 1))
    den = sum((x - mean) ** 2 for x in data)
    lag1 = num / den if den > 0 else 0.0
    return {
        "bytes": n,
        "unique": len(counts),
        "shannon_bits_per_byte": round(shannon, 4),
        "monobit_ones_ratio": round(monobit, 4),
        "chi2_255dof": round(chi2, 2),
        "lag1_autocorr": round(lag1, 4),
        "sha256": hashlib.sha256(data).hexdigest(),
    }


def extract_boot(text: str) -> tuple[bytes, str]:
    chunks: dict[int, bytes] = {}
    pub = ""
    for line in text.splitlines():
        m = re.match(r"NIHOS_RNG_SAMPLE off=(\d+) hex=([0-9a-f]+)", line)
        if m:
            chunks[int(m.group(1))] = bytes.fromhex(m.group(2))
        mp = re.match(r"NIHOS_RNG_P256 ok=1 pub=([0-9a-f]+)", line)
        if mp:
            pub = mp.group(1)
    ordered = b"".join(chunks[k] for k in sorted(chunks))
    return ordered, pub


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--port", default="/dev/cu.usbmodem101")
    ap.add_argument("--skip-restore", action="store_true")
    args = ap.parse_args()

    try:
        subprocess.run(["bash", str(ROOT / "tools/build-rng-entropy-probe.sh")], check=True)
        flash_0x10000(args.port, PROBE_BIN, verify=True)

        print("=== BOOT 1 ===", flush=True)
        out1 = capture_boot(args.port, ("NIHOS_RNG_DONE", "NIHOS_RNG_TRAP"), timeout_s=30.0)
        if "NIHOS_RNG_DONE pass=1" not in out1:
            raise SystemExit("boot 1 failed")

        print("=== BOOT 2 ===", flush=True)
        out2 = capture_boot(args.port, ("NIHOS_RNG_DONE", "NIHOS_RNG_TRAP"), timeout_s=30.0)
        if "NIHOS_RNG_DONE pass=1" not in out2:
            raise SystemExit("boot 2 failed")

        d1, pub1 = extract_boot(out1)
        d2, pub2 = extract_boot(out2)
        if len(d1) != 2048 or len(d2) != 2048:
            raise SystemExit(f"unexpected sample lengths: {len(d1)}, {len(d2)}")
        if d1 == d2 or pub1 == pub2 or not pub1 or not pub2:
            raise SystemExit("boot 1 and boot 2 repeated entropy or keys!")

        hamming = sum(bin(a ^ b).count("1") for a, b in zip(d1, d2)) / (len(d1) * 8)
        s1 = analyze(d1)
        s2 = analyze(d2)
        sall = analyze(d1 + d2)
        print("HOST_RNG_BOOT1:", s1, "pub:", pub1[:20] + "...", flush=True)
        print("HOST_RNG_BOOT2:", s2, "pub:", pub2[:20] + "...", flush=True)
        print("HOST_RNG_COMBINED:", sall, "cross_boot_hamming_ratio:", round(hamming, 4), flush=True)

        ok = (
            s1["shannon_bits_per_byte"] >= 7.80
            and s2["shannon_bits_per_byte"] >= 7.80
            and sall["shannon_bits_per_byte"] >= 7.90
            and 0.47 <= sall["monobit_ones_ratio"] <= 0.53
            and 180.0 <= sall["chi2_255dof"] <= 340.0
            and abs(sall["lag1_autocorr"]) < 0.08
            and 0.47 <= hamming <= 0.53
        )
        print(f"HOST_RNG_AUDIT pass={int(ok)}", flush=True)
        if not ok:
            raise SystemExit("host statistical audit failed")
    finally:
        if not args.skip_restore and NORMAL_BIN.exists():
            print("RESTORING_NORMAL_XY", flush=True)
            flash_0x10000(args.port, NORMAL_BIN, verify=True)
            restore_out = capture_boot(args.port, ("NIHOS_NATIVE_XY_READY",), timeout_s=35.0)
            if "NIHOS_NATIVE_XY_READY" not in restore_out:
                print("WARNING: NIHOS_NATIVE_XY_READY not observed during restore", flush=True)


if __name__ == "__main__":
    main()
