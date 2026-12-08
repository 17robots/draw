#!/usr/bin/env bash
set -euo pipefail

DRAW="${1:-./build/draw}"
DRAW="$(cd "$(dirname "$DRAW")" && pwd)/$(basename "$DRAW")"
TMP=$(mktemp -d /tmp/draw-smoke.XXXXXX)
IMG_TAG="localhost/draw-smoke-test-$$:v1"
MOCK_PID=""

OCI_CLI="$(command -v podman || command -v docker || true)"
run_dcf() {
  if command -v dcf >/dev/null 2>&1; then
    dcf "$@"
  else
    mise exec -- dcf "$@"
  fi
}

cleanup() {
  if [ -n "${MOCK_PID:-}" ]; then kill "$MOCK_PID" 2>/dev/null || true; fi
  if [ -n "$OCI_CLI" ]; then "$OCI_CLI" rmi -f "$IMG_TAG" >/dev/null 2>&1 || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT

echo "==> 1. version / schemas / init / validate / render"
"$DRAW" version
"$DRAW" schemas
(cd "$TMP" && "$DRAW" init starter.dcf && "$DRAW" validate starter.dcf)
run_dcf check "$TMP/starter.dcf"

echo "==> 2. draw import Dockerfile (multi-stage)"
cat <<'EOF' > "$TMP/Dockerfile"
FROM docker.io/library/alpine:3.20 AS build
WORKDIR /src
RUN echo "hello-from-imported-df" > /src/msg.txt

FROM docker.io/library/alpine:3.20 AS run
WORKDIR /app
COPY --from=build /src/msg.txt /app/msg.txt
ENV PORT=8080
EXPOSE 8080
CMD ["/bin/sh", "-c", "cat /app/msg.txt"]
EOF
(cd "$TMP" && "$DRAW" import Dockerfile -o imported.dcf --name imported-smoke && "$DRAW" validate imported.dcf)
run_dcf check "$TMP/imported.dcf"

echo "==> 3. Real multi-stage Podman OCI build + content-addressed cache HIT + emitted .dcf + SBOM"
mkdir -p "$TMP/app"
echo "payload-v1" > "$TMP/app/data.txt"
cat <<EOF > "$TMP/app/image.dcf"
name = smoke-oci
target = oci
tags = ["$IMG_TAG"]
context = "."
output_dcf = "$TMP/generated/image.dcf"

stages = [
  {
    name = builder
    from = "docker.io/library/alpine:3.20"
    workdir = /src
    copy = [{ src = data.txt, dst = /src/data.txt }]
    run = ["tr a-z A-Z < /src/data.txt > /src/upper.txt"]
  }
  {
    name = runtime
    from = "docker.io/library/alpine:3.20"
    workdir = /app
    copy = [{ src = /src/upper.txt, dst = /app/upper.txt, from = builder }]
    cmd = ["/bin/sh", "-c", "cat /app/upper.txt"]
  }
]
EOF

(cd "$TMP/app" && "$DRAW" render image.dcf | grep "COPY --from=builder" >/dev/null)
(cd "$TMP/app" && "$DRAW" build image.dcf)
OUT=$("$OCI_CLI" run --rm "$IMG_TAG")
echo "Container output: $OUT"
[ "$OUT" = "PAYLOAD-V1" ]

# Verify emitted .dcf artifact & SBOM exist
grep -q "IMAGE = \"$IMG_TAG\"" "$TMP/generated/image.dcf"
[ -f "$TMP/app/.draw/smoke-oci.sbom.json" ]

# Verify 2nd build hits content-addressed cache immediately!
CACHE_OUT=$(cd "$TMP/app" && "$DRAW" build image.dcf)
echo "$CACHE_OUT"
echo "$CACHE_OUT" | grep "cached (up-to-date)" >/dev/null

echo "==> 4. Packer-style AWS AMI (SigV4 + polling) & GCP Image (builder VM + startup-script) baking"
python3 - "$TMP/mock.log" <<'PY' &
import sys
from http.server import HTTPServer, BaseHTTPRequestHandler
log = open(sys.argv[1], "w", buffering=1)
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        log.write(f"GET {self.path}\n")
        if "/instances/" in self.path:
            self.send_response(200); self.end_headers()
            self.wfile.write(b'{"status":"TERMINATED"}')
        else:
            self.send_response(200); self.end_headers()
            self.wfile.write(b'{"status":"DONE"}')
    def do_DELETE(self):
        log.write(f"DELETE {self.path}\n")
        self.send_response(200); self.end_headers()
        self.wfile.write(b'{"status":"DONE"}')
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n).decode("utf-8", "replace")
        auth = self.headers.get("Authorization", "")
        log.write(f"POST {self.path} auth={auth[:16]} body={body[:80]}\n")
        if "Action=RunInstances" in body:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<RunInstancesResponse><instancesSet><item><instanceId>i-draw001</instanceId></item></instancesSet></RunInstancesResponse>")
        elif "Action=DescribeInstances" in body:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<DescribeInstancesResponse><instanceState><name>running</name></instanceState></DescribeInstancesResponse>")
        elif "Action=CreateImage" in body:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<CreateImageResponse><imageId>ami-draw999</imageId></CreateImageResponse>")
        elif "Action=DescribeImages" in body:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<DescribeImagesResponse><imageState>available</imageState></DescribeImagesResponse>")
        elif "Action=TerminateInstances" in body:
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<TerminateInstancesResponse/>")
        elif "/instances" in self.path and self.path.endswith("/stop"):
            self.send_response(200); self.end_headers()
            self.wfile.write(b'{"status":"DONE"}')
        elif "/instances" in self.path:
            self.send_response(200); self.end_headers()
            self.wfile.write(b'{"status":"RUNNING"}')
        elif "/global/images" in self.path:
            self.send_response(200); self.end_headers()
            self.wfile.write(b'{"status":"DONE","name":"desk-worker"}')
        else:
            self.send_response(404); self.end_headers()
HTTPServer(("127.0.0.1", 19811), H).serve_forever()
PY
MOCK_PID=$!
sleep 0.5

cat <<EOF > "$TMP/aws_ami.dcf"
name = smoke-ami
target = aws_ami
tags = ["desk-worker"]
output_dcf = "$TMP/generated/ami.dcf"
vm {
  base_image = "ami-base123"
  region = us-east-1
  instance_type = t3.small
  endpoint = "http://127.0.0.1:19811"
}
provisioners = [
  { kind = podman }
  { kind = desk_agent, version = "0.7.0" }
]
EOF

(cd "$TMP" && AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DRAW" build aws_ami.dcf)
grep -q 'ARTIFACT_ID = "ami-draw999"' "$TMP/generated/ami.dcf"
grep -q "AWS4-HMAC-SHA256" "$TMP/mock.log"
grep -q "Action=DescribeInstances" "$TMP/mock.log"
grep -q "Action=DescribeImages" "$TMP/mock.log"

cat <<EOF > "$TMP/gcp_img.dcf"
name = smoke-gcp
target = gcp_image
tags = ["desk-worker"]
output_dcf = "$TMP/generated/gcp.dcf"
vm {
  base_image = "projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-amd64"
  project = "demo-proj"
  zone = us-central1-a
  endpoint = "http://127.0.0.1:19811"
}
provisioners = [
  { kind = podman }
]
EOF
(cd "$TMP" && GCP_ACCESS_TOKEN=ya29.test "$DRAW" build gcp_img.dcf)
grep -q 'ARTIFACT_ID = "projects/demo-proj/global/images/desk-worker-' "$TMP/generated/gcp.dcf"
grep -q "DELETE /compute/v1/projects/demo-proj/zones/us-central1-a/instances/" "$TMP/mock.log"

echo "==> 5. SPDX 2.3 SBOM + Pure-Dyn Ed25519 sign/verify + parallel draw bake"
grep -q '"spdxVersion":"SPDX-2.3"' "$TMP/app/.draw/smoke-oci.sbom.json"
(cd "$TMP/app" && "$DRAW" sign image.dcf --key "$TMP/ci.key")
(cd "$TMP/app" && "$DRAW" verify .draw/smoke-oci.sig.json --pub "$TMP/ci.key.pub" | grep "VERIFIED:" >/dev/null)

cat <<EOF > "$TMP/bake.dcf"
name = smoke-bake
platforms = ["linux/amd64", "linux/arm64"]
targets {
  base {
    recipe = "app/image.dcf"
  }
  ami {
    recipe = "aws_ami.dcf"
    depends_on = base
  }
}
EOF
(cd "$TMP" && "$DRAW" bake bake.dcf --dry-run --sign --key "$TMP/ci.key" | grep "bake 'smoke-bake' complete (2 target(s))" >/dev/null)

echo "==> 6. History"
(cd "$TMP/app" && "$DRAW" history)

echo "DRAW SMOKE TEST PASSED!"
