#!/usr/bin/env bash
set -euo pipefail

DRAW="${1:-./build/draw}"
DRAW="$(cd "$(dirname "$DRAW")" && pwd)/$(basename "$DRAW")"
TMP=$(mktemp -d /tmp/draw-smoke.XXXXXX)
IMG_TAG="localhost/draw-smoke-test-$$:v1"
GATED_TAG="localhost/draw-smoke-gated-$$:v1"
SSH_TAG="localhost/draw-smoke-ssh-$$:v1"
BAKE_TAG_A="localhost/draw-smoke-bake-a-$$:v1"
BAKE_TAG_B="localhost/draw-smoke-bake-b-$$:v1"
MOCK_PID=""
REG_NAME="draw-smoke-registry-$$"
REG_STARTED=""
REG_IMG_V1=""
REG_IMG_V2=""

OCI_CLI="$(command -v podman || command -v docker || true)"
fail() { echo "SMOKE FAILURE: $*" >&2; exit 1; }
run_dcf() {
  if command -v dcf >/dev/null 2>&1; then
    dcf "$@"
  else
    mise exec -- dcf "$@"
  fi
}

cleanup() {
  if [ -n "${MOCK_PID:-}" ]; then kill "$MOCK_PID" 2>/dev/null || true; fi
  if [ -n "$REG_STARTED" ]; then
    "$OCI_CLI" rm -f "$REG_NAME" >/dev/null 2>&1 || true
    "$OCI_CLI" rmi -f "$REG_IMG_V1" "$REG_IMG_V2" >/dev/null 2>&1 || true
  fi
  if [ -n "$OCI_CLI" ]; then "$OCI_CLI" rmi -f "$IMG_TAG" "$GATED_TAG" "$SSH_TAG" "$BAKE_TAG_A" "$BAKE_TAG_B" >/dev/null 2>&1 || true; fi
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

echo "==> 2b. Local QEMU target: no qemu-img or base image is a failed build, never a stand-in disk"
# The qemu tools are stubs on a PATH of their own (the stubs use shell builtins only).
mkdir -p "$TMP/qemu/nobin" "$TMP/qemu/bin"
cat <<'EOF' > "$TMP/qemu/bin/qemu-img"
#!/bin/sh
for a in "$@"; do last="$a"; done
printf 'QFI\373stub-overlay' > "$last"
EOF
chmod +x "$TMP/qemu/bin/qemu-img"
printf 'QFI\373base' > "$TMP/qemu/base.qcow2"
qemu_recipe() {
  cat <<EOF > "$TMP/qemu/$1.dcf"
name = smoke-$1
target = qemu
output_dcf = "$TMP/qemu/generated/$1.dcf"
vm {
  base_image = "$2"
  output_path = "$TMP/qemu/out/$1.qcow2"
}
provisioners = ["echo baked"]
EOF
}
qemu_recipe noimg "$TMP/qemu/base.qcow2"
if OUT=$(cd "$TMP/qemu" && PATH="$TMP/qemu/nobin" "$DRAW" build noimg.dcf 2>&1); then fail "qemu build without qemu-img succeeded: $OUT"; fi
echo "$OUT" | grep "requires \`qemu-img\`" >/dev/null || fail "unexpected qemu error: $OUT"
[ ! -e "$TMP/qemu/out/noimg.qcow2" ] || fail "a file was written to the qcow2 path without qemu-img"
[ ! -e "$TMP/qemu/generated/noimg.dcf" ] || fail "an output DCF was written for a failed qemu build"
qemu_recipe nobase "$TMP/qemu/missing.qcow2"
if OUT=$(cd "$TMP/qemu" && PATH="$TMP/qemu/bin" "$DRAW" build nobase.dcf 2>&1); then fail "qemu build without its base image succeeded: $OUT"; fi
echo "$OUT" | grep "base image '$TMP/qemu/missing.qcow2' does not exist" >/dev/null || fail "unexpected qemu error: $OUT"
[ ! -e "$TMP/qemu/out/nobase.qcow2" ] || fail "a file was written to the qcow2 path without a base image"
(cd "$TMP/qemu" && PATH="$TMP/qemu/nobin" "$DRAW" build noimg.dcf --dry-run | grep "^dry-run:" >/dev/null)
[ ! -e "$TMP/qemu/out/noimg.qcow2" ] || fail "--dry-run wrote to the qcow2 path"
qemu_recipe ok "$TMP/qemu/base.qcow2"
(cd "$TMP/qemu" && PATH="$TMP/qemu/bin" "$DRAW" build ok.dcf | grep "^built: " >/dev/null)
[ "$(cat "$TMP/qemu/out/ok.qcow2")" = "$(printf 'QFI\373stub-overlay')" ] || fail "the qcow2 is not the disk qemu-img made"
grep -q "ARTIFACT_ID = \"$TMP/qemu/out/ok.qcow2\"" "$TMP/qemu/generated/ok.dcf"

# Everything below builds real images. macOS CI runners have no podman or docker, so skip
# there; set DRAW_SMOKE_REQUIRE_OCI=1 to make a missing builder a failure instead.
if [ -z "$OCI_CLI" ]; then
  if [ "${DRAW_SMOKE_REQUIRE_OCI:-0}" = 1 ]; then
    echo "no podman or docker found, and DRAW_SMOKE_REQUIRE_OCI=1" >&2
    exit 1
  fi
  echo "==> 3-8 skipped: no podman or docker on PATH"
  echo "DRAW SMOKE TEST PASSED (no OCI builder; image sections skipped)"
  exit 0
fi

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
        if self.path.startswith("/noami") and "Action=CreateImage" in body:
            # An EC2 that answers without an image id.
            self.send_response(200); self.end_headers()
            self.wfile.write(b"<CreateImageResponse/>")
        elif "/projects/broken-proj/" in self.path and self.path.endswith("/instances"):
            self.send_response(403); self.end_headers()
            self.wfile.write(b'{"error":{"message":"builder VM quota exceeded"}}')
        elif "Action=RunInstances" in body:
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

(cd "$TMP" && AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DRAW" build aws_ami.dcf --sign --key "$TMP/ci.key")
grep -q 'ARTIFACT_ID = "ami-draw999"' "$TMP/generated/ami.dcf"
# A VM image is signed by its image id.
(cd "$TMP" && "$DRAW" verify .draw/smoke-ami.sig.json --pub "$TMP/ci.key.pub" | grep "digest=ami-draw999" >/dev/null)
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

# A cloud that returns no image id, or no builder VM, fails the build; draw never invents an id or
# images the unprovisioned base instead.
sed -e 's/smoke-ami/smoke-noami/' -e 's#generated/ami.dcf#generated/noami.dcf#' -e 's#19811"#19811/noami/"#' "$TMP/aws_ami.dcf" > "$TMP/noami.dcf"
if OUT=$(cd "$TMP" && AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DRAW" build noami.dcf 2>&1); then fail "AMI build without an image id succeeded: $OUT"; fi
echo "$OUT" | grep "CreateImage returned no imageId" >/dev/null || fail "unexpected AMI error: $OUT"
[ ! -e "$TMP/generated/noami.dcf" ] || fail "an output DCF was written for an AMI that does not exist"
grep "POST /noami/ .*Action=TerminateInstances" "$TMP/mock.log" >/dev/null || fail "the builder instance was not terminated"
sed -e 's/smoke-gcp/smoke-gcp-broken/' -e 's#generated/gcp.dcf#generated/gcp-broken.dcf#' -e 's/demo-proj/broken-proj/' "$TMP/gcp_img.dcf" > "$TMP/gcp_broken.dcf"
if OUT=$(cd "$TMP" && GCP_ACCESS_TOKEN=ya29.test "$DRAW" build gcp_broken.dcf 2>&1); then fail "GCP build without a builder VM succeeded: $OUT"; fi
echo "$OUT" | grep "GCP create builder VM HTTP 403" >/dev/null || fail "unexpected GCP error: $OUT"
[ ! -e "$TMP/generated/gcp-broken.dcf" ] || fail "an output DCF was written for an unbaked GCP image"
if grep "POST /compute/v1/projects/broken-proj/global/images" "$TMP/mock.log" >/dev/null; then fail "imaged the unprovisioned base image"; fi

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

# Two targets building one recipe in parallel each get their own Containerfile, signature and SBOM.
cat <<EOF > "$TMP/bake2.dcf"
name = smoke-bake-shared
targets {
  a {
    recipe = "app/image.dcf"
    tags = ["$BAKE_TAG_A"]
  }
  b {
    recipe = "app/image.dcf"
    tags = ["$BAKE_TAG_B"]
  }
}
EOF
(cd "$TMP" && "$DRAW" bake bake2.dcf --sign --key "$TMP/ci.key" | grep "bake 'smoke-bake-shared' complete (2 target(s))" >/dev/null)
for t in a b; do
  (cd "$TMP" && "$DRAW" verify ".draw/smoke-oci.$t.sig.json" --pub "$TMP/ci.key.pub" | grep "VERIFIED:" >/dev/null)
  grep "draw-smoke-bake-$t-" "$TMP/.draw/smoke-oci.$t.sig.json" >/dev/null
done

echo "==> 6. Supply-chain hardening: trust root, signed SBOM, cache key, context hash, sbom gate"
# verify never trusts the key embedded in the signature: no --pub, no verify.
if OUT=$(cd "$TMP/app" && "$DRAW" verify .draw/smoke-oci.sig.json 2>&1); then fail "verify without --pub passed"; fi
echo "$OUT" | grep "no trusted public key" >/dev/null
(cd "$TMP/app" && DRAW_PUB_KEY="$TMP/ci.key.pub" "$DRAW" verify .draw/smoke-oci.sig.json | grep "VERIFIED:" >/dev/null)
# A signed SBOM that is missing fails verify unless --skip-sbom.
mv "$TMP/app/.draw/smoke-oci.sbom.json" "$TMP/sbom.bak"
if OUT=$(cd "$TMP/app" && "$DRAW" verify .draw/smoke-oci.sig.json --pub "$TMP/ci.key.pub" 2>&1); then fail "verify passed with the signed SBOM missing"; fi
echo "$OUT" | grep "was not found" >/dev/null
(cd "$TMP/app" && "$DRAW" verify .draw/smoke-oci.sig.json --pub "$TMP/ci.key.pub" --skip-sbom | grep "sbom=skipped" >/dev/null)
mv "$TMP/sbom.bak" "$TMP/app/.draw/smoke-oci.sbom.json"
# A stale .pub next to the signing key is regenerated.
echo "c3RhbGU=" > "$TMP/ci.key.pub"
(cd "$TMP/app" && "$DRAW" sign image.dcf --key "$TMP/ci.key" >/dev/null)
(cd "$TMP/app" && "$DRAW" verify .draw/smoke-oci.sig.json --pub "$TMP/ci.key.pub" | grep "VERIFIED:" >/dev/null)
# Signing needs a real image digest.
sed "s#$IMG_TAG#localhost/draw-smoke-never-built-$$:v1#" "$TMP/app/image.dcf" > "$TMP/app/unbuilt.dcf"
if (cd "$TMP/app" && "$DRAW" sign unbuilt.dcf --key "$TMP/ci.key" >/dev/null 2>&1); then fail "signed an image that does not exist"; fi
rm -f "$TMP/app/unbuilt.dcf"

# --arg and --platform are part of the cache key.
build_status() { (cd "$TMP/app" && "$DRAW" build image.dcf "$@" 2>&1 | grep -o "cached (up-to-date)\|^built: " || true); }
[ "$(build_status)" = "cached (up-to-date)" ] || fail "plain rebuild not cached"
[ "$(build_status --arg SMOKE=1)" = "built: " ] || fail "--arg reused the plain build"
[ "$(build_status --arg SMOKE=1)" = "cached (up-to-date)" ] || fail "same --arg not cached"
(cd "$TMP/app" && "$DRAW" inspect image.dcf --arg SMOKE=1 | grep "Cache Status: HIT" >/dev/null)
(cd "$TMP/app" && "$DRAW" inspect image.dcf | grep "Cache Status: MISS" >/dev/null)
[ "$(build_status)" = "built: " ] || fail "plain build reused the --arg build"
# An explicit linux/amd64 build only runs where amd64 is native; elsewhere it needs emulation.
if [ "$(uname -m)" = x86_64 ]; then
  [ "$(build_status --platform linux/amd64)" = "built: " ] || fail "--platform reused the plain build"
  [ "$(build_status)" = "built: " ] || fail "plain build reused the --platform build"
else
  echo "    (skipped --platform cache check: host is $(uname -m), not x86_64)"
fi

# The context hash covers what the builder copies (build/, symlink targets, nested files),
# and .dockerignore patterns are root-anchored, as the builder reads them.
mkdir -p "$TMP/app/build"
echo one > "$TMP/app/build/out.txt"
[ "$(build_status)" = "built: " ] || fail "build/ change was cached"
ln -s data.txt "$TMP/app/current"
build_status >/dev/null
rm "$TMP/app/current"
ln -s image.dcf "$TMP/app/current"
[ "$(build_status)" = "built: " ] || fail "symlink retarget was cached"
mkdir -p "$TMP/app/logs/sub"
printf 'logs/*.log\n' > "$TMP/app/.dockerignore"
echo one > "$TMP/app/logs/top.log"
echo one > "$TMP/app/logs/sub/deep.log"
build_status >/dev/null
echo two > "$TMP/app/logs/top.log"
[ "$(build_status)" = "cached (up-to-date)" ] || fail "an ignored file changed the cache key"
echo two > "$TMP/app/logs/sub/deep.log"
[ "$(build_status)" = "built: " ] || fail "a file the builder copies was cached"
rm -rf "$TMP/app/.dockerignore" "$TMP/app/logs" "$TMP/app/build" "$TMP/app/current"

# The recipe sbom gate is case-insensitive, and ssh:// builds (which cannot enforce it) refuse it.
cat <<EOF > "$TMP/app/gated.dcf"
name = smoke-gated
target = oci
tags = ["$GATED_TAG"]
from = "docker.io/library/alpine:3.20"
sbom = {
  deny = ["BUSYBOX"]
}
EOF
if OUT=$(cd "$TMP/app" && "$DRAW" build gated.dcf 2>&1); then fail "sbom deny gate passed busybox"; fi
echo "$OUT" | grep "denied package 'busybox'" >/dev/null
if OUT=$(cd "$TMP/app" && "$DRAW" build gated.dcf --builder ssh://nobody@127.0.0.1:1 2>&1); then fail "ssh build ignored the policy"; fi
echo "$OUT" | grep "allow-unenforced-policy" >/dev/null

# An ssh:// build sends only what the context hash covers: no ignored files, nothing under .draw/.
# A fake ssh runs the remote command on this host.
mkdir -p "$TMP/shim" "$TMP/sshctx/.draw" "$TMP/sshctx/src"
cat <<'EOF' > "$TMP/shim/ssh"
#!/bin/sh
while [ $# -gt 1 ]; do case "$1" in -o|-p) shift 2;; *) shift; break;; esac; done
exec sh -c "$1"
EOF
chmod +x "$TMP/shim/ssh"
echo "TOKEN=1" > "$TMP/sshctx/secret.env"
echo "key" > "$TMP/sshctx/private.pem"
echo "private.pem" > "$TMP/sshctx/.drawignore"
echo "seed" > "$TMP/sshctx/.draw/signing.key"
echo "int x;" > "$TMP/sshctx/src/main.c"
cat <<EOF > "$TMP/sshctx/ssh.dcf"
name = smoke-ssh
target = oci
tags = ["$SSH_TAG"]
from = "docker.io/library/alpine:3.20"
copy = [{ src = ".", dst = "/ctx" }]
ignore = ["secret.env"]
EOF
(cd "$TMP/sshctx" && PATH="$TMP/shim:$PATH" "$DRAW" build ssh.dcf --builder ssh://smoke@remote >/dev/null)
SENT=$("$OCI_CLI" run --rm "$SSH_TAG" find /ctx)
echo "$SENT" | grep "/ctx/src/main.c" >/dev/null || fail "ssh build did not send the context"
if echo "$SENT" | grep "secret.env\|private.pem\|^/ctx/\.draw$\|^/ctx/\.draw/" >/dev/null; then fail "ssh build sent ignored files: $SENT"; fi

echo "==> 7. Registry attachments: push, digest-bound remote verify, replay rejection"
REG_IMAGE="docker.io/library/registry:2"
if [ "$(basename "${OCI_CLI:-none}")" = "podman" ] && { "$OCI_CLI" image exists "$REG_IMAGE" || "$OCI_CLI" pull -q "$REG_IMAGE" >/dev/null 2>&1; }; then
  REG_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])')
  REG_IMG_V1="localhost:$REG_PORT/smoke/app:v1"
  REG_IMG_V2="localhost:$REG_PORT/smoke/app:v2"
  REG_URL="http://127.0.0.1:$REG_PORT/v2/smoke/app"
  "$OCI_CLI" run -d --rm --name "$REG_NAME" -p "127.0.0.1:$REG_PORT:5000" "$REG_IMAGE" >/dev/null
  REG_STARTED=1
  for _ in $(seq 1 50); do
    if curl -fsS "http://127.0.0.1:$REG_PORT/v2/" >/dev/null 2>&1; then break; fi
    sleep 0.2
  done
  mkdir -p "$TMP/reg"
  echo reg-v1 > "$TMP/reg/data.txt"
  cat <<EOF > "$TMP/reg/v1.dcf"
name = reg-v1
target = oci
tags = ["$REG_IMG_V1"]
tls_verify = false
output_dcf = "out/reg-v1.dcf"
from = "docker.io/library/alpine:3.20"
copy = [{ src = data.txt, dst = /data.txt }]
EOF
  sed -e 's/reg-v1/reg-v2/' -e "s#$REG_IMG_V1#$REG_IMG_V2#" "$TMP/reg/v1.dcf" > "$TMP/reg/v2.dcf"
  (cd "$TMP/reg" && "$DRAW" build v1.dcf --push --sign --key "$TMP/ci.key" | grep "pushed=true" >/dev/null)
  grep "IMAGE_DIGEST = \"localhost:$REG_PORT/smoke/app@sha256:[0-9a-f]\{64\}\"" "$TMP/reg/out/reg-v1.dcf" >/dev/null
  TAGS=$(curl -fsS "$REG_URL/tags/list")
  echo "$TAGS" | grep '"v1.sig"' >/dev/null
  echo "$TAGS" | grep '"v1.att"' >/dev/null
  echo "$TAGS" | grep '"sha256-[0-9a-f]*\.sig"' >/dev/null
  (cd "$TMP/reg" && "$DRAW" verify "$REG_IMG_V1" --pub "$TMP/ci.key.pub" --no-tls-verify | grep "VERIFIED:" >/dev/null)
  (cd "$TMP/reg" && "$DRAW" verify "$REG_IMG_V1" --pub "$TMP/ci.key.pub" --no-tls-verify --provenance | grep "VERIFIED (DSSE SLSA v1.0):" >/dev/null)
  # Elsewhere than the signer's checkout, the signed SBOM comes from the image's .spdx attachment.
  mkdir -p "$TMP/elsewhere"
  (cd "$TMP/elsewhere" && "$DRAW" verify "$REG_IMG_V1" --pub "$TMP/ci.key.pub" --no-tls-verify | grep "sbom=SPDX SHA-256 verified" >/dev/null)
  (cd "$TMP/elsewhere" && "$DRAW" verify "$REG_IMG_V1" --pub "$TMP/ci.key.pub" --no-tls-verify --provenance | grep "VERIFIED (DSSE SLSA v1.0):" >/dev/null)
  # draw sign --push signs what this machine pushed, and only while the tag still points at it.
  (cd "$TMP/reg" && "$DRAW" sign v1.dcf --push --key "$TMP/ci.key" --no-tls-verify | grep "pushed OCI attestation" >/dev/null)
  (cd "$TMP/reg" && "$DRAW" sbom v1.dcf --push --no-tls-verify | grep "pushed OCI CycloneDX SBOM" >/dev/null)
  curl -fsS "$REG_URL/tags/list" | grep '"v1.sbom"' >/dev/null
  # Replay v1's signature onto a different image: verify must reject it.
  echo reg-v2 > "$TMP/reg/data.txt"
  (cd "$TMP/reg" && "$DRAW" build v2.dcf --push >/dev/null)
  SIG_MANIFEST=$(curl -fsS -H 'Accept: application/vnd.oci.image.manifest.v1+json' "$REG_URL/manifests/v1.sig")
  curl -fsS -X PUT -H 'Content-Type: application/vnd.oci.image.manifest.v1+json' --data-binary "$SIG_MANIFEST" "$REG_URL/manifests/v2.sig" >/dev/null
  if OUT=$(cd "$TMP/reg" && "$DRAW" verify "$REG_IMG_V2" --pub "$TMP/ci.key.pub" --no-tls-verify --skip-sbom 2>&1); then fail "replayed signature verified"; fi
  echo "$OUT" | grep "different image" >/dev/null
  # Someone moves the v1 tag to another image: draw sign --push refuses and pushes nothing.
  V2_TYPE=$(curl -fsS -o "$TMP/v2.manifest" -w '%{content_type}' -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' "$REG_URL/manifests/v2")
  curl -fsS -X PUT -H "Content-Type: $V2_TYPE" --data-binary "@$TMP/v2.manifest" "$REG_URL/manifests/v1" >/dev/null
  SIG_BEFORE=$(curl -fsS -H 'Accept: application/vnd.oci.image.manifest.v1+json' "$REG_URL/manifests/v1.sig")
  if OUT=$(cd "$TMP/reg" && "$DRAW" sign v1.dcf --push --key "$TMP/ci.key" --no-tls-verify 2>&1); then fail "signed a moved registry tag"; fi
  echo "$OUT" | grep "now points at" >/dev/null || fail "unexpected sign error: $OUT"
  [ "$(curl -fsS -H 'Accept: application/vnd.oci.image.manifest.v1+json' "$REG_URL/manifests/v1.sig")" = "$SIG_BEFORE" ] || fail "a signature was pushed for the moved tag"
  # An image that was never pushed from here is not signed in the registry either.
  "$OCI_CLI" tag "$IMG_TAG" "localhost:$REG_PORT/smoke/never:v1"
  sed -e 's/reg-v1/reg-never/' -e "s#$REG_IMG_V1#localhost:$REG_PORT/smoke/never:v1#" "$TMP/reg/v1.dcf" > "$TMP/reg/never.dcf"
  if OUT=$(cd "$TMP/reg" && "$DRAW" sign never.dcf --push --key "$TMP/ci.key" --no-tls-verify 2>&1); then fail "signed an image that was never pushed"; fi
  echo "$OUT" | grep "no record of being pushed" >/dev/null || fail "unexpected sign error: $OUT"
  "$OCI_CLI" rmi -f "localhost:$REG_PORT/smoke/never:v1" >/dev/null 2>&1 || true
else
  echo "skip: podman with $REG_IMAGE is not available"
fi

echo "==> 8. History"
(cd "$TMP/app" && "$DRAW" history)

echo "DRAW SMOKE TEST PASSED!"
