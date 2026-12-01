# beyond-eyetracking-linux

Native Linux SteamVR eye-tracking bridge for the Bigscreen Beyond 2e (`35bd:0101` HMD, `35bd:0202` Bigeye camera).

Relays combined gaze direction `(x, y, z)` and validity from Bigscreen Beyond Utility (`VRCFTMemmapData`) under Proton 10 to a native Linux SteamVR driver (`driver_BeyondEyetracking.so`), exposing `/eyetracking` and OpenXR `XR_EXT_eye_gaze_interaction` (no per-eye rays, blinks, or pupil sizes). Uses Bigscreen's own calibration and inference inside the utility rather than Baballonia. Valve's `SteamVR/` install is never modified. Not affiliated with or endorsed by Bigscreen or Valve.

> **Scope:** Tested live on Arch Linux with Bigscreen Beyond Utility `0.108.2`, Proton `10.0-4b` (on a host with the Linux Bigeye `uvcvideo` fix installed), and native desktop SteamVR / OpenXR. Flatpak and Snap Steam packages are not supported; stock unpatched `uvcvideo`, non-Arch distros on live hardware, and firmware/DFU modes are unverified.

## Setup

### Prerequisites

- **Headset display working in native SteamVR:** On NVIDIA Linux drivers, missing display output on Beyond can be a DSC issue unrelated to eye tracking; see the [Linux VR Adventures Bigscreen Beyond guide](https://lvra.gitlab.io/docs/hardware/bigscreen-beyond/).
- **Steam apps:** Install native desktop **SteamVR** (supporting OpenVR `IVRDriverInput_004` eye tracking) and **Bigscreen Beyond Utility** (AppID `2467050`). Run install and build commands as your normal user, never root.

### Install

1. **Get the release (or build from source):**
   - **Prebuilt release (recommended, needs only `bash`, `python3`, and `flock` from `util-linux`):** Download the release tarball and `SHA256SUMS` from [GitHub Releases](https://github.com/michaelkrauty/beyond-eyetracking-linux/releases), verify with `sha256sum -c SHA256SUMS`, extract (`tar -xzf beyond-eyetracking-linux-*-linux-x86_64.tar.gz`), and `cd` into the extracted directory.
   - **Or build from source:** See [Building from source](#building-from-source) below and run `make`.

2. **Install udev rules and initialize SteamVR + Utility once:**
   ```sh
   sudo install -m 644 udev/70-bigscreen-beyond.rules /etc/udev/rules.d/
   sudo udevadm control --reload-rules
   sudo udevadm trigger --subsystem-match=hidraw --subsystem-match=usb --subsystem-match=video4linux
   ```
   `uaccess` grants local active-seat access (not remote SSH; replug the HMD if permissions do not update immediately). If the camera hangs on reopen (for example on camera firmware v54 or stock `uvcvideo`), test twice with `v4l2-ctl` and see the [LVRA Bigscreen Beyond 2e Eyetracking guide](https://lvra.gitlab.io/docs/hardware/bigscreen-beyond/#bigscreen-beyond-2e-eyetracking):
   ```sh
   timeout 5 v4l2-ctl -d /dev/videoN --stream-mmap --stream-count=30
   timeout 5 v4l2-ctl -d /dev/videoN --stream-mmap --stream-count=30
   ```
   Next, launch native **SteamVR** once with the Beyond attached and close it (creates `~/.config/openvr/openvrpaths.vrpath`). In Steam, set **Bigscreen Beyond Utility** compatibility to **Proton 10** (tested with `10.0-4b`), launch it once, and close it (creates the Proton prefix and `bin/beyond_settings.json`).

3. **Run the installer and set the Steam launch option:**
   ```sh
   ./scripts/install.sh
   ```
   Paste the launch option printed by `install.sh` into **Bigscreen Beyond Utility → Properties → Launch Options**:
   ```sh
   "/home/<you>/.local/share/beyond-eyetracking/launch-beyond.sh" %command%
   ```
   Put environment overrides **before** the script path, never after `%command%` (for example `PROTON_LOG=1 "/home/<you>/..." %command%`).

   Launch SteamVR (as the active OpenXR runtime) and Bigscreen Beyond Utility in any order with the HMD attached (dismiss the utility's "restart SteamVR" prompt if it appears). Eye tracking activates on the first launch with no extra seeding restart.

   **What `install.sh` does:** auto-discovers Steam libraries, deploys the bridge binaries and prefix-only `C:\bsb-steamvr` shadow, registers `ETDriver`, saves a `0600` backup (`bin/beyond_settings.json.bsb-et-bak`) before merging required eye-tracking keys, seeds Wine camera registry keys from Linux sysfs when attached, and installs a self-contained copy into `~/.local/share/beyond-eyetracking/` (you can delete the release/repo folder afterward; `launch-beyond.sh` self-heals after Steam updates or library moves, and after a full prefix wipe simply close and relaunch once). **Never share `beyond_settings.json`:** it contains account tokens and HMD serials.

### Verify end-to-end

- **Driver registration:** Check SteamVR's `vrserver.txt` (path from `log` in `openvrpaths.vrpath`, typically `~/.local/share/Steam/logs/vrserver.txt`) for `et_driver: registered /eyetracking` and `et_driver: enabled OpenXR eye gaze capability`. Interruptions longer than 1 s while SteamVR stays up may also log `et_driver: bridge stale, waiting for relay` followed by `et_driver: gaze stream resumed`.
- **Upstream camera & inference:** Open eye view inside Bigscreen Beyond Utility.
- **Downstream OpenXR delivery:** Test in an OpenXR app or probe using `XR_EXT_eye_gaze_interaction` and confirm gaze poses track left, right, up, and down.

## Uninstall

1. Remove the custom Steam launch option from Bigscreen Beyond Utility.
2. Close Bigscreen Beyond Utility and SteamVR.
3. Run the installed uninstaller (or `make uninstall` from the repo, with the same path overrides including `BSB_ET_BRIDGE_LINUX_PATH` if customized):
   ```sh
   "${XDG_DATA_HOME:-$HOME/.local/share}/beyond-eyetracking/uninstall.sh"
   ```
   This reverts `steamvr_path` in `bin/beyond_settings.json`, unregisters `ETDriver`, and removes the deployed binaries, `C:\bsb-steamvr` shadow, and installed scripts directory. If a previously used library or Proton prefix was deleted, unmounted, or recreated and ordinary uninstall refuses, pass `--force` (`uninstall.sh --force`).
4. Optionally restore your install-time `bin/beyond_settings.json.bsb-et-bak` snapshot if you want all eye-tracking settings reverted (note: this reflects install-time settings and tokens, not later changes).
5. Optionally remove `/etc/udev/rules.d/70-bigscreen-beyond.rules`, run `sudo udevadm control --reload-rules`, and replug the HMD.

`driver.vrdrivermanifest` and Wine camera registry entries are left intact.

## Architecture

```text
Supervision (Proton 10 / Win32 Job Object):
  bsb_launcher.exe  ==> supervises BeyondHID.exe and et_bridge.exe

Data path:
  BeyondHID.exe --> VRCFTMemmapData --> et_bridge.exe (MapViewOfFile seqlock)
                                              |
                                              v  initial rename + in-place updates
                                  ~/.cache/beyond-et/gaze.bin (40 B, 0700 dir)
                                              |
                                              v  open(O_NOFOLLOW) + pread()
                                  driver_BeyondEyetracking.so (native SteamVR)
                                              |
                                              v
                                  /eyetracking + OpenXR XR_EXT_eye_gaze_interaction
```

- **Protocol (`src/et_bridge_protocol.h`):** 40-byte lock-free seqlock wire format carrying only combined gaze `(x, y, z)` and validity, with 64-bit generation tracking.
- **Relay & launcher (`src/et_bridge.c`, `src/et_bridge_logic.h`, `src/bsb_launcher.c`):** 5 ms polling relay that writes on nonzero vendor timestamp changes (plus 500 ms stall and clean-exit invalidations). Publishes a fresh inode once via atomic temp-file rename while retaining its handle for in-place seqlock updates. `bsb_launcher.exe` supervises assigned children in a `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE` Job Object (requiring assignment for `et_bridge.exe`; falling back to running `BeyondHID.exe` unassigned if job assignment fails).
- **SteamVR driver (`src/et_driver.cpp`, `src/et_driver_logic.h`):** Registers `/eyetracking` and sets `Prop_SupportsXrEyeGazeInteraction_Bool` as soon as a Bigscreen Beyond HMD connects, opens the bridge file with `O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, reads snapshots via bounded `pread()` (avoiding `SIGBUS` on external truncation), and handles inode replacement, suspend/frame gaps, and HMD container reconnects.
- **Prefix shadow & wrapper (`scripts/`, `src/vrpathreg_stub.c`):** A prefix-only `C:\bsb-steamvr` shadow substitutes a minimal `vrpathreg.exe` stub so the utility never modifies Valve's `SteamVR/`. `launch-beyond.sh` repairs binaries or the shadow on launch, synthesizes Wine camera registry keys from Linux sysfs (`35bd:0202`) when the prefix is idle, merges `PROTON_ENABLE_HIDRAW` and `SDL_GAMECONTROLLER_IGNORE_DEVICES_EXCEPT`, and appends `wineusb.sys=d` to `WINEDLLOVERRIDES` by default (worked around Proton 10 `winedevice.exe` PnP crashes on the test rig).

## Building from source

Build tools: `x86_64-w64-mingw32-gcc`, a C++11 compiler, GNU Make, Python 3, and OpenVR SDK headers containing `VREyeTrackingData_t` and `Prop_SupportsXrEyeGazeInteraction_Bool` (tested with Arch `openvr 2.15.6` and upstream SDK `v2.12.14` / `v2.15.6`; `v2.5.1` is too old).

- Arch (tested): `sudo pacman -S mingw-w64-gcc gcc make python openvr`
- Debian/Ubuntu (build tested in containers; live VR untested): `sudo apt install g++ make mingw-w64 python3` and build against upstream OpenVR SDK headers (`v2.12.14` or newer) via `make OPENVR_CFLAGS=-I/path/to/openvr/headers` (distro `libopenvr-dev` 1.x is too old; `<openvr_driver.h>` on `OPENVR_CFLAGS` takes priority over system headers).
- Fedora (build tested in containers; live VR untested): `sudo dnf install gcc-c++ make mingw64-gcc python3` plus `openvr-devel >= 2.12.14` (Fedora 44+; Fedora 43 ships `2.7.1`, which is too old, so use `make OPENVR_CFLAGS=-I/path/to/openvr/headers` against upstream SDK `v2.12.14` or newer). Install `libasan libubsan libtsan` as well to run sanitizer test targets.

Run `make clean` before rebuilding if you change `OPENVR_CFLAGS`.

## Troubleshooting

- **Wrapper or registry errors:** Steam hides launch-option stderr; start `steam` from a terminal to see `launch-beyond:` and `fix-camera-registry:` messages.
- **Launcher or relay errors:** Launch with `PROTON_LOG=1` before the script path and inspect `$HOME/steam-2467050.log` (or `$PROTON_LOG_DIR/steam-2467050.log`) for `bsb_launcher:` and `et_bridge:` lines.
- **SteamVR driver errors:** Inspect `vrserver.txt` in your SteamVR log directory for `et_driver:` lines.
- **Before sharing logs:** Redact Proton, Steam, and wrapper logs; they include full filesystem paths and environment variables.

## Path overrides & privacy

- **Non-default Steam paths:** `install.sh` and `uninstall.sh` auto-detect Steam (`~/.local/share/Steam`, `~/.steam/steam`, `~/.steam/debian-installation`) and `libraryfolders.vdf`; `launch-beyond.sh` derives `compatdata/<app>` from `%command%`. Override with `STEAM_ROOT`, `BSB_APP_ID`, `BEYOND_DIR`, `STEAMVR_DIR` (install only), `STEAM_COMPAT_DATA_PATH`, `VR_PATHREG_OVERRIDE` (must match what native SteamVR reads), `XDG_CONFIG_HOME`, or `XDG_DATA_HOME`. Pass `BSB_DISABLE_WINEUSB=0` to keep `wineusb.sys` enabled, or `BSB_CONFIGURE_SETTINGS=0` to skip `beyond_settings.json` edits. Run `install.sh --help` or `uninstall.sh --help` for a quick summary.
- **Bridge file & privacy:** `~/.cache/beyond-et/gaze.bin` (40 bytes, local filesystem, `0700` directory; `launch-beyond.sh` sets `umask 077` for `0600` when it starts `wineserver`) stores only combined gaze `(x, y, z)` and a validity flag, with no network I/O. Clean exit zeroes the payload; a hard kill can leave the last sample until overwritten or removed. Any process running as your user (or root/backups) can read it.
- **Relocating `gaze.bin`:** Set an absolute `BSB_ET_BRIDGE_LINUX_PATH` inside a dedicated, user-owned, non-symlink local `0700` directory under `$HOME` (avoid `/tmp`, `/run/user`, and network/FUSE mounts) that is mounted into Steam's Proton container. Set it in **both** SteamVR's environment and the utility's Steam launch option, and pass it to `uninstall.sh`. Overwrite/delete checks use size, magic, and version heuristics rather than cryptographic provenance, so keep the directory private.

## Testing & limitations

- **Automated tests:** Run as a normal user (not root): `make test`, `make test-asan` (ASan + UBSan with `-fno-sanitize-recover=all`), and `make test-tsan` cover protocol framing, relay and driver state transitions, file-safety/truncation checks, wide Win32 quoting, and shell/Python script fixtures.
- **Live hardware verification:** Verified end-to-end on Arch Linux / Proton `10.0-4b` / native SteamVR (with the `uvcvideo` Bigeye reopen fix) covering fresh-prefix sysfs camera synthesis and first-launch gaze streaming without `wineusb` seeding or `.inf` installs, Steam custom Launch Options, order-independent OpenXR `XR_EXT_eye_gaze_interaction` (`XR_MND_headless`, `+X` right / `+Y` up / `-Z` forward in `VIEW` space), clean-exit invalidation, live utility restarts, `SIGKILL` orphan cleanup, external bridge truncation without `vrserver` crashes, launch-time self-healing, and standalone `uninstall.sh`.
- Published as-is without ongoing maintenance guarantees.

## References & license

- `VRCFTMemmapData` 72-byte layout: [BigscreenVR/VRCFT-Beyond](https://github.com/BigscreenVR/VRCFT-Beyond)
- Linux hardware setup & kernel notes: [Linux VR Adventures Bigscreen Beyond guide](https://lvra.gitlab.io/docs/hardware/bigscreen-beyond/)
- Alternative Baballonia/OSC bridge: [movkx0/bigscreenbeyond_eyetracking_linux_bridge](https://github.com/movkx0/bigscreenbeyond_eyetracking_linux_bridge) (Babble Software Distribution License 1.0)

Bigscreen, Bigscreen Beyond, Bigeye, Valve, Steam, SteamVR, OpenVR, OpenXR, and other names are trademarks of their respective owners.

Copyright 2026 Michael Krautkramer. Licensed under Apache-2.0; see [LICENSE](LICENSE).
