# Face unlock for the OnePlus Pad 2 Pro (Erhai / Denial)

Windows Hello-style face unlock on the OnePlus Pad 2 Pro running Arch Linux
ARM (Erhai / Denial, Umbriel + Noctalia) with
[Gaze](https://github.com/GunduLabs/gaze). The front camera is driven by
**braun**, the Denial/Erhai camera service; this repo relays braun's preview
into a `v4l2loopback` device that Gaze can capture. Adds a Face ID-style
overlay that shows while Gaze is scanning.

Adapted from [dmicheel/px13-face-unlock](https://github.com/dmicheel/px13-face-unlock)
(ASUS ProArt PX13): the PX13's USB RGB+IR webcam, niri/greeter integration
and Ryzen AI NPU setup are replaced by this tablet's camera stack.

| Where | How |
|---|---|
| `sudo`, polkit prompts | automatic (confirmation enabled for elevation) |
| Noctalia lock screen | press **Enter** on the empty password box |
| TTY console login | automatic after entering the user name |
| Camera app | keeps working: the bridge yields when braun is busy |

The password keeps working everywhere as fallback (`pam_gaze.so` is
`sufficient`, placed before the normal stack).

## How it works

- **braun** (`org.braun.Camera1`) owns the Qualcomm cameras: it reads raw
  Bayer frames from `qcom-camss` and renders upright BGRA previews.
- **`gaze-bridge`** connects to braun, opens the front camera
  (`smartsens-cs-0010`, 816x612 preview) and writes its BGRA frames into
  `/dev/video42` (a `v4l2loopback` node, `V4L2_PIX_FMT_ABGR32`).
  - It only opens the camera while something has `/dev/video42` open (Gaze
    opens it per authentication attempt), so the sensor is not streaming all
    the time.
  - braun lets the newest client take the camera. If the Denial Camera app
    opens the camera while Gaze is waiting, the bridge closes and waits until
    braun is idle again instead of stealing the camera back.
- **Gaze** (`gaze` package from the Erhai repo, 0.7+) is configured for
  **RGB only** (this tablet has no IR camera):
  - `cameras.rgb = "/dev/video42"`, `cameras.ir = ""`,
  - `cameras.allow_nonphysical_rgb = true` (v4l2loopback is a virtual node;
    Gaze's opt-in for a trusted bridge; the udev rule sets root:video 0660
    and drops the seat's uaccess ACL so no `allow_untrusted_rgb_writers` is
    needed),
  - `security.level = "high"` (ResNet50 + SCRFD-10G, threshold 0.5;
    liveness is Gaze's MiniFASNet model, since there is no IR anti-spoofing),
  - `storage.encrypt_templates = false` (no TPM on this tablet; Gaze fails
    closed with `true`),
  - CPU inference (`execution_provider = "cpu"`, no NPU).
- **PAM** (`/etc/pam.d/login`): `pam_faillock preauth` and `pam_gaze` after
  `pam_nologin`; `sudo` and `polkit-1` are set up by the `gaze` package.
- **Empty-password submit** (`allow_empty_password = true` in
  `~/.config/noctalia/config.toml` `[lockscreen]`): Noctalia's lock screen
  only runs PAM after the password box is submitted, so Enter on an empty box
  starts the face check.
- **Overlay** (`gaze-overlay/`, Rust + GTK4 layer shell): a small HUD that
  follows the `gazed` journal; skipped on the lock screen, click-through.

## Build (GitHub Actions)

The repo is built on GitHub's native arm64 runners (`ubuntu-24.04-arm` in an
Arch Linux ARM container) by `.github/workflows/build.yml`:

- `gaze-bridge` (Rust, aarch64)
- `gaze-overlay` (Rust + GTK4 + gtk4-layer-shell, aarch64)
- `v4l2loopback.ko` built against the main and testing kernel headers:
  `linux-erhai-headers`, `linux-erhai-lts-headers` and
  `linux-erhai-testing-headers`

Every push to `main` and every manual `workflow_dispatch` uploads a workflow
artifact and refreshes the prerelease `ci-latest` with:

- `gaze-bridge`
- `gaze-overlay`
- `v4l2loopback-<kernel release>.ko`
- `SHA256SUMS`

When a kernel updates, the module artifacts are rebuilt with new versions;
re-run the workflow (or wait for the next push) to pick up new headers.

## Install

Prerequisites on the tablet:

- Arch Linux ARM with `braun.service` active (package `braun`)
- `gaze` 0.7+ installed (`sudo pacman -S gaze`)
- `noctalia` (optional; skipped if absent)

### Arch packages (recommended)

Every push to `main` builds six packages with `makepkg` and attaches them to
the `ci-latest` release:

- `pad2pro-face-unlock` — setup helper and meta package (depends on `gaze-bridge`, `gaze-overlay`, `gaze`)
- `gaze-bridge` — relay binary, systemd unit, udev rule, modprobe/modules-load config
- `gaze-overlay` — overlay binary and user service (depends on `gtk4`, `gtk4-layer-shell`)
- kernel modules, one per kernel series:
  - `v4l2loopback-erhai` — for `linux-erhai` (main kernel)
  - `v4l2loopback-erhai-lts` — for `linux-erhai-lts`
  - `v4l2loopback-erhai-testing` — for `linux-erhai-testing` (testing kernel)

Install exactly the module package matching `uname -r`:

```sh
gh release download ci-latest -R shaklow/px13-face-unlock -D dist --clobber
# main kernel (linux-erhai); use v4l2loopback-erhai-lts or -erhai-testing for the others
sudo pacman -U dist/pad2pro-face-unlock-*.pkg.tar.* \
               dist/gaze-bridge-*.pkg.tar.* \
               dist/gaze-overlay-*.pkg.tar.* \
               dist/v4l2loopback-erhai-[0-9]*-*.pkg.tar.*
pad2pro-face-setup               # once, as your regular user (asks for sudo)
gaze add-face default            # enroll; run in a real terminal (TUI)
```

If you previously installed with the raw `install.sh`, run
`bash install.sh uninstall` first (or pass `--overwrite` to `pacman -U`) so
the package files do not conflict with the old copies.

`pad2pro-face-setup` is `install.sh --packaged`: it loads the module, applies
udev permissions, enables `gaze-bridge` and `gazed`, updates
`/etc/gaze/config.toml`, PAM (`/etc/pam.d/login`) and Noctalia's config, and
enables the overlay user service. Remove the packages with
`sudo pacman -Rns pad2pro-face-unlock v4l2loopback-erhai gaze-bridge gaze-overlay`
(run `pad2pro-face-setup uninstall` first to revert PAM/Noctalia settings).

### Raw installer (alternate)

```sh
bash install.sh                  # downloads ci-latest artifacts; --from DIR uses local files
gaze add-face default            # enroll; run in a real terminal (TUI)
```

`install.sh` runs as a regular user (asks for sudo) and is idempotent. Use
`--from dist/` to install artifacts downloaded from the Actions run or
`gh release download ci-latest -R shaklow/px13-face-unlock -D dist`.
`--no-overlay` skips the overlay.

## What it installs

- `/usr/lib/modules/<kernel>/extra/v4l2loopback.ko`, `depmod` index,
  `/etc/modprobe.d/gaze-v4l2loopback.conf`
  (`video_nr=42 card_label="gaze-rgb"`, `exclusive_caps` left off so the node
  can be opened before the first frame), `/etc/modules-load.d/`.
- `/etc/udev/rules.d/71-gaze-rgb.rules`: `video42` is root:video 0660 without
  the `uaccess` ACL.
- `/usr/libexec/gaze-bridge` and `/etc/systemd/system/gaze-bridge.service`
  (root; connects to `org.braun` on the system bus).
- Gaze config updates in `/etc/gaze/config.toml` (see above).
- `pam_gaze` in `/etc/pam.d/login`, `allow_empty_password = true` in the
  Noctalia config.
- `gaze-overlay` in `~/.local/bin` with the user service.

## Verify

```sh
gaze doctor                       # expect 0 errors
systemctl status gaze-bridge      # active; "opened smartsens-cs-0010 ..." in journal when Gaze scans
sudo -k; sudo true                # should pass without a password prompt
journalctl -u gazed -f            # "Face auth requested service=..." per attempt
```

Bridge diagnostics (works without root or the kernel module):

```sh
/usr/libexec/gaze-bridge --probe  # connects to braun, prints 5 frame sizes/luma
```

## Troubleshooting

- **`gaze doctor` says the RGB camera is missing / cannot open `/dev/video42`**
  — check `systemctl status gaze-bridge`, `journalctl -u gaze-bridge -n 50`,
  `ls -l /dev/video42`, and `sudo dmesg | grep v4l2loopback`. The module
  vermagic must equal `uname -r`; re-run the workflow after kernel updates.
- **Gaze refuses the node as writable by unprivileged users** — the udev rule
  or `setfacl -b /dev/video42` did not apply; re-run `bash install.sh` (the
  bridge also drops the ACL at startup as root).
- **Face auth times out while the Camera app is open** — expected: the
  bridge yields the camera to braun's newest client (the Camera app) and
  resumes when it closes.
- **No overlay** — `journalctl --user -u gaze-overlay`; the user needs journal
  access (`wheel` or `systemd-journal`).
- **Nothing matches after changing `level`** — re-enroll:
  `gaze remove-face default && gaze add-face default`.

## Known limitations

- **No IR camera.** Authentication is RGB only with Gaze's liveness model;
  there is no IR anti-spoofing and no dark-room unlock. Keep `liveness.enabled
  = true`.
- **Virtual RGB node.** `allow_nonphysical_rgb = true` trusts `/dev/video42`;
  anyone able to write that node can feed recorded frames. The installer keeps
  it root:video 0660 without an ACL, and the bridge runs as root.
- **Camera sharing.** braun allows one streaming client at a time. Starting
  the Camera app interrupts an in-progress face scan; the scan resumes after
  the app closes (within Gaze's capture timeout), otherwise fall back to the
  password.
- **Empty Enter + failed face = faillock strike.** A failed face check on the
  lock screen submits an empty password to `pam_unix`, which counts toward
  `pam_faillock` (default 3 failures / 15 min).
- **No TPM.** Face templates are stored unencrypted under `/var/lib/gaze`.
- **No NPU.** Inference runs on the CPU.

## Uninstall

```sh
bash install.sh uninstall        # bridge, module, udev rule, PAM login, noctalia, overlay
sudo pacman -Rns gaze            # Gaze itself; also cleans sudo and polkit-1
```

The biometric keys written to `/etc/gaze/config.toml` (`rgb`, `ir`,
`allow_nonphysical_rgb`, `encrypt_templates`, `level`) are left in place;
reset them with `gaze config` or edit the file if you keep Gaze for another
camera.

## Layout

```text
install.sh               module, bridge, Gaze config, PAM, lock screen, overlay (uninstall too)
gaze-bridge/             braun (org.braun.Camera1) -> v4l2loopback relay (Rust)
gaze-overlay/            Face ID-style overlay (Rust, GTK4) and its user service
packaging/               PKGBUILDs, build.sh (makepkg driver) and pad2pro-face-setup wrapper
.github/workflows/       arm64 CI: builds binaries, v4l2loopback module and Arch packages, publishes ci-latest
```

## Credits

- **dmicheel** — [px13-face-unlock](https://github.com/dmicheel/px13-face-unlock),
  the original PX13 setup and overlay
- **Gundu Labs** — [Gaze](https://github.com/GunduLabs/gaze)
  ([docs](https://gaze.gundulabs.com): configuration, cameras, troubleshooting)
- **Denial / phonewave** — `braun` camera service (its `proto.rs` is MIT;
  `gaze-bridge` adapts its client protocol)
- **umlaeute** — [v4l2loopback](https://github.com/umlaeute/v4l2loopback)
- **Noctalia** — [lock screen](https://github.com/noctalia-dev/noctalia)

## License

Guide and scripts: CC0. Overlay: MIT, text in `gaze-overlay/LICENSE`.
`gaze-bridge`: MIT. Gaze and v4l2loopback are not included. Details in
`LICENSE`.

## AI notice

Parts of this repository (scripts, bridge, and this README) were written or
revised with assistance from an AI coding tool. Review before use on other
hardware.
