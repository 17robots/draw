# draw

**DCF-native container & golden VM image baker** written in pure [Dyn](https://github.com/17robots/dyn).

Single native binary replacing both **Dockerfiles** and **HashiCorp Packer** with typed, schema-validated `.dcf` recipes, `dcf lsp` autocomplete, content-addressed caching, SBOM provenance, Dockerfile import, and pure-Dyn AWS SigV4 / GCP / QEMU golden VM baking.

> Works **100% standalone** with Podman, Docker, Kubernetes, AWS, or GCP — and emits immutable `.dcf` artifact manifests (`IMAGE`, `ARTIFACT_ID`, `RECIPE_HASH`, `CONTEXT_HASH`) consumable directly via DCF `use` in [`dam`](../dam) and [`desk`](../desk).

---

## Highlights

- **Typed Multi-Stage OCI Recipes (`target = oci`):** Replace untyped Dockerfiles with schema-validated stages (`from`, `copy` with `--from=` & `--chown=`, `run`, `steps`, `env`, `args`, `expose`, `user`, `healthcheck`, `entrypoint`, `cmd`, multi-arch `platforms`, `cache_from`/`cache_to`, and post-build `verify` smoke checks) with live `dcf lsp` autocomplete.
- **Supply-Chain Security (Ed25519 + SLSA v1.0 + SPDX & CycloneDX 1.5 SBOMs):** Pure-Dyn RFC 8032 Ed25519 signing with embedded in-toto/SLSA v1.0 provenance, SPDX 2.3 and CycloneDX 1.5 SBOMs (`draw sbom`), and OCI 1.1 registry push/verify (`<tag>.sig` & `<tag>.sbom`, bound to the image digest; `draw verify` requires a trusted `--pub` key) with full **OCI Registry Bearer Auth** (`~/.docker/config.json`, `containers/auth.json`, `REGISTRY_*`).
- **Packer-Style Golden VM Baking (`target = aws_ami | gcp_image | qemu | do_image`):** Pre-bake `podman`, `desk_agent` (systemd unit), `vm.from_oci` container-to-VM systemd services, `file`, and `shell` provisioners into AWS AMIs (pure-Dyn **AWS SigV4**), GCP Compute Images, local QEMU `.qcow2` disks, or DigitalOcean custom images (a QEMU boot uploaded to Spaces and imported).
- **Parallel Bake, Watch, Remote SSH Builder & Prune:** `draw bake` builds multi-recipe dependency waves in parallel; `draw watch` rebuilds on save; `--builder ssh://user@host` offloads builds; `draw prune` cleans scratch files and build history.
- **Instant Migration & Zero-Glue Handoff:** `draw import Dockerfile -o image.dcf` converts multi-stage Dockerfiles, and `output_dcf = "./generated/image.dcf"` writes immutable tags/digests/AMI IDs as valid DCF for `dam` and `desk`.

---

## Quickstart

```bash
# Build & install to ~/.local/bin/draw (+ install schemas for dcf lsp)
just install

# Upgrade later to the newest release (SHA-256 verified; mise installs use `mise upgrade`)
draw self-update            # or: draw self-update --check, draw self-update 1.2.3

# Scaffold a starter recipe (oci | aws_ami | gcp_image | qemu | do_image)
draw init image.dcf
# or convert an existing Dockerfile:
draw import Dockerfile -o image.dcf

# Validate, inspect compiled Containerfile / cloud-init, and build
draw validate image.dcf
draw render image.dcf
draw build image.dcf            # add --push to push to registry, --no-cache to force rebuild
draw inspect image.dcf
draw history
```

---

## Enterprise Supply Chain (v0.9+)

- **DSSE SLSA v1.0 Provenance**: `draw sign` emits standard DSSE (`application/vnd.in-toto+json`) SLSA v1.0 provenance (`.draw/<name>.slsa.intoto.json`), pushes OCI 1.1 `<tag>.att` referrers (`--push`), and verifies via `draw verify --provenance`.
- **SPDX 2.3 & CycloneDX 1.5 SBOM Policy Gates**: an `sbom { deny = [...] }` block in the recipe blocks bad packages before push; `draw sbom app.dcf --deny-pkg openssl=1.0 --max-components 50` checks ad hoc.
- **Quick Install**: `curl -fsSL https://raw.githubusercontent.com/17robots/draw/main/scripts/install.sh | bash`

## Documentation

- **Recipe & CLI Reference:** [docs/CONFIG.md](docs/CONFIG.md)
- **Examples:** [examples/oci_app.dcf](examples/oci_app.dcf), [examples/aws_worker_ami.dcf](examples/aws_worker_ami.dcf), [examples/gcp_worker_image.dcf](examples/gcp_worker_image.dcf)

## Development

```bash
just check    # Typecheck all Dyn packages
just test     # Validate DCF schemas + run all unit tests
just verify   # Build + live OCI multi-stage + AWS SigV4 / GCP smoke suite
just install  # Build optimized release binary and install to ~/.local/bin
```
