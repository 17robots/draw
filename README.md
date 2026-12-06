# draw

**DCF-native container & golden VM image baker** written in pure [Dyn](https://github.com/17robots/dyn).

Single native binary replacing both **Dockerfiles** and **HashiCorp Packer** with typed, schema-validated `.dcf` recipes, `dcf lsp` autocomplete, content-addressed caching, SBOM provenance, Dockerfile import, and pure-Dyn AWS SigV4 / GCP / QEMU golden VM baking.

> Works **100% standalone** with Podman, Docker, Kubernetes, AWS, or GCP — and emits immutable `.dcf` artifact manifests (`IMAGE`, `ARTIFACT_ID`, `RECIPE_HASH`, `CONTEXT_HASH`) consumable directly via DCF `use` in [`dam`](../dam) and [`desk`](../desk).

---

## Highlights

- **Typed Multi-Stage OCI Recipes (`target = oci`):** Replace untyped Dockerfiles with schema-validated stages (`from`, `copy` with `--from=` & `--chown=`, `run`, `env`, `args`, `expose`, `user`, `healthcheck`, `entrypoint`, `cmd`) and live `dcf lsp` autocomplete.
- **Content-Addressed Caching & SBOMs:** Recursively SHA-256 hashes your recipe + build context (`draw.recipe_hash`, `draw.context_hash`), skipping rebuilds when unchanged and writing `.draw/<name>.sbom.json` provenance.
- **Packer-Style Golden VM Baking (`target = aws_ami | gcp_image | qemu`):** Pre-bake `podman`, `desk_agent` (systemd unit), `file`, and `shell` provisioners into AWS AMIs (pure-Dyn **AWS SigV4**), GCP Compute Images, or local QEMU `.qcow2` disks.
- **Instant Migration:** `draw import Dockerfile -o image.dcf` converts existing multi-stage Dockerfiles into schema-valid `image.dcf` recipes.
- **Zero-Glue Handoff:** `output_dcf = "./generated/image.dcf"` writes immutable tags/digests/AMI IDs as valid DCF for `dam` and `desk`.

---

## Quickstart

```bash
# Build & install to ~/.local/bin/draw (+ install schemas for dcf lsp)
just install

# Scaffold a starter recipe (oci | aws_ami | gcp_image | qemu)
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
