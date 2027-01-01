#!/usr/bin/env python3
"""Host CLI for Tab5 microSD inspection and NIHFONT1 provisioning over USB-Serial/JTAG.

Always flashes ONLY 0x10000 (preserving bootloader, partition table, NVS, PHY).
Always restores the normal `xy` firmware and verifies boot in finally:.
"""
from __future__ import annotations

import argparse
from pathlib import Path
import re
import struct
import subprocess
import sys
import time
import zlib

ROOT = Path(__file__).resolve().parents[1]
PROBE_BIN = ROOT / "build/sd-maint-probe/nihos-sd-maint-probe.bin"
NORMAL_BIN = ROOT / "build/native-device-network-devices-camera-sqld/nihos-native.bin"
BUILD_OUT = ROOT / "build/sd-maint-probe"
FONT_OUT = ROOT / "build/bunsen-sd"

REQ_MAGIC = b"NSDM"
RESP_MAGIC = b"NSDR"
CMD_INFO = 0x01
CMD_READ_SECTOR = 0x02
CMD_WRITE_CHUNK = 0x03
CMD_WRITE_MBR = 0x04
CMD_VERIFY_CRC32 = 0x05

CHUNK_SECTORS = 64
MIN_FONT_LBA = 16384
FONT_PART_TYPE = 0xDB


def flash_0x10000(port: str, bin_path: Path, verify: bool = False) -> None:
    subprocess.run([
        sys.executable, "-m", "esptool", "--chip", "esp32p4", "--port", port, "--baud", "921600",
        "write_flash", "--flash_mode", "dio", "--flash_freq", "80m", "--flash_size", "16MB",
        "0x10000", str(bin_path),
    ], check=True)
    if verify:
        subprocess.run([
            sys.executable, "-m", "esptool", "--chip", "esp32p4", "--port", port, "--baud", "921600",
            "verify_flash", "0x10000", str(bin_path),
        ], check=True)


def wait_normal_boot(port: str, timeout_s: float = 35.0) -> None:
    import serial  # type: ignore
    sqld_ok = False
    xy_ok = False
    with serial.Serial(port, 115200, timeout=0.2, exclusive=True) as ser:
        ser.dtr = False
        ser.rts = True
        time.sleep(0.1)
        ser.rts = False
        deadline = time.time() + timeout_s
        buf = bytearray()
        while time.time() < deadline:
            chunk = ser.read(4096)
            if chunk:
                buf.extend(chunk)
                while b"\n" in buf:
                    idx = buf.index(b"\n")
                    line = bytes(buf[:idx]).rstrip(b"\r").decode("utf-8", errors="replace")
                    del buf[: idx + 1]
                    if line.startswith(("NIHOS_NATIVE_SQLD ", "NIHOS_NATIVE_XY_READY", "NIHOS_NATIVE_DISPLAY_IRQ_PASS", "SD ready")):
                        print("RESTORE:", line, flush=True)
                    if "NIHOS_NATIVE_SQLD " in line and "phase=00000002" in line:
                        sqld_ok = True
                    if line.startswith("NIHOS_NATIVE_XY_READY"):
                        xy_ok = True
                    if sqld_ok and xy_ok:
                        return
    if not (sqld_ok and xy_ok):
        raise RuntimeError(f"normal restore boot incomplete (sqld_ok={sqld_ok}, xy_ok={xy_ok})")


def read_exact(ser, n: int, timeout_s: float = 15.0) -> bytes:
    out = bytearray()
    deadline = time.monotonic() + timeout_s
    while len(out) < n:
        if time.monotonic() > deadline:
            raise TimeoutError(f"short USB read: got {len(out)}/{n} bytes")
        chunk = ser.read(n - len(out))
        if chunk:
            out.extend(chunk)
    return bytes(out)


def rpc(ser, cmd: int, count: int, arg0: int, arg1: int, payload: bytes = b"", timeout_s: float = 20.0) -> tuple[int, int, bytes]:
    crc = zlib.crc32(payload) & 0xFFFFFFFF if payload else 0
    hdr = struct.pack("<4sBBHII", REQ_MAGIC, cmd, 0, count, arg0, arg1)
    ser.write(hdr)
    if payload:
        ser.write(payload)
    ser.write(struct.pack("<I", crc))
    ser.flush()

    # Sync on NSDR magic.
    matched = 0
    deadline = time.monotonic() + timeout_s
    while matched < 4:
        if time.monotonic() > deadline:
            raise TimeoutError("timed out waiting for NSDR response header")
        b = ser.read(1)
        if not b:
            continue
        if b[0] == RESP_MAGIC[matched]:
            matched += 1
        elif b[0] == RESP_MAGIC[0]:
            matched = 1
        else:
            matched = 0
    rest = read_exact(ser, 16, timeout_s=timeout_s)
    status, _p0, _p1, _p2, val0, val1, payload_len = struct.unpack("<BBBBIII", rest)
    data = read_exact(ser, payload_len, timeout_s=timeout_s) if payload_len else b""
    rx_crc = struct.unpack("<I", read_exact(ser, 4, timeout_s=timeout_s))[0]
    calc_crc = zlib.crc32(data) & 0xFFFFFFFF if data else 0
    if rx_crc != calc_crc:
        raise RuntimeError(f"response CRC mismatch: rx=0x{rx_crc:08x} calc=0x{calc_crc:08x}")
    if status != 0:
        raise RuntimeError(f"device command 0x{cmd:02x} failed: status={status} val0=0x{val0:08x} val1=0x{val1:08x}")
    return val0, val1, data


def decode_mbr(mbr: bytes) -> list[dict]:
    entries = []
    if len(mbr) == 512 and mbr[510:512] == b"\x55\xaa":
        for idx in range(4):
            off = 446 + idx * 16
            ptype = mbr[off + 4]
            first, count = struct.unpack_from("<II", mbr, off + 8)
            entries.append({"slot": idx, "type": ptype, "first_lba": first, "sectors": count})
    return entries


def print_mbr(cid_crc: int, sectors: int, mbr: bytes) -> None:
    print(f"CARD cid_crc={cid_crc:08x} sectors={sectors} ({sectors * 512 / (1024**3):.2f} GiB)")
    print(f"MBR sig=0x{mbr[510]:02x}{mbr[511]:02x} nihsqld1={mbr[400:408] == b'NIHSQLD1'} crc32=0x{zlib.crc32(mbr) & 0xFFFFFFFF:08x}")
    for e in decode_mbr(mbr):
        end = e["first_lba"] + e["sectors"] - 1 if e["sectors"] else 0
        print(f"  slot {e['slot']}: type=0x{e['type']:02x} first_lba={e['first_lba']} sectors={e['sectors']} end_lba={end}")


def align_up(value: int, align: int) -> int:
    return ((value + align - 1) // align) * align


def choose_font_slot(mbr: bytes, total_sectors: int, needed_sectors: int, explicit_lba: int | None) -> tuple[int, int]:
    entries = decode_mbr(mbr)
    if not entries:
        raise RuntimeError("card does not have a valid MBR (0x55AA)")

    # Reuse existing 0xDB slot 1..3 if it fits.
    for e in entries[1:]:
        if e["type"] == FONT_PART_TYPE and e["first_lba"] >= MIN_FONT_LBA and e["sectors"] >= needed_sectors:
            if explicit_lba is None or explicit_lba == e["first_lba"]:
                return e["slot"], e["first_lba"]

    empty_slots = [e["slot"] for e in entries[1:] if e["type"] == 0 and e["sectors"] == 0]
    if not empty_slots:
        raise RuntimeError("no empty MBR slot in 1..3 for NIHFONT1 partition")
    slot = empty_slots[0]

    used_ranges = [(e["first_lba"], e["first_lba"] + e["sectors"]) for e in entries if e["sectors"] > 0]
    if explicit_lba is not None:
        start = explicit_lba
    else:
        max_end = max((end for _, end in used_ranges), default=0)
        start = max(MIN_FONT_LBA, align_up(max_end, 2048))

    if start < MIN_FONT_LBA or start + needed_sectors > total_sectors:
        raise RuntimeError(
            f"no unallocated space >= LBA {MIN_FONT_LBA} for {needed_sectors} sectors "
            f"(candidate start={start}, total_sectors={total_sectors})"
        )
    for u_start, u_end in used_ranges:
        if start < u_end and start + needed_sectors > u_start:
            raise RuntimeError(f"target [{start}, {start + needed_sectors}) overlaps existing partition [{u_start}, {u_end})")
    return slot, start


def open_probe(port: str):
    import serial  # type: ignore
    ser = serial.Serial(port, 115200, timeout=0.2, exclusive=True)
    ser.dtr = False
    ser.rts = True
    time.sleep(0.1)
    ser.rts = False
    deadline = time.time() + 15.0
    buf = bytearray()
    while time.time() < deadline:
        chunk = ser.read(1024)
        if chunk:
            buf.extend(chunk)
            while b"\n" in buf:
                idx = buf.index(b"\n")
                line = bytes(buf[:idx]).rstrip(b"\r").decode("utf-8", errors="replace")
                del buf[: idx + 1]
                print("PROBE:", line, flush=True)
                if m := re.match(r"NIHOS_SD_MAINT_READY cid_crc=([0-9a-f]{8}) sectors=(\d+)", line):
                    return ser, int(m.group(1), 16), int(m.group(2))
                if "NIHOS_SD_MAINT_FAIL" in line or "NIHOS_SD_MAINT_TRAP" in line:
                    ser.close()
                    raise RuntimeError(line)
    ser.close()
    raise TimeoutError("timed out waiting for NIHOS_SD_MAINT_READY")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p_info = sub.add_parser("info")
    p_info.add_argument("--port", default="/dev/cu.usbmodem101")
    p_info.add_argument("--skip-restore", action="store_true")

    p_mbr = sub.add_parser("read-mbr")
    p_mbr.add_argument("--port", default="/dev/cu.usbmodem101")
    p_mbr.add_argument("--out", type=Path, required=True)
    p_mbr.add_argument("--skip-restore", action="store_true")

    p_font = sub.add_parser("provision-font")
    p_font.add_argument("--port", default="/dev/cu.usbmodem101")
    p_font.add_argument("--font", type=Path, required=True)
    p_font.add_argument("--name", default=None)
    p_font.add_argument("--lba", type=int, default=None)
    p_font.add_argument("--dry-run", action="store_true")
    p_font.add_argument("--skip-restore", action="store_true")

    args = ap.parse_args()
    if not PROBE_BIN.exists():
        raise SystemExit(f"missing probe binary: {PROBE_BIN} (run tools/build-sd-maint-probe.sh)")

    ser = None
    try:
        flash_0x10000(args.port, PROBE_BIN, verify=True)
        ser, cid_crc, sectors = open_probe(args.port)
        val0, val1, mbr = rpc(ser, CMD_INFO, 0, 0, 0)
        assert val0 == cid_crc and val1 == sectors and len(mbr) == 512
        print_mbr(cid_crc, sectors, mbr)

        if args.cmd == "info":
            for e in decode_mbr(mbr)[1:]:
                if e["type"] == FONT_PART_TYPE and e["first_lba"] >= MIN_FONT_LBA and e["sectors"] >= 2:
                    _, _, hdr = rpc(ser, CMD_READ_SECTOR, 0, e["first_lba"], 0)
                    if hdr[:8] == b"NIHFONT1":
                        ver, fbytes, fcrc, faces, flags = struct.unpack_from("<IQIHH", hdr, 8)
                        name = hdr[28:76].split(b"\x00", 1)[0].decode("utf-8", errors="replace")
                        print(f"NIHFONT1 slot={e['slot']} lba={e['first_lba']} ver={ver} name={name} bytes={fbytes} faces={faces} crc32=0x{fcrc:08x} flags={flags}")
            return 0

        if args.cmd == "read-mbr":
            args.out.parent.mkdir(parents=True, exist_ok=True)
            args.out.write_bytes(mbr)
            print(f"saved MBR to {args.out}")
            return 0

        if args.cmd == "provision-font":
            FONT_OUT.mkdir(parents=True, exist_ok=True)
            BUILD_OUT.mkdir(parents=True, exist_ok=True)
            label = args.name or args.font.stem
            part_img = FONT_OUT / f"{args.font.stem.lower()}.nihfont1"
            subprocess.run([
                sys.executable, str(ROOT / "tools/provision-sd-font.py"),
                "pack", "--font", str(args.font), "--output", str(part_img), "--name", label,
            ], check=True)
            img_bytes = part_img.read_bytes()
            needed_sectors = len(img_bytes) // 512
            assert len(img_bytes) % 512 == 0
            ver, font_bytes, expected_crc, face_count, _flags = struct.unpack_from("<IQIHH", img_bytes, 8)
            assert ver == 1

            slot, start_lba = choose_font_slot(mbr, sectors, needed_sectors, args.lba)
            print(f"PLAN slot={slot} start_lba={start_lba} sectors={needed_sectors} font_bytes={font_bytes} faces={face_count} crc32=0x{expected_crc:08x}", flush=True)
            if args.dry_run:
                print("DRY_RUN complete; nothing written.")
                return 0

            ts = time.strftime("%Y%m%d-%H%M%S")
            backup = BUILD_OUT / f"mbr-backup-{cid_crc:08x}-{ts}.bin"
            backup.write_bytes(mbr)
            print(f"MBR backup saved: {backup}", flush=True)

            t0 = time.monotonic()
            sent_sectors = 0
            next_log_mb = 4
            while sent_sectors < needed_sectors:
                cnt = min(CHUNK_SECTORS, needed_sectors - sent_sectors)
                chunk = img_bytes[sent_sectors * 512 : (sent_sectors + cnt) * 512]
                for attempt in range(3):
                    try:
                        rpc(ser, CMD_WRITE_CHUNK, cnt, start_lba + sent_sectors, 0, chunk, timeout_s=30.0)
                        break
                    except Exception as exc:
                        if attempt == 2:
                            raise
                        print(f"RETRY chunk lba={start_lba + sent_sectors} attempt={attempt + 1}: {exc}", flush=True)
                sent_sectors += cnt
                mb = (sent_sectors * 512) / (1024 * 1024)
                if mb >= next_log_mb or sent_sectors == needed_sectors:
                    elapsed = max(time.monotonic() - t0, 0.001)
                    print(f"WRITE {mb:.1f}/{len(img_bytes) / (1024 * 1024):.1f} MiB ({mb / elapsed:.2f} MiB/s)", flush=True)
                    next_log_mb += 4

            print("VERIFYING CRC32 on-device...", flush=True)
            actual_crc, actual_len, _ = rpc(ser, CMD_VERIFY_CRC32, 0, start_lba + 1, font_bytes, timeout_s=180.0)
            if actual_len != font_bytes or actual_crc != expected_crc:
                raise RuntimeError(f"on-device CRC32 mismatch: got 0x{actual_crc:08x} ({actual_len} B), expected 0x{expected_crc:08x} ({font_bytes} B)")
            print(f"VERIFY_OK crc32=0x{actual_crc:08x} bytes={actual_len}", flush=True)

            old_mbr_crc = zlib.crc32(mbr) & 0xFFFFFFFF
            new_mbr = bytearray(mbr)
            off = 446 + slot * 16
            new_mbr[off : off + 16] = b"\x00" * 16
            new_mbr[off + 4] = FONT_PART_TYPE
            struct.pack_into("<II", new_mbr, off + 8, start_lba, needed_sectors)
            rpc(ser, CMD_WRITE_MBR, 1, old_mbr_crc, 0, bytes(new_mbr), timeout_s=20.0)

            _, _, readback_mbr = rpc(ser, CMD_INFO, 0, 0, 0)
            _, _, readback_hdr = rpc(ser, CMD_READ_SECTOR, 0, start_lba, 0)
            assert readback_hdr[:8] == b"NIHFONT1"
            print_mbr(cid_crc, sectors, readback_mbr)
            print(f"NIHOS_FONT_PROVISION_DONE pass=1 slot={slot} start_lba={start_lba} sectors={needed_sectors} crc32=0x{actual_crc:08x}", flush=True)
            return 0
        return 1
    finally:
        if ser is not None:
            ser.close()
        if not args.skip_restore and NORMAL_BIN.exists():
            print("RESTORING_NORMAL_XY", flush=True)
            flash_0x10000(args.port, NORMAL_BIN, verify=True)
            wait_normal_boot(args.port)


if __name__ == "__main__":
    raise SystemExit(main())
