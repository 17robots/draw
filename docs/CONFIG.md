# Draw Configuration Guide (`image.dcf` Recipes)

`draw` recipes are written in **DCF** (typed, schema-checked configuration). Every field is validated against [`schemas/`](../schemas/) and supports live autocomplete, hover docs, and inline diagnostics via `dcf lsp`.

---

## 1. Enable Live Editor Autocomplete (`dcf lsp`)

```bash
draw schemas
# -> writes ~/.draw/schemas/{recipe,stage,provisioner}.schema.dcf
```

Add `//@schema` on line 1 (added automatically by `draw init` and `draw import`):
```dcf
//@schema $draw/recipe
```

---

## 2. Single-Stage & Multi-Stage OCI Recipes (`target = oci`)

For single-stage images, put `from`, `workdir`, `steps`, `expose`, and `cmd` directly at the top level. For multi-stage builds, use keyed `stages { builder { ... } runtime { ... } }` (or ordered `stages = [...]`):

```dcf
//@schema $draw/recipe
name = my-api
tags = ["localhost/my-api:v1", "ghcr.io/org/my-api:v1"]
context = "."
platform = "linux/amd64"        // optional
push = false                    // or pass --push at build time
tls_verify = true
output_dcf = "./generated/image.dcf"

args {
  RELEASE = "v1"
}

stages {
  builder {
    from = "docker.io/oven/bun:1.3.10-slim"
    workdir = /src
    steps = [
      { copy = "package.json ./" }
      { copy = "bun.lock ./" }
      "bun install --frozen-lockfile --production"
      { copy = "server.ts ./" }
    ]
  }
  runtime {
    from = "docker.io/oven/bun:1.3.10-slim"
    workdir = /app
    copy = [
      // Full CopyStep table when you need chown; shorthand "builder:/src /app" also works
      { src = /src, dst = /app, from = builder, chown = "bun:bun" }
    ]
    env { PORT = "8080" }
    expose = 8080
    user = bun
    healthcheck {
      cmd = "curl -fsS http://127.0.0.1:8080/healthz || exit 1"
      interval = 10s
      timeout = 2s
      retries = 3
    }
    cmd = "bun run server.ts"
  }
}
```

Use `draw render image.dcf` anytime to preview the generated multi-stage `Containerfile`.

---

## 3. Golden VM Image Recipe (`target = aws_ami | gcp_image | qemu | do_image`)

```dcf
//@schema $draw/recipe
name = desk-worker
target = aws_ami                // aws_ami | gcp_image | qemu | do_image
tag = "desk-worker"
output_dcf = "./generated/ami.dcf"

vm {
  base_image = "ami-0c55b159cbfafe1f0"
  region = us-east-1            // GCP: also set `project` and `zone`; do_image: see docs/vm-images.md
  instance_type = t3.small
  disk_size = 20GB
  ssh_user = ubuntu
  // endpoint = "http://127.0.0.1:4566"  // optional LocalStack/mock endpoint
  // generalize = false            // keep machine-id, SSH host keys and cloud-init state (default: generalize)
}

provisioners = [
  { kind = podman, name = install-podman }
  { kind = desk_agent, name = bake-desk-agent, version = "0.6.0" }
  { kind = file, name = sysctl-conf, src = "./99-desk.conf", dst = "/etc/sysctl.d/99-desk.conf" }
  {
    kind = shell
    name = harden
    inline = [
      "sysctl --system"
      "apt-get clean && rm -rf /var/lib/apt/lists/*"
    ]
  }
]
```

Use `draw render image.dcf` to inspect the generated provisioning script before baking!

---

## 4. Handoff to `dam` and `desk`

When `output_dcf = "./generated/image.dcf"` is set, `draw build` writes:
```dcf
IMAGE = "localhost/my-api:v1"
ARTIFACT_ID = "sha256:..."      // or "ami-..." / "projects/.../global/images/..." / a DigitalOcean image id
TARGET = "oci"
RECIPE_HASH = "..."
CONTEXT_HASH = "..."
PUSHED = "false"
```
Import it directly in `dam` (`infra.dcf`) or `desk` (`cluster.dcf`) via pure DCF `use`, or use `draw` standalone with any other tool.

---

## 5. Supply-Chain Security, Container-to-VM & CLI Reference

### Post-Build Verification (`verify`)
Run smoke assertions against the built OCI image before pushing or signing:
```dcf
verify = [
  "myapp --help"
  { cmd = "myapp --version", expect = "1.0", expect_exit = 0 }
]
```

### Container-to-VM Baking (`vm.from_oci`)
Pre-pull an OCI image and bake a `draw-app.service` systemd unit directly into an AWS AMI, GCP Image, or QEMU VM:
```dcf
target = qemu
vm {
  base_image = "/var/lib/images/ubuntu-24.04.qcow2"
  from_oci = "ghcr.io/org/my-api:v1"
}
```

### OCI 1.1 Signing, SLSA v1.0 Provenance & CycloneDX 1.5 SBOMs
`draw sign` signs the image's content digest and an in-toto/SLSA v1.0 provenance statement with Ed25519; `--push` attaches `sha256-<digest>.sig` and `<tag>.sig` (and `draw sbom --push` attaches `<tag>.sbom`). `draw verify` requires a trusted key (`--pub` or `$DRAW_PUB_KEY`) and, for a registry reference, that the signature covers the digest the reference resolves to. Attachments are pushed using standard OCI Registry Bearer authentication (`REGISTRY_TOKEN`, `REGISTRY_USER`/`REGISTRY_PASSWORD`, `$XDG_RUNTIME_DIR/containers/auth.json`, or `~/.docker/config.json`).

### Quick CLI Reference

```bash
draw init [image.dcf] [--target oci|aws_ami|gcp_image|qemu|do_image]
draw import <Dockerfile> [-o image.dcf] [--name NAME]
draw schemas
draw validate <image.dcf>
draw render <image.dcf>
draw build <image.dcf> [--arg K=V] [--platform P] [--cache-from C] [--cache-to C] [--builder ssh://HOST] [--sign] [--key K] [--push] [--no-cache] [--emit-dcf PATH] [--dry-run] [--allow-unenforced-policy]
draw bake [bake.dcf] [--target NAME] [--push] [--sign] [--dry-run]
draw sign <image.dcf> [--key PATH] [--push]
draw verify <sig.json|registry/repo:tag> --pub KEY_PATH_OR_B64 [--provenance] [--skip-sbom] [--no-tls-verify]
draw sbom <image.dcf> [--out FILE] [--push] [--no-inspect]
draw watch <image.dcf> [--interval MS] [--push] [--emit-dcf PATH] [--once]
draw prune [--keep 20] [--images]
draw inspect <image.dcf> [build flags]
draw history
```
