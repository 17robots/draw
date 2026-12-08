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

## Context Hashing, `.drawignore` & Cache Hits

Draw hashes both the canonical recipe (`recipe_hash`) and the build context directory (`context_hash`) while excluding `.drawignore` patterns, `ignore = [...]`, and the recipe's own `output_dcf`. When an image with matching labels already exists locally, `draw build` reports a cache HIT in milliseconds and immediately refreshes `output_dcf`.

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

Every build writes a standard **SPDX 2.3 JSON SBOM** to `.draw/<name>.sbom.json`, emits a typed `output_dcf` file, and (when `sign = true` or `draw sign` is run) produces a pure-Dyn RFC 8032 **Ed25519 attestation** (`.draw/<name>.sig.json`) verifiable offline with `draw verify`:

### What the SBOMs list

For OCI images, `draw build` (SPDX) and `draw sbom` (CycloneDX) run a shell in the built image and read its package database (`apk`, `dpkg` or `rpm`) and `/etc/os-release`. Each SBOM then lists:

- the base image of every stage,
- the operating system, for example `debian 12`,
- every installed package with its own name and version, and a distro [purl](https://github.com/package-url/purl-spec) such as `pkg:deb/debian/bsdutils@1%3A2.38.1-5%2Bdeb12u3?arch=amd64&distro=debian-12`.

Vulnerability scanners such as Grype, Trivy and Dependency-Track match these purls against distro advisories. Images without a shell (distroless, `scratch`) and `--dry-run` builds list only the base images. `draw sbom --no-inspect` skips the scan.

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
- The build-time check covers single-architecture local builds. For multi-arch or `ssh://` remote builds, run `draw sbom` on the result.

```bash
draw sign api.dcf --key ci.key
draw verify .draw/pulse-api.sig.json --pub ci.key.pub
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
