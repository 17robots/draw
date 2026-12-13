# draw

**DCF-native container & golden VM image baker** written in pure [Dyn](https://github.com/17robots/dyn).

Single native binary replacing both **Dockerfiles** and **HashiCorp Packer** with typed, schema-validated `.dcf` recipes, `dcf lsp` autocomplete, content-addressed caching, SBOM provenance, Dockerfile import, and pure-Dyn AWS SigV4 / GCP / QEMU golden VM baking.

> Works **100% standalone** with Podman, Docker, Kubernetes, AWS, GCP, or DigitalOcean — and emits immutable `.dcf` artifact manifests (`IMAGE`, `ARTIFACT_ID`, `RECIPE_HASH`, `CONTEXT_HASH`) consumable directly via DCF `use` in [`dam`](https://github.com/17robots/dam) and [`desk`](https://github.com/17robots/desk). See [`starter-stack`](https://github.com/17robots/starter-stack) for a 7-stage progressive walkthrough.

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
# Homebrew (macOS Apple Silicon & Linux)
brew tap 17robots/tap && brew install dcf draw

# Or mise (pinned & SLSA-attested)
mise use -g github:17robots/dcf@latest github:17robots/draw@latest

# Or verified one-shot installer (no brew or mise required)
curl -fsSL https://17robots.github.io/install.sh | sh -s -- dcf draw
```

## Bare-Minimum Quickstart (4 lines)

A valid single-stage OCI recipe needs only `name`, `from`, and `cmd`:

```dcf
//@schema $draw/recipe
name = my-app
from = "docker.io/library/alpine:3.20"
cmd = "echo hello from draw"
```

```bash
draw validate image.dcf
draw render image.dcf
draw build image.dcf
```

Other install routes, multi-stage builds, Dockerfile import, and watch mode are in [Getting started](docs/getting-started.md).

## Documentation

- [Getting started](docs/getting-started.md): install, first recipe, Dockerfile import, watch mode
- [OCI container images](docs/oci-images.md): steps, `extend`, caching, multi-arch, bake, signing, SBOMs and package gates
- [Golden VM images](docs/vm-images.md): `aws_ami`, `gcp_image`, `qemu`, `do_image`, generalization, Dam wiring
- [Migrating to Draw](docs/migrating.md): Dockerfile, Buildx Bake and Packer concept maps
- [CLI reference](docs/cli.md): commands, build flags, cloud credentials
- [Configuration schema](docs/CONFIG.md): every recipe field, the `output_dcf` handoff file
- Examples: [examples/oci_app.dcf](examples/oci_app.dcf), [examples/aws_worker_ami.dcf](examples/aws_worker_ami.dcf), [examples/gcp_worker_image.dcf](examples/gcp_worker_image.dcf)

## Verifying a release

Releases from v0.13.3 on publish, beside the archives, `SHA256SUMS.txt`, its Ed25519
signature `SHA256SUMS.txt.minisig`, and GitHub build provenance attestations for every
archive and `SHA256SUMS.txt`.

- `draw self-update` checks the signature against the 17robots release keys built into the
  binary before it trusts `SHA256SUMS.txt`, and refuses a release from v0.13.3 on whose
  signature is missing, does not verify, names another release or comes from an unknown key.
  `scripts/install.sh` does the same with `minisign` or OpenSSL 3; with neither (a stock
  Mac has only LibreSSL, which cannot) it refuses such a release: `brew install minisign`. mise (`github:17robots/draw`) checks the attestations on install.
- By hand, next to the downloaded archive, `SHA256SUMS.txt` and `SHA256SUMS.txt.minisig`:

  ```sh
  minisign -Vm SHA256SUMS.txt -P RWRKdZ5kBBYIE4uzvPmLWJJbB97SPP7NxGiTYpUy3BJaouSl7H5vx/ix
  sha256sum -c --ignore-missing SHA256SUMS.txt
  gh attestation verify draw-VERSION-linux-x86_64.tar.gz -R 17robots/draw \
    --signer-workflow 17robots/kit/.github/workflows/release.yml
  ```

The release key is `13081604649E754A`; [kit](https://github.com/17robots/kit#release-signing) holds
the trusted keys and describes the format and key rotation. In an emergency (say, a release
signed by a key this binary does not know yet) `ROBOTS17_INSECURE_SKIP_SIGNATURE=1` skips the
signature check; the archive is still checked against `SHA256SUMS.txt`.

## Development

```bash
deck run check    # Typecheck all Dyn packages (host + macOS arm64)
deck run vet      # Run static analysis on all Dyn packages
deck run test     # Validate DCF schemas, run the unit tests (plain, --check-memory, --race) and fuzz targets
deck run smoke    # Release build + scripts/smoke.sh (mocked VM clouds; real OCI builds with podman or docker)
deck run verify   # All of the above, plus the self-update e2e check and the docs site test
deck run install  # Build optimized release binary and install to ~/.local/bin
```
