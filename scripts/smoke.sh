#!/usr/bin/env bash
# End-to-end smoke suite for a draw binary: ./scripts/smoke.sh [path/to/draw]
#
# Sections 1-3 need only python3 (the qemu tools and the cloud APIs are stubs and mocks). Sections
# 4-9 build real images with podman or docker; without either they are skipped, unless
# DRAW_SMOKE_REQUIRE_OCI=1. Section 8 also needs podman and docker.io/library/registry:2.
set -euo pipefail
# Name the line of any unexpected failure at the top level (set -e alone exits silently).
trap 'echo "smoke: stopped at line $LINENO: $BASH_COMMAND" >&2' ERR

DRAW="${1:-./build/draw}"
DRAW="$(cd "$(dirname "$DRAW")" && pwd)/$(basename "$DRAW")"
TMP=$(mktemp -d /tmp/draw-smoke.XXXXXX)
IMG_TAG="localhost/draw-smoke-test-$$:v1"
GATED_TAG="localhost/draw-smoke-gated-$$:v1"
VERIFIED_TAG="localhost/draw-smoke-verified-$$:v1"
SSH_TAG="localhost/draw-smoke-ssh-$$:v1"
BAKE_TAG_A="localhost/draw-smoke-bake-a-$$:v1"
BAKE_TAG_B="localhost/draw-smoke-bake-b-$$:v1"
MOCK_PID=""
DO_MOCK_PID=""
BEARER_PID=""
REG_NAME="draw-smoke-registry-$$"
REG_STARTED=""
REG_IMAGES=()

OCI_CLI="$(command -v podman || command -v docker || true)"

# stop_pid PID: kill a background job and reap it, or bash 3.2 reports it as "Terminated" (with
# its whole heredoc).
stop_pid() {
  kill "$1" 2>/dev/null || true
  wait "$1" 2>/dev/null || true
}
cleanup() {
  for pid in "$MOCK_PID" "$DO_MOCK_PID" "$BEARER_PID"; do
    if [ -n "$pid" ]; then stop_pid "$pid"; fi
  done
  if [ -n "$REG_STARTED" ]; then
    "$OCI_CLI" rm -f "$REG_NAME" >/dev/null 2>&1 || true
    "$OCI_CLI" rmi -f "${REG_IMAGES[@]}" >/dev/null 2>&1 || true
  fi
  if [ -n "$OCI_CLI" ]; then "$OCI_CLI" rmi -f "$IMG_TAG" "$GATED_TAG" "$VERIFIED_TAG" "$SSH_TAG" "$BAKE_TAG_A" "$BAKE_TAG_B" >/dev/null 2>&1 || true; fi
  rm -rf "$TMP"
}
trap cleanup EXIT

# --- Shared helpers ---

fail() { echo "SMOKE FAILURE: $*" >&2; exit 1; }
run_dcf() {
  if command -v dcf >/dev/null 2>&1; then dcf "$@"; else mise exec -- dcf "$@"; fi
}
# expect_fail WHAT PATTERN CMD...: CMD must fail, with PATTERN (grep BRE) in its output. Sets OUT.
expect_fail() {
  local what="$1" pattern="$2"
  shift 2
  if OUT=$("$@" 2>&1); then fail "$what succeeded: $OUT"; fi
  printf '%s\n' "$OUT" | grep -e "$pattern" >/dev/null || fail "unexpected error for $what: $OUT"
}
# no_file PATH WHY: fails with WHY when PATH exists.
no_file() { [ ! -e "$1" ] || fail "$2"; }
# same_sum FILE SUM WHY: fails with WHY when FILE's checksum is no longer SUM.
same_sum() { [ "$(cksum < "$1")" = "$2" ] || fail "$3"; }
# edit_file FILE SED_ARGS...: sed in place (portable to BSD sed).
edit_file() { local f="$1"; shift; sed "$@" "$f" > "$f.tmp" && mv "$f.tmp" "$f"; }
# free_port: a TCP port free right now, for a server that cannot bind port 0 itself.
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1])'; }
# mock_port FILE: the port of a mock server that bound port 0 and wrote its port to FILE.
mock_port() {
  for _ in $(seq 1 100); do
    if [ -s "$1" ]; then cat "$1"; return 0; fi
    sleep 0.1
  done
  fail "no mock server wrote its port to $1"
}
# wait_port PORT [PATH]: waits until an HTTP server answers on 127.0.0.1:PORT.
wait_port() {
  for _ in $(seq 1 100); do
    if curl -s -o /dev/null "http://127.0.0.1:$1${2:-/}"; then return 0; fi
    sleep 0.1
  done
  fail "nothing answered on 127.0.0.1:$1"
}

echo "==> 1. version / schemas / init / validate / import"
"$DRAW" version
"$DRAW" schemas
(cd "$TMP" && "$DRAW" init starter.dcf && "$DRAW" validate starter.dcf)
run_dcf check "$TMP/starter.dcf"
(cd "$TMP" && "$DRAW" init do-starter.dcf --target do_image && "$DRAW" validate do-starter.dcf)
run_dcf check "$TMP/do-starter.dcf"
# Post-build verify checks, as bare commands and as tables with an expected output.
cat <<'EOF' > "$TMP/checks.dcf"
name = checked-svc
from = "docker.io/library/alpine:3.20"
tags = ["localhost/checked-svc:v1"]
verify = [
  "echo hello",
  { cmd = "uname -s", expect = "Linux" }
]
EOF
(cd "$TMP" && "$DRAW" validate checks.dcf)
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
# scripts/install.sh fetches the release archive for each platform a release covers. Stub uname
# and curl (which fails after logging the URL), so nothing is downloaded.
mkdir -p "$TMP/install-stub"
cat <<'EOF' > "$TMP/install-stub/uname"
#!/bin/sh
if [ "$1" = -s ]; then echo "$STUB_OS"; else echo "$STUB_ARCH"; fi
EOF
cat <<'EOF' > "$TMP/install-stub/curl"
#!/bin/sh
for a in "$@"; do case "$a" in https://*) echo "$a" >> "$STUB_LOG" ;; esac; done
exit 22
EOF
chmod +x "$TMP/install-stub/uname" "$TMP/install-stub/curl"
INSTALL_SH="$(cd "$(dirname "$0")" && pwd)/install.sh"
for p in Linux:x86_64:linux-x86_64 Linux:aarch64:linux-aarch64 Darwin:arm64:macos-aarch64; do
  : > "$TMP/install.log"
  if STUB_OS="${p%%:*}" STUB_ARCH="$(echo "$p" | cut -d: -f2)" STUB_LOG="$TMP/install.log" DRAW_VERSION=0.0.1 \
    DRAW_INSTALL_DIR="$TMP/install-bin" PATH="$TMP/install-stub:$PATH" bash "$INSTALL_SH" >/dev/null 2>&1; then
    fail "install.sh succeeded without a download"
  fi
  grep -x "https://github.com/17robots/draw/releases/download/v0.0.1/draw-0.0.1-${p##*:}.tar.gz" "$TMP/install.log" >/dev/null ||
    fail "install.sh on ${p%:*} did not fetch the ${p##*:} archive: $(cat "$TMP/install.log")"
done

echo "==> 2. Local QEMU target: no qemu-img or base image is a failed build, never a stand-in disk"
# The qemu tools are stubs on a PATH of their own (the stubs use shell builtins only).
mkdir -p "$TMP/qemu/nobin" "$TMP/qemu/bin"
cat <<'EOF' > "$TMP/qemu/bin/qemu-img"
#!/bin/sh
for a in "$@"; do last="$a"; done
printf 'QFI\373stub-overlay' > "$last"
EOF
chmod +x "$TMP/qemu/bin/qemu-img"
printf 'QFI\373base' > "$TMP/qemu/base.qcow2"
STUB_DISK="$(printf 'QFI\373stub-overlay')"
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
# qemu_build TOOL_PATH ARGS...: draw build in $TMP/qemu with only TOOL_PATH on PATH.
qemu_build() { local tools="$1"; shift; (cd "$TMP/qemu" && PATH="$tools" "$DRAW" build "$@"); }
qemu_recipe noimg "$TMP/qemu/base.qcow2"
expect_fail "qemu build without qemu-img" "requires \`qemu-img\`" qemu_build "$TMP/qemu/nobin" noimg.dcf
no_file "$TMP/qemu/out/noimg.qcow2" "a file was written to the qcow2 path without qemu-img"
no_file "$TMP/qemu/generated/noimg.dcf" "an output DCF was written for a failed qemu build"
qemu_recipe nobase "$TMP/qemu/missing.qcow2"
expect_fail "qemu build without its base image" "base image '$TMP/qemu/missing.qcow2' does not exist" qemu_build "$TMP/qemu/bin" nobase.dcf
no_file "$TMP/qemu/out/nobase.qcow2" "a file was written to the qcow2 path without a base image"
# A dry run writes nothing: an existing output_dcf (the handoff file dam reads) stays byte-identical,
# and the DCF a build would write is printed instead.
mkdir -p "$TMP/qemu/generated"
printf 'ARTIFACT_ID = "real-disk"\n' > "$TMP/qemu/generated/noimg.dcf"
OUT=$(qemu_build "$TMP/qemu/nobin" noimg.dcf --dry-run)
echo "$OUT" | grep "^dry-run:" >/dev/null || fail "unexpected dry-run output: $OUT"
echo "$OUT" | grep "dry run: not writing $TMP/qemu/generated/noimg.dcf" >/dev/null || fail "dry run did not say what it would write: $OUT"
echo "$OUT" | grep 'ARTIFACT_ID = "dry-run-qemu-' >/dev/null || fail "dry run did not print the would-be DCF: $OUT"
[ "$(cat "$TMP/qemu/generated/noimg.dcf")" = 'ARTIFACT_ID = "real-disk"' ] || fail "--dry-run overwrote output_dcf"
no_file "$TMP/qemu/out/noimg.qcow2" "--dry-run wrote to the qcow2 path"
no_file "$TMP/qemu/.draw/smoke-noimg.sbom.json" "--dry-run wrote an SBOM"
# Only an explicit --emit-dcf PATH is written.
qemu_build "$TMP/qemu/nobin" noimg.dcf --dry-run --emit-dcf "$TMP/qemu/dry.dcf" | grep "emitted artifact DCF -> $TMP/qemu/dry.dcf" >/dev/null
grep -q 'ARTIFACT_ID = "dry-run-qemu-' "$TMP/qemu/dry.dcf"
rm -f "$TMP/qemu/generated/noimg.dcf"
qemu_recipe ok "$TMP/qemu/base.qcow2"
qemu_build "$TMP/qemu/bin" ok.dcf | grep "^built: " >/dev/null
[ "$(cat "$TMP/qemu/out/ok.qcow2")" = "$STUB_DISK" ] || fail "the qcow2 is not the disk qemu-img made"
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
console() { printf '%s\n' "$1" > "$TMP/qemu/bootbin/console"; }
qemu_recipe boot "$TMP/qemu/base.qcow2"
edit_file "$TMP/qemu/boot.dcf" -e 's#^  output_path = #  boot = true, output_path = #'
console "draw-provision-result: failed exit=100"
expect_fail "qemu boot with failed provisioning" "provisioning failed in the QEMU boot (draw-provision-result: failed exit=100" qemu_build "$TMP/qemu/bootbin" boot.dcf
no_file "$TMP/qemu/out/boot.qcow2" "a failed provisioning boot left a disk"
no_file "$TMP/qemu/out/boot.qcow2.partial" "a failed provisioning boot left a partial disk"
console "reboot: Power down"
expect_fail "qemu boot without a provisioning result" "ended without reporting a provisioning result" qemu_build "$TMP/qemu/bootbin" boot.dcf
no_file "$TMP/qemu/out/boot.qcow2" "a boot without a provisioning result left a disk"
console "draw-provision-result: ok exit=0"
qemu_build "$TMP/qemu/bootbin" boot.dcf | grep "^built: " >/dev/null || fail "qemu boot with successful provisioning failed"
[ -e "$TMP/qemu/out/boot.qcow2" ] || fail "the provisioned disk is missing"

echo "==> 3. DigitalOcean custom image: qemu boot -> flattened qcow2 -> Spaces -> POST /v2/images"
# A mock DigitalOcean API (path prefix = scenario) and Spaces (bucket = scenario) on one port.
python3 - "$TMP/do-mock.log" "$TMP/do-mock.port" <<'PY' &
import json, os, sys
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
        if sc == "ready":
            return self.reply(200)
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
srv = HTTPServer(("127.0.0.1", 0), H)
with open(sys.argv[2] + ".tmp", "w") as f: f.write(str(srv.server_port))
os.rename(sys.argv[2] + ".tmp", sys.argv[2])
srv.serve_forever()
PY
DO_MOCK_PID=$!
DO_PORT=$(mock_port "$TMP/do-mock.port")
wait_port "$DO_PORT" /ready
console "draw-provision-result: ok exit=0"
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
  endpoint = "http://127.0.0.1:$DO_PORT/ok"
  spaces_endpoint = "http://127.0.0.1:$DO_PORT"
}
provisioners = ["echo baked"]
EOF
do_variant() { # scenario, wait_secs
  sed -e "s/do-ok/do-$1/g" -e "s#spaces_bucket = \"ok\"#spaces_bucket = \"$1\"#" -e "s#$DO_PORT/ok\"#$DO_PORT/$1\"#" -e "s#^  boot = true#  boot = true, wait_secs = $2#" "$TMP/qemu/do-ok.dcf" > "$TMP/qemu/do-$1.dcf"
}
do_build() { # recipe; the credentials are set for this command only.
  (cd "$TMP/qemu" && PATH="$TMP/qemu/bootbin" DIGITALOCEAN_TOKEN=dop_v1_smoketoken SPACES_ACCESS_KEY_ID=SMOKEKEYID SPACES_SECRET_ACCESS_KEY=SMOKESECRET "$DRAW" build "$1" 2>&1)
}
no_secrets() { # output
  if printf '%s' "$1" | grep -e dop_v1_smoketoken -e SMOKESECRET -e SMOKEKEYID -e X-Amz-Signature >/dev/null; then fail "a credential or presigned URL leaked into draw's output: $1"; fi
}
# Without credentials nothing is built, uploaded or written.
nocred_build() { (cd "$TMP/qemu" && env -u DIGITALOCEAN_TOKEN -u SPACES_ACCESS_KEY_ID -u SPACES_SECRET_ACCESS_KEY PATH="$TMP/qemu/bootbin" "$DRAW" build do-ok.dcf); }
expect_fail "do_image build without credentials" "requires DIGITALOCEAN_TOKEN, SPACES_ACCESS_KEY_ID, SPACES_SECRET_ACCESS_KEY in the environment" nocred_build
[ ! -s "$TMP/do-mock.log" ] || fail "a build without credentials called the API"
no_file "$TMP/qemu/out/do-ok.qcow2" "a build without credentials wrote a disk"
# Happy path: one PUT, the import from a presigned URL, the upload deleted once the image is available.
OUT=$(do_build do-ok.dcf) || fail "do_image build failed: $OUT"
no_secrets "$OUT"
grep -q 'ARTIFACT_ID = "424242"' "$TMP/qemu/generated/do-ok.dcf" || fail "the output DCF does not name the image id"
grep -q 'TARGET = "do_image"' "$TMP/qemu/generated/do-ok.dcf"
[ "$(cat "$TMP/qemu/out/do-ok.qcow2")" = "$STUB_DISK" ] || fail "the flattened disk is not what qemu-img convert wrote"
no_file "$TMP/qemu/out/do-ok.qcow2.overlay.partial" "the overlay was left behind"
no_file "$TMP/qemu/out/do-ok.qcow2.partial" "a partial disk was left behind"
grep "^PUT /ok/draw/cloudlab-[0-9a-f]*-[0-9]*t[0-9]*z-[0-9a-f]*\.qcow2 " "$TMP/do-mock.log" >/dev/null || fail "the disk was not uploaded to Spaces under a per-build key"
grep '^POST /ok/v2/images body=.*"url":"http://127.0.0.1:'"$DO_PORT"'/ok/draw/cloudlab-[0-9a-z-]*\.qcow2?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=SMOKEKEYID%2F' "$TMP/do-mock.log" >/dev/null || fail "the image was not imported from a presigned URL"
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
[ "$(grep -c "^PUT /ok/draw/" "$TMP/do-mock.log")" -eq 2 ] || fail "expected two uploads"
[ "$(grep "^PUT /ok/draw/" "$TMP/do-mock.log" | cut -d' ' -f2 | sort -u | wc -l)" -eq 2 ] || fail "two builds of one recipe uploaded to the same key"
[ "$(grep "^DELETE /ok/draw/" "$TMP/do-mock.log" | cut -d' ' -f2 | sort -u | wc -l)" -eq 2 ] || fail "each build must delete its own upload"
sed -e 's/smoke-do-ok/smoke-do-raw/' -e 's#generated/do-ok.dcf#generated/do-raw.dcf#' -e 's#out/do-ok.qcow2#out/do-raw.qcow2#' -e 's#^  boot = true#  boot = true, generalize = false#' "$TMP/qemu/do-ok.dcf" > "$TMP/qemu/do-raw.dcf"
OUT=$(do_build do-raw.dcf) || fail "do_image build with generalize = false failed: $OUT"
if seed_wrapper smoke-do-raw | grep -e "cloud-init clean" -e machine-id -e ssh_host_ >/dev/null; then fail "generalize = false still generalized the image"; fi
# A dry run leaves the handoff file byte-identical, calls nothing and writes no disk.
DO_SUM=$(cksum < "$TMP/qemu/generated/do-ok.dcf")
DO_LINES=$(wc -l < "$TMP/do-mock.log")
rm -f "$TMP/qemu/out/do-ok.qcow2"
OUT=$(qemu_build "$TMP/qemu/nobin" do-ok.dcf --dry-run)
echo "$OUT" | grep 'ARTIFACT_ID = "dry-run-do_image-' >/dev/null || fail "dry run did not print the would-be DCF: $OUT"
same_sum "$TMP/qemu/generated/do-ok.dcf" "$DO_SUM" "--dry-run overwrote the do_image handoff file"
[ "$(wc -l < "$TMP/do-mock.log")" -eq "$DO_LINES" ] || fail "--dry-run called the DigitalOcean API or Spaces"
no_file "$TMP/qemu/out/do-ok.qcow2" "--dry-run wrote a disk"
# The image poll answers 503 twice, then available: the build succeeds.
do_variant flaky 60
OUT=$(do_build do-flaky.dcf) || fail "do_image build with transient API errors failed: $OUT"
grep -q 'ARTIFACT_ID = "424242"' "$TMP/qemu/generated/do-flaky.dcf"
[ "$(grep -c "^GET /flaky/v2/images/424242 " "$TMP/do-mock.log")" -ge 3 ] || fail "image poll errors were not retried"
# The import fails: the image and the upload are deleted, and nothing is left behind.
do_variant importfail 60
expect_fail "do_image build with a failed import" "DigitalOcean image 424242 failed to import: Unsupported image format; the image and the uploaded object were deleted" do_build do-importfail.dcf
no_secrets "$OUT"
grep -q "^DELETE /importfail/v2/images/424242 " "$TMP/do-mock.log" || fail "the failed image was not deleted"
grep -q "^DELETE /importfail/draw/cloudlab-" "$TMP/do-mock.log" || fail "the upload of a failed import was not deleted"
no_file "$TMP/qemu/generated/do-importfail.dcf" "an output DCF was written for a failed import"
no_file "$TMP/qemu/out/do-importfail.qcow2" "a failed import left a disk"
# The image poll keeps failing: the build fails at the deadline and cleans up.
do_variant down 1
expect_fail "do_image build whose image never became available" "DigitalOcean image 424242 did not become available within 1s (last: DigitalOcean GET image HTTP 503" do_build do-down.dcf
no_secrets "$OUT"
grep -q "^DELETE /down/v2/images/424242 " "$TMP/do-mock.log" || fail "the unfinished image was not deleted"
grep -q "^DELETE /down/draw/cloudlab-" "$TMP/do-mock.log" || fail "the upload was not deleted"
no_file "$TMP/qemu/generated/do-down.dcf" "an output DCF was written for an image that never became available"
no_file "$TMP/qemu/out/do-down.qcow2" "a timed-out import left a disk"
# A failed provisioning run uploads nothing.
do_variant provfail 60
console "draw-provision-result: failed exit=7"
expect_fail "do_image build with failed provisioning" "provisioning failed in the QEMU boot (draw-provision-result: failed exit=7" do_build do-provfail.dcf
if grep " /provfail/" "$TMP/do-mock.log" >/dev/null; then fail "a disk whose provisioning failed was uploaded"; fi
stop_pid "$DO_MOCK_PID"
DO_MOCK_PID=""

# Everything below builds real images. macOS CI runners have no podman or docker, so skip
# there; set DRAW_SMOKE_REQUIRE_OCI=1 to make a missing builder a failure instead.
if [ -z "$OCI_CLI" ]; then
  if [ "${DRAW_SMOKE_REQUIRE_OCI:-0}" = 1 ]; then
    echo "no podman or docker found, and DRAW_SMOKE_REQUIRE_OCI=1" >&2
    exit 1
  fi
  echo "==> 4-9 skipped: no podman or docker on PATH"
  echo "DRAW SMOKE TEST PASSED (no OCI builder; image sections skipped)"
  exit 0
fi

echo "==> 4. Real multi-stage OCI build + emitted .dcf + SPDX SBOM + dry run"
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
[ "$OUT" = "PAYLOAD-V1" ] || fail "unexpected container output: $OUT"
grep -q "IMAGE = \"$IMG_TAG\"" "$TMP/generated/image.dcf"
grep -q '"spdxVersion":"SPDX-2.3"' "$TMP/app/.draw/smoke-oci.sbom.json" || fail "no SPDX 2.3 SBOM"
# A dry run leaves the handoff file and the SBOM of the real build byte-identical.
IMG_SUM=$(cksum < "$TMP/generated/image.dcf")
SBOM_SUM=$(cksum < "$TMP/app/.draw/smoke-oci.sbom.json")
OUT=$(cd "$TMP/app" && "$DRAW" build image.dcf --dry-run)
echo "$OUT" | grep 'ARTIFACT_ID = "dry-run-' >/dev/null || fail "dry run did not print the would-be DCF: $OUT"
same_sum "$TMP/generated/image.dcf" "$IMG_SUM" "--dry-run overwrote the OCI handoff file"
same_sum "$TMP/app/.draw/smoke-oci.sbom.json" "$SBOM_SUM" "--dry-run overwrote the SBOM"

echo "==> 5. Packer-style AWS AMI (SigV4 + polling) & GCP Image (builder VM + startup-script) baking"
python3 - "$TMP/mock.log" "$TMP/mock.port" <<'PY' &
import base64, json, os, sys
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
        if self.path == "/ready":
            return self.reply(200, b"")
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
srv = HTTPServer(("127.0.0.1", 0), H)
with open(sys.argv[2] + ".tmp", "w") as f: f.write(str(srv.server_port))
os.rename(sys.argv[2] + ".tmp", sys.argv[2])
srv.serve_forever()
PY
MOCK_PID=$!
MOCK_PORT=$(mock_port "$TMP/mock.port")
wait_port "$MOCK_PORT" /ready
aws_build() { (cd "$TMP" && AWS_ACCESS_KEY_ID=AKIATEST AWS_SECRET_ACCESS_KEY=SECRETTEST "$DRAW" build "$@"); }
gcp_build() { (cd "$TMP" && GCP_ACCESS_TOKEN=ya29.test "$DRAW" build "$@"); }

cat <<EOF > "$TMP/aws_ami.dcf"
name = smoke-ami
target = aws_ami
tags = ["desk-worker"]
output_dcf = "$TMP/generated/ami.dcf"
vm {
  base_image = "ami-base123"
  region = us-east-1
  instance_type = t3.small
  endpoint = "http://127.0.0.1:$MOCK_PORT"
}
provisioners = [
  { kind = podman }
  { kind = desk_agent, version = "0.7.0" }
]
EOF
aws_build aws_ami.dcf --sign --key "$TMP/ci.key"
grep -q 'ARTIFACT_ID = "ami-draw999"' "$TMP/generated/ami.dcf"
# A VM image is signed by its image id.
verify_ami() { (cd "$TMP" && "$DRAW" verify .draw/smoke-ami.sig.json --pub "$TMP/ci.key.pub" | grep "digest=ami-draw999" >/dev/null); }
verify_ami || fail "the AMI signature does not cover its image id"
grep -q "AWS4-HMAC-SHA256" "$TMP/mock.log"
grep -q "Action=DescribeInstances" "$TMP/mock.log"
grep -q "Action=DescribeImages" "$TMP/mock.log"
grep -q "InstanceInitiatedShutdownBehavior=stop" "$TMP/mock.log"
# A dry run leaves the real handoff file byte-identical (and contacts no cloud).
AMI_SUM=$(cksum < "$TMP/generated/ami.dcf")
MOCK_LINES=$(wc -l < "$TMP/mock.log")
OUT=$(cd "$TMP" && "$DRAW" build aws_ami.dcf --dry-run --sign --key "$TMP/ci.key")
same_sum "$TMP/generated/ami.dcf" "$AMI_SUM" "--dry-run overwrote the AMI handoff file"
echo "$OUT" | grep 'ARTIFACT_ID = "dry-run-aws_ami-' >/dev/null || fail "dry run did not print the would-be DCF: $OUT"
[ "$(wc -l < "$TMP/mock.log")" -eq "$MOCK_LINES" ] || fail "--dry-run called the cloud API"
verify_ami || fail "--dry-run disturbed the signed build's files"

cat <<EOF > "$TMP/gcp_img.dcf"
name = smoke-gcp
target = gcp_image
tags = ["desk-worker"]
output_dcf = "$TMP/generated/gcp.dcf"
vm {
  base_image = "projects/ubuntu-os-cloud/global/images/family/ubuntu-2404-lts-amd64"
  project = "demo-proj"
  zone = us-central1-a
  endpoint = "http://127.0.0.1:$MOCK_PORT"
}
provisioners = [
  { kind = podman }
]
EOF
gcp_build gcp_img.dcf
grep -q 'ARTIFACT_ID = "projects/demo-proj/global/images/desk-worker-' "$TMP/generated/gcp.dcf"
grep -q "DELETE /compute/v1/projects/demo-proj/zones/us-central1-a/instances/" "$TMP/mock.log"
grep -q "GET /compute/v1/projects/demo-proj/global/images/desk-worker-" "$TMP/mock.log" || fail "the GCP image was not polled until READY"
if grep "POST /compute/v1/projects/demo-proj/zones/us-central1-a/instances/.*/stop" "$TMP/mock.log" >/dev/null; then fail "draw stopped the builder instead of waiting for provisioning"; fi

# A cloud that returns no image id, or no builder VM, fails the build; draw never invents an id or
# images the unprovisioned base instead.
sed -e 's/smoke-ami/smoke-noami/' -e 's#generated/ami.dcf#generated/noami.dcf#' -e "s#$MOCK_PORT\"#$MOCK_PORT/noami/\"#" "$TMP/aws_ami.dcf" > "$TMP/noami.dcf"
expect_fail "AMI build without an image id" "CreateImage returned no imageId" aws_build noami.dcf
no_file "$TMP/generated/noami.dcf" "an output DCF was written for an AMI that does not exist"
grep "POST /noami/ .*Action=TerminateInstances" "$TMP/mock.log" >/dev/null || fail "the builder instance was not terminated"
sed -e 's/smoke-gcp/smoke-gcp-broken/' -e 's#generated/gcp.dcf#generated/gcp-broken.dcf#' -e 's/demo-proj/broken-proj/' "$TMP/gcp_img.dcf" > "$TMP/gcp_broken.dcf"
expect_fail "GCP build without a builder VM" "GCP create builder VM HTTP 403" gcp_build gcp_broken.dcf
no_file "$TMP/generated/gcp-broken.dcf" "an output DCF was written for an unbaked GCP image"
if grep "POST /compute/v1/projects/broken-proj/global/images" "$TMP/mock.log" >/dev/null; then fail "imaged the unprovisioned base image"; fi

# Only a builder that finished provisioning is imaged, and only an available image is a result.
# Recipes that are meant to time out wait 1s.
aws_variant() { # name, endpoint path prefix, wait_secs
  sed -e "s/smoke-ami/smoke-$1/" -e "s#generated/ami.dcf#generated/$1.dcf#" -e "s#$MOCK_PORT\"#$MOCK_PORT/$2/\"#" -e "s#^  endpoint = #  wait_secs = $3, endpoint = #" "$TMP/aws_ami.dcf" > "$TMP/$1.dcf"
}
gcp_variant() { # name, project, wait_secs
  sed -e "s/smoke-gcp/smoke-$1/" -e "s#generated/gcp.dcf#generated/$1.dcf#" -e "s/demo-proj/$2/" -e "s#^  endpoint = #  wait_secs = $3, endpoint = #" "$TMP/gcp_img.dcf" > "$TMP/$1.dcf"
}
# DescribeImages answers 500 twice, then available: the build succeeds.
aws_variant flaky flaky 60
aws_build flaky.dcf >/dev/null || fail "AMI build with transient DescribeImages errors failed"
grep -q 'ARTIFACT_ID = "ami-draw999"' "$TMP/generated/flaky.dcf"
[ "$(grep -c "POST /flaky/ .*Action=DescribeImages" "$TMP/mock.log")" -ge 3 ] || fail "DescribeImages errors were not retried"
# DescribeImages keeps failing: the build fails at the deadline, terminates the builder and deregisters the AMI.
aws_variant imgdown imgdown 1
expect_fail "AMI build whose AMI never became available" "did not become available within 1s (last: DescribeImages HTTP 503" aws_build imgdown.dcf
no_file "$TMP/generated/imgdown.dcf" "an output DCF was written for an AMI that is not available"
grep "POST /imgdown/ .*Action=TerminateInstances" "$TMP/mock.log" >/dev/null || fail "the builder instance was not terminated"
grep "POST /imgdown/ .*Action=DeregisterImage" "$TMP/mock.log" >/dev/null || fail "the unavailable AMI was not deregistered"
# A failed AMI fails the build, and is deregistered with its snapshots deleted.
aws_variant amifail amifail 60
expect_fail "AMI build with a failed AMI" "entered failed state: snapshot failed" aws_build amifail.dcf
echo "$OUT" | grep "the AMI deregistered with its snapshots deleted" >/dev/null || fail "unexpected AMI error: $OUT"
grep "POST /amifail/ .*Action=DeregisterImage" "$TMP/mock.log" >/dev/null || fail "the failed AMI was not deregistered"
grep "POST /amifail/ .*Action=DeleteSnapshot&Version=2016-11-15&SnapshotId=snap-draw1" "$TMP/mock.log" >/dev/null || fail "the failed AMI's snapshot snap-draw1 was not deleted"
grep "POST /amifail/ .*Action=DeleteSnapshot&Version=2016-11-15&SnapshotId=snap-draw2" "$TMP/mock.log" >/dev/null || fail "the failed AMI's snapshot snap-draw2 was not deleted"
no_file "$TMP/generated/amifail.dcf" "an output DCF was written for a failed AMI"
# A snapshot that cannot be deleted is reported after the original error.
aws_variant snapfail snapfail 60
expect_fail "AMI build with an undeletable snapshot" "entered failed state: snapshot failed; cleanup failed: DeleteSnapshot snap-draw2 HTTP 400" aws_build snapfail.dcf
# A GCP builder still provisioning when the wait ends is deleted, never imaged.
gcp_variant gcp-busy busy-proj 1
expect_fail "GCP build of a builder still provisioning" "did not finish provisioning within 1s (last: VM status RUNNING)" gcp_build gcp-busy.dcf
if grep "POST /compute/v1/projects/busy-proj/global/images" "$TMP/mock.log" >/dev/null; then fail "imaged a builder that was still provisioning"; fi
grep -q "DELETE /compute/v1/projects/busy-proj/zones/us-central1-a/instances/" "$TMP/mock.log" || fail "the builder VM was not deleted"
no_file "$TMP/generated/gcp-busy.dcf" "an output DCF was written for an unfinished GCP image"
# A provisioning failure reported on the serial console fails the build without waiting out the deadline.
gcp_variant gcp-failprov failprov-proj 60
expect_fail "GCP build with failed provisioning" "provisioning failed on builder VM .*(draw-provision-result: failed exit=100)" gcp_build gcp-failprov.dcf
if grep "POST /compute/v1/projects/failprov-proj/global/images" "$TMP/mock.log" >/dev/null; then fail "imaged a builder whose provisioning failed"; fi
grep -q "DELETE /compute/v1/projects/failprov-proj/zones/us-central1-a/instances/" "$TMP/mock.log" || fail "the builder VM was not deleted"

echo "==> 6. Pure-Dyn Ed25519 sign/verify + parallel draw bake"
(cd "$TMP/app" && "$DRAW" sign image.dcf --key "$TMP/ci.key")
verify_oci() { (cd "$TMP/app" && "$DRAW" verify .draw/smoke-oci.sig.json "$@"); }
verify_oci --pub "$TMP/ci.key.pub" | grep "VERIFIED:" >/dev/null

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
same_sum "$TMP/generated/image.dcf" "$IMG_SUM" "bake --dry-run overwrote the OCI handoff file"
same_sum "$TMP/generated/ami.dcf" "$AMI_SUM" "bake --dry-run overwrote the AMI handoff file"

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

echo "==> 7. Supply-chain hardening: trust root, signed SBOM, cache key, context hash, verify checks, sbom gate"
# verify never trusts the key embedded in the signature: no --pub, no verify.
expect_fail "verify without --pub" "no trusted public key" verify_oci
DRAW_PUB_KEY="$TMP/ci.key.pub" verify_oci | grep "VERIFIED:" >/dev/null
# A signed SBOM that is missing fails verify unless --skip-sbom.
mv "$TMP/app/.draw/smoke-oci.sbom.json" "$TMP/sbom.bak"
expect_fail "verify with the signed SBOM missing" "was not found" verify_oci --pub "$TMP/ci.key.pub"
verify_oci --pub "$TMP/ci.key.pub" --skip-sbom | grep "sbom=skipped" >/dev/null
mv "$TMP/sbom.bak" "$TMP/app/.draw/smoke-oci.sbom.json"
# A stale .pub next to the signing key is regenerated.
echo "c3RhbGU=" > "$TMP/ci.key.pub"
(cd "$TMP/app" && "$DRAW" sign image.dcf --key "$TMP/ci.key" >/dev/null)
verify_oci --pub "$TMP/ci.key.pub" | grep "VERIFIED:" >/dev/null || fail "the stale .pub was not regenerated"
# Signing needs a real image digest.
sed "s#$IMG_TAG#localhost/draw-smoke-never-built-$$:v1#" "$TMP/app/image.dcf" > "$TMP/app/unbuilt.dcf"
if (cd "$TMP/app" && "$DRAW" sign unbuilt.dcf --key "$TMP/ci.key" >/dev/null 2>&1); then fail "signed an image that does not exist"; fi
rm -f "$TMP/app/unbuilt.dcf"

# A rebuild of an unchanged recipe is a cache hit; --arg and --platform are part of the cache key.
build_status() { (cd "$TMP/app" && "$DRAW" build image.dcf "$@" 2>&1 | grep -o -e "cached (up-to-date)" -e "^built: " || true); }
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

# The recipe's verify checks run in the built image: a check whose output lacks `expect` fails the build.
sed -e "s#localhost/checked-svc:v1#$VERIFIED_TAG#" "$TMP/checks.dcf" > "$TMP/app/verified.dcf"
verified_build() { (cd "$TMP/app" && "$DRAW" build verified.dcf); }
verified_build | grep "^built: " >/dev/null || fail "a build whose verify checks pass failed"
edit_file "$TMP/app/verified.dcf" -e 's/expect = "Linux"/expect = "Plan9"/'
expect_fail "a build with a failing verify check" "verify check #2 ('uname -s') output did not contain expected 'Plan9'" verified_build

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
gated_build() { (cd "$TMP/app" && "$DRAW" build gated.dcf "$@"); }
expect_fail "sbom deny gate on busybox" "denied package 'busybox'" gated_build
expect_fail "ssh build of a gated recipe" "allow-unenforced-policy" gated_build --builder ssh://nobody@127.0.0.1:1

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
if echo "$SENT" | grep -e secret.env -e private.pem -e '^/ctx/\.draw$' -e '^/ctx/\.draw/' >/dev/null; then fail "ssh build sent ignored files: $SENT"; fi

echo "==> 8. Registry attachments: push, digest-bound remote verify, replay rejection, bearer token auth"
REG_IMAGE="docker.io/library/registry:2"
if [ "$(basename "${OCI_CLI:-none}")" = "podman" ] && { "$OCI_CLI" image exists "$REG_IMAGE" || "$OCI_CLI" pull -q "$REG_IMAGE" >/dev/null 2>&1; }; then
  REG_PORT=$(free_port)
  REG_IMG_V1="localhost:$REG_PORT/smoke/app:v1"
  REG_IMG_V2="localhost:$REG_PORT/smoke/app:v2"
  REG_URL="http://127.0.0.1:$REG_PORT/v2/smoke/app"
  REG_IMAGES+=("$REG_IMG_V1" "$REG_IMG_V2")
  "$OCI_CLI" run -d --rm --name "$REG_NAME" -p "127.0.0.1:$REG_PORT:5000" "$REG_IMAGE" >/dev/null
  REG_STARTED=1
  wait_port "$REG_PORT" /v2/
  mkdir -p "$TMP/reg" "$TMP/elsewhere"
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
  reg() { (cd "$TMP/reg" && "$DRAW" "$@"); }
  # Elsewhere than the signer's checkout, the signed SBOM comes from the image's .spdx attachment.
  elsewhere() { (cd "$TMP/elsewhere" && "$DRAW" "$@"); }
  reg build v1.dcf --push --sign --key "$TMP/ci.key" | grep "pushed=true" >/dev/null
  grep "IMAGE_DIGEST = \"localhost:$REG_PORT/smoke/app@sha256:[0-9a-f]\{64\}\"" "$TMP/reg/out/reg-v1.dcf" >/dev/null
  TAGS=$(curl -fsS "$REG_URL/tags/list")
  echo "$TAGS" | grep '"v1.sig"' >/dev/null
  echo "$TAGS" | grep '"v1.att"' >/dev/null
  echo "$TAGS" | grep '"sha256-[0-9a-f]*\.sig"' >/dev/null
  reg verify "$REG_IMG_V1" --pub "$TMP/ci.key.pub" --no-tls-verify | grep "VERIFIED:" >/dev/null
  reg verify "$REG_IMG_V1" --pub "$TMP/ci.key.pub" --no-tls-verify --provenance | grep "VERIFIED (DSSE SLSA v1.0):" >/dev/null
  elsewhere verify "$REG_IMG_V1" --pub "$TMP/ci.key.pub" --no-tls-verify | grep "sbom=SPDX SHA-256 verified" >/dev/null
  elsewhere verify "$REG_IMG_V1" --pub "$TMP/ci.key.pub" --no-tls-verify --provenance | grep "VERIFIED (DSSE SLSA v1.0):" >/dev/null
  # draw sign --push signs what this machine pushed, and only while the tag still points at it.
  reg sign v1.dcf --push --key "$TMP/ci.key" --no-tls-verify | grep "pushed OCI attestation" >/dev/null
  reg sbom v1.dcf --push --no-tls-verify | grep "pushed OCI CycloneDX SBOM" >/dev/null
  curl -fsS "$REG_URL/tags/list" | grep '"v1.sbom"' >/dev/null
  # Replay v1's signature onto a different image: verify must reject it.
  echo reg-v2 > "$TMP/reg/data.txt"
  reg build v2.dcf --push >/dev/null
  SIG_MANIFEST=$(curl -fsS -H 'Accept: application/vnd.oci.image.manifest.v1+json' "$REG_URL/manifests/v1.sig")
  curl -fsS -X PUT -H 'Content-Type: application/vnd.oci.image.manifest.v1+json' --data-binary "$SIG_MANIFEST" "$REG_URL/manifests/v2.sig" >/dev/null
  expect_fail "verify of a replayed signature" "different image" reg verify "$REG_IMG_V2" --pub "$TMP/ci.key.pub" --no-tls-verify --skip-sbom
  # Someone moves the v1 tag to another image: draw sign --push refuses and pushes nothing.
  V2_TYPE=$(curl -fsS -o "$TMP/v2.manifest" -w '%{content_type}' -H 'Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' "$REG_URL/manifests/v2")
  curl -fsS -X PUT -H "Content-Type: $V2_TYPE" --data-binary "@$TMP/v2.manifest" "$REG_URL/manifests/v1" >/dev/null
  SIG_BEFORE=$(curl -fsS -H 'Accept: application/vnd.oci.image.manifest.v1+json' "$REG_URL/manifests/v1.sig")
  expect_fail "sign --push of a moved registry tag" "now points at" reg sign v1.dcf --push --key "$TMP/ci.key" --no-tls-verify
  [ "$(curl -fsS -H 'Accept: application/vnd.oci.image.manifest.v1+json' "$REG_URL/manifests/v1.sig")" = "$SIG_BEFORE" ] || fail "a signature was pushed for the moved tag"
  # An image that was never pushed from here is not signed in the registry either.
  REG_IMAGES+=("localhost:$REG_PORT/smoke/never:v1")
  "$OCI_CLI" tag "$IMG_TAG" "localhost:$REG_PORT/smoke/never:v1"
  sed -e 's/reg-v1/reg-never/' -e "s#$REG_IMG_V1#localhost:$REG_PORT/smoke/never:v1#" "$TMP/reg/v1.dcf" > "$TMP/reg/never.dcf"
  expect_fail "sign --push of an image never pushed from here" "no record of being pushed" reg sign never.dcf --push --key "$TMP/ci.key" --no-tls-verify

  # Bearer token auth: the same registry behind a proxy that answers 401 with a
  # `WWW-Authenticate: Bearer realm=...` challenge until the client brings a token from the realm
  # (as Docker Hub, GHCR and Harbor do). The push, the signatures and remote verify all go through it.
  python3 - "$TMP/bearer.port" "$REG_PORT" "$TMP/bearer.log" <<'PY' &
import http.client, json, os, sys
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
UPSTREAM = int(sys.argv[2])
log = open(sys.argv[3], "w", buffering=1)
TOKEN = "draw-smoke-bearer-token"
HOP = {"connection", "keep-alive", "transfer-encoding", "proxy-connection", "te", "upgrade", "authorization"}
class Proxy(BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def body(self):
        if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
            out = b""
            while True:
                size = int(self.rfile.readline().split(b";")[0].strip(), 16)
                if size == 0:
                    while self.rfile.readline() not in (b"\r\n", b"\n", b""): pass
                    return out
                out += self.rfile.read(size)
                self.rfile.readline()
        n = int(self.headers.get("Content-Length", "0"))
        return self.rfile.read(n) if n else b""
    def send(self, status, headers, data, head=False):
        self.send_response(status)
        length = str(len(data))
        for k, v in headers:
            if k.lower() == "content-length":
                if head: length = v  # a HEAD answer keeps the size of what a GET would return
                continue
            if k.lower() not in HOP: self.send_header(k, v)
        self.send_header("Content-Length", length)
        self.end_headers()
        if not head: self.wfile.write(data)
    def handle_any(self, method):
        data = self.body()
        if self.path.startswith("/token"):
            log.write(f"TOKEN {self.path}\n")
            return self.send(200, [("Content-Type", "application/json")], json.dumps({"token": TOKEN}).encode())
        authed = self.headers.get("Authorization") == f"Bearer {TOKEN}"
        log.write(f"{method} {self.path} auth={'bearer' if authed else 'none'}\n")
        if not authed:
            challenge = f'Bearer realm="http://127.0.0.1:{PORT}/token",service="draw-smoke"'
            return self.send(401, [("WWW-Authenticate", challenge), ("Content-Type", "application/json")], b'{"errors":[{"code":"UNAUTHORIZED"}]}', method == "HEAD")
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP and k.lower() != "content-length"}
        conn = http.client.HTTPConnection("127.0.0.1", UPSTREAM, timeout=60)
        conn.request(method, self.path, body=data if method in ("PUT", "POST", "PATCH") else None, headers=headers)
        resp = conn.getresponse()
        payload = resp.read()
        self.send(resp.status, resp.getheaders(), payload, method == "HEAD")
        conn.close()
    def do_GET(self): self.handle_any("GET")
    def do_HEAD(self): self.handle_any("HEAD")
    def do_PUT(self): self.handle_any("PUT")
    def do_POST(self): self.handle_any("POST")
    def do_PATCH(self): self.handle_any("PATCH")
    def do_DELETE(self): self.handle_any("DELETE")
srv = ThreadingHTTPServer(("127.0.0.1", 0), Proxy)
PORT = srv.server_port
with open(sys.argv[1] + ".tmp", "w") as f: f.write(str(PORT))
os.rename(sys.argv[1] + ".tmp", sys.argv[1])
srv.serve_forever()
PY
  BEARER_PID=$!
  BEARER_PORT=$(mock_port "$TMP/bearer.port")
  wait_port "$BEARER_PORT" /v2/
  BEARER_IMG="localhost:$BEARER_PORT/smoke/bearer:v1"
  REG_IMAGES+=("$BEARER_IMG")
  sed -e 's/reg-v1/reg-bearer/' -e "s#$REG_IMG_V1#$BEARER_IMG#" "$TMP/reg/v1.dcf" > "$TMP/reg/bearer.dcf"
  reg build bearer.dcf --push --sign --key "$TMP/ci.key" | grep "pushed=true" >/dev/null || fail "build --push --sign through a bearer-token registry failed"
  curl -fsS "http://127.0.0.1:$REG_PORT/v2/smoke/bearer/tags/list" | grep '"v1.sig"' >/dev/null || fail "no signature was pushed through the bearer-token registry"
  grep '^TOKEN /token?service=draw-smoke&scope=repository:smoke/bearer:' "$TMP/bearer.log" >/dev/null || fail "draw did not ask the realm for a repository-scoped token"
  grep '^PUT /v2/smoke/bearer/manifests/v1.sig auth=bearer' "$TMP/bearer.log" >/dev/null || fail "the signature was not pushed with the bearer token"
  elsewhere verify "$BEARER_IMG" --pub "$TMP/ci.key.pub" --no-tls-verify | grep "VERIFIED:" >/dev/null || fail "remote verify through a bearer-token registry failed"
  reg sign bearer.dcf --push --key "$TMP/ci.key" --no-tls-verify | grep "pushed OCI attestation" >/dev/null || fail "sign --push through a bearer-token registry failed"
  stop_pid "$BEARER_PID"
  BEARER_PID=""
else
  echo "skip: podman with $REG_IMAGE is not available"
fi

echo "==> 9. History"
(cd "$TMP/app" && "$DRAW" history)

echo "==> 10. CLI usability: safe --help, strict flags, --flag=value, and local verify paths"
HELP_DIR="$TMP/help-check"
mkdir -p "$HELP_DIR/.draw"
echo "keep" > "$HELP_DIR/.draw/keep.Containerfile"
(cd "$HELP_DIR" && "$DRAW" init --help >/dev/null) || fail "draw init --help failed"
[ ! -f "$HELP_DIR/draw.dcf" ] || fail "draw init --help created draw.dcf"
(cd "$HELP_DIR" && "$DRAW" prune --help >/dev/null) || fail "draw prune --help failed"
[ -f "$HELP_DIR/.draw/keep.Containerfile" ] || fail "draw prune --help deleted scratch file"
(cd "$HELP_DIR" && "$DRAW" bake --help >/dev/null) || fail "draw bake --help failed"
if "$DRAW" validate --definitely-unknown-flag "$TMP/app/image.dcf" >/dev/null 2>&1; then
  fail "unknown flag on validate should fail"
fi
if "$DRAW" sbom --max-components notanumber "$TMP/app/image.dcf" >/dev/null 2>&1; then
  fail "non-numeric --max-components should fail"
fi
if (cd "$HELP_DIR" && "$DRAW" init --target bogus-target >/dev/null 2>&1); then
  fail "invalid --target on init should fail"
fi
RENDER_EQ=$(cd "$TMP/app" && "$DRAW" render --no-context-hash --arg=SMOKE_ARG=42 image.dcf) || fail "render --arg=K=V failed"
printf '%s\n' "$RENDER_EQ" | grep 'LABEL draw.context_hash="0000000000000000"' >/dev/null || fail "--no-context-hash did not skip hashing"
MISSING_VER_OUT=$("$DRAW" verify "$HELP_DIR/does-not-exist.sig.json" --pub "$TMP/ci.key.pub" 2>&1 || true)
printf '%s\n' "$MISSING_VER_OUT" | grep -E "not found|cannot read" >/dev/null || fail "verify of missing local file misrouted: $MISSING_VER_OUT"

# Rich --help, did-you-mean, default ./image.dcf, --force, --json, history --limit.
"$DRAW" build --help | grep -e "--secret" >/dev/null || fail "build --help missing --secret"
"$DRAW" build --help | grep -e "--builder" >/dev/null || fail "build --help missing --builder"
"$DRAW" build --help | grep -e "--emit-dcf" >/dev/null || fail "build --help missing --emit-dcf"
"$DRAW" build --help | grep -e "--json" >/dev/null || fail "build --help missing --json"
"$DRAW" sbom --help | grep -e "--no-inspect" >/dev/null || fail "sbom --help missing --no-inspect"
"$DRAW" history --help | grep -e "--limit" >/dev/null || fail "history --help missing --limit"
expect_fail "unknown command suggestion" "did you mean 'build'" "$DRAW" biuld
expect_fail "validate without ./image.dcf" "no recipe given and ./image.dcf not found" sh -c "cd '$HELP_DIR' && '$DRAW' validate"
(cd "$TMP/app" && "$DRAW" validate --json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] and d["name"]=="smoke-oci"')
(cd "$TMP/app" && "$DRAW" inspect --json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] and d["recipe"]=="smoke-oci"')
(cd "$TMP/app" && "$DRAW" build --dry-run --json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] and d["dry_run"] and d["status"]=="dry-run"')
(cd "$TMP" && "$DRAW" bake --dry-run --json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] and len(d["targets"])==2')
(cd "$TMP/app" && "$DRAW" history --limit 1 --json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert isinstance(d, list) and len(d)==1')
expect_fail "import -o without --force refuses overwrite" "already exists" sh -c "cd '$TMP' && '$DRAW' import Dockerfile -o imported.dcf --name overwrite-test"
(cd "$TMP" && "$DRAW" import Dockerfile -o imported.dcf --name overwrite-test --force >/dev/null)
grep -q "name = \"overwrite-test\"" "$TMP/imported.dcf" || grep -q "name = overwrite-test" "$TMP/imported.dcf" || fail "import --force did not overwrite imported.dcf"

echo "DRAW SMOKE TEST PASSED!"
