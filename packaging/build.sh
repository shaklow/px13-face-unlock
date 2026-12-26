#!/usr/bin/env bash
# Build the Arch Linux ARM packages for this repo into dist/.
# Run as a non-root user (makepkg refuses to run as root).
#
# Inputs:
#   dist/v4l2loopback-<kernel release>.ko  one or more prebuilt modules
#   CI_PKGREL                              numeric pkgrel suffix (CI run number)
# Outputs:
#   dist/gaze-bridge, dist/gaze-overlay (raw binaries)
#   dist/*.pkg.tar.*                    app and per-kernel module packages
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="${DIST:-$ROOT/dist}"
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
export CI_PKGREL
export DIST

create_source_tar() {
  local pkg tmp
  tmp="$(mktemp)"
  tar -C "$ROOT" \
    --exclude='./.git' --exclude='./dist' --exclude='./target*' \
    --exclude='./packaging/*/src' --exclude='./packaging/*/pkg' \
    --exclude='./packaging/*/*.tar.gz' --exclude='./packaging/*/*.ko' \
    --exclude='./packaging/*/*.pkg.tar.*' \
    --transform="s|^\.|$SRC_NAME|" \
    -czf "$tmp" .
  for pkg in gaze-bridge gaze-overlay pad2pro-face-unlock; do
    cp -f "$tmp" "$ROOT/packaging/$pkg/$SRC_TAR"
  done
  rm -f "$tmp"
}

collect_pkg() {
  local pkgdir="$1"
  shopt -s nullglob
  local pkgs=( *.pkg.tar.zst *.pkg.tar.xz )
  [ "${#pkgs[@]}" -gt 0 ] || { echo "Error: makepkg produced no package in $pkgdir" >&2; exit 1; }
  mv -f -- "${pkgs[@]}" "$DIST/"
}

build_pkg() {
  local dir="$1"
  local pkgdir="$ROOT/packaging/$dir"
  echo "==> Packaging $dir"
  (
    cd "$pkgdir"
    rm -rf src pkg
    makepkg --force --noconfirm --nodeps --cleanbuild --clean
    collect_pkg "$pkgdir"
  )
}

build_module_pkg() {
  local ko="$1"
  local krel pkgname dep pkgdir="$ROOT/packaging/v4l2loopback-erhai"
  krel="$(basename "$ko" .ko)"
  krel="${krel#v4l2loopback-}"
  case "$krel" in
    *erhai-testing*) pkgname=v4l2loopback-erhai-testing; dep=linux-erhai-testing ;;
    *erhai-lts*) pkgname=v4l2loopback-erhai-lts; dep=linux-erhai-lts ;;
    *) pkgname=v4l2loopback-erhai; dep=linux-erhai ;;
  esac
  echo "==> Packaging $pkgname ($krel)"
  cp -f "$ko" "$pkgdir/v4l2loopback-$krel.ko"
  (
    cd "$pkgdir"
    rm -rf src pkg
    MODULE_PKGNAME="$pkgname" MODULE_KERNEL_DEP="$dep" ERHAI_KREL="$krel" \
      makepkg --force --noconfirm --nodeps --cleanbuild --clean
    collect_pkg "$pkgdir"
  )
  rm -f "$pkgdir/v4l2loopback-$krel.ko"
}

cleanup_sources() {
  local pkg
  for pkg in gaze-bridge gaze-overlay pad2pro-face-unlock; do
    rm -f "$ROOT/packaging/$pkg/$SRC_TAR"
  done
  rm -f "$ROOT/packaging/v4l2loopback-erhai"/v4l2loopback-*.ko
}
trap cleanup_sources EXIT

shopt -s nullglob
modules=( "$DIST"/v4l2loopback-*.ko )
[ "${#modules[@]}" -gt 0 ] || {
  echo "Error: no dist/v4l2loopback-*.ko modules; build the v4l2loopback modules first." >&2
  exit 1
}

create_source_tar
build_pkg gaze-bridge
build_pkg gaze-overlay
build_pkg pad2pro-face-unlock
for ko in "${modules[@]}"; do
  build_module_pkg "$ko"
done

cp -f "$TARGET_DIR/release/gaze-bridge" "$DIST/gaze-bridge"
cp -f "$TARGET_DIR/release/gaze-overlay" "$DIST/gaze-overlay"
echo "==> Packages in $DIST:"
ls -lh "$DIST"/*.pkg.tar.*
