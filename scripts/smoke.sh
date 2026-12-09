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
DO_MOCK_PID=""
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
  if [ -n "${DO_MOCK_PID:-}" ]; then kill "$DO_MOCK_PID" 2>/dev/null || true; fi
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
(cd "$TMP" && "$DRAW" init do-starter.dcf --target do_image && "$DRAW" validate do-starter.dcf)
run_dcf check "$TMP/do-starter.dcf"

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
# A dry run writes nothing: an existing output_dcf (the handoff file dam reads) stays byte-identical,
# and the DCF a build would write is printed instead.
mkdir -p "$TMP/qemu/generated"
printf 'ARTIFACT_ID = "real-disk"\n' > "$TMP/qemu/generated/noimg.dcf"
OUT=$(cd "$TMP/qemu" && PATH="$TMP/qemu/nobin" "$DRAW" build noimg.dcf --dry-run)
echo "$OUT" | grep "^dry-run:" >/dev/null || fail "unexpected dry-run output: $OUT"
echo "$OUT" | grep "dry run: not writing $TMP/qemu/generated/noimg.dcf" >/dev/null || fail "dry run did not say what it would write: $OUT"
echo "$OUT" | grep 'ARTIFACT_ID = "dry-run-qemu-' >/dev/null || fail "dry run did not print the would-be DCF: $OUT"
[ "$(cat "$TMP/qemu/generated/noimg.dcf")" = 'ARTIFACT_ID = "real-disk"' ] || fail "--dry-run overwrote output_dcf"
[ ! -e "$TMP/qemu/out/noimg.qcow2" ] || fail "--dry-run wrote to the qcow2 path"
[ ! -e "$TMP/qemu/.draw/smoke-noimg.sbom.json" ] || fail "--dry-run wrote an SBOM"
# Only an explicit --emit-dcf PATH is written.
(cd "$TMP/qemu" && PATH="$TMP/qemu/nobin" "$DRAW" build noimg.dcf --dry-run --emit-dcf "$TMP/qemu/dry.dcf" | grep "emitted artifact DCF -> $TMP/qemu/dry.dcf" >/dev/null)
grep -q 'ARTIFACT_ID = "dry-run-qemu-' "$TMP/qemu/dry.dcf"
rm -f "$TMP/qemu/generated/noimg.dcf"
qemu_recipe ok "$TMP/qemu/base.qcow2"
(cd "$TMP/qemu" && PATH="$TMP/qemu/bin" "$DRAW" build ok.dcf | grep "^built: " >/dev/null)
[ "$(cat "$TMP/qemu/out/ok.qcow2")" = "$(printf 'QFI\373stub-overlay')" ] || fail "the qcow2 is not the disk qemu-img made"
grep -q "ARTIFACT_ID = \"$TMP/qemu/out/ok.qcow2\"" "$TMP/qemu/generated/ok.dcf"
# vm.boot: the build succeeds only when the guest reports a successful provisioning run on its serial
# console (qemu exits 0 after poweroff either way). The stub qemu writes bootbin/console as the
# guest's serial console (draw passes tools only an allowlist of environment variables).
mkdir -p "$TMP/qemu/bootbin"
cp "$TMP/qemu/bin/qemu-img" "$TMP/qemu/bootbin/qemu-img"
cat <<'EOF' > "$TMP/qemu/bootbin/genisoimage"
#!/bin/sh
while [ $# -gt 0 ]; do if [ "$1" = -output ]; then o="$2"; fi; shift; done
printf iso > "$o"
EOF
cat <<'EOF' > "$TMP/qemu/bootbin/qemu-system-x86_64"
#!/bin/sh
while [ $# -gt 0 ]; do if [ "$1" = -serial ]; then s="${2#file:}"; fi; shift; done
while IFS= read -r line; do printf '%s\n' "$line"; done < "${0%/*}/console" > "$s"
EOF
chmod +x "$TMP/qemu/bootbin/genisoimage" "$TMP/qemu/bootbin/qemu-system-x86_64"
qemu_recipe boot "$TMP/qemu/base.qcow2"
sed -e 's#^  output_path = #  boot = true, output_path = #' "$TMP/qemu/boot.dcf" > "$TMP/qemu/boot.tmp" && mv "$TMP/qemu/boot.tmp" "$TMP/qemu/boot.dcf"
if OUT=$(printf '%s\n' "draw-provision-result: failed exit=100" > "$TMP/qemu/bootbin/console"; cd "$TMP/qemu" && PATH="$TMP/qemu/bootbin" "$DRAW" build boot.dcf 2>&1); then fail "qemu boot with failed provisioning succeeded: $OUT"; fi
echo "$OUT" | grep "provisioning failed in the QEMU boot (draw-provision-result: failed exit=100" >/dev/null || fail "unexpected qemu error: $OUT"
[ ! -e "$TMP/qemu/out/boot.qcow2" ] && [ ! -e "$TMP/qemu/out/boot.qcow2.partial" ] || fail "a failed provisioning boot left a disk"
if OUT=$(printf '%s\n' "reboot: Power down" > "$TMP/qemu/bootbin/console"; cd "$TMP/qemu" && PATH="$TMP/qemu/bootbin" "$DRAW" build boot.dcf 2>&1); then fail "qemu boot without a provisioning result succeeded: $OUT"; fi
echo "$OUT" | grep "ended without reporting a provisioning result" >/dev/null || fail "unexpected qemu error: $OUT"
[ ! -e "$TMP/qemu/out/boot.qcow2" ] || fail "a boot without a provisioning result left a disk"
(printf '%s\n' "draw-provision-result: ok exit=0" > "$TMP/qemu/bootbin/console"; cd "$TMP/qemu" && PATH="$TMP/qemu/bootbin" "$DRAW" build boot.dcf | grep "^built: " >/dev/null) || fail "qemu boot with successful provisioning failed"
[ -e "$TMP/qemu/out/boot.qcow2" ] || fail "the provisioned disk is missing"

echo "==> 2c. DigitalOcean custom image: qemu boot -> flattened qcow2 -> Spaces -> POST /v2/images"
# A mock DigitalOcean API (path prefix = scenario) and Spaces (bucket = scenario) on one port.
python3 - "$TMP/do-mock.log" <<'PY' &
import json, sys
from http.server import HTTPServer, BaseHTTPRequestHandler
log = open(sys.argv[1], "w", buffering=1)
calls = {}
def count(key):
    calls[key] = calls.get(key, 0) + 1
    return calls[key]
IMG = 424242
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, status, body=b"", headers=()):
        self.send_response(status)
        for k, v in headers: self.send_header(k, v)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body if isinstance(body, bytes) else body.encode())
    def handle_any(self, method):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n).decode("utf-8", "replace") if n else ""
        auth = self.headers.get("Authorization", "")
        sc, _, rest = self.path.lstrip("/").partition("/")
        log.write(f"{method} {self.path} body={body[:2000]}\n")
        if rest.startswith("v2/images"):
            if auth != "Bearer dop_v1_smoketoken":
                return self.reply(401, '{"id":"Unauthorized"}')
            if method == "POST":
                return self.reply(202, json.dumps({"image": {"id": IMG, "name": "x", "status": "NEW", "error_message": ""}}))
            if method == "DELETE":
                return self.reply(204)
            if (sc == "flaky" and count("flaky") <= 2) or sc == "down":
                return self.reply(503, '{"id":"service_unavailable"}')
            state = {"status": "available", "error_message": ""}
            if sc == "importfail":
                state = {"status": "NEW", "error_message": "Unsupported image format"}
            return self.reply(200, json.dumps({"image": dict(id=IMG, **state)}))
        # Spaces, path-style: /<bucket>/<key>
        signed = auth.startswith("AWS4-HMAC-SHA256 Credential=SMOKEKEYID/") and "x-amz-content-sha256" in {k.lower() for k in self.headers.keys()}
        if not signed:
            return self.reply(403, b"<Error><Code>SignatureDoesNotMatch</Code></Error>")
        if method == "PUT":
            return self.reply(200, headers=[("ETag", '"smoke-etag"')])
        if method == "DELETE":
            return self.reply(204)
        return self.reply(400, b"<Error><Code>InvalidRequest</Code></Error>")
    def do_GET(self): self.handle_any("GET")
    def do_PUT(self): self.handle_any("PUT")
    def do_POST(self): self.handle_any("POST")
    def do_DELETE(self): self.handle_any("DELETE")
HTTPServer(("127.0.0.1", 19812), H).serve_forever()
PY
DO_MOCK_PID=$!
sleep 0.5
printf '%s\n' "draw-provision-result: ok exit=0" > "$TMP/qemu/bootbin/console"
cat <<EOF > "$TMP/qemu/do-ok.dcf"
name = smoke-do-ok
target = do_image
tags = ["cloudlab"]
output_dcf = "$TMP/qemu/generated/do-ok.dcf"
vm {
  base_image = "$TMP/qemu/base.qcow2"
  boot = true
  region = nyc3
  spaces_bucket = "ok"
  distribution = "Ubuntu"
  output_path = "$TMP/qemu/out/do-ok.qcow2"
  endpoint = "http://127.0.0.1:19812/ok"
  spaces_endpoint = "http://127.0.0.1:19812"
}
provisioners = ["echo baked"]
EOF
do_variant() { # scenario, wait_secs
  sed -e "s/do-ok/do-$1/g" -e "s#spaces_bucket = \"ok\"#spaces_bucket = \"$1\"#" -e "s#19812/ok\"#19812/$1\"#" -e "s#^  boot = true#  boot = true, wait_secs = $2#" "$TMP/qemu/do-ok.dcf" > "$TMP/qemu/do-$1.dcf"
}
do_build() { # recipe; prints the build's output. The credentials are set for this command only.
  (cd "$TMP/qemu" && PATH="$TMP/qemu/bootbin" DIGITALOCEAN_TOKEN=dop_v1_smoketoken SPACES_ACCESS_KEY_ID=SMOKEKEYID SPACES_SECRET_ACCESS_KEY=SMOKESECRET "$DRAW" build "$1" 2>&1)
}
no_secrets() { # output
  if printf '%s' "$1" | grep -e dop_v1_smoketoken -e SMOKESECRET -e SMOKEKEYID -e X-Amz-Signature >/dev/null; then fail "a credential or presigned URL leaked into draw's output: $1"; fi
}
# Without credentials nothing is built, uploaded or written.
if OUT=$(cd "$TMP/qemu" && env -u DIGITALOCEAN_TOKEN -u DIGITALOCEAN_ACCESS_TOKEN -u SPACES_ACCESS_KEY_ID -u SPACES_SECRET_ACCESS_KEY PATH="$TMP/qemu/bootbin" "$DRAW" build do-ok.dcf 2>&1); then fail "do_image build without credentials succeeded: $OUT"; fi
echo "$OUT" | grep "requires DIGITALOCEAN_TOKEN, SPACES_ACCESS_KEY_ID, SPACES_SECRET_ACCESS_KEY in the environment" >/dev/null || fail "unexpected do_image error: $OUT"
[ ! -s "$TMP/do-mock.log" ] || fail "a build without credentials called the API"
[ ! -e "$TMP/qemu/out/do-ok.qcow2" ] || fail "a build without credentials wrote a disk"
# Happy path: one PUT, the import from a presigned URL, the upload deleted once the image is available.
OUT=$(do_build do-ok.dcf) || fail "do_image build failed: $OUT"
no_secrets "$OUT"
grep -q 'ARTIFACT_ID = "424242"' "$TMP/qemu/generated/do-ok.dcf" || fail "the output DCF does not name the image id"
grep -q 'TARGET = "do_image"' "$TMP/qemu/generated/do-ok.dcf"
[ "$(cat "$TMP/qemu/out/do-ok.qcow2")" = "$(printf 'QFI\373stub-overlay')" ] || fail "the flattened disk is not what qemu-img convert wrote"
[ ! -e "$TMP/qemu/out/do-ok.qcow2.overlay.partial" ] && [ ! -e "$TMP/qemu/out/do-ok.qcow2.partial" ] || fail "intermediate disks were left behind"
grep "^PUT /ok/draw/cloudlab-[0-9a-f]*-[0-9]*t[0-9]*z-[0-9a-f]*\.qcow2 " "$TMP/do-mock.log" >/dev/null || fail "the disk was not uploaded to Spaces under a per-build key"
grep '^POST /ok/v2/images body=.*"url":"http://127.0.0.1:19812/ok/draw/cloudlab-[0-9a-z-]*\.qcow2?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=SMOKEKEYID%2F' "$TMP/do-mock.log" >/dev/null || fail "the image was not imported from a presigned URL"
grep '^POST /ok/v2/images body=.*"region":"nyc3","distribution":"Ubuntu"' "$TMP/do-mock.log" >/dev/null || fail "the import did not name region and distribution"
grep -q "^GET /ok/v2/images/424242 " "$TMP/do-mock.log" || fail "the image was not polled"
grep -q "^DELETE /ok/draw/cloudlab-" "$TMP/do-mock.log" || fail "the upload was not deleted"
if grep "^DELETE /ok/v2/images" "$TMP/do-mock.log" >/dev/null; then fail "a good image was deleted"; fi
if grep SMOKESECRET "$TMP/do-mock.log" >/dev/null; then fail "the Spaces secret key was sent"; fi
# The boot generalizes the image (cloud-init clean, machine-id, SSH host keys) unless vm.generalize = false.
seed_wrapper() { python3 -c 'import base64,re,sys; print(base64.b64decode(re.search(r"content: (\S+)", open(sys.argv[1]).read()).group(1)).decode())' "$TMP/qemu/.draw/$1-seed/user-data"; }
seed_wrapper smoke-do-ok | grep -q "cloud-init clean --logs --seed" || fail "the do_image boot does not generalize the image"
seed_wrapper smoke-do-ok | grep -q ": > /etc/machine-id" || fail "the do_image boot does not reset the machine id"
# A second build of the same recipe uploads to its own key and deletes only that.
OUT=$(do_build do-ok.dcf) || fail "second do_image build failed: $OUT"
[ "$(grep -c "^PUT /ok/draw/" "$TMP/do-mock.log")" = 2 ] || fail "expected two uploads"
[ "$(grep "^PUT /ok/draw/" "$TMP/do-mock.log" | cut -d' ' -f2 | sort -u | wc -l)" = 2 ] || fail "two builds of one recipe uploaded to the same key"
[ "$(grep "^DELETE /ok/draw/" "$TMP/do-mock.log" | cut -d' ' -f2 | sort -u | wc -l)" = 2 ] || fail "each build must delete its own upload"
sed -e 's/smoke-do-ok/smoke-do-raw/' -e 's#generated/do-ok.dcf#generated/do-raw.dcf#' -e 's#out/do-ok.qcow2#out/do-raw.qcow2#' -e 's#^  boot = true#  boot = true, generalize = false#' "$TMP/qemu/do-ok.dcf" > "$TMP/qemu/do-raw.dcf"
OUT=$(do_build do-raw.dcf) || fail "do_image build with generalize = false failed: $OUT"
if seed_wrapper smoke-do-raw | grep -e "cloud-init clean" -e machine-id -e ssh_host_ >/dev/null; then fail "generalize = false still generalized the image"; fi
# A dry run leaves the handoff file byte-identical, calls nothing and writes no disk.
DO_SUM=$(cksum < "$TMP/qemu/generated/do-ok.dcf")
DO_LINES=$(wc -l < "$TMP/do-mock.log")
rm -f "$TMP/qemu/out/do-ok.qcow2"
OUT=$(cd "$TMP/qemu" && PATH="$TMP/qemu/nobin" "$DRAW" build do-ok.dcf --dry-run)
echo "$OUT" | grep 'ARTIFACT_ID = "dry-run-do_image-' >/dev/null || fail "dry run did not print the would-be DCF: $OUT"
[ "$(cksum < "$TMP/qemu/generated/do-ok.dcf")" = "$DO_SUM" ] || fail "--dry-run overwrote the do_image handoff file"
[ "$(wc -l < "$TMP/do-mock.log")" = "$DO_LINES" ] || fail "--dry-run called the DigitalOcean API or Spaces"
[ ! -e "$TMP/qemu/out/do-ok.qcow2" ] || fail "--dry-run wrote a disk"
# The image poll answers 503 twice, then available: the build succeeds.
do_variant flaky 60
OUT=$(do_build do-flaky.dcf) || fail "do_image build with transient API errors failed: $OUT"
grep -q 'ARTIFACT_ID = "424242"' "$TMP/qemu/generated/do-flaky.dcf"
[ "$(grep -c "^GET /flaky/v2/images/424242 " "$TMP/do-mock.log")" -ge 3 ] || fail "image poll errors were not retried"
# The import fails: the image and the upload are deleted, and nothing is left behind.
do_variant importfail 60
if OUT=$(do_build do-importfail.dcf); then fail "do_image build with a failed import succeeded: $OUT"; fi
no_secrets "$OUT"
echo "$OUT" | grep "DigitalOcean image 424242 failed to import: Unsupported image format; the image and the uploaded object were deleted" >/dev/null || fail "unexpected do_image error: $OUT"
grep -q "^DELETE /importfail/v2/images/424242 " "$TMP/do-mock.log" || fail "the failed image was not deleted"
grep -q "^DELETE /importfail/draw/cloudlab-" "$TMP/do-mock.log" || fail "the upload of a failed import was not deleted"
[ ! -e "$TMP/qemu/generated/do-importfail.dcf" ] || fail "an output DCF was written for a failed import"
[ ! -e "$TMP/qemu/out/do-importfail.qcow2" ] || fail "a failed import left a disk"
# The image poll keeps failing: the build fails at the deadline and cleans up.
do_variant down 1
if OUT=$(do_build do-down.dcf); then fail "do_image build whose image never became available succeeded: $OUT"; fi
no_secrets "$OUT"
echo "$OUT" | grep "DigitalOcean image 424242 did not become available within 1s (last: DigitalOcean GET image HTTP 503" >/dev/null || fail "unexpected do_image error: $OUT"
grep -q "^DELETE /down/v2/images/424242 " "$TMP/do-mock.log" || fail "the unfinished image was not deleted"
grep -q "^DELETE /down/draw/cloudlab-" "$TMP/do-mock.log" || fail "the upload was not deleted"
[ ! -e "$TMP/qemu/generated/do-down.dcf" ] || fail "an output DCF was written for an image that never became available"
[ ! -e "$TMP/qemu/out/do-down.qcow2" ] || fail "a timed-out import left a disk"
# A failed provisioning run uploads nothing.
do_variant provfail 60
if OUT=$(printf '%s\n' "draw-provision-result: failed exit=7" > "$TMP/qemu/bootbin/console"; do_build do-provfail.dcf); then fail "do_image build with failed provisioning succeeded: $OUT"; fi
echo "$OUT" | grep "provisioning failed in the QEMU boot (draw-provision-result: failed exit=7" >/dev/null || fail "unexpected do_image error: $OUT"
if grep " /provfail/" "$TMP/do-mock.log" >/dev/null; then fail "a disk whose provisioning failed was uploaded"; fi
kill "$DO_MOCK_PID" 2>/dev/null || true
DO_MOCK_PID=""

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

# A dry run leaves the handoff file and the SBOM of the real build byte-identical.
IMG_SUM=$(cksum < "$TMP/generated/image.dcf")
SBOM_SUM=$(cksum < "$TMP/app/.draw/smoke-oci.sbom.json")
OUT=$(cd "$TMP/app" && "$DRAW" build image.dcf --dry-run)
echo "$OUT" | grep 'ARTIFACT_ID = "dry-run-' >/dev/null || fail "dry run did not print the would-be DCF: $OUT"
[ "$(cksum < "$TMP/generated/image.dcf")" = "$IMG_SUM" ] || fail "--dry-run overwrote the OCI handoff file"
[ "$(cksum < "$TMP/app/.draw/smoke-oci.sbom.json")" = "$SBOM_SUM" ] || fail "--dry-run overwrote the SBOM"

echo "==> 4. Packer-style AWS AMI (SigV4 + polling) & GCP Image (builder VM + startup-script) baking"
python3 - "$TMP/mock.log" <<'PY' &
import base64, json, sys
from http.server import HTTPServer, BaseHTTPRequestHandler
log = open(sys.argv[1], "w", buffering=1)
calls = {}
def count(key):
    calls[key] = calls.get(key, 0) + 1
    return calls[key]
class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, status, body):
        self.send_response(status); self.end_headers()
        self.wfile.write(body if isinstance(body, bytes) else body.encode())
    def do_GET(self):
        log.write(f"GET {self.path}\n")
        if "/serialPort" in self.path:
            text = "startup-script: ==> [draw provisioner 1/1] podman\n"
            if "/projects/failprov-proj/" in self.path:
                text += "startup-script: E: Unable to locate package podman\nstartup-script: draw-provision-result: failed exit=100\n"
            self.reply(200, json.dumps({"contents": text, "start": "0", "next": str(len(text))}))
        elif "/instances/" in self.path:
            # The builder powers itself off once provisioning succeeded; busy and failprov never do.
            busy = "/projects/busy-proj/" in self.path or "/projects/failprov-proj/" in self.path
            self.reply(200, json.dumps({"status": "RUNNING" if busy else "TERMINATED"}))
        elif "/global/images/" in self.path:
            self.reply(200, '{"status":"READY"}')
        else:
            self.reply(200, '{"status":"DONE"}')
    def do_DELETE(self):
        log.write(f"DELETE {self.path}\n")
        self.reply(200, '{"status":"DONE"}')
    def do_POST(self):
        n = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(n).decode("utf-8", "replace")
        auth = self.headers.get("Authorization", "")
        log.write(f"POST {self.path} auth={auth[:16]} body={body[:200]}\n")
        if self.path.startswith("/noami") and "Action=CreateImage" in body:
            # An EC2 that answers without an image id.
            self.reply(200, b"<CreateImageResponse/>")
        elif "/projects/broken-proj/" in self.path and self.path.endswith("/instances"):
            self.reply(403, b'{"error":{"message":"builder VM quota exceeded"}}')
        elif "Action=RunInstances" in body:
            self.reply(200, b"<RunInstancesResponse><instancesSet><item><instanceId>i-draw001</instanceId></item></instancesSet></RunInstancesResponse>")
        elif "Action=DescribeInstances" in body:
            # Provisioning finished: the wrapper powered the builder off.
            self.reply(200, b"<DescribeInstancesResponse><instanceState><code>80</code><name>stopped</name></instanceState></DescribeInstancesResponse>")
        elif "Action=GetConsoleOutput" in body:
            out = base64.b64encode(b"==> [draw] golden image provisioning complete\ndraw-provision-result: ok exit=0\n").decode()
            self.reply(200, f"<GetConsoleOutputResponse><output>{out}</output></GetConsoleOutputResponse>")
        elif "Action=CreateImage" in body:
            self.reply(200, b"<CreateImageResponse><imageId>ami-draw999</imageId></CreateImageResponse>")
        elif "Action=DescribeImages" in body:
            if self.path.startswith("/flaky") and count("flaky") <= 2:
                self.reply(500, b"<Response><Errors><Error><Code>InternalError</Code></Error></Errors></Response>")
            elif self.path.startswith("/imgdown"):
                self.reply(503, b"<Response><Errors><Error><Code>Unavailable</Code></Error></Errors></Response>")
            elif self.path.startswith("/amifail") or self.path.startswith("/snapfail"):
                self.reply(200, b"<DescribeImagesResponse><imageState>failed</imageState><blockDeviceMapping><item><ebs><snapshotId>snap-draw1</snapshotId></ebs></item><item><ebs><snapshotId>snap-draw2</snapshotId></ebs></item></blockDeviceMapping><stateReason><message>snapshot failed</message></stateReason></DescribeImagesResponse>")
            else:
                self.reply(200, b"<DescribeImagesResponse><imageState>available</imageState></DescribeImagesResponse>")
        elif "Action=TerminateInstances" in body:
            self.reply(200, b"<TerminateInstancesResponse/>")
        elif "Action=DeleteSnapshot" in body:
            if self.path.startswith("/snapfail") and "snap-draw2" in body:
                self.reply(400, b"<Response><Errors><Error><Code>InvalidSnapshot.InUse</Code></Error></Errors></Response>")
            else:
                self.reply(200, b"<DeleteSnapshotResponse><return>true</return></DeleteSnapshotResponse>")
        elif "Action=DeregisterImage" in body:
            self.reply(200, b"<DeregisterImageResponse><return>true</return></DeregisterImageResponse>")
        elif "/instances" in self.path:
            self.reply(200, b'{"status":"RUNNING","kind":"compute#operation"}')
        elif "/global/images" in self.path:
            self.reply(200, b'{"status":"RUNNING","kind":"compute#operation"}')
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
grep -q "InstanceInitiatedShutdownBehavior=stop" "$TMP/mock.log"

# A dry run leaves the real handoff file byte-identical (and contacts no cloud).
AMI_SUM=$(cksum < "$TMP/generated/ami.dcf")
MOCK_LINES=$(wc -l < "$TMP/mock.log")
OUT=$(cd "$TMP" && "$DRAW" build aws_ami.dcf --dry-run --sign --key "$TMP/ci.key")
[ "$(cksum < "$TMP/generated/ami.dcf")" = "$AMI_SUM" ] || fail "--dry-run overwrote the AMI handoff file"
echo "$OUT" | grep 'ARTIFACT_ID = "dry-run-aws_ami-' >/dev/null || fail "dry run did not print the would-be DCF: $OUT"
[ "$(wc -l < "$TMP/mock.log")" = "$MOCK_LINES" ] || fail "--dry-run called the cloud API"
(cd "$TMP" && "$DRAW" verify .draw/smoke-ami.sig.json --pub "$TMP/ci.key.pub" | grep "digest=ami-draw999" >/dev/null) || fail "--dry-run disturbed the signed build's files"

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
grep -q "GET /compute/v1/projects/demo-proj/global/images/desk-worker-" "$TMP/mock.log" || fail "the GCP image was not polled until READY"
if grep "POST /compute/v1/projects/demo-proj/zones/us-central1-a/instances/.*/stop" "$TMP/mock.log" >/dev/null; then fail "draw stopped the builder instead of waiting for provisioning"; fi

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

# Only a builder that finished provisioning is imaged, and only an available image is a result.
# Recipes that are meant to time out wait 1s.
aws_variant() { # name, endpoint path prefix, wait_secs
  sed -e "s/smoke-ami/smoke-$1/" -e "s#generated/ami.dcf#generated/$1.dcf#" -e "s#19811\"#19811/$2/\"#" -e "s#^  endpoint = #  wait_secs = $3, endpoint = #" "$TMP/aws_ami.dcf" > "$TMP/$1.dcf"
}
gcp_variant() { # name, project, wait_secs
  sed -e "s/smoke-gcp/smoke-$1/" -e "s#generated/gcp.dcf#generated/$1.dcf#" -e "s/demo-proj/$2/" -e "s#^  endpoint = #  wait_secs = $3, endpoint = #" "$TMP/gcp_img.dcf" > "$TMP/$1.dcf"
}
# DescribeImages answers 500 twice, then available: the build succeeds.
aws_variant flaky flaky 60
(cd "$TMP" && AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DRAW" build flaky.dcf >/dev/null) || fail "AMI build with transient DescribeImages errors failed"
grep -q 'ARTIFACT_ID = "ami-draw999"' "$TMP/generated/flaky.dcf"
[ "$(grep -c "POST /flaky/ .*Action=DescribeImages" "$TMP/mock.log")" -ge 3 ] || fail "DescribeImages errors were not retried"
# DescribeImages keeps failing: the build fails at the deadline, terminates the builder and deregisters the AMI.
aws_variant imgdown imgdown 1
if OUT=$(cd "$TMP" && AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DRAW" build imgdown.dcf 2>&1); then fail "AMI build whose AMI never became available succeeded: $OUT"; fi
echo "$OUT" | grep "did not become available within 1s (last: DescribeImages HTTP 503" >/dev/null || fail "unexpected AMI error: $OUT"
[ ! -e "$TMP/generated/imgdown.dcf" ] || fail "an output DCF was written for an AMI that is not available"
grep "POST /imgdown/ .*Action=TerminateInstances" "$TMP/mock.log" >/dev/null || fail "the builder instance was not terminated"
grep "POST /imgdown/ .*Action=DeregisterImage" "$TMP/mock.log" >/dev/null || fail "the unavailable AMI was not deregistered"
# A failed AMI fails the build.
aws_variant amifail amifail 60
if OUT=$(cd "$TMP" && AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DRAW" build amifail.dcf 2>&1); then fail "AMI build with a failed AMI succeeded: $OUT"; fi
echo "$OUT" | grep "entered failed state: snapshot failed" >/dev/null || fail "unexpected AMI error: $OUT"
grep "POST /amifail/ .*Action=DeregisterImage" "$TMP/mock.log" >/dev/null || fail "the failed AMI was not deregistered"
grep "POST /amifail/ .*Action=DeleteSnapshot&Version=2016-11-15&SnapshotId=snap-draw1" "$TMP/mock.log" >/dev/null || fail "the failed AMI's snapshot snap-draw1 was not deleted"
grep "POST /amifail/ .*Action=DeleteSnapshot&Version=2016-11-15&SnapshotId=snap-draw2" "$TMP/mock.log" >/dev/null || fail "the failed AMI's snapshot snap-draw2 was not deleted"
echo "$OUT" | grep "the AMI deregistered with its snapshots deleted" >/dev/null || fail "unexpected AMI error: $OUT"
# A snapshot that cannot be deleted is reported after the original error.
aws_variant snapfail snapfail 60
if OUT=$(cd "$TMP" && AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DRAW" build snapfail.dcf 2>&1); then fail "AMI build with a failed AMI succeeded: $OUT"; fi
echo "$OUT" | grep "entered failed state: snapshot failed; cleanup failed: DeleteSnapshot snap-draw2 HTTP 400" >/dev/null || fail "unexpected AMI cleanup error: $OUT"
[ ! -e "$TMP/generated/amifail.dcf" ] || fail "an output DCF was written for a failed AMI"
# A GCP builder still provisioning when the wait ends is deleted, never imaged.
gcp_variant gcp-busy busy-proj 1
if OUT=$(cd "$TMP" && GCP_ACCESS_TOKEN=ya29.test "$DRAW" build gcp-busy.dcf 2>&1); then fail "GCP build of a builder still provisioning succeeded: $OUT"; fi
echo "$OUT" | grep "did not finish provisioning within 1s (last: VM status RUNNING)" >/dev/null || fail "unexpected GCP error: $OUT"
if grep "POST /compute/v1/projects/busy-proj/global/images" "$TMP/mock.log" >/dev/null; then fail "imaged a builder that was still provisioning"; fi
grep -q "DELETE /compute/v1/projects/busy-proj/zones/us-central1-a/instances/" "$TMP/mock.log" || fail "the builder VM was not deleted"
[ ! -e "$TMP/generated/gcp-busy.dcf" ] || fail "an output DCF was written for an unfinished GCP image"
# A provisioning failure reported on the serial console fails the build without waiting out the deadline.
gcp_variant gcp-failprov failprov-proj 60
if OUT=$(cd "$TMP" && GCP_ACCESS_TOKEN=ya29.test "$DRAW" build gcp-failprov.dcf 2>&1); then fail "GCP build with failed provisioning succeeded: $OUT"; fi
echo "$OUT" | grep "provisioning failed on builder VM .*(draw-provision-result: failed exit=100)" >/dev/null || fail "unexpected GCP error: $OUT"
if grep "POST /compute/v1/projects/failprov-proj/global/images" "$TMP/mock.log" >/dev/null; then fail "imaged a builder whose provisioning failed"; fi
grep -q "DELETE /compute/v1/projects/failprov-proj/zones/us-central1-a/instances/" "$TMP/mock.log" || fail "the builder VM was not deleted"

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
IMG_SUM=$(cksum < "$TMP/generated/image.dcf")
AMI_SUM=$(cksum < "$TMP/generated/ami.dcf")
(cd "$TMP" && "$DRAW" bake bake.dcf --dry-run --sign --key "$TMP/ci.key" | grep "bake 'smoke-bake' complete (2 target(s))" >/dev/null)
[ "$(cksum < "$TMP/generated/image.dcf")" = "$IMG_SUM" ] || fail "bake --dry-run overwrote the OCI handoff file"
[ "$(cksum < "$TMP/generated/ami.dcf")" = "$AMI_SUM" ] || fail "bake --dry-run overwrote the AMI handoff file"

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
