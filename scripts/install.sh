#!/usr/bin/env bash
set -euo pipefail

REPO="17robots/draw"
BIN_DIR="${DRAW_INSTALL_DIR:-$HOME/.local/bin}"
VERSION="${DRAW_VERSION:-latest}"

OS="$(uname -s)"
ARCH="$(uname -m)"
case "$OS-$ARCH" in
  Linux-x86_64)  LABEL="linux-x86_64" ;;
  Linux-aarch64|Linux-arm64) LABEL="linux-aarch64" ;;
  Darwin-arm64)  LABEL="macos-aarch64" ;;
  *) echo "Unsupported platform: $OS-$ARCH" >&2; exit 1 ;;
esac

if [ "$VERSION" = "latest" ]; then
  TAG="$(curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" | sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -n1)"
else
  TAG="v${VERSION#v}"
fi
VER="${TAG#v}"
URL="https://github.com/$REPO/releases/download/$TAG/draw-$VER-$LABEL.tar.gz"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
echo "Downloading draw $TAG ($LABEL)..."
curl -fsSL "$URL" -o "$TMP/draw.tar.gz"
tar -xzf "$TMP/draw.tar.gz" -C "$TMP"
mkdir -p "$BIN_DIR"
install -m 755 "$TMP/draw-$VER-$LABEL/bin/draw" "$BIN_DIR/draw"
echo "Installed draw $TAG -> $BIN_DIR/draw"
"$BIN_DIR/draw" version
