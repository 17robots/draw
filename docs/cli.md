# CLI Reference

## Commands

| Command | Description |
| --- | --- |
| `draw init [image.dcf] [--target oci\|aws_ami\|gcp_image\|qemu\|do_image]` | Scaffold a starter recipe (`//@schema $draw/recipe`). |
| `draw import <Dockerfile> [-o image.dcf] [--name NAME]` | Convert a multi-stage Dockerfile into a typed DCF recipe. |
| `draw validate <image.dcf>` | Validate DCF schemas, stage graph references, and compute recipe hash. |
| `draw render <image.dcf>` | Print the compiled Containerfile (for `oci`) or cloud-init provisioning script (for VM targets). |
| `draw build <image.dcf> [flags]` | Build an OCI (single or multi-arch) or golden VM image, emit `output_dcf`, write SPDX 2.3 SBOM, and optionally sign. A build that cannot produce the image (e.g. `target = qemu` without `qemu-img` or its base image) exits non-zero and writes no image file or `output_dcf`. `target = do_image` reads `DIGITALOCEAN_TOKEN`, `SPACES_ACCESS_KEY_ID` and `SPACES_SECRET_ACCESS_KEY` from the environment only (never flags). |
| `draw bake [bake.dcf] [--target NAME] [flags]` | Build multiple recipes in dependency-ordered parallel waves. |
| `draw sign <image.dcf> [--key PATH] [--push]` | Sign the built image's content digest & its SPDX 2.3 SBOM using pure-Dyn RFC 8032 Ed25519. Fails when the image has no resolvable digest (build it first; with `--push`, push it first). |
| `draw verify <sig.json\|slsa.intoto.json\|registry/repo:tag> --pub KEY_OR_B64 [--provenance] [--skip-sbom] [--no-tls-verify]` | Verify an Ed25519 attestation or DSSE SLSA v1.0 provenance against a trusted key (`--pub`, or `$DRAW_PUB_KEY`; the key embedded in the file is never trusted) and the signed SBOM digest (a missing SBOM fails unless `--skip-sbom`). A registry reference must resolve to the signed image digest. |
| `draw watch <image.dcf> [--interval MS] [--push] [--once]` | Poll recipe & context hashes and rebuild automatically on change. |
| `draw inspect <image.dcf> [build flags]` | Show target, primary tag, recipe/context hashes, resolved `Output DCF:`, and OCI cache HIT/MISS status for the given build flags (`--arg`, `--platform`, `--cache-from`, ...). |
| `draw history` | Show past builds recorded in `.draw/history.log`. |
| `draw schemas` | Reinstall `~/.draw/schemas` and register `$draw` in `~/.config/dcf/prefixes.dcf`. |

## Build Flags

- `--platform P` — Target platform(s), e.g. `linux/amd64,linux/arm64` (repeatable). Part of the cache key.
- `--cache-from REF` / `--cache-to REF` — Remote registry cache sources & destinations (repeatable). Part of the cache key.
- `--sign` / `--key PATH` — Automatically generate/load an Ed25519 signing key and write `.draw/<name>.sig.json`.
- `--arg key=val` — Override a build arg (repeatable). Part of the cache key.
- `--secret id=NAME,src=PATH` — Mount a BuildKit build secret (repeatable).
- `--push` — Push the built OCI image or multi-arch manifest list to its registry and capture its immutable `IMAGE_DIGEST`.
- `--no-cache` — Bypass content-addressed and builder layer caches.
- `--emit-dcf PATH` — Override the recipe's `output_dcf` destination.
- `--dry-run` — Validate and compute hashes without executing the build backend. Nothing is built and nothing is written: no image, no `qemu-img`, no `.qcow2`, no cloud builder VM, no Spaces upload or DigitalOcean import, no `output_dcf`, no SBOM, no signature and no history entry, so the handoff file of a real build is never overwritten. The output DCF a build would write (with `ARTIFACT_ID = "dry-run-..."`) is printed to stdout instead; pass `--emit-dcf PATH` to write it to `PATH`. `draw bake --dry-run` does the same for every target.
- `--allow-unenforced-policy` — Build even when the recipe's `verify` checks or `sbom` policy cannot be enforced (a platform image this host cannot run, `ssh://` builders, docker buildx multi-arch, an incomplete package scan); prints a `warning:` instead of failing.

## Cloud Credentials

VM targets read cloud credentials from the environment only; draw never takes them as flags, never passes them to `qemu-img` / `qemu-system-x86_64` / the ISO tool, and never prints them.

| Target | Environment |
| --- | --- |
| `aws_ami` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` |
| `gcp_image` | `GCP_ACCESS_TOKEN` |
| `do_image` | `DIGITALOCEAN_TOKEN` (or doctl's `DIGITALOCEAN_ACCESS_TOKEN`), `SPACES_ACCESS_KEY_ID`, `SPACES_SECRET_ACCESS_KEY` |
