#!/usr/bin/env python3
"""Host runner for live over-the-air Tab5 DNS-over-UDP + TLS 1.3 + NIHOS-SYNC-1 qualification.

Flashes ONLY 0x10000 (preserving bootloader, partition table, NVS, PHY).
Always closes the serial port and restores normal `xy` firmware in finally:.
"""
import argparse
import http.server
import json
import os
from pathlib import Path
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


def find_openssl() -> str:
    cand = Path("/opt/homebrew/opt/openssl@3/bin/openssl")
    return str(cand) if cand.exists() else "openssl"


def get_lan_ip() -> str:
    out = subprocess.check_output(["ipconfig", "getifaddr", "en0"], text=True).strip()
    if not out:
        raise RuntimeError("failed to determine Mac LAN IP on en0")
    return out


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


def start_server(srv_pem: Path, srv_key: Path, events: list[str]):
    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_args):
            pass

        def _auth_ok(self) -> bool:
            return all(self.headers.get(h) for h in ("X-Nihos-Key-Id", "X-Nihos-Timestamp", "X-Nihos-Nonce", "X-Nihos-Signature"))

        def do_POST(self):
            ln = int(self.headers.get("Content-Length", "0"))
            body = self.rfile.read(ln) if ln else b""
            tls_ver = self.connection.version()
            if self.path == "/v1/devices/register" and self._auth_ok() and b'"pub"' in body:
                events.append(f"POST {self.path} 200 {tls_ver}")
                resp = json.dumps({"registered": True}).encode()
                self.send_response(200)
            else:
                events.append(f"POST {self.path} 401 {tls_ver}")
                resp = b"{}"
                self.send_response(401)
            self.send_header("Content-Length", str(len(resp)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(resp)

        def do_GET(self):
            tls_ver = self.connection.version()
            if self.path == "/v1/bookshelf/manifest" and self._auth_ok():
                events.append(f"GET {self.path} 200 {tls_ver}")
                self.send_response(200)
                self.send_header("Content-Length", str(len(MANIFEST)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(MANIFEST)
                return
            events.append(f"GET {self.path} 401 {tls_ver}")
            self.send_response(401)
            self.send_header("Content-Length", "0")
            self.send_header("Connection", "close")
            self.end_headers()

    srv = http.server.HTTPServer(("0.0.0.0", 0), Handler)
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


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--port", default="/dev/cu.usbmodem101")
    ap.add_argument("--hostname", default="sync.nihos.local")
    ap.add_argument("--skip-restore", action="store_true")
    args = ap.parse_args()

    lan_ip = get_lan_ip()
    events: list[str] = []
    srv = None
    tmp = Path(tempfile.mkdtemp(prefix="nihos-livenet-"))
    try:
        ca_der, rogue_der, srv_pem, srv_key = gen_certs(tmp, lan_ip, args.hostname)
        srv, srv_port = start_server(srv_pem, srv_key, events)
        print(f"HOST_TLS_SERVER ip={lan_ip} port={srv_port} host={args.hostname}", flush=True)
        subprocess.run([
            "bash", str(ROOT / "tools/build-live-net-tls-probe.sh"),
            "--server-ip", lan_ip,
            "--server-port", str(srv_port),
            "--server-host", args.hostname,
            "--ca-der", str(ca_der),
            "--rogue-ca-der", str(rogue_der),
        ], check=True)
        flash_0x10000(args.port, PROBE_BIN, verify=True)
        out = capture_until(args.port, ("NIHOS_LIVE_NET_DONE", "NIHOS_LIVE_NET_TRAP"), timeout_s=120.0)
        print("HOST_TLS_EVENTS:", json.dumps(events), flush=True)
        if "NIHOS_LIVE_NET_DONE pass=1" not in out:
            raise SystemExit("probe did not pass")
    finally:
        if srv is not None:
            srv.shutdown()
            srv.server_close()
        shutil.rmtree(tmp, ignore_errors=True)
        if not args.skip_restore and NORMAL_BIN.exists():
            print("RESTORING_NORMAL_XY", flush=True)
            flash_0x10000(args.port, NORMAL_BIN, verify=True)
            restore_out = capture_until(args.port, ("NIHOS_NATIVE_XY_READY",), timeout_s=35.0)
            if "NIHOS_NATIVE_XY_READY" not in restore_out:
                print("WARNING: NIHOS_NATIVE_XY_READY not observed during restore", flush=True)


if __name__ == "__main__":
    main()
