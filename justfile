set shell := ["bash", "-euo", "pipefail", "-c"]
dyn := env('DYN', 'mise exec -- dyn')
dcf := env('DCF', 'mise exec -- dcf')

# Fetch dependencies
deps:
    {{dyn}} get

# Validate all DCF schemas and example recipes
schemas:
    {{dcf}} schema schemas/stage.schema.dcf
    {{dcf}} schema schemas/provisioner.schema.dcf
    {{dcf}} schema schemas/recipe.schema.dcf
    {{dcf}} schema schemas/bake.schema.dcf
    {{dcf}} check examples/oci_app.dcf
    {{dcf}} check examples/aws_worker_ami.dcf
    {{dcf}} check examples/gcp_worker_image.dcf

# Typecheck and vet all Dyn packages
check:
    {{dyn}} check .
    {{dyn}} vet .

# Run Dyn unit tests (plain, sanitized, race-checked) and the fuzz targets
test: schemas
    {{dyn}} test core
    {{dyn}} test core --check-memory
    {{dyn}} test core --race
    {{dyn}} fuzz core --iterations 2000 --check-memory

# Build debug binary
build:
    mkdir -p build
    {{dyn}} build . --output build/draw

# Build optimized release binary
release:
    mkdir -p build
    {{dyn}} build . --release --output build/draw

# Install release binary & DCF schemas for dcf lsp into ~/.local/bin and ~/.draw/schemas
install: release
    mkdir -p ~/.local/bin
    install -m 755 build/draw ~/.local/bin/draw
    ~/.local/bin/draw schemas

# Format all Dyn sources
fmt:
    {{dyn}} fmt main.dyn
    {{dyn}} fmt core
    {{dyn}} fmt cli

# Build the static documentation site into build/site
site:
    mkdir -p build
    {{dyn}} build site --release --output build/draw-site
    ./build/draw-site . build/site

# Run the smoke suite (scripts/smoke.sh) against a release build
smoke: release
    ./scripts/smoke.sh ./build/draw

# Run full verification suite (schemas, unit tests, fuzz, smoke suite, docs site)
verify: check test smoke
    bash deps/kit/scripts/self_update_e2e.sh ./build/draw
    mise exec -- python3 tests/site.py
