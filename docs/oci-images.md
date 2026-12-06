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

## Artifact DCF Output & SBOM Provenance

Every build writes `.draw/<name>.sbom.json` and emits a typed `output_dcf` file:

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
