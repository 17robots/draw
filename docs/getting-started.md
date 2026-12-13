# Getting Started

Draw is a single-binary container and golden VM image baker driven by typed [DCF](https://17robots.github.io/dcf/) recipes. It replaces Dockerfiles and Packer HCL templates with schema-checked recipes, content-addressed caching, SBOM provenance, and typed DCF outputs for [Dam](https://17robots.github.io/dam/) and [Desk](https://17robots.github.io/desk/).

## Install

Install Draw via [mise](https://mise.jdx.dev/):

```bash
mise use -g github:17robots/dcf@latest github:17robots/draw@latest
draw --version
```

Without mise, `curl -fsSL https://raw.githubusercontent.com/17robots/draw/main/scripts/install.sh | bash` installs the latest release, and `deck run install` in a checkout builds and installs from source into `~/.local/bin`.

Prebuilt releases cover Linux x86_64, Linux arm64 and macOS on Apple Silicon. On Linux it needs glibc 2.34+ (Debian 12, Ubuntu 22.04, Raspberry Pi OS bookworm or newer). Upgrade later with `draw self-update`.

On first run (and automatically after every upgrade), Draw installs its DCF schemas into `~/.draw/schemas` and registers the `$draw` prefix in `~/.config/dcf/prefixes.dcf` so `dcf check` and `dcf lsp` work immediately.

## Bare-Minimum Quickstart (4 lines)

A minimal single-stage OCI recipe (`image.dcf`) needs only `name`, `from`, and `cmd` (`target` defaults to `oci`):

```dcf
//@schema $draw/recipe
name = my-app
from = "docker.io/library/alpine:3.20"
cmd = "echo hello from draw"
```

Validate, preview the compiled Containerfile, and build:

```bash
draw validate image.dcf
draw render image.dcf
draw build image.dcf
```

## Scaffold a Full Starter Recipe

Scaffold a fuller OCI or VM recipe (`--target oci|aws_ami|gcp_image|qemu|do_image`):

```bash
draw init image.dcf --target oci
```

```dcf
//@schema $draw/recipe
name = my-app
tags = ["localhost/my-app:v1"]
from = "docker.io/library/alpine:3.20"
workdir = /app
env { APP_ENV = prod }
run = ["echo 'hello from draw' > /app/banner.txt"]
expose = 8080
cmd = "cat /app/banner.txt"
output_dcf = "./generated/image.dcf"
```

Single-stage images stay flat at the top level; for multi-stage builds see [OCI container images](oci-images.md).

Inspect cache state after a build with `draw inspect image.dcf`.

## Importing an Existing Dockerfile

`draw import Dockerfile -o image.dcf --name my-app` converts a multi-stage Dockerfile into a typed DCF recipe. [Migrating to Draw](migrating.md) walks through it and maps Dockerfile, Buildx Bake and Packer concepts to recipe fields.

## Watch Mode & Desk Integration

Rebuild automatically whenever source files or the recipe change:

```bash
draw watch image.dcf
```

Or link the recipe directly inside a Desk workload (`draw = "../draw/api.dcf"`) so `desk dev` rebuilds and rolls your service on every save.
