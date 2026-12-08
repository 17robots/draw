# Migrating to Draw

Draw replaces **Dockerfiles**, **Docker Buildx Bake**, and **HashiCorp Packer** with one typed DCF recipe schema (`//@schema $draw/recipe`), content-addressed caching, SBOM provenance, and direct handoff to [Dam](https://17robots.github.io/dam/) and [Desk](https://17robots.github.io/desk/).

## From Dockerfile & Docker Buildx Bake

Convert an existing multi-stage `Dockerfile` automatically:

```bash
draw import Dockerfile -o image.dcf --name my-app
draw validate image.dcf
draw render image.dcf   # inspect generated Containerfile
draw build image.dcf
```

### Concept Mapping

| Dockerfile / Buildx Bake | Draw |
| --- | --- |
| `Dockerfile` + `docker-bake.hcl` | `image.dcf` (`//@schema $draw/recipe`) + per-env `extend` |
| `FROM img AS builder` | Top-level `from = "img"` (single-stage) or `stages { builder { from = "img", ... } }` (multi-stage) |
| `WORKDIR /app` | `workdir = /app` |
| Interleaved `COPY` and `RUN` | Ordered `steps = [{ copy = "src dst" }, "run cmd"]` (or full `{ copy { ... } }` table) |
| `COPY --from=builder` | `copy = ["builder:/out/app /app"]` or `{ from = builder, src = "...", dst = "...", chown = "..." }` |
| `RUN --mount=type=cache,target=...` | `cache_mounts = ["/root/.bun/install/cache"]` |
| `RUN --mount=type=secret,id=...` + `--secret` | `secrets = ["npmrc"]` + `draw build --secret id=npmrc,src=...` |
| `.dockerignore` | Kept as is (same pattern rules), plus optional `.drawignore` and/or `ignore = ["node_modules", ".git"]` |
| `ARG` / `ENV` / `EXPOSE` / `CMD` | `args { ... }` / `env { ... }` / `expose = 8080` / `cmd = "bun run server.ts"` (or argv list) |
| `docker build --push --iidfile` + shell parsing | `push = true` + `output_dcf` (auto-emits `IMAGE`, `IMAGE_DIGEST`, `ARTIFACT_ID` + SBOM) |

### Side-by-Side Example

**Before (`Dockerfile`):**

```dockerfile
FROM docker.io/oven/bun:1.2-alpine AS runtime
WORKDIR /app
COPY package.json bun.lock /app/
RUN --mount=type=cache,target=/root/.bun/install/cache bun install --frozen-lockfile
COPY server.ts /app/
EXPOSE 8080
CMD ["bun", "run", "server.ts"]
```

**After (`draw/api.dcf`):**

```dcf
//@schema $draw/recipe
name = pulse-api
tag = "localhost/pulse-api:dev"
context = "../apps/api"
output_dcf = "../generated/dev/api.dcf"
ignore = ["node_modules", ".git"]

from = "docker.io/oven/bun:1.2-alpine"
workdir = /app
cache_mounts = ["/root/.bun/install/cache"]
steps = [
  { copy = "package.json /app/" }
  { copy = "bun.lock /app/" }
  "bun install --frozen-lockfile"
  { copy = "server.ts /app/" }
]
expose = 8080
cmd = "bun run server.ts"
```

Need multi-stage builds or per-file `chown`? Expand to keyed `stages { builder { ... } runtime { ... } }` and full `{ src, dst, from, chown }` tables whenever you need them — both forms validate against the same `$draw/recipe` schema.

And instead of duplicating Dockerfiles or writing `docker-bake.hcl` matrices, specialize for `prod` in 6 lines:

```dcf
//@schema $draw/recipe
extend "../../api.dcf"
name = pulse-api-prod
tag = "ghcr.io/acme/pulse-api:prod"
context = "../../../apps/api"
output_dcf = "../../../generated/prod/api.dcf"
push = true
```

## From HashiCorp Packer

Draw replaces Packer HCL templates, manifest post-processors, and CI glue scripts with the same `//@schema $draw/recipe` format — and plugs directly into [Dam](https://17robots.github.io/dam/) via `dam-provider-draw`.

### Concept Mapping

| HashiCorp Packer | Draw |
| --- | --- |
| `source "amazon-ebs"` | `target = aws_ami` + `vm { base_image, region, instance_type, disk_size }` |
| `source "googlecompute"` | `target = gcp_image` + `vm { base_image, project, region, zone, instance_type }` |
| `source "qemu"` | `target = qemu` + `vm { base_image, disk_size }` |
| `provisioner "shell"` | `{ kind = shell, name = ..., inline = [...] }` |
| `provisioner "file"` | `{ kind = file, src = ..., dst = ... }` |
| Custom apt/dnf + Podman + agent scripts | Built-in `{ kind = packages }`, `{ kind = podman }`, `{ kind = desk_agent, version = "..." }` |
| `post-processor "manifest"` + `jq` into Terraform | `output_dcf` + `dam-provider-draw` (`${ref.worker_ami.artifact_id}`) |
| `packer validate` / `packer build` | `draw validate` / `draw render` / `draw build` |

### Side-by-Side Example

**Before (`worker.pkr.hcl`):**

```hcl
source "amazon-ebs" "worker" {
  ami_name      = "pulse-worker-prod"
  instance_type = "t3.small"
  region        = "us-east-1"
  source_ami    = "ami-0c55b159cbfafe1f0"
}

build {
  sources = ["source.amazon-ebs.worker"]
  provisioner "shell" {
    inline = [
      "apt-get update && apt-get install -y podman wireguard-tools",
      "sysctl -w net.ipv4.ip_forward=1"
    ]
  }
}
```

**After (`draw/envs/prod/worker_ami.dcf`):**

```dcf
//@schema $draw/recipe
name = pulse-worker-prod
target = aws_ami
tags = ["pulse-worker-prod"]
output_dcf = "../../../generated/prod/worker_ami.dcf"

vm {
  base_image = "ami-0c55b159cbfafe1f0"
  region = us-east-1
  instance_type = t3.small
  disk_size = 20GB
}

provisioners = [
  { kind = packages, packages = ["ca-certificates", "curl", "wireguard-tools"] }
  { kind = podman }
  { kind = desk_agent, version = "0.5.0" }
  { kind = shell, name = tune, inline = ["sysctl -w net.ipv4.ip_forward=1"] }
]
```

Wire it directly into your Dam infrastructure stack via `kind = draw.image` so `dam plan` detects changes to your VM recipe and rolls new EC2 workers automatically.
