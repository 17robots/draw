# draw

**DCF-native container & golden VM image baker** written in pure [Dyn](https://github.com/17robots/dyn).

Single native binary replacing both **Dockerfiles** and **HashiCorp Packer** with typed, schema-validated `.dcf` recipes, `dcf lsp` autocomplete, content-addressed caching, SBOM provenance, Dockerfile import, and pure-Dyn AWS SigV4 / GCP / QEMU golden VM baking.

> Works **100% standalone** with Podman, Docker, Kubernetes, AWS, or GCP — and emits immutable `.dcf` artifact manifests (`IMAGE`, `ARTIFACT_ID`, `RECIPE_HASH`, `CONTEXT_HASH`) consumable directly via DCF `use` in [`dam`](../dam) and [`desk`](../desk).

---

## Highlights

- **Typed Multi-Stage OCI Recipes (`target = oci`):** Replace untyped Dockerfiles with schema-validated stages (`from`, `copy` with `--from=` & `--chown=`, `run`, `steps`, `env`, `args`, `expose`, `user`, `healthcheck`, `entrypoint`, `cmd`, multi-arch `platforms`, `cache_from`/`cache_to`, and post-build `verify` smoke checks) with live `dcf lsp` autocomplete.
- **Supply-Chain Security (Ed25519 + SLSA v1.0 + SPDX & CycloneDX 1.5 SBOMs):** Pure-Dyn RFC 8032 Ed25519 signing with DSSE in-toto/SLSA v1.0 provenance, SPDX 2.3 and CycloneDX 1.5 SBOMs (`draw sbom`) with recipe `sbom { deny = [...] }` package gates, and OCI 1.1 registry push/verify (`<tag>.sig` & `<tag>.sbom`, bound to the image digest; `draw verify` requires a trusted `--pub` key) with OCI registry Bearer auth.
- **Packer-Style Golden VM Baking (`target = aws_ami | gcp_image | qemu | do_image`):** Pre-bake `podman`, `desk_agent` (systemd unit), `vm.from_oci` container-to-VM systemd services, `file`, and `shell` provisioners into AWS AMIs (pure-Dyn **AWS SigV4**), GCP Compute Images, local QEMU `.qcow2` disks, or DigitalOcean custom images (a QEMU boot uploaded to Spaces and imported).
- **Parallel Bake, Watch, Remote SSH Builder & Prune:** `draw bake` builds multi-recipe dependency waves in parallel; `draw watch` rebuilds on save; `--builder ssh://user@host` offloads builds; `draw prune` cleans scratch files and build history.
- **Instant Migration & Zero-Glue Handoff:** `draw import Dockerfile -o image.dcf` converts multi-stage Dockerfiles, and `output_dcf = "./generated/image.dcf"` writes immutable tags/digests/AMI IDs as valid DCF for `dam` and `desk`.

---

## Install

```bash
mise use -g github:17robots/dcf@latest github:17robots/draw@latest
```

Other install routes, the first recipe and the build loop are in [Getting started](docs/getting-started.md).

## Documentation

- [Getting started](docs/getting-started.md): install, first recipe, Dockerfile import, watch mode
- [OCI container images](docs/oci-images.md): steps, `extend`, caching, multi-arch, bake, signing, SBOMs and package gates
- [Golden VM images](docs/vm-images.md): `aws_ami`, `gcp_image`, `qemu`, `do_image`, generalization, Dam wiring
- [Migrating to Draw](docs/migrating.md): Dockerfile, Buildx Bake and Packer concept maps
- [CLI reference](docs/cli.md): commands, build flags, cloud credentials
- [Configuration schema](docs/CONFIG.md): every recipe field, the `output_dcf` handoff file
- Examples: [examples/oci_app.dcf](examples/oci_app.dcf), [examples/aws_worker_ami.dcf](examples/aws_worker_ami.dcf), [examples/gcp_worker_image.dcf](examples/gcp_worker_image.dcf)

## Development

```bash
just check    # Typecheck and vet all Dyn packages
just test     # Validate DCF schemas, run the unit tests (plain, --check-memory, --race) and fuzz targets
just smoke    # Release build + scripts/smoke.sh (mocked VM clouds; real OCI builds with podman or docker)
just verify   # All of the above, plus the self-update e2e check and the docs site test
just install  # Build optimized release binary and install to ~/.local/bin
```
