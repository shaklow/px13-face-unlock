#!/usr/bin/env bash
# Face unlock for the OnePlus Pad 2 Pro (Erhai / Denial / Arch Linux ARM)
# with Gaze: braun's front camera is relayed through v4l2loopback.
# Run as a regular user; requests sudo when required.
#   bash install.sh [--no-overlay] [--from DIR] [--packaged]
#   bash install.sh uninstall
# --packaged is used by pad2pro-face-setup after installing the Arch packages.
#
# Installs the v4l2loopback module and bridge, points Gaze at the loopback
# node (RGB only, no IR camera on this tablet), adds face auth to the
# Noctalia lock screen and TTY login (sudo and polkit come with the gaze
# package) and installs the Face ID-style overlay. Idempotent.
[ -n "${BASH_VERSION:-}" ] || exec bash "$0" "$@"
set -Eeuo pipefail
trap 'echo "Error: install.sh failed at line $LINENO (exit $?)" >&2' ERR

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RELEASE_TAG="${RELEASE_TAG:-ci-latest}"
RELEASE_URL="https://github.com/shaklow/px13-face-unlock/releases/download/$RELEASE_TAG"
DIST_DIR="${DIST_DIR:-}"
KREL="$(uname -r)"
VIDEO_NR=42
CAMERA_DEVICE="/dev/video$VIDEO_NR"
BRIDGE_BIN=/usr/libexec/gaze-bridge
BRIDGE_UNIT=/etc/systemd/system/gaze-bridge.service
MODPROBE_CONF=/etc/modprobe.d/gaze-v4l2loopback.conf
MODULES_LOAD_CONF=/etc/modules-load.d/gaze-v4l2loopback.conf
UDEV_RULE=/etc/udev/rules.d/71-gaze-rgb.rules
MODULE_DEST="/usr/lib/modules/$KREL/extra/v4l2loopback.ko"
GAZE_CONFIG=/etc/gaze/config.toml
CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
NOCTALIA_CONFIG="$CONFIG_HOME/noctalia/config.toml"
OVERLAY_BIN="$HOME/.local/bin/gaze-overlay"
OVERLAY_UNIT="$CONFIG_HOME/systemd/user/gaze-overlay.service"
# Same lines gaze's package puts into sudo and polkit-1, inserted after pam_nologin.
PAM_FAILLOCK='-auth       requisite     pam_faillock.so preauth'
PAM_GAZE='auth        sufficient    pam_gaze.so'

ACTION=install OVERLAY=1 CHANGED=0 PACKAGED=0
while [ $# -gt 0 ]; do
  case "$1" in
    uninstall) ACTION=uninstall ;;
    --no-overlay) OVERLAY=0 ;;
    --packaged) PACKAGED=1 ;;
    --from) shift; DIST_DIR="${1:-}"; [ -n "$DIST_DIR" ] || { echo "--from needs a directory" >&2; exit 2; } ;;
    --from=*) DIST_DIR="${1#--from=}" ;;
    -h|--help) echo "usage: bash install.sh [--no-overlay] [--from DIR] [--packaged] | uninstall"; exit 0 ;;
    *) echo "usage: bash install.sh [--no-overlay] [--from DIR] [--packaged] | uninstall" >&2; exit 2 ;;
  esac
  shift
done
if [ "$(id -u)" -eq 0 ]; then
  echo "Error: run as your regular user (the overlay and Noctalia config are per user)." >&2
  exit 1
fi

# Prints FILE with KEY = VALUE in [SECTION]: replaces the key's first
# uncommented assignment there, else adds it below the section header, else
# appends the section. Reads the file twice (first pass: does the key exist?).
# shellcheck disable=SC2016
TOML_SET='
  BEGIN { keyre = "^[[:space:]]*" key "[[:space:]]*=" }
  FNR == 1 { pass++ }
  /^[[:space:]]*\[/ { insec = ($0 ~ "^[[:space:]]*\\[" sec "\\]") }
  pass == 1 { if (insec) { seen = 1; if ($0 ~ keyre) has = 1 }; next }
  insec && !done && $0 ~ keyre { print key " = " val; done = 1; next }
  { print }
  insec && !done && !has && /^[[:space:]]*\[/ { print key " = " val; done = 1 }
  END { if (!seen) printf "%s[%s]\n%s = %s\n", (NR ? "\n" : ""), sec, key, val }'

# toml_set FILE SECTION KEY VALUE [sudo] -- sets CHANGED=1 if the file changed.
toml_set() {
  local file=$1 sec=$2 key=$3 val=$4 run=${5:-} tmp
  tmp="$(mktemp)"
  $run awk -v sec="$sec" -v key="$key" -v val="$val" "$TOML_SET" "$file" "$file" > "$tmp"
  if ! $run cmp -s "$tmp" "$file"; then
    $run cp "$tmp" "$file"
    CHANGED=1
  fi
  rm -f "$tmp"
}

toml_get() {  # FILE SECTION KEY -- prints the raw value
  sudo awk -v sec="$2" -v key="$3" '
    /^[[:space:]]*\[/ { insec = ($0 ~ "^[[:space:]]*\\[" sec "\\]") }
    insec && $0 ~ "^[[:space:]]*" key "[[:space:]]*=" { sub(/^[^=]*=[[:space:]]*/, ""); print; exit }' "$1"
}

# fetch_artifact NAME DEST -- copies from the local build directory or
# downloads the rolling CI release asset.
fetch_artifact() {
  local name=$1 dest=$2
  if [ -n "$DIST_DIR" ] && [ -f "$DIST_DIR/$name" ]; then
    cp "$DIST_DIR/$name" "$dest"
  elif [ -f "$REPO/dist/$name" ]; then
    cp "$REPO/dist/$name" "$dest"
  elif [ -f "$REPO/$name" ]; then
    cp "$REPO/$name" "$dest"
  else
    curl -fsSL "$RELEASE_URL/$name" -o "$dest" || {
      echo "Error: cannot download $RELEASE_URL/$name" >&2
      echo "       Run the 'Build ARM64 artifacts' workflow or pass --from DIR." >&2
      exit 1
    }
  fi
}

pam_add() {
  local file=$1
  if grep -q 'pam_gaze\.so' "$file"; then
    echo "    $file: already has pam_gaze"
    return
  fi
  grep -qE '^auth[[:space:]]+requisite[[:space:]]+pam_nologin\.so' "$file" ||
    { echo "Error: no 'auth requisite pam_nologin.so' line in $file to insert after" >&2; exit 1; }
  sudo sed -i -E "/^auth[[:space:]]+requisite[[:space:]]+pam_nologin\.so/a $PAM_FAILLOCK\n$PAM_GAZE" "$file"
  echo "    $file: added pam_gaze (sufficient, before the password)"
}

pam_remove() {
  local file=$1
  [ -f "$file" ] && grep -q 'pam_gaze\.so' "$file" || return 0
  sudo sed -i -E -e '/^auth[[:space:]]+sufficient[[:space:]]+pam_gaze\.so/d' \
    -e '/^-auth[[:space:]]+requisite[[:space:]]+pam_faillock\.so[[:space:]]+preauth/d' "$file"
  echo "    $file: removed pam_gaze"
}

if [ "$ACTION" = uninstall ]; then
  if [ "$PACKAGED" = 0 ]; then
    echo "==> Removing the bridge, module and udev rule (requires sudo)"
    sudo systemctl disable --now gaze-bridge 2>/dev/null || true
    sudo rm -f "$BRIDGE_UNIT" "$BRIDGE_BIN" "$UDEV_RULE" "$MODPROBE_CONF" "$MODULES_LOAD_CONF"
    sudo systemctl daemon-reload 2>/dev/null || true
    sudo udevadm control --reload-rules 2>/dev/null || true
    if [ -e "$MODULE_DEST" ] || [ -e "$MODULE_DEST.zst" ]; then
      sudo rm -f "$MODULE_DEST" "$MODULE_DEST.zst"
      sudo depmod -a "$KREL" 2>/dev/null || true
    fi
  else
    echo "==> Stopping the bridge (packages stay installed)"
    sudo systemctl disable --now gaze-bridge 2>/dev/null || true
  fi
  sudo modprobe -r v4l2loopback 2>/dev/null || true

  echo "==> Removing face auth from the lock screen and TTY login (requires sudo)"
  pam_remove /etc/pam.d/login
  if [ -f "$NOCTALIA_CONFIG" ]; then
    CHANGED=0
    toml_set "$NOCTALIA_CONFIG" lockscreen allow_empty_password false
    echo "    $NOCTALIA_CONFIG: allow_empty_password = false"
  fi

  echo "==> Removing the overlay"
  systemctl --user disable --now gaze-overlay 2>/dev/null || true
  if [ "$PACKAGED" = 0 ]; then
    rm -f "$OVERLAY_BIN" "$OVERLAY_UNIT"
  fi
  systemctl --user daemon-reload 2>/dev/null || true

  echo
  echo "==> Done. Gaze itself is still installed (sudo/polkit face auth, enrolled faces)."
  if [ "$PACKAGED" = 1 ]; then
    echo "    Remove the packages with:"
    echo "      sudo pacman -Rns pad2pro-face-unlock v4l2loopback-erhai v4l2loopback-erhai-lts v4l2loopback-erhai-testing gaze-bridge gaze-overlay"
  else
    echo "    Remove it with: sudo pacman -Rns gaze   (also cleans sudo and polkit-1)"
  fi
  exit 0
fi

echo "==> 0/6 Checks"
[ "$(uname -m)" = aarch64 ] || { echo "Error: this fork targets the OnePlus Pad 2 Pro (aarch64)." >&2; exit 1; }
command -v gaze >/dev/null || {
  echo "Error: gaze is not installed. Install it first: sudo pacman -S gaze" >&2
  exit 1
}
command -v braun >/dev/null && [ -S /run/dbus/system_bus_socket ] || {
  echo "Error: braun (the Denial camera service) is not installed." >&2
  exit 1
}
systemctl is-active --quiet braun.service || sudo systemctl start braun.service
[ -f "$GAZE_CONFIG" ] || { echo "Error: $GAZE_CONFIG is missing; reinstall the gaze package." >&2; exit 1; }
echo "    gaze $(gaze --version 2>/dev/null | awk '{print $2}'), kernel $KREL"

echo "==> 1/6 v4l2loopback module and bridge (requires sudo)"
if [ "$PACKAGED" = 0 ] && [ ! -e "$MODULE_DEST" ] && [ ! -e "$MODULE_DEST.zst" ]; then
  TMP="$(mktemp --suffix=.ko)"
  fetch_artifact "v4l2loopback-$KREL.ko" "$TMP"
  if command -v modinfo >/dev/null; then
    VM="$(modinfo -F vermagic "$TMP" 2>/dev/null | awk '{print $1}')" || VM=""
    [ "$VM" = "$KREL" ] || {
      echo "Error: artifact v4l2loopback-$KREL.ko has vermagic '${VM:-unknown}', not '$KREL'." >&2
      echo "       Re-run the CI workflow (it builds against the latest erhai-testing headers)." >&2
      exit 1
    }
  fi
  sudo install -Dm644 "$TMP" "$MODULE_DEST"
  rm -f "$TMP"
  sudo depmod -a "$KREL"
  echo "    installed $MODULE_DEST"
elif [ "$PACKAGED" = 0 ]; then
  echo "    module already installed at $MODULE_DEST"
fi
if [ "$PACKAGED" = 1 ]; then
  [ -e "$MODULE_DEST" ] || [ -e "$MODULE_DEST.zst" ] || {
    case "$KREL" in
      *erhai-testing*) MODULE_PKG=v4l2loopback-erhai-testing ;;
      *erhai-lts*) MODULE_PKG=v4l2loopback-erhai-lts ;;
      *) MODULE_PKG=v4l2loopback-erhai ;;
    esac
    echo "Error: no v4l2loopback module for kernel $KREL ($MODULE_DEST missing)." >&2
    echo "       Install the matching package: sudo pacman -S $MODULE_PKG" >&2
    exit 1
  }
  [ -x "$BRIDGE_BIN" ] || {
    echo "Error: gaze-bridge package is not installed ($BRIDGE_BIN missing)." >&2
    exit 1
  }
  [ -f "$MODPROBE_CONF" ] && [ -f "$MODULES_LOAD_CONF" ] || {
    echo "Error: packaged module config $MODPROBE_CONF / $MODULES_LOAD_CONF is missing." >&2
    exit 1
  }
  echo "    using packaged module and bridge"
  sudo depmod -a "$KREL" 2>/dev/null || true
else
  printf '%s\n' "options v4l2loopback video_nr=$VIDEO_NR card_label=\"gaze-rgb\"" |
    sudo install -Dm644 /dev/stdin "$MODPROBE_CONF"
  printf '%s\n' v4l2loopback |
    sudo install -Dm644 /dev/stdin "$MODULES_LOAD_CONF"
fi
if [ -e /sys/module/v4l2loopback ] &&
   [ "$(cat /sys/module/v4l2loopback/parameters/video_nr 2>/dev/null || true)" != "$VIDEO_NR" ]; then
  sudo modprobe -r v4l2loopback 2>/dev/null || true
fi
if [ ! -e /sys/module/v4l2loopback ]; then
  sudo modprobe v4l2loopback
fi
for _ in $(seq 1 20); do [ -e "$CAMERA_DEVICE" ] && break; sleep 0.1; done
sudo udevadm settle 2>/dev/null || true
[ -e "$CAMERA_DEVICE" ] || {
  echo "Error: $CAMERA_DEVICE did not appear after loading v4l2loopback." >&2
  echo "       Check: sudo dmesg | tail; sudo modinfo v4l2loopback" >&2
  exit 1
}
NODE_NAME="$(cat "/sys/class/video4linux/video$VIDEO_NR/name" 2>/dev/null || true)"
[ "$NODE_NAME" = "gaze-rgb" ] || {
  echo "Error: $CAMERA_DEVICE is not the gaze-rgb v4l2loopback node (name: ${NODE_NAME:-missing})." >&2
  exit 1
}
if [ "$PACKAGED" = 1 ]; then
  [ -f "$UDEV_RULE" ] || {
    echo "Error: packaged udev rule $UDEV_RULE is missing." >&2
    exit 1
  }
else
  cat <<EOF | sudo install -Dm644 /dev/stdin "$UDEV_RULE"
# Gaze's RGB loopback node: root:video 0660 without the seat uaccess ACL.
KERNEL=="video$VIDEO_NR", SUBSYSTEM=="video4linux", TAG-="uaccess", OWNER="root", GROUP="video", MODE="0660"
EOF
fi
sudo udevadm control --reload-rules 2>/dev/null || true
sudo udevadm trigger --action=change --sysname-match="video$VIDEO_NR" 2>/dev/null || true
sudo udevadm settle 2>/dev/null || true
sudo chown root:video "$CAMERA_DEVICE"
sudo chmod 0660 "$CAMERA_DEVICE"
sudo setfacl -b "$CAMERA_DEVICE" 2>/dev/null || true

if [ "$PACKAGED" = 0 ]; then
  TMP="$(mktemp)"
  fetch_artifact gaze-bridge "$TMP"
  sudo install -Dm755 "$TMP" "$BRIDGE_BIN"
  rm -f "$TMP"
  cat <<EOF | sudo install -Dm644 /dev/stdin "$BRIDGE_UNIT"
[Unit]
Description=Braun camera to V4L2 loopback bridge for Gaze
After=dbus.service braun.service systemd-udevd.service
Wants=braun.service

[Service]
ExecStartPre=-/usr/bin/depmod -a
ExecStartPre=-/usr/bin/modprobe v4l2loopback
ExecStart=$BRIDGE_BIN --device $CAMERA_DEVICE
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
else
  [ -f /usr/lib/systemd/system/gaze-bridge.service ] || {
    echo "Error: packaged gaze-bridge.service is missing." >&2
    exit 1
  }
fi
sudo systemctl daemon-reload
sudo systemctl enable gaze-bridge >/dev/null
sudo systemctl restart gaze-bridge
sleep 1
if ! systemctl is-active --quiet gaze-bridge; then
  echo "    WARNING: gaze-bridge is not running:"
  sudo journalctl -u gaze-bridge -n 10 --no-pager || true
fi
echo "    gaze-bridge $(systemctl is-active gaze-bridge 2>/dev/null || true), $CAMERA_DEVICE ready"

echo "==> 2/6 Gaze daemon and configuration"
# Update the config before starting gazed: with encrypt_templates = true and
# no TPM, gazed refuses to start.
sudo systemctl enable gazed >/dev/null
CHANGED=0
OLD_LEVEL="$(toml_get "$GAZE_CONFIG" security level)"
# braun renders the front camera through the v4l2loopback node. There is no
# IR camera: RGB only, with Gaze's liveness model as anti-spoofing.
toml_set "$GAZE_CONFIG" cameras rgb "\"$CAMERA_DEVICE\"" sudo
toml_set "$GAZE_CONFIG" cameras ir '""' sudo
toml_set "$GAZE_CONFIG" cameras allow_nonphysical_rgb true sudo
# braun's auto exposure starts dark; let those frames through until it settles.
toml_set "$GAZE_CONFIG" cameras dark_luma_threshold 0 sudo
toml_set "$GAZE_CONFIG" cameras emitter_enabled false sudo
toml_set "$GAZE_CONFIG" cameras auto_rotate false sudo
toml_set "$GAZE_CONFIG" security level '"high"' sudo
toml_set "$GAZE_CONFIG" inference execution_provider '"cpu"' sudo
toml_set "$GAZE_CONFIG" inference device '"cpu"' sudo
# No TPM on this tablet: encrypt_templates = true makes gazed fail closed.
toml_set "$GAZE_CONFIG" storage encrypt_templates false sudo
toml_set "$GAZE_CONFIG" auth abort_if_lid_closed false sudo
sudo systemctl restart gazed
if [ "$CHANGED" = 1 ]; then
  echo "    Updated $GAZE_CONFIG, restarted gazed"
else
  echo "    $GAZE_CONFIG already set, restarted gazed"
fi
FACES="$(gaze list-faces 2>/dev/null || true)"
if [ -n "$OLD_LEVEL" ] && [ "$OLD_LEVEL" != '"high"' ] && grep -q '•' <<< "$FACES"; then
  echo "    WARNING: level changed from $OLD_LEVEL to \"high\"; templates are tied to the"
  echo "    recognizer model, so re-enroll: gaze remove-face <name> && gaze add-face <name>"
fi

echo "==> 3/6 TTY login and lock screen PAM (requires sudo)"
# Noctalia's lock screen authenticates against the hard-coded PAM service "login".
pam_add /etc/pam.d/login
for svc in sudo polkit-1; do
  grep -qs 'pam_gaze\.so' "/etc/pam.d/$svc" ||
    echo "    Note: /etc/pam.d/$svc has no pam_gaze (opted out?); no face auth there"
done

echo "==> 4/6 Noctalia lock screen"
if command -v noctalia >/dev/null; then
  mkdir -p "$(dirname "$NOCTALIA_CONFIG")"
  touch "$NOCTALIA_CONFIG"
  # PAM only runs after the password box is submitted; Enter on an empty box starts the face check.
  toml_set "$NOCTALIA_CONFIG" lockscreen allow_empty_password true
  echo "    $NOCTALIA_CONFIG: allow_empty_password = true"
else
  echo "    (skipped: noctalia not installed)"
fi

echo "==> 5/6 Face ID-style overlay"
if [ "$OVERLAY" = 0 ]; then
  echo "    (skipped: --no-overlay)"
else
  if [ "$PACKAGED" = 1 ]; then
    command -v gaze-overlay >/dev/null || {
      echo "Error: gaze-overlay package is not installed." >&2
      exit 1
    }
  else
    MISSING_PKGS="$(pacman -T gtk4 gtk4-layer-shell 2>/dev/null || true)"
    if [ -n "$MISSING_PKGS" ]; then
      # shellcheck disable=SC2086
      sudo pacman -S --needed --noconfirm $MISSING_PKGS
    fi
    TMP="$(mktemp)"
    fetch_artifact gaze-overlay "$TMP"
    install -Dm755 "$TMP" "$OVERLAY_BIN"
    rm -f "$TMP"
    install -Dm644 "$REPO/gaze-overlay/gaze-overlay.service" "$OVERLAY_UNIT"
  fi
  systemctl --user daemon-reload
  systemctl --user enable gaze-overlay >/dev/null 2>&1 || true
  systemctl --user reset-failed gaze-overlay 2>/dev/null || true
  systemctl --user restart gaze-overlay 2>/dev/null ||
    echo "    (not started: no graphical session; starts with the next login)"
  if [ "$PACKAGED" = 1 ]; then
    echo "    Enabled the packaged gaze-overlay user service"
  else
    echo "    Installed $OVERLAY_BIN and the gaze-overlay user service"
  fi
  # The overlay follows the gazed journal.
  id -nG | grep -qwE 'wheel|systemd-journal|adm' ||
    echo "    WARNING: no journal access; add yourself to systemd-journal and log in again"
fi

echo "==> 6/6 Verify"
gaze doctor 2>&1 | grep -E '^Summary|✗|⚠' | sed 's/^/    /' || true
if gaze list-faces 2>/dev/null | grep -q '•'; then
  echo "==> Done. Test: sudo -k; sudo true"
else
  echo "==> Done. Enroll your face (in a real terminal): gaze add-face default"
fi
