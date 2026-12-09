# Getting Started

Draw is a single-binary container and golden VM image baker driven by typed [DCF](https://17robots.github.io/dcf/) recipes. It replaces Dockerfiles and Packer HCL templates with schema-checked recipes, content-addressed caching, SBOM provenance, and typed DCF outputs for [Dam](https://17robots.github.io/dam/) and [Desk](https://17robots.github.io/desk/).

## Install

Install Draw via [mise](https://mise.jdx.dev/):

```bash
mise use -g github:17robots/dcf@latest github:17robots/draw@latest
draw --version
```

Prebuilt releases cover Linux x86_64, Linux arm64 and macOS on Apple Silicon. On Linux it needs glibc 2.34+ (Debian 12, Ubuntu 22.04, Raspberry Pi OS bookworm or newer). Upgrade later with `draw self-update`.

On first run (and automatically after every upgrade), Draw installs its DCF schemas into `~/.draw/schemas` and registers the `$draw` prefix in `~/.config/dcf/prefixes.dcf` so `dcf check` and `dcf lsp` work immediately.

## Quickstart

Scaffold a starter OCI or VM recipe (`--target oci|aws_ami|gcp_image|qemu|do_image`):

```bash
draw init image.dcf --target oci
```

```dcf
//@schema $draw/recipe
name = my-app
tag = "localhost/my-app:v1"
from = "docker.io/library/alpine:3.20"
workdir = /app
env { APP_ENV = prod }
run = ["echo 'hello from draw' > /app/banner.txt"]
expose = 8080
cmd = "cat /app/banner.txt"
output_dcf = "./generated/image.dcf"
```

Single-stage images stay flat at the top level; when you need multi-stage builds, expand to keyed `stages { builder { ... } runtime { ... } }`.

Validate, preview the compiled Containerfile, build, and inspect cache state:

```bash
draw validate image.dcf
draw render image.dcf
draw build image.dcf
draw inspect image.dcf
```

## Importing an Existing Dockerfile

Convert multi-stage Dockerfiles straight into typed DCF recipes:

```bash
draw import Dockerfile -o image.dcf --name my-app
draw validate image.dcf
draw build image.dcf
```

## Watch Mode & Desk Integration

Rebuild automatically whenever source files or the recipe change:

```bash
draw watch image.dcf
```

Or link the recipe directly inside a Desk workload (`draw = "../draw/api.dcf"`) so `desk dev` rebuilds and rolls your service on every save.
