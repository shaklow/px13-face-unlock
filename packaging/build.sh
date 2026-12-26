#!/usr/bin/env bash
# Build the all-in-one pad2pro-face-unlock Arch package into dist/.
# Run as a non-root user (makepkg refuses to run as root).
#
# Inputs:
#   dist/v4l2loopback-<kernel release>.ko  prebuilt modules for each kernel
#   CI_PKGREL                              numeric pkgrel suffix (CI run number)
# Outputs:
#   dist/gaze-bridge, dist/gaze-overlay   raw binaries
#   dist/*.pkg.tar.*                      pad2pro-face-unlock package
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="${DIST:-$ROOT/dist}"
CI_PKGREL="${CI_PKGREL:-1}"
case "$CI_PKGREL" in (*[!0-9]*|'') echo "Error: CI_PKGREL must be numeric (got '$CI_PKGREL')" >&2; exit 1 ;; esac
SRC_NAME="px13-face-unlock-0.1.0"
SRC_TAR="$SRC_NAME.tar.gz"
PKGDIR="$ROOT/packaging/pad2pro-face-unlock"
TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT/target-packages}"

if [ "$(id -u)" -eq 0 ]; then
  echo "Error: build.sh must run as a regular user; makepkg refuses root." >&2
  exit 1
fi
command -v makepkg >/dev/null || { echo "Error: makepkg not found (install pacman/base-devel)." >&2; exit 1; }
mkdir -p "$DIST" "$TARGET_DIR"
export CARGO_TARGET_DIR="$TARGET_DIR"
export CI_PKGREL
export DIST

shopt -s nullglob
modules=( "$DIST"/v4l2loopback-*.ko )
[ "${#modules[@]}" -gt 0 ] || {
  echo "Error: no dist/v4l2loopback-*.ko modules; build the v4l2loopback modules first." >&2
  exit 1
}

cleanup_sources() {
  rm -f "$PKGDIR/$SRC_TAR" "$PKGDIR/v4l2loopback-modules.tar"
}
trap cleanup_sources EXIT

tmp="$(mktemp)"
tar -C "$ROOT" \
  --exclude='./.git' --exclude='./dist' --exclude='./target*' \
  --exclude='./packaging/*/src' --exclude='./packaging/*/pkg' \
  --exclude='./packaging/*/*.tar.gz' --exclude='./packaging/*/*.tar' \
  --exclude='./packaging/*/*.ko' --exclude='./packaging/*/*.pkg.tar.*' \
  --transform="s|^\.|$SRC_NAME|" \
  -czf "$tmp" .
cp -f "$tmp" "$PKGDIR/$SRC_TAR"
rm -f "$tmp"
(cd "$DIST" && tar -cf "$PKGDIR/v4l2loopback-modules.tar" "${modules[@]##*/}")

echo "==> Packaging pad2pro-face-unlock"
(
  cd "$PKGDIR"
  rm -rf src pkg
  makepkg --force --noconfirm --nodeps --cleanbuild --clean
  shopt -s nullglob
  pkgs=( *.pkg.tar.zst *.pkg.tar.xz )
  [ "${#pkgs[@]}" -gt 0 ] || { echo "Error: makepkg produced no package in $PKGDIR" >&2; exit 1; }
  mv -f -- "${pkgs[@]}" "$DIST/"
)

cp -f "$TARGET_DIR/release/gaze-bridge" "$DIST/gaze-bridge"
cp -f "$TARGET_DIR/release/gaze-overlay" "$DIST/gaze-overlay"
echo "==> Packages in $DIST:"
ls -lh "$DIST"/*.pkg.tar.*
