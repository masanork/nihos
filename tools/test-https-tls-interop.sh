#!/bin/sh
# End-to-end live TLS 1.3 loopback interoperability test for std.crypto.tls.Client
# and src/sync/client.zig (positive register + manifest sync, 3 negative cases).
set -eu
repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
zig=$(sh "$repo_root/tools/bootstrap-zig.sh")
tmp=$(mktemp -d)
server_pid=''

cleanup() {
    if [ -n "$server_pid" ]; then
        kill "$server_pid" 2>/dev/null || true
        wait "$server_pid" 2>/dev/null || true
    fi
    rm -rf "$tmp"
}
trap cleanup EXIT INT TERM

openssl_bin=openssl
if [ -x /opt/homebrew/opt/openssl@3/bin/openssl ]; then
    openssl_bin=/opt/homebrew/opt/openssl@3/bin/openssl
fi

# Ephemeral Root CA + Leaf cert (localhost) + Rogue CA for negative test.
"$openssl_bin" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -pkeyopt ec_param_enc:named_curve -nodes -days 2 \
    -subj "/CN=nihos-test-ca" -keyout "$tmp/ca.key" -out "$tmp/ca.pem" >/dev/null 2>&1
"$openssl_bin" req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -pkeyopt ec_param_enc:named_curve -nodes \
    -subj "/CN=localhost" -keyout "$tmp/server.key" -out "$tmp/server.csr" >/dev/null 2>&1
printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\n' > "$tmp/ext.cnf"
"$openssl_bin" x509 -req -in "$tmp/server.csr" -CA "$tmp/ca.pem" -CAkey "$tmp/ca.key" \
    -CAcreateserial -days 2 -extfile "$tmp/ext.cnf" -out "$tmp/server.pem" >/dev/null 2>&1
"$openssl_bin" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -pkeyopt ec_param_enc:named_curve -nodes -days 2 \
    -subj "/CN=rogue-ca" -keyout "$tmp/bad.key" -out "$tmp/bad.pem" >/dev/null 2>&1

py_bin=''
for cand in python3 /opt/homebrew/bin/python3 /opt/homebrew/bin/python3.14 /opt/homebrew/bin/python3.12; do
    if command -v "$cand" >/dev/null 2>&1 && "$cand" -c 'import ssl; c=ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER); c.minimum_version=ssl.TLSVersion.TLSv1_3' 2>/dev/null; then
        py_bin="$cand"
        break
    fi
done
if [ -z "$py_bin" ]; then
    echo "no python3 with TLS 1.3 support found" >&2
    exit 1
fi

"$py_bin" - "$tmp/server.pem" "$tmp/server.key" "$tmp/port.txt" <<'PY' &
import http.server, json, ssl, sys
cert_path, key_path, port_file = sys.argv[1:4]
MANIFEST = b'{"books":[{"id":"kusamakura"}]}'

class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *_args):
        pass
    def _auth_ok(self):
        return all(self.headers.get(h) for h in ("X-Nihos-Key-Id", "X-Nihos-Timestamp", "X-Nihos-Nonce", "X-Nihos-Signature"))
    def do_POST(self):
        ln = int(self.headers.get("Content-Length", "0"))
        _ = self.rfile.read(ln) if ln else b""
        if self.path == "/v1/devices/register" and self._auth_ok():
            body = json.dumps({"registered": True}).encode()
            self.send_response(200)
        else:
            body = b"{}"
            self.send_response(401)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)
    def do_GET(self):
        if self.path == "/v1/bookshelf/manifest" and self._auth_ok():
            self.send_response(200)
            self.send_header("Content-Length", str(len(MANIFEST)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(MANIFEST)
            return
        self.send_response(401)
        self.send_header("Content-Length", "0")
        self.send_header("Connection", "close")
        self.end_headers()

srv = http.server.HTTPServer(("127.0.0.1", 0), Handler)
ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
ctx.minimum_version = ssl.TLSVersion.TLSv1_3
ctx.load_cert_chain(cert_path, key_path)
srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
with open(port_file, "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY
server_pid=$!

i=0
while [ ! -s "$tmp/port.txt" ] && [ "$i" -lt 50 ]; do
    i=$((i + 1))
    sleep 0.1
done
[ -s "$tmp/port.txt" ]
port=$(cat "$tmp/port.txt")

"$zig" run \
    --dep sync_client \
    -Mroot="$repo_root/probes/https-tls/interop.zig" \
    -Msync_client="$repo_root/src/sync_client_rv32_probe.zig" \
    -- "$port" "$tmp/ca.pem" "$tmp/bad.pem"
