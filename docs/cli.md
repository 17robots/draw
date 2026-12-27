# CLI Reference

## Commands

| Command | Description |
| --- | --- |
| `draw init [image.dcf] [--target oci\|aws_ami\|gcp_image\|qemu\|do_image] [-f\|--force]` | Scaffold a starter recipe (`//@schema $draw/recipe`). |
| `draw import <Dockerfile> [-o\|--out image.dcf] [--name NAME] [-f\|--force]` | Convert a multi-stage Dockerfile into a typed DCF recipe (refuses to overwrite existing `-o` unless `--force`). |
| `draw validate [image.dcf] [--json]` | Validate DCF schemas, stage graph references, and compute recipe hash (defaults to `./image.dcf`). |
| `draw render [image.dcf] [build flags] [--no-context-hash]` | Print the compiled Containerfile (for `oci`) or cloud-init provisioning script (for VM targets; defaults to `./image.dcf`). |
| `draw build [image.dcf] [build flags] [--json]` | Build an OCI (single or multi-arch) or golden VM image (defaults to `./image.dcf`), emit `output_dcf`, write the SPDX 2.3 SBOM, and optionally sign and push. A build that cannot produce the image exits non-zero and writes no image file or `output_dcf`. |
| `draw bake [bake.dcf] [--target NAME] [build flags] [--json]` | Build multiple recipes in dependency-ordered parallel waves (`--target` is repeatable) with live wave/target progress. |
| `draw sign [image.dcf] [--key PATH] [--push] [--no-tls-verify]` | Sign the built image's content digest, its SPDX SBOM and DSSE SLSA v1.0 provenance with Ed25519 (defaults to `./image.dcf`). Fails when the image has no resolvable digest (build it first; with `--push`, push it first). |
| `draw verify <sig.json\|slsa.intoto.json\|registry/repo:tag> --pub KEY_OR_B64 [--provenance] [--skip-sbom] [--no-tls-verify]` | Verify a signature or DSSE SLSA v1.0 provenance against a trusted key (`--pub`, or `$DRAW_PUB_KEY`) and the signed SBOM. See [what is signed, and how it is verified](oci-images.md#what-is-signed-and-how-it-is-verified). |
| `draw sbom [image.dcf] [-o\|--out FILE] [--push] [--no-tls-verify] [--no-inspect] [--deny-pkg P] [--max-components N] [--require-packages]` | Write a CycloneDX 1.5 SBOM and apply the recipe's `sbom` gate plus the given rules (`--deny-pkg` is repeatable; defaults to `./image.dcf`). |
| `draw watch [image.dcf] [--interval MS] [build flags] [--once]` | Poll recipe & context hashes and rebuild automatically on change (defaults to `./image.dcf`). |
| `draw inspect [image.dcf] [build flags] [--json]` | Show target, primary tag, recipe/context hashes, resolved `Output DCF:`, and OCI cache HIT/MISS status for the given build flags (`--arg`, `--platform`, `--cache-from`, ...; defaults to `./image.dcf`). |
| `draw history [--limit N] [--json]` | Show past builds recorded in `.draw/history.log` as an aligned table (or JSON array). |
| `draw prune [--keep 20] [--images]` | Remove stale `.draw` scratch files, keep the newest history entries, and with `--images` prune dangling draw-built images (`label=draw.managed=true`). |
| `draw schemas` | Reinstall `~/.draw/schemas` and register `$draw` in `~/.config/dcf/prefixes.dcf`. |
| `draw completions <bash\|zsh\|fish>` | Print a shell tab-completion script (`bash`, `zsh`, or `fish`). |
| `draw version` (`-V`, `--version`) | Print the version. |
| `draw self-update [VERSION] [--check] [--force]` | Upgrade to the latest release (or `VERSION`), verified against its signed `SHA256SUMS.txt` (`SHA256SUMS.txt.minisig`). |

## Build Flags

- `--platform P` — Target platform(s), e.g. `linux/amd64,linux/arm64` (repeatable). Part of the cache key.
- `--cache-from REF` / `--cache-to REF` — Remote registry cache sources & destinations (repeatable). Part of the cache key.
- `--sign` / `--key PATH` — Automatically generate/load an Ed25519 signing key and write `.draw/<name>.sig.json`.
- `--builder ssh://USER@HOST` — Run the OCI build on a remote host over SSH (only the files the context hash covers are sent).
- `--arg key=val` — Override a build arg (repeatable). Part of the cache key.
- `--secret id=NAME,src=PATH` — Mount a BuildKit build secret (repeatable).
- `--push` — Push the built OCI image or multi-arch manifest list to its registry and capture its immutable `IMAGE_DIGEST`.
- `--no-cache` — Bypass content-addressed and builder layer caches.
- `--no-tls-verify` — Skip TLS certificate verification when pushing OCI images or attachments.
- `--timeout SECS` — Override the OCI build timeout (default `600` seconds).
- `--verbose` (`-v`) — Stream builder stdout/stderr live instead of buffering.
- `--emit-dcf PATH` — Override the recipe's `output_dcf` destination.
- `--dry-run` — Validate and compute hashes without executing the build backend. Nothing is built and nothing is written: no image, no `qemu-img`, no `.qcow2`, no cloud builder VM, no Spaces upload or DigitalOcean import, no `output_dcf`, no SBOM, no signature and no history entry, so the handoff file of a real build is never overwritten. The output DCF a build would write (with `ARTIFACT_ID = "dry-run-..."`) is printed to stdout instead; pass `--emit-dcf PATH` to write it to `PATH`. `draw bake --dry-run` does the same for every target.
- `--allow-unenforced-policy` — Build even when the recipe's `verify` checks or `sbom` policy cannot be enforced (a platform image this host cannot run, `ssh://` builders, docker buildx multi-arch, an incomplete package scan); prints a `warning:` instead of failing.

## Cloud Credentials

VM targets read cloud credentials from the environment only; draw never takes them as flags, never passes them to `qemu-img` / `qemu-system-x86_64` / the ISO tool, and never prints them.

| Target | Environment |
| --- | --- |
| `aws_ami` | `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, optional `AWS_SESSION_TOKEN` |
| `gcp_image` | `GCP_ACCESS_TOKEN` |
| `do_image` | `DIGITALOCEAN_TOKEN`, `SPACES_ACCESS_KEY_ID`, `SPACES_SECRET_ACCESS_KEY` |
