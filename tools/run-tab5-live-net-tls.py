#!/usr/bin/env python3
"""Host runner for live over-the-air Tab5 DNS-over-UDP + TLS 1.3 + NIHOS-SYNC-1 qualification.

Supports:
  - `--mode single` (default): single-boot in-memory mode with SAR-ADC hardware RNG
  - `--mode persist-campaign`: 3-boot shared SDMMC coexistence + durable microSD key/checkpoint
    persistence + revocation wipe + real OpenSSL 3 ES256 signature verification

Flashes ONLY 0x10000 (preserving bootloader, partition table, NVS, PHY).
Never touches NIHSQLD1 (LBA 2048..10239) or NIHFONT1 (LBA 16384..).
Always closes the serial port and restores normal `xy` firmware in finally:.
"""
from __future__ import annotations

import argparse
import hashlib
import http.server
import json
from pathlib import Path
import re
import shutil
import ssl
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
IDF_PY = Path.home() / ".espressif/python_env/idf5.4_py3.9_env/bin/python"
NORMAL_BIN = ROOT / "build/native-device-network-devices-camera-sqld/nihos-native.bin"
PROBE_BIN = ROOT / "build/live-net-tls-probe/nihos-live-net-tls-probe.bin"
MANIFEST = b'{"books":[{"id":"kusamakura"}]}'
# ASN.1 DER prefix for P-256 SubjectPublicKeyInfo wrapping 65-byte uncompressed SEC1 key.
P256_SPKI_PREFIX = bytes.fromhex("3059301306072a8648ce3d020106082a8648ce3d030107034200")


def find_openssl() -> str:
    cand = Path("/opt/homebrew/opt/openssl@3/bin/openssl")
    return str(cand) if cand.exists() else "openssl"


def get_lan_ip() -> str:
    out = subprocess.check_output(["ipconfig", "getifaddr", "en0"], text=True).strip()
    if not out:
        raise RuntimeError("failed to determine Mac LAN IP on en0")
    return out


def der_int(raw: bytes) -> bytes:
    stripped = raw.lstrip(b"\x00") or b"\x00"
    if stripped[0] & 0x80:
        stripped = b"\x00" + stripped
    return b"\x02" + bytes([len(stripped)]) + stripped


def raw_sig_to_der(sig_raw: bytes) -> bytes:
    if len(sig_raw) != 64:
        raise ValueError(f"expected 64-byte raw ES256 signature, got {len(sig_raw)}")
    r = der_int(sig_raw[:32])
    s = der_int(sig_raw[32:])
    body = r + s
    return b"\x30" + bytes([len(body)]) + body


def verify_es256_request(
    pub_sec1: bytes,
    method: str,
    path: str,
    timestamp_str: str,
    body: bytes,
    sig_hex: str,
) -> bool:
    ossl = find_openssl()
    body_sha_hex = hashlib.sha256(body).hexdigest()
    payload = f"NIHOS-AUTH-V1\n{method}\n{path}\n{timestamp_str}\n{body_sha_hex}\n".encode("ascii")
    try:
        sig_der = raw_sig_to_der(bytes.fromhex(sig_hex))
    except ValueError:
        return False
    spki_der = P256_SPKI_PREFIX + pub_sec1
    with tempfile.TemporaryDirectory(prefix="nihos-es256-") as td:
        p_pub = Path(td) / "pub.der"
        p_msg = Path(td) / "msg.bin"
        p_sig = Path(td) / "sig.der"
        p_pub.write_bytes(spki_der)
        p_msg.write_bytes(payload)
        p_sig.write_bytes(sig_der)
        res = subprocess.run(
            [ossl, "dgst", "-sha256", "-verify", str(p_pub), "-keyform", "DER", "-signature", str(p_sig), str(p_msg)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        return res.returncode == 0


def gen_certs(tmp: Path, lan_ip: str, hostname: str) -> tuple[Path, Path, Path, Path]:
    ossl = find_openssl()
    ca_key, ca_pem, ca_der = tmp / "ca.key", tmp / "ca.pem", tmp / "ca.der"
    srv_key, srv_csr, srv_pem = tmp / "srv.key", tmp / "srv.csr", tmp / "srv.pem"
    bad_key, bad_pem, bad_der = tmp / "bad.key", tmp / "bad.pem", tmp / "bad.der"
    ext = tmp / "ext.cnf"

    subprocess.run([ossl, "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                    "-pkeyopt", "ec_param_enc:named_curve", "-nodes", "-days", "2",
                    "-subj", "/CN=nihos-tab5-test-ca", "-keyout", str(ca_key), "-out", str(ca_pem)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    subprocess.run([ossl, "x509", "-in", str(ca_pem), "-outform", "DER", "-out", str(ca_der)], check=True)

    subprocess.run([ossl, "req", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                    "-pkeyopt", "ec_param_enc:named_curve", "-nodes",
                    "-subj", f"/CN={hostname}", "-keyout", str(srv_key), "-out", str(srv_csr)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    ext.write_text(f"subjectAltName=DNS:{hostname},IP:{lan_ip}\n")
    subprocess.run([ossl, "x509", "-req", "-in", str(srv_csr), "-CA", str(ca_pem), "-CAkey", str(ca_key),
                    "-CAcreateserial", "-days", "2", "-extfile", str(ext), "-out", str(srv_pem)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    subprocess.run([ossl, "req", "-x509", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                    "-pkeyopt", "ec_param_enc:named_curve", "-nodes", "-days", "2",
                    "-subj", "/CN=nihos-rogue-ca", "-keyout", str(bad_key), "-out", str(bad_pem)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    subprocess.run([ossl, "x509", "-in", str(bad_pem), "-outform", "DER", "-out", str(bad_der)], check=True)
    return ca_der, bad_der, srv_pem, srv_key


def start_server(srv_pem: Path, srv_key: Path, events: list[str], state: dict):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        timeout = 5.0

        def log_message(self, *_args):
            pass

        def _headers(self) -> tuple[str, str, str, str] | None:
            vals = (
                self.headers.get("X-Nihos-Key-Id"),
                self.headers.get("X-Nihos-Timestamp"),
                self.headers.get("X-Nihos-Nonce"),
                self.headers.get("X-Nihos-Signature"),
            )
            if not all(vals):
                return None
            return vals  # type: ignore[return-value]

        def do_POST(self):
            ln = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(ln) if ln else b""
            tls_ver = self.connection.version()
            hdrs = self._headers()
            if self.path == "/v1/devices/register" and hdrs is not None:
                key_id, ts, _nonce, sig_hex = hdrs
                try:
                    data = json.loads(body.decode("utf-8"))
                    pub = bytes.fromhex(data["pub"])
                except (ValueError, KeyError, UnicodeDecodeError):
                    pub = b""
                if (
                    len(pub) == 65
                    and pub[0] == 0x04
                    and hashlib.sha256(pub).hexdigest() == key_id
                    and verify_es256_request(pub, "POST", self.path, ts, body, sig_hex)
                ):
                    state["keys"][key_id] = pub
                    events.append(f"POST {self.path} 200 {tls_ver} sig_ok=1")
                    resp = json.dumps({"registered": True}).encode()
                    self.send_response(200)
                else:
                    events.append(f"POST {self.path} 401 {tls_ver} sig_ok=0")
                    resp = b"{}"
                    self.send_response(401)
            else:
                events.append(f"POST {self.path} 401 {tls_ver} sig_ok=0")
                resp = b"{}"
                self.send_response(401)
            self.send_header("Content-Length", str(len(resp)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(resp)

        def do_GET(self):
            tls_ver = self.connection.version()
            hdrs = self._headers()
            if hdrs is None:
                events.append(f"GET {self.path} 401 {tls_ver} sig_ok=0")
                self.send_response(401)
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "close")
                self.end_headers()
                return
            key_id, ts, _nonce, sig_hex = hdrs
            pub = state["keys"].get(key_id)
            revoked = key_id in state["revoked"]
            sig_ok = pub is not None and verify_es256_request(pub, "GET", self.path, ts, b"", sig_hex)
            if self.path == "/v1/bookshelf/manifest" and sig_ok and not revoked:
                events.append(f"GET {self.path} 200 {tls_ver} sig_ok=1")
                self.send_response(200)
                self.send_header("Content-Length", str(len(MANIFEST)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(MANIFEST)
                return
            if self.path == "/v1/bookshelf/revoked" and sig_ok:
                state["revoked"].add(key_id)
                events.append(f"GET {self.path} 401 {tls_ver} sig_ok=1")
            else:
                events.append(f"GET {self.path} 401 {tls_ver} sig_ok={int(sig_ok)}")
            self.send_response(401)
            self.send_header("Content-Length", "0")
            self.send_header("Connection", "close")
            self.end_headers()

    class Server(http.server.ThreadingHTTPServer):
        daemon_threads = True
        allow_reuse_address = True

    srv = Server(("0.0.0.0", 0), Handler)
    srv.socket.settimeout(5.0)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_3
    ctx.load_cert_chain(str(srv_pem), str(srv_key))
    srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    return srv, port


def flash_0x10000(port: str, bin_path: Path, verify: bool = False):
    cmd = [str(IDF_PY), "-m", "esptool", "--chip", "esp32p4", "--port", port, "--baud", "921600",
           "write_flash", "--flash_mode", "dio", "--flash_freq", "80m", "--flash_size", "16MB",
           "0x10000", str(bin_path)]
    subprocess.run(cmd, check=True)
    if verify:
        vcmd = [str(IDF_PY), "-m", "esptool", "--chip", "esp32p4", "--port", port, "--baud", "921600",
                "verify_flash", "0x10000", str(bin_path)]
        subprocess.run(vcmd, check=True)


def capture_until(port: str, done_markers: tuple[str, ...], timeout_s: float) -> str:
    helper = (
        "import serial, sys, time\n"
        "port, timeout_s = sys.argv[1], float(sys.argv[2])\n"
        "markers = sys.argv[3:]\n"
        "with serial.Serial(port, 115200, timeout=0.2, exclusive=True) as ser:\n"
        "    ser.dtr = False; ser.rts = True; time.sleep(0.1); ser.rts = False\n"
        "    deadline = time.time() + timeout_s; buf = b''\n"
        "    while time.time() < deadline:\n"
        "        chunk = ser.read(4096)\n"
        "        if chunk:\n"
        "            buf += chunk\n"
        "            while b'\\n' in buf:\n"
        "                raw, buf = buf.split(b'\\n', 1)\n"
        "                line = raw.decode('utf-8', errors='replace').rstrip('\\r')\n"
        "                print(line, flush=True)\n"
        "                if any(m in line for m in markers):\n"
        "                    raise SystemExit(0)\n"
    )
    proc = subprocess.Popen(
        [str(IDF_PY), "-u", "-c", helper, port, str(timeout_s), *done_markers],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
    )
    lines: list[str] = []
    assert proc.stdout is not None
    for line in proc.stdout:
        stripped = line.rstrip("\n")
        print(stripped, flush=True)
        lines.append(stripped)
    proc.wait()
    return "\n".join(lines)


def extract_field(text: str, pattern: str) -> str:
    m = re.search(pattern, text)
    if not m:
        raise RuntimeError(f"missing expected pattern: {pattern}")
    return m.group(1)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--port", default="/dev/cu.usbmodem101")
    ap.add_argument("--hostname", default="sync.nihos.local")
    ap.add_argument("--mode", choices=("single", "persist-campaign"), default="single")
    ap.add_argument("--persist-lba", type=int, default=15360)
    ap.add_argument("--skip-restore", action="store_true")
    args = ap.parse_args()

    lan_ip = get_lan_ip()
    events: list[str] = []
    server_state = {"keys": {}, "revoked": set()}
    srv = None
    tmp = Path(tempfile.mkdtemp(prefix="nihos-livenet-"))
    try:
        ca_der, rogue_der, srv_pem, srv_key = gen_certs(tmp, lan_ip, args.hostname)
        srv, srv_port = start_server(srv_pem, srv_key, events, server_state)
        print(f"HOST_TLS_SERVER ip={lan_ip} port={srv_port} host={args.hostname} mode={args.mode}", flush=True)
        build_args = [
            "bash", str(ROOT / "tools/build-live-net-tls-probe.sh"),
            "--server-ip", lan_ip,
            "--server-port", str(srv_port),
            "--server-host", args.hostname,
            "--ca-der", str(ca_der),
            "--rogue-ca-der", str(rogue_der),
        ]
        if args.mode == "persist-campaign":
            build_args += ["--persist-lba", str(args.persist_lba)]
        subprocess.run(build_args, check=True)
        flash_0x10000(args.port, PROBE_BIN, verify=True)

        if args.mode == "single":
            out = capture_until(args.port, ("NIHOS_LIVE_NET_DONE", "NIHOS_LIVE_NET_TRAP"), timeout_s=120.0)
            print("HOST_TLS_EVENTS:", json.dumps(events), flush=True)
            if "NIHOS_LIVE_NET_DONE pass=1" not in out:
                raise SystemExit("probe did not pass")
            return

        # 3-boot durable coexistence & persistence campaign.
        rng_commits: list[str] = []
        boots: list[str] = []
        for idx in (1, 2, 3):
            out = ""
            for attempt in range(1, 4):
                print(f"=== CAMPAIGN_BOOT {idx}/3 (attempt {attempt}) ===", flush=True)
                out = capture_until(args.port, ("NIHOS_LIVE_NET_DONE", "NIHOS_LIVE_NET_TRAP"), timeout_s=150.0)
                if idx == 1 and "NIHOS_PERSIST_RESET cleaned=1" in out:
                    continue
                if "err=SntpTimeout" in out or "err=WifiTimeout" in out:
                    continue
                break
            boots.append(out)
            if "NIHOS_LIVE_NET_DONE pass=1" not in out:
                raise SystemExit(f"campaign boot {idx} did not pass")
            rng_commits.append(extract_field(out, r"NIHOS_HW_RNG ok=1 bytes=64 sha256=([0-9a-f]{16})"))

        print("HOST_TLS_EVENTS:", json.dumps(events), flush=True)
        if len(set(rng_commits)) != 3:
            raise SystemExit(f"expected 3 distinct HW RNG commitments across boots, got {rng_commits}")
        k1 = extract_field(boots[0], r"NIHOS_PERSIST_BOOT stage=1 key_id=([0-9a-f]{64}) gen=1 saved=1")
        k2 = extract_field(boots[1], r"NIHOS_PERSIST_BOOT stage=2 key_id=([0-9a-f]{64}) reloaded=1 gen=2 revoked=1 key_wiped=1")
        if k1 != k2:
            raise SystemExit(f"persisted key_id mismatch across reboot: {k1} != {k2}")
        if "NIHOS_PERSIST_BOOT stage=3 key_absent=1 phase=revoked cleaned=1" not in boots[2]:
            raise SystemExit("stage 3 revocation persistence verification missing")
        manifest_ok = [e for e in events if e.startswith("GET /v1/bookshelf/manifest 200 TLSv1.3 sig_ok=1")]
        if len(manifest_ok) != 2:
            raise SystemExit(f"expected 2 cryptographically verified manifest syncs (boot1 + reloaded boot2), got {manifest_ok}")
        print(f"CAMPAIGN_PASS=1 key_id={k1} rng_commits={rng_commits}", flush=True)
    finally:
        if srv is not None:
            srv.server_close()
        shutil.rmtree(tmp, ignore_errors=True)
        if not args.skip_restore and NORMAL_BIN.exists():
            print("RESTORING_NORMAL_XY", flush=True)
            flash_0x10000(args.port, NORMAL_BIN, verify=True)
            restore_out = capture_until(args.port, ("NIHOS_NATIVE_FONT ", "NIHOS_NATIVE_TRAP"), timeout_s=35.0)
            if "NIHOS_NATIVE_XY_READY" not in restore_out or "NIHOS_NATIVE_SQLD phase=00000002" not in restore_out:
                print("WARNING: expected restore markers missing", flush=True)


if __name__ == "__main__":
    main()
