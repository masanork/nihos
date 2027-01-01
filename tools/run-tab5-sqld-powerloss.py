#!/usr/bin/env python3
"""Tab5 native sqld microSD abrupt mid-write hard-reset & physical power-cut qualification.

Verifies the unmodified default `xy` firmware (`0x10000` only; never flashes 0x0).
Always closes the serial port cleanly in finally:.
"""
from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_IMAGE = ROOT / "build/native-device-network-devices-camera-sqld/nihos-native.bin"
MARKER_RE = re.compile(r"(\w+)=([0-9a-f]{8})(?:\s|$)")


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def parse_marker(line: str, name: str) -> dict[str, int] | None:
    prefix = name + " "
    if not line.startswith(prefix):
        return None
    fields = {k: int(v, 16) for k, v in MARKER_RE.findall(line[len(prefix) :])}
    return fields if fields else None


def verify_flash_0x10000(port: str, image: Path) -> None:
    cmd = [
        sys.executable, "-m", "esptool", "--chip", "esp32p4",
        "--port", port, "--baud", "921600",
        "verify_flash", "0x10000", str(image),
    ]
    subprocess.run(cmd, check=True)


def hard_reset(ser) -> None:
    ser.dtr = False
    ser.rts = True
    time.sleep(0.1)
    ser.rts = False


def read_lines(ser, buf: bytearray) -> list[str]:
    chunk = ser.read(max(1, ser.in_waiting))
    if not chunk:
        return []
    buf.extend(chunk)
    out: list[str] = []
    while b"\n" in buf:
        idx = buf.index(b"\n")
        raw = bytes(buf[:idx]).rstrip(b"\r")
        del buf[: idx + 1]
        out.append(raw.decode("utf-8", errors="replace"))
    return out


def wait_sqld_ready(ser, buf: bytearray, timeout_s: float = 60.0) -> dict:
    deadline = time.monotonic() + timeout_s
    rst_reason = ""
    sqld_info: dict[str, int] | None = None
    xy_ready = False
    display_pass = False
    while time.monotonic() < deadline:
        for line in read_lines(ser, buf):
            if line.startswith("rst:"):
                rst_reason = line
            if "NIHOS_NATIVE_FAIL" in line:
                raise RuntimeError(f"native fault observed: {line}")
            if m := parse_marker(line, "NIHOS_NATIVE_SQLD"):
                if m.get("phase") == 2:
                    if m.get("error_code", 0) != 0:
                        raise RuntimeError(f"sqld non-zero error_code: {m}")
                    sqld_info = m
                elif m.get("phase") in (3, 4):
                    raise RuntimeError(f"sqld failed/unavailable on boot: {m}")
            if parse_marker(line, "NIHOS_NATIVE_DISPLAY_IRQ_PASS"):
                display_pass = True
            if line.startswith("NIHOS_NATIVE_XY_READY"):
                xy_ready = True
            if sqld_info is not None and xy_ready:
                return {
                    "rst": rst_reason,
                    "display_pass": display_pass,
                    **sqld_info,
                }
    raise TimeoutError(f"timed out waiting for sqld+xy ready (sqld={sqld_info}, xy={xy_ready})")


def wait_next_progress(ser, buf: bytearray, timeout_s: float = 15.0) -> dict[str, int]:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        for line in read_lines(ser, buf):
            if "NIHOS_NATIVE_FAIL" in line:
                raise RuntimeError(f"native fault observed: {line}")
            if m := parse_marker(line, "NIHOS_NATIVE_SQLD"):
                if m.get("phase") != 2 or m.get("error_code", 0) != 0:
                    raise RuntimeError(f"sqld left ready state: {m}")
            if m := parse_marker(line, "NIHOS_NATIVE_SQLD_PROGRESS"):
                return m
    raise TimeoutError("timed out waiting for NIHOS_NATIVE_SQLD_PROGRESS")


def wait_generation_advance(ser, buf: bytearray, prev_gen: int, timeout_s: float = 35.0) -> dict[str, int]:
    deadline = time.monotonic() + timeout_s
    last: dict[str, int] | None = None
    while time.monotonic() < deadline:
        for line in read_lines(ser, buf):
            if "NIHOS_NATIVE_FAIL" in line:
                raise RuntimeError(f"native fault observed: {line}")
            if m := parse_marker(line, "NIHOS_NATIVE_SQLD"):
                if m.get("phase") != 2 or m.get("error_code", 0) != 0:
                    raise RuntimeError(f"sqld left ready state: {m}")
            if m := parse_marker(line, "NIHOS_NATIVE_SQLD_PROGRESS"):
                last = m
                if m.get("generation", 0) > prev_gen and m.get("completed", -1) == m.get("requests", -2):
                    return m
    raise TimeoutError(f"generation did not advance past {prev_gen} (last={last})")


def enter_scratch(ser, buf: bytearray) -> dict[str, int]:
    ser.write(b"n")
    ser.flush()
    time.sleep(0.5)
    return wait_next_progress(ser, buf, timeout_s=15.0)


def eval_minibuffer(ser, expr: str) -> None:
    payload = expr.encode("utf-8")
    if len(payload) >= 245:
        raise ValueError(f"Scheme expression too long for 256 B minibuffer ({len(payload)} B): {expr}")
    ser.write(b"\x1b")
    ser.flush()
    time.sleep(0.25)
    ser.write(payload + b"\r")
    ser.flush()


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--port", default="/dev/cu.usbmodem101")
    ap.add_argument("--mode", choices=("hard-reset", "physical-power-cut"), default="hard-reset")
    ap.add_argument("--image", type=Path, default=DEFAULT_IMAGE)
    args = ap.parse_args()

    image = args.image.resolve()
    if not image.exists():
        raise SystemExit(f"missing image: {image}")
    img_sha = sha256_file(image)
    print(f"IMAGE path={image} bytes={image.stat().st_size} sha256={img_sha}", flush=True)
    verify_flash_0x10000(args.port, image)

    import serial  # type: ignore

    report: dict = {
        "mode": args.mode,
        "image_sha256": img_sha,
        "physical_power_cut_tested": False,
        "cuts": [],
        "passed": False,
    }

    with serial.Serial(args.port, 115200, timeout=0.1, exclusive=True) as ser:
        buf = bytearray()
        ser.reset_input_buffer()
        hard_reset(ser)
        boot0 = wait_sqld_ready(ser, buf)
        cid_crc = boot0["cid_crc"]
        g0 = boot0["generation"]
        report["cid_crc"] = f"{cid_crc:08x}"
        report["sectors"] = boot0["sectors"]
        report["boot0"] = boot0
        print(f"PHASE_0_BOOT gen={g0} cid_crc={cid_crc:08x} sectors={boot0['sectors']} rst='{boot0['rst']}'", flush=True)

        # Phase A: baseline committed SQL rows and file with checksum.
        prog = enter_scratch(ser, buf)
        prev = prog["generation"]
        eval_minibuffer(ser, '(sql/exec! "CREATE TABLE IF NOT EXISTS power_probe(id PRIMARY KEY,val)")')
        prog = wait_generation_advance(ser, buf, prev)
        prev = prog["generation"]

        eval_minibuffer(ser, "(sql/exec! \"INSERT OR REPLACE INTO power_probe VALUES(1,'v1-ok')\")")
        prog = wait_generation_advance(ser, buf, prev)
        prev = prog["generation"]

        eval_minibuffer(ser, '(begin (buffer/insert! "NIHOS-PWR-V1") (buffer/save! "pwr-1.txt"))')
        prog = wait_generation_advance(ser, buf, prev)
        g1 = prog["generation"]
        report["phase_a_committed_gen"] = g1
        report["phase_a_progress"] = prog
        print(f"PHASE_A_COMMITTED gen={g1} req={prog['requests']} done={prog['completed']} writes={prog['writes']} syncs={prog['syncs']}", flush=True)

        # Phase B: abrupt mid-write cuts.
        if args.mode == "hard-reset":
            cut_expr = (
                "(begin (sql/begin!) "
                "(sql/exec! \"UPDATE power_probe SET val='dirty'\") "
                "(sql/exec! \"INSERT OR REPLACE INTO power_probe VALUES(99,'d1')\") "
                "(sql/exec! \"INSERT OR REPLACE INTO power_probe VALUES(100,'d2')\"))"
            )
            g_cur = g1
            for idx, delay_ms in enumerate((120, 280, 500), start=1):
                eval_minibuffer(ser, cut_expr)
                time.sleep(delay_ms / 1000.0)
                hard_reset(ser)
                buf.clear()
                ser.reset_input_buffer()
                rec = wait_sqld_ready(ser, buf)
                if rec["cid_crc"] != cid_crc:
                    raise RuntimeError(f"cid_crc changed after cut {idx}: {rec['cid_crc']:08x} != {cid_crc:08x}")
                if rec["generation"] < g1:
                    raise RuntimeError(f"generation regressed after cut {idx}: {rec['generation']} < {g1}")
                g_cur = rec["generation"]
                report["cuts"].append({"index": idx, "delay_ms": delay_ms, "recovered_gen": g_cur, "rst": rec["rst"], "display_pass": rec["display_pass"]})
                print(f"PHASE_B_CUT idx={idx} delay_ms={delay_ms} recovered_gen={g_cur} rst='{rec['rst']}'", flush=True)
                _ = enter_scratch(ser, buf)
            g_after_cuts = g_cur
        else:
            print("PHYSICAL_POWER_CUT_PROMPT: Unplug USB / cut power to Tab5 now while commits run...", flush=True)
            seq = 1
            disconnected = False
            while not disconnected:
                try:
                    eval_minibuffer(ser, f"(sql/exec! \"INSERT OR REPLACE INTO power_probe VALUES(200,'run-{seq}')\")")
                    seq += 1
                    time.sleep(0.15)
                except OSError:
                    disconnected = True
            print("PHYSICAL_POWER_CUT_DISCONNECTED: Reconnect power now...", flush=True)
            report["physical_power_cut_tested"] = True
            # Re-open occurs outside this with-block; instruct caller below.
            return 2

        # Phase C: post-cut conditional SQLite integrity + rollback + file checksum proof.
        sql_check_expr = (
            "(begin (if (and (= (car (car (sql/query \"SELECT count(*) FROM power_probe WHERE id=1 AND val='v1-ok'\"))) 1) "
            "(= (car (car (sql/query \"SELECT count(*) FROM power_probe WHERE id=99\"))) 0) "
            "(equal? (sql/check) '((\"ok\")))) "
            "(sql/exec! \"INSERT OR REPLACE INTO power_probe VALUES(2,'verified')\") (car '())))"
        )
        # Keep strictly under minibuffer 256-byte limit by splitting SQL check into 2 short expressions.
        expr_sql1 = (
            "(begin (if (= (car (car (sql/query \"SELECT count(*) FROM power_probe WHERE id=1 AND val='v1-ok'\"))) 1) "
            "(sql/exec! \"INSERT OR REPLACE INTO power_probe VALUES(2,'v1-verified')\") (car '())))"
        )
        expr_sql2 = (
            "(begin (if (= (car (car (sql/query \"SELECT count(*) FROM power_probe WHERE id=99\"))) 0) "
            "(sql/exec! \"INSERT OR REPLACE INTO power_probe VALUES(3,'no-dirty')\") (car '())))"
        )
        expr_sql3 = (
            "(begin (if (equal? (sql/check) '((\"ok\"))) "
            "(sql/exec! \"INSERT OR REPLACE INTO power_probe VALUES(4,'integrity-ok')\") (car '())))"
        )
        _ = sql_check_expr
        prev = g_after_cuts
        for label, expr in (("sql_v1_preserved", expr_sql1), ("sql_dirty_rolled_back", expr_sql2), ("sql_integrity_ok", expr_sql3)):
            eval_minibuffer(ser, expr)
            prog = wait_generation_advance(ser, buf, prev)
            prev = prog["generation"]
            print(f"PHASE_C_CHECK name={label} ok=1 gen={prev} req={prog['requests']} done={prog['completed']}", flush=True)
            report[label] = prog

        # Reboot to get a clean empty *scratch* before buffer/load! + fs/verify + conditional save.
        hard_reset(ser)
        buf.clear()
        ser.reset_input_buffer()
        mid_boot = wait_sqld_ready(ser, buf)
        if mid_boot["generation"] != prev:
            raise RuntimeError(f"generation mismatch across mid-check reboot: {mid_boot['generation']} != {prev}")
        _ = enter_scratch(ser, buf)
        expr_file = (
            '(begin (buffer/load! "pwr-1.txt") (define f (fs/open "pwr-1.txt")) (fs/verify f) (fs/close! f) '
            '(if (string=? (buffer/text) "NIHOS-PWR-V1") (buffer/save! "pwr-ok.txt") (car \'())))'
        )
        eval_minibuffer(ser, expr_file)
        prog_file = wait_generation_advance(ser, buf, prev)
        g_final = prog_file["generation"]
        report["file_checksum_and_content_ok"] = prog_file
        print(f"PHASE_C_CHECK name=file_checksum_and_content ok=1 gen={g_final} req={prog_file['requests']} done={prog_file['completed']}", flush=True)

        # Phase D: final clean reboot persistence + display IRQ health.
        hard_reset(ser)
        buf.clear()
        ser.reset_input_buffer()
        final_boot = wait_sqld_ready(ser, buf)
        if final_boot["cid_crc"] != cid_crc or final_boot["generation"] != g_final or not final_boot["display_pass"]:
            raise RuntimeError(f"final reboot check failed: {final_boot} expected_gen={g_final}")
        report["final_boot"] = final_boot
        report["final_gen"] = g_final
        report["hard_reset_cuts"] = len(report["cuts"])
        report["passed"] = True

    print("NIHOS_SQLD_POWERLOSS_DONE pass=1 " + json.dumps(report, separators=(",", ":")), flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
