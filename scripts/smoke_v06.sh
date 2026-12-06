#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DRAW="$(realpath "${1:-$ROOT/build/draw}")"
TMP="$(mktemp -d /tmp/draw-smoke-v06.XXXXXX)"
trap 'kill ${REG_PID:-} 2>/dev/null || true; rm -rf "$TMP"' EXIT

PORT=19844
python3 - "$PORT" <<'PY' &
import sys
from http.server import HTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs

BLOBS = {}
MANIFESTS = {}
PORT = int(sys.argv[1])
BEARER_TOKEN = "draw-test-bearer-tok-123"

class Reg(BaseHTTPRequestHandler):
    def log_message(self, *args): pass
    def check_auth(self):
        if self.headers.get("Authorization") == f"Bearer {BEARER_TOKEN}":
            return True
        self.send_response(401)
        self.send_header("WWW-Authenticate", f'Bearer realm="http://127.0.0.1:{PORT}/token",service="draw-reg"')
        self.end_headers()
        return False
    def do_PUT(self):
        if not self.check_auth(): return
        u = urlparse(self.path)
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n)
        if "/blobs/uploads/" in u.path:
            qs = parse_qs(u.query)
            dig = qs.get("digest", [""])[0]
            BLOBS[dig] = body
            self.send_response(201)
            self.end_headers()
            return
        if "/manifests/" in u.path:
            MANIFESTS[u.path] = body
            self.send_response(201)
            self.end_headers()
            return
        self.send_response(404)
        self.end_headers()

    def do_GET(self):
        u = urlparse(self.path)
        if u.path == "/token":
            body = f'{{"token":"{BEARER_TOKEN}"}}'.encode()
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if not self.check_auth(): return
        if "/manifests/" in u.path:
            data = MANIFESTS.get(u.path)
            if data is None:
                self.send_response(404); self.end_headers(); return
            self.send_response(200)
            self.send_header("Content-Type", "application/vnd.oci.image.manifest.v1+json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        if "/blobs/" in u.path:
            dig = u.path.split("/blobs/", 1)[1]
            data = BLOBS.get(dig)
            if data is None:
                self.send_response(404); self.end_headers(); return
            self.send_response(200)
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)
            return
        self.send_response(404); self.end_headers()

HTTPServer(("127.0.0.1", int(sys.argv[1])), Reg).serve_forever()
PY
REG_PID=$!

for _ in $(seq 1 20); do
  if curl -s "http://127.0.0.1:$PORT/v2/" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

cd "$TMP"
cat > app.dcf <<EOF
name = signed-svc
from = "docker.io/library/alpine:3.20"
tag = "127.0.0.1:$PORT/org/signed-svc:v1"
tls_verify = false
verify = [
  "echo hello",
  { cmd = "uname -s", expect = "Linux" }
]
EOF

echo "[1/3] Validating recipe with verify checks..."
"$DRAW" validate app.dcf

echo "[2/3] Signing and pushing OCI 1.1 attestation manifest to mock registry..."
"$DRAW" sign app.dcf --key "$TMP/ci.key" --push --no-tls-verify

echo "[3/3] Verifying remote OCI attestation by image reference..."
"$DRAW" verify "127.0.0.1:$PORT/org/signed-svc:v1" --pub "$TMP/ci.key.pub" --no-tls-verify

echo "DRAW V0.6.0 SMOKE PASSED!"
