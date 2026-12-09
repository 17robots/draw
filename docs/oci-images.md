# OCI Container Images

Draw compiles `target = oci` recipes into clean multi-stage Containerfiles and executes them via Podman, Docker, or Buildah — while enforcing schema validation, cross-stage dependency checks, and content-addressed caching.

## Ordered `steps`, Cache Mounts & BuildKit Secrets

Use `steps = [...]` whenever copy and run order matters (such as installing dependencies before copying source code):

```dcf
//@schema $draw/recipe
name = pulse-api
tag = "localhost/pulse-api:dev"
context = "../apps/api"
output_dcf = "../generated/dev/api.dcf"
ignore = ["node_modules", ".git", "dist"]

from = "docker.io/oven/bun:1.2-alpine"
workdir = /app
cache_mounts = ["/root/.bun/install/cache"]
secrets = ["npmrc"]
steps = [
  { copy = "package.json /app/" }
  "bun install --production"
  { copy = "src /app/src" }
]
expose = 8080
cmd = "bun run src/index.ts"
```

Need multi-stage builds or per-file `chown`? Expand to keyed `stages { builder { ... } runtime { ... } }` and full `{ src, dst, from, chown }` copy tables:

```dcf
//@schema $draw/recipe
name = go-api
tag = "localhost/go-api:v1"

stages {
  builder {
    from = "docker.io/library/golang:1.23-alpine"
    workdir = /src
    copy = [". ."]
    run = "go build -o /out/api ."
  }
  runtime {
    from = "docker.io/library/alpine:3.20"
    copy = ["builder:/out/api /usr/local/bin/api"]
    expose = 8080
    cmd = "/usr/local/bin/api"
  }
}
```

Pass build-time secrets on the CLI without baking them into image layers:

```bash
draw build api.dcf --secret id=npmrc,src=$HOME/.npmrc
```

## Multi-Environment Inheritance with `extend`

Keep a single base recipe (`draw/api.dcf`) and override tags, registry push, and output path per environment:

```dcf
//@schema $draw/recipe
extend "../../api.dcf"
name = pulse-api-prod
tags = ["ghcr.io/acme/pulse-api:prod"]
context = "../../../apps/api"
output_dcf = "../../../generated/prod/api.dcf"
push = true
args { APP_ENV = "prod" }
```

## Context Hashing, Ignore Files & Cache Hits

Draw hashes the canonical recipe (`recipe_hash`) and the build context directory (`context_hash`). The context hash covers exactly what the builder receives, because draw hands the builder the same ignore list it hashes with (`--ignorefile` for podman/buildah, `<Containerfile>.dockerignore` for docker). That list is, in order:

1. draw's built-in excludes: `.git`, `.draw`, `.desk`, `.dam`;
2. the recipe's own `output_dcf`;
3. `.containerignore` (or `.dockerignore` when there is none) in the context root;
4. `.drawignore` in the context root;
5. the recipe's `ignore = [...]` list.

Patterns follow `.dockerignore` rules: they are anchored at the context root (`*.log` matches only top-level `.log` files; use `**/*.log` for any depth), `*` and `?` stop at `/`, `**` spans directories, a pattern that matches a directory covers everything below it, and `!pattern` re-includes a path an earlier pattern excluded. Nothing else is skipped: `build/`, `node_modules/` and editor temp files are hashed when the builder would copy them, there is no depth limit, and a symbolic link is hashed by its target text, so retargeting it invalidates the cache.

The image also carries a `draw.render_hash` label: a hash of the rendered Containerfile plus the build inputs that are not in it (`--arg` values, the effective platforms, `cache_from`/`cache_to` and `--secret` specs). When an image with matching `recipe_hash`, `context_hash` and `render_hash` labels already exists locally, `draw build` reports a cache HIT in milliseconds and refreshes `output_dcf`. `draw build --arg X=y` after a plain build is therefore a rebuild, and so is the reverse. `draw inspect` accepts the same build flags, so pass the flags the image was built with to see its cache status.

## Multi-Arch Builds, Remote Registry Cache & Parallel `draw bake`

Target multiple architectures (`platforms = ["linux/amd64", "linux/arm64"]`) to build and push an OCI manifest list via Docker Buildx or Podman manifests, and attach remote registry build caches for fast CI runs:

```dcf
//@schema $draw/recipe
name = pulse-api
tag = "ghcr.io/acme/pulse-api:v1"
platforms = ["linux/amd64", "linux/arm64"]
cache_from = "type=registry,ref=ghcr.io/acme/pulse-api:buildcache"
cache_to = "type=registry,ref=ghcr.io/acme/pulse-api:buildcache,mode=max"
sign = true
push = true
from = "docker.io/library/alpine:3.20"
```

Build a whole monorepo of recipes in parallel dependency waves with `bake.dcf`:

```dcf
//@schema $draw/bake
name = pulse-monorepo
platforms = ["linux/amd64", "linux/arm64"]
targets {
  base   { recipe = "draw/base.dcf" }
  api    { recipe = "draw/api.dcf", depends_on = base }
  worker { recipe = "draw/worker.dcf", depends_on = base }
}
```

```bash
draw bake bake.dcf --push --sign
```

## Artifact DCF Output, SPDX 2.3 SBOM & Ed25519 Signing

Every build writes a standard **SPDX 2.3 JSON SBOM** to `.draw/<name>.sbom.json`, emits a typed `output_dcf` file, and (when `sign = true` or `draw sign` is run) produces a pure-Dyn RFC 8032 **Ed25519 attestation** (`.draw/<name>.sig.json`) verifiable offline with `draw verify`.

### What is signed, and how it is verified

- The attestation and the SLSA provenance subject are the **image's content digest** (`sha256:<hex>`): the registry manifest digest once the image is pushed, otherwise the local image's digest. draw never signs a tag, recipe hash or a hash of a tag string. `draw sign` refuses to sign an image it cannot find (build it first). With `--push` it signs the digest this machine pushed: the record `draw build --push` keeps in `.draw/pushed/`, or docker's `RepoDigests`. It refuses when the registry tag now points at a different digest, or when the image was never pushed from here, so a tag someone else moved is never signed with your key. VM targets (`aws_ami`, `gcp_image`, `qemu`, `do_image`) sign the artifact id (for `do_image`, the numeric DigitalOcean image id), or the SHA-256 of the qcow2 for `qemu`.
- `draw verify` needs a **trusted public key**: `--pub <key.pub|base64>`, or the `DRAW_PUB_KEY` environment variable. An existing file is read as a key file; otherwise a value that decodes to 32 bytes is used as the key itself. It never trusts the key embedded in the signature file, since anyone can make a self-consistent one.
- When the signed payload references an SBOM, the SBOM must exist and match its signed SHA-256. For a registry reference verified away from the signer's checkout, draw fetches the signed SPDX SBOM from the `.spdx` attachment (falling back to `.sbom`). Pass `--skip-sbom` to verify the signature without it.
- `draw verify <registry/repo:tag>` resolves the reference to its manifest digest, fetches the attachment, checks the blob against its descriptor's digest and size, and requires the signed digest to equal the resolved one. A signature copied from another image fails with "signature belongs to a different image".
- `--push` attaches the signature, provenance and SBOM as OCI 1.1 artifact manifests under `sha256-<image digest>.sig|.att|.spdx` (the cosign convention, which follows the image content) and `<tag>.sig|.att|.spdx`; `draw sbom --push` attaches the CycloneDX SBOM as `.sbom`. Registry credentials go only to the registry's own scheme, host and port: an upload `Location` or redirect to another host gets no `Authorization` header, and an https to http downgrade is refused. Blobs are uploaded with the standard `POST /v2/<repo>/blobs/uploads/` and `PUT <Location>?digest=` sequence, and a failed push fails the build or command.
- `<key>.pub` is always regenerated from the private key, so a stale public key file next to a signing key is corrected.

### What the SBOMs list

For OCI images, `draw build` (SPDX) and `draw sbom` (CycloneDX) run a shell in the built image and read its package database (`apk`, `dpkg` or `rpm`) and `/etc/os-release`. Each SBOM then lists:

- the base image of every stage,
- the operating system, for example `debian 12`,
- every installed package with its own name and version, and a distro [purl](https://github.com/package-url/purl-spec) such as `pkg:deb/debian/bsdutils@1%3A2.38.1-5%2Bdeb12u3?arch=amd64&distro=debian-12`.

Vulnerability scanners such as Grype, Trivy and Dependency-Track match these purls against distro advisories. Images without a shell (distroless, `scratch`) list only the base images. A `--dry-run` build writes no SBOM. `draw sbom --no-inspect` skips the scan.

### Package gates in the recipe

An `sbom` block makes package rules part of the recipe, so every build enforces them:

```dcf
name = "api"
from = "debian:12-slim"
push = true
tag  = "ghcr.io/acme/api:prod"

sbom = {
  deny = ["openssl=1.1", "pkg:deb/debian/curl@"]  // substrings of "<name>=<version> <purl>"
  max_components = 400                             // most packages allowed (0 = unlimited)
  require_packages = true                          // fail if no package database is found
}
```

- `draw build` scans the built image and fails **before pushing or signing** when a rule is broken, listing every offending package.
- `draw sbom` applies the same rules to the CycloneDX SBOM. `--deny-pkg`, `--max-components` and `--require-packages` add to the recipe's rules.
- `require_packages` stops a deny list from passing silently on an image without a package database (`scratch`, distroless).
- Deny patterns match case-insensitively, and every package is checked (there is no package-count cap).
- A scan that fails or is cut short (no shell in the image, the package manager errors, output truncated) fails the gate: a policy is never judged on a partial package list.
- Multi-arch podman builds run the `verify` checks and the gate once per platform image (`podman run --platform`). A platform this host cannot run (no qemu-user binfmt support) fails the build.
- `ssh://` remote builds and docker buildx multi-arch builds leave no local image to check, so a recipe with `verify` checks or an `sbom` policy fails there.
- A single-arch docker build with `cache_from`/`cache_to` and `--push` pushes during the build, before any gate could run, so it fails there too when the recipe has `verify` checks, an `sbom` policy or signing.
- `ssh://` builds send only the files the context hash covers: `.dockerignore`/`.containerignore`, `.drawignore`, the recipe's `ignore` and the built-in excludes all apply, and `.draw/` (which holds signing keys) is never sent. The remote host needs a `tar` that supports `--null`, `-T` and `--no-recursion` (GNU tar and bsdtar both do).
- Ignore patterns follow Go's `filepath.Match`, like podman and docker: inside brackets only `^` negates (`[^a]`), and `!` is a literal character.
- `draw bake` gives each target its own files (`.draw/<recipe>.<target>.*`), so parallel targets from one recipe never overwrite each other's signature or SBOM.
- `--allow-unenforced-policy` builds anyway in all of these cases and prints a `warning:` naming what was skipped.

```bash
draw sign api.dcf --key ci.key
draw verify .draw/pulse-api.sig.json --pub ci.key.pub
draw verify ghcr.io/acme/pulse-api:prod --pub ci.key.pub   # remote, bound to the image digest
```

```dcf
IMAGE = "ghcr.io/acme/pulse-api:prod"
IMAGE_DIGEST = "ghcr.io/acme/pulse-api@sha256:..."
ARTIFACT_ID = "sha256:..."
TARGET = "oci"
RECIPE_HASH = "87ebb7e6ef070122"
CONTEXT_HASH = "1eff16d301f26d2b"
PUSHED = "true"
```

Desk imports this file directly via `env { use "../generated/prod/api.dcf" }` and pins production workloads to `IMAGE_DIGEST` automatically when `PUSHED = "true"`.
