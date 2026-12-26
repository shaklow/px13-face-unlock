#!/usr/bin/env bash
# Build the Arch Linux ARM packages for this repo into dist/.
# Run as a non-root user (makepkg refuses to run as root).
#
# Inputs:
#   dist/v4l2loopback-<kernel release>.ko  already built module
#   $ERHAI_KREL (or first argument)        kernel release, default uname -r
# Outputs:
#   dist/gaze-bridge, dist/gaze-overlay (raw binaries)
#   dist/*.pkg.tar.zst                  four packages
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="${DIST:-$ROOT/dist}"
KREL="${1:-${ERHAI_KREL:-$(uname -r)}}"
CI_PKGREL="${CI_PKGREL:-1}"
case "$CI_PKGREL" in (*[!0-9]*|'') echo "Error: CI_PKGREL must be numeric (got '$CI_PKGREL')" >&2; exit 1 ;; esac
SRC_NAME="px13-face-unlock-0.1.0"
SRC_TAR="$SRC_NAME.tar.gz"
TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT/target-packages}"

if [ "$(id -u)" -eq 0 ]; then
  echo "Error: build.sh must run as a regular user; makepkg refuses root." >&2
  exit 1
fi
command -v makepkg >/dev/null || { echo "Error: makepkg not found (install pacman/base-devel)." >&2; exit 1; }
mkdir -p "$DIST" "$TARGET_DIR"
export CARGO_TARGET_DIR="$TARGET_DIR"
export ERHAI_KREL="$KREL"
export CI_PKGREL
export DIST

create_source_tar() {
  local pkg tmp
  tmp="$(mktemp)"
  tar -C "$ROOT" \
    --exclude='./.git' --exclude='./dist' --exclude='./target*' \
    --exclude='./packaging/*/src' --exclude='./packaging/*/pkg' \
    --exclude='./packaging/*/*.tar.gz' --exclude='./packaging/*/*.ko' \
    --exclude='./packaging/*/*.pkg.tar.zst' \
    --transform="s|^\.|$SRC_NAME|" \
    -czf "$tmp" .
  for pkg in gaze-bridge gaze-overlay pad2pro-face-unlock; do
    cp -f "$tmp" "$ROOT/packaging/$pkg/$SRC_TAR"
  done
  rm -f "$tmp"
}

build_pkg() {
  local dir="$1"
  local pkgdir="$ROOT/packaging/$dir"
  echo "==> Packaging $dir"
  (
    cd "$pkgdir"
    rm -rf src pkg
    makepkg --force --noconfirm --nodeps --cleanbuild --clean
    shopt -s nullglob
    pkgs=( *.pkg.tar.zst *.pkg.tar.xz )
    [ "${#pkgs[@]}" -gt 0 ] || { echo "Error: makepkg produced no package in $pkgdir" >&2; exit 1; }
    mv -f -- "${pkgs[@]}" "$DIST/"
  )
}

cleanup_sources() {
  local pkg
  for pkg in gaze-bridge gaze-overlay pad2pro-face-unlock; do
    rm -f "$ROOT/packaging/$pkg/$SRC_TAR"
  done
  rm -f "$ROOT/packaging/v4l2loopback-erhai-testing/v4l2loopback-$KREL.ko"
}
trap cleanup_sources EXIT

KO="$DIST/v4l2loopback-$KREL.ko"
[ -f "$KO" ] || {
  echo "Error: $KO is missing; build the v4l2loopback module first." >&2
  exit 1
}
cp -f "$KO" "$ROOT/packaging/v4l2loopback-erhai-testing/v4l2loopback-$KREL.ko"

create_source_tar
build_pkg gaze-bridge
build_pkg gaze-overlay
build_pkg pad2pro-face-unlock
build_pkg v4l2loopback-erhai-testing

cp -f "$TARGET_DIR/release/gaze-bridge" "$DIST/gaze-bridge"
cp -f "$TARGET_DIR/release/gaze-overlay" "$DIST/gaze-overlay"
echo "==> Packages in $DIST:"
ls -lh "$DIST"/*.pkg.tar.*
