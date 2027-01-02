#!/usr/bin/env python3
"""End-to-end Zig-client <-> local Cloudflare Worker preview <-> offline reading test.

Uses the REAL compiled Zig binary (probes/bookshelf-sync/main.zig) linking
device_key.zig, dpop.zig, https_client.zig, sync/client.zig, and src/xy/reader.zig
against a real local Miniflare D1 + R2 Worker (`wrangler dev --local`) and a
local ES256 Mikaki OIDC test IdP.

Scope: isolated local preview + host Zig client (NOT remote nihos.mikaki.org or Tab5 silicon).
"""
from __future__ import annotations

import base64
import hashlib
import http.server
import json
import os
from pathlib import Path
import secrets
import shutil
import socket
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[1]
WORKER_DIR = ROOT / "services/bookshelf-worker"
BUILD_DIR = ROOT / "build/bookshelf-e2e"
ZIG_BIN = BUILD_DIR / "bookshelf-client"


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def b64u(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def build_zig_client() -> Path:
    zig = subprocess.check_output(["sh", str(ROOT / "tools/bootstrap-zig.sh")], text=True).strip().splitlines()[-1]
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    cmd = [
        zig, "build-exe",
        "--dep", "sync_pkg",
        "--dep", "reader_pkg",
        f"-Mroot={ROOT / 'probes/bookshelf-sync/main.zig'}",
        f"-Msync_pkg={ROOT / 'src/sync_client_rv32_probe.zig'}",
        f"-Mreader_pkg={ROOT / 'src/xy/reader.zig'}",
        f"-femit-bin={ZIG_BIN}",
        "-O", "ReleaseSafe",
    ]
    subprocess.run(cmd, check=True)
    return ZIG_BIN


def make_es256_idp():
    ossl = "/opt/homebrew/opt/openssl@3/bin/openssl"
    if not Path(ossl).exists():
        ossl = "openssl"
    td = Path(tempfile.mkdtemp(prefix="nihos-idp-"))
    key_pem = td / "idp.pem"
    pub_der = td / "idp_pub.der"
    subprocess.run([ossl, "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(key_pem)], check=True)
    subprocess.run([ossl, "ec", "-in", str(key_pem), "-pubout", "-outform", "DER", "-out", str(pub_der)], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    raw_der = pub_der.read_bytes()
    uncompressed = raw_der[-65:]
    assert uncompressed[0] == 0x04
    pub_jwk = {"kty": "EC", "crv": "P-256", "x": b64u(uncompressed[1:33]), "y": b64u(uncompressed[33:65]), "kid": "mikaki-e2e-1", "alg": "ES256"}

    def der_sig_to_raw(der: bytes) -> bytes:
        assert der[0] == 0x30
        idx = 2
        assert der[idx] == 0x02
        rlen = der[idx + 1]
        r = der[idx + 2 : idx + 2 + rlen].lstrip(b"\x00").rjust(32, b"\x00")
        idx = idx + 2 + rlen
        assert der[idx] == 0x02
        slen = der[idx + 1]
        s = der[idx + 2 : idx + 2 + slen].lstrip(b"\x00").rjust(32, b"\x00")
        return r + s

    def sign_jwt(payload: dict) -> str:
        hdr = b64u(json.dumps({"alg": "ES256", "typ": "JWT", "kid": "mikaki-e2e-1"}).encode())
        pay = b64u(json.dumps(payload).encode())
        msg = f"{hdr}.{pay}".encode("ascii")
        mfile = td / "msg.bin"
        sfile = td / "sig.der"
        mfile.write_bytes(msg)
        subprocess.run([ossl, "dgst", "-sha256", "-sign", str(key_pem), "-out", str(sfile), str(mfile)], check=True)
        raw = der_sig_to_raw(sfile.read_bytes())
        return f"{hdr}.{pay}.{b64u(raw)}"

    return td, pub_jwk, sign_jwt


def send_raw_http(port: int, raw_req: bytes) -> bytes:
    with socket.create_connection(("127.0.0.1", port), timeout=10.0) as sock:
        sock.sendall(raw_req)
        chunks = []
        while True:
            data = sock.recv(65536)
            if not data:
                break
            chunks.append(data)
        return b"".join(chunks)


def split_http(raw_resp: bytes) -> tuple[int, dict[str, str], bytes]:
    head, body = raw_resp.split(b"\r\n\r\n", 1)
    lines = head.decode("latin1").split("\r\n")
    status = int(lines[0].split(" ")[1])
    headers = {}
    for line in lines[1:]:
        k, v = line.split(":", 1)
        headers[k.strip().lower()] = v.strip()
    return status, headers, body


def run_zig(args: list[str], capture_bytes: bool = False):
    res = subprocess.run([str(ZIG_BIN), *args], check=True, capture_output=True)
    return res.stdout if capture_bytes else res.stdout.decode("utf-8")


def start_worker(persist_dir: Path, port: int, env_file: Path):
    proc = subprocess.Popen(
        ["wrangler", "dev", "--local", "--ip", "127.0.0.1", "--port", str(port), "--persist-to", str(persist_dir), "--env-file", str(env_file)],
        cwd=WORKER_DIR,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    deadline = time.time() + 25.0
    while time.time() < deadline:
        try:
            raw = send_raw_http(port, f"GET /healthz HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n".encode())
            status, _, _ = split_http(raw)
            if status == 200:
                return proc
        except OSError:
            time.sleep(0.2)
    proc.terminate()
    raise RuntimeError("Worker failed to start")


def stop_worker(proc: subprocess.Popen):
    proc.terminate()
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=5)


def main() -> int:
    build_zig_client()
    subprocess.run(["npm", "run", "ingest"], cwd=WORKER_DIR, check=True)
    kusa_bytes = (WORKER_DIR / "catalog/generated/kusamakura.json").read_bytes()
    kusa_meta = json.loads((WORKER_DIR / "catalog/generated/kusamakura.meta.json").read_text())

    tmp = Path(tempfile.mkdtemp(prefix="nihos-e2e-"))
    idp_dir, pub_jwk, sign_jwt = make_es256_idp()
    sessions: dict[str, dict] = {}
    idp_port = free_port()
    idp_origin = f"http://127.0.0.1:{idp_port}"

    class IdpHandler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def do_GET(self):
            if self.path == "/.well-known/jwks.json":
                body = json.dumps({"keys": [pub_jwk]}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            else:
                self.send_response(404)
                self.end_headers()

        def do_POST(self):
            if self.path == "/session/check":
                ln = int(self.headers.get("Content-Length", "0"))
                data = json.loads(self.rfile.read(ln) or b"{}")
                sess = sessions.get(data.get("sid", ""))
                body = json.dumps({"active": True, "sub": sess["sub"], "expires_at": sess["exp"]} if sess else {"active": False}).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            else:
                self.send_response(404)
                self.end_headers()

    idp_srv = http.server.ThreadingHTTPServer(("127.0.0.1", idp_port), IdpHandler)
    threading.Thread(target=idp_srv.serve_forever, daemon=True).start()

    worker_proc = None
    try:
        persist_dir = tmp / "wrangler-state"
        state_dir = tmp / "zig-state"
        state_dir.mkdir()
        admin_token = f"e2e-admin-{secrets.token_hex(16)}"
        worker_port = free_port()
        host = f"127.0.0.1:{worker_port}"
        worker_url = f"http://{host}"
        env_file = tmp / "preview.env"
        env_file.write_text(
            f"MIKAKI_ISSUER={idp_origin}\n"
            f"MIKAKI_AUTHORIZATION_URI={idp_origin}/authorize\n"
            f"MIKAKI_TOKEN_URI={idp_origin}/token\n"
            f"MIKAKI_JWKS_URI={idp_origin}/.well-known/jwks.json\n"
            f"MIKAKI_SESSION_CHECK_URI={idp_origin}/session/check\n"
            f"MIKAKI_CLIENT_ID=nihos-bookshelf-preview\n"
            f"MIKAKI_RP_KEY_ID=nihos-e2e-1\n"
            f"BOOKS_PUBLIC_ORIGIN={worker_url}\n"
            f"ALLOW_DIRECT_ID_TOKEN_LOGIN=1\n"
            f"ENABLE_FAULT_INJECTION=1\n"
            f"ADMIN_INGEST_TOKEN={admin_token}\n"
        )

        for mig in ("migrations/0001_init.sql", "migrations/0002_oidc_rp.sql"):
            subprocess.run(
                ["wrangler", "d1", "execute", "DB", "--local", "--persist-to", str(persist_dir), "--file", mig],
                cwd=WORKER_DIR, check=True, stdout=subprocess.DEVNULL,
            )
        worker_proc = start_worker(persist_dir, worker_port, env_file)

        # Seed kusamakura via bounded admin ingest endpoint.
        ingest_req = (
            f"POST /v1/admin/ingest HTTP/1.1\r\nHost: {host}\r\n"
            f"Authorization: Bearer {admin_token}\r\n"
            f"Content-Type: application/json\r\n"
            f"X-Expected-Content-SHA256: {kusa_meta['content_sha256']}\r\n"
            f"Content-Length: {len(kusa_bytes)}\r\nConnection: close\r\n\r\n"
        ).encode() + kusa_bytes
        st, _, _ = split_http(send_raw_http(worker_port, ingest_req))
        assert st == 200, f"ingest failed: {st}"

        # Owner Mikaki OIDC login.
        now = int(time.time())
        sessions["sid-e2e-alice"] = {"sub": "acct-e2e-alice", "exp": now + 3600}
        id_tok = sign_jwt({"iss": idp_origin, "aud": "nihos-bookshelf-preview", "sub": "acct-e2e-alice", "sid": "sid-e2e-alice", "nonce": "n1", "iat": now, "exp": now + 3600})
        login_body = json.dumps({"id_token": id_tok, "expected_nonce": "n1"}).encode()
        st, _, lbody = split_http(send_raw_http(worker_port, (f"POST /v1/auth/owner/login HTTP/1.1\r\nHost: {host}\r\nContent-Type: application/json\r\nContent-Length: {len(login_body)}\r\nConnection: close\r\n\r\n").encode() + login_body))
        assert st == 200
        owner_tok = json.loads(lbody)["session_token"]

        # 1. Zig client provisions durable P-256 device key and starts DPoP device auth.
        print(run_zig(["provision", str(state_dir), host]).strip())
        jti_ctr = 0
        def zig_dpop_call(method: str, path: str, tok: str = "", nonce: str = "", body: str = "", inm: str = "", idem: str = ""):
            nonlocal jti_ctr
            jti_ctr += 1
            raw_req = run_zig(
                ["dpop-request", str(state_dir), host, method, path, f"{worker_url}{path}", f"zig-jti-{jti_ctr:08d}", tok, nonce, str(int(time.time())), body, inm, idem],
                capture_bytes=True,
            )
            return send_raw_http(worker_port, raw_req)

        raw_start = zig_dpop_call("POST", "/v1/auth/device/start", body='{"device_label":"zig-emu"}')
        st, hdrs, sbody = split_http(raw_start)
        assert st == 200, f"device/start failed: {st} {sbody}"
        as_nonce = hdrs["dpop-nonce"]
        started = json.loads(sbody)

        # Owner approves device.
        app_body = json.dumps({"user_code": started["user_code"]}).encode()
        st, _, _ = split_http(send_raw_http(worker_port, (f"POST /v1/auth/device/approve HTTP/1.1\r\nHost: {host}\r\nAuthorization: Bearer {owner_tok}\r\nContent-Type: application/json\r\nContent-Length: {len(app_body)}\r\nConnection: close\r\n\r\n").encode() + app_body))
        assert st == 200

        # Zig client exchanges device_code for DPoP-bound token.
        raw_tok = zig_dpop_call("POST", "/v1/auth/device/token", nonce=as_nonce, body=json.dumps({"device_code": started["device_code"]}))
        st, hdrs, tbody = split_http(raw_tok)
        assert st == 200, f"device/token failed: {st} {tbody}"
        tok_json = json.loads(tbody)
        access_tok = tok_json["access_token"]
        device_id = tok_json["device_id"]
        rs_nonce = hdrs["dpop-nonce"]
        print(run_zig(["mark-registered", str(state_dir), host, str(int(time.time()))]).strip())

        # 2. Zig client selects 草枕 onto account's shelf (with idempotency key).
        raw_put = zig_dpop_call("PUT", "/v1/bookshelf/items/kusamakura", tok=access_tok, nonce=rs_nonce, body='{"source":"catalog"}', idem="zig-idem-1")
        st, hdrs, pbody = split_http(raw_put)
        assert st == 200, f"put item failed: {st} {pbody}"
        rs_nonce = hdrs["dpop-nonce"]

        # 3. Zig client syncs manifest and commits NIHOS-SYNC-1 checkpoint to disk.
        raw_man = zig_dpop_call("GET", "/v1/bookshelf/manifest", tok=access_tok, nonce=rs_nonce)
        st, hdrs, mbody = split_http(raw_man)
        assert st == 200
        rs_nonce = hdrs["dpop-nonce"]
        etag = hdrs["etag"]
        man_sha = hdrs["x-content-sha256"]
        man_file = tmp / "manifest.resp"
        man_file.write_bytes(raw_man)
        print(run_zig(["commit-manifest", str(state_dir), host, str(man_file), man_sha, etag, "1", str(int(time.time()))]).strip())

        # 4. Zig client downloads real 草枕 content and verifies SHA-256.
        raw_book = zig_dpop_call("GET", "/v1/bookshelf/items/kusamakura/content", tok=access_tok, nonce=rs_nonce)
        st, hdrs, bbody = split_http(raw_book)
        assert st == 200
        assert hashlib.sha256(bbody).hexdigest() == kusa_meta["content_sha256"]
        offline_book = state_dir / "kusamakura.json"
        offline_book.write_bytes(bbody)

        # 5. TRUE OFFLINE TEST: stop Worker preview completely, restart Zig client, read 草枕!
        stop_worker(worker_proc)
        worker_proc = None
        print(run_zig(["verify-offline-read", str(state_dir), host, str(offline_book), kusa_meta["content_sha256"]]).strip())

        # 6. Restart Worker, verify idempotent 304, then revoke device & assert fail-closed across restart.
        worker_proc = start_worker(persist_dir, worker_port, env_file)
        raw_304 = zig_dpop_call("GET", "/v1/bookshelf/manifest", tok=access_tok, nonce=rs_nonce, inm=etag)
        st, hdrs, _ = split_http(raw_304)
        if st == 401 and "use_dpop_nonce" in hdrs.get("www-authenticate", ""):
            rs_nonce = hdrs["dpop-nonce"]
            raw_304 = zig_dpop_call("GET", "/v1/bookshelf/manifest", tok=access_tok, nonce=rs_nonce, inm=etag)
            st, hdrs, _ = split_http(raw_304)
        assert st == 304, f"expected 304 after restart, got {st}"
        rs_nonce = hdrs["dpop-nonce"]

        st, _, _ = split_http(send_raw_http(worker_port, (f"POST /v1/devices/{device_id}/revoke HTTP/1.1\r\nHost: {host}\r\nAuthorization: Bearer {owner_tok}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").encode()))
        assert st == 200
        raw_rev = zig_dpop_call("GET", "/v1/bookshelf/manifest", tok=access_tok, nonce=rs_nonce)
        st, _, _ = split_http(raw_rev)
        assert st == 401
        rev_file = tmp / "revoke.resp"
        rev_file.write_bytes(raw_rev)
        print(run_zig(["apply-revoke", str(state_dir), host, str(rev_file), str(int(time.time()))]).strip())
        print(run_zig(["assert-revoked", str(state_dir), host]).strip())

        print("BOOKSHELF_ZIG_E2E_PASS scope=local-worker-preview-and-host-zig")
        return 0
    finally:
        if worker_proc is not None:
            stop_worker(worker_proc)
        idp_srv.server_close()
        shutil.rmtree(tmp, ignore_errors=True)
        shutil.rmtree(idp_dir, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
