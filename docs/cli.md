# CLI Reference

## Commands

| Command | Description |
| --- | --- |
| `draw init [image.dcf] [--target oci\|aws_ami\|gcp_image\|qemu]` | Scaffold a starter recipe (`//@schema $draw/recipe`). |
| `draw import <Dockerfile> [-o image.dcf] [--name NAME]` | Convert a multi-stage Dockerfile into a typed DCF recipe. |
| `draw validate <image.dcf>` | Validate DCF schemas, stage graph references, and compute recipe hash. |
| `draw render <image.dcf>` | Print the compiled Containerfile (for `oci`) or cloud-init provisioning script (for VM targets). |
| `draw build <image.dcf> [flags]` | Build an OCI or golden VM image, emit `output_dcf`, and write SBOM provenance. |
| `draw watch <image.dcf> [--interval MS] [--push] [--once]` | Poll recipe & context hashes and rebuild automatically on change. |
| `draw inspect <image.dcf>` | Show target, primary tag, recipe/context hashes, resolved `Output DCF:`, and OCI cache HIT/MISS status. |
| `draw history` | Show past builds recorded in `.draw/history.log`. |
| `draw schemas` | Reinstall `~/.draw/schemas` and register `$draw` in `~/.config/dcf/prefixes.dcf`. |

## Build Flags

- `--arg key=val` — Override a build arg (repeatable).
- `--secret id=NAME,src=PATH` — Mount a BuildKit build secret (repeatable).
- `--push` — Push the built OCI image to its registry and capture its immutable `IMAGE_DIGEST`.
- `--no-cache` — Bypass content-addressed and builder layer caches.
- `--emit-dcf PATH` — Override the recipe's `output_dcf` destination.
- `--dry-run` — Validate and compute hashes without executing the build backend.
