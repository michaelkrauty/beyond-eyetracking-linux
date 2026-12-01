#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

# Isolate fixtures from any caller environment overrides.
unset VR_PATHREG_OVERRIDE XDG_CONFIG_HOME XDG_DATA_HOME STEAM_ROOT BSB_APP_ID \
      BEYOND_DIR STEAMVR_DIR STEAM_COMPAT_DATA_PATH BSB_ET_BRIDGE_LINUX_PATH \
      BSB_ET_BRIDGE_PATH BSB_DISABLE_WINEUSB BSB_CONFIGURE_SETTINGS BSB_SYSFS_USB_DIR \
      PROTON_ENABLE_HIDRAW SDL_GAMECONTROLLER_IGNORE_DEVICES_EXCEPT \
      WINEDLLOVERRIDES PYTHONOPTIMIZE

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/bsb-script-tests.XXXXXX")
trap 'rm -rf -- "$tmp"' EXIT
export BSB_SYSFS_USB_DIR="$tmp/empty-sysfs"
mkdir -p "$BSB_SYSFS_USB_DIR"

# Copy scripts and create dummy built binaries so install/uninstall tests run hermetically.
mkdir -p "$tmp/repo"
cp -a "$repo/scripts" "$tmp/repo/"
for bin in bsb_launcher.exe et_bridge.exe vrpathreg.exe driver_BeyondEyetracking.so; do
    printf 'dummy-%s\n' "$bin" > "$tmp/repo/$bin"
    chmod 755 "$tmp/repo/$bin"
done

home_dir=$tmp/home
steam=$tmp/steam
beyond="$steam/steamapps/common/Bigscreen Beyond Driver"
steamvr="$steam/steamapps/common/SteamVR"
pfx="$steam/steamapps/compatdata/2467050/pfx"
vrpath="$home_dir/.config/openvr/openvrpaths.vrpath"

mkdir -p "$home_dir/.config/openvr" "$beyond/bin" "$steamvr/bin/linux64" "$pfx/drive_c"
touch "$beyond/bin/BeyondHID.exe"
touch "$steamvr/steamvr.txt" "$steamvr/.dotfile" "$steamvr/bin/linux64/vrserver"

# 1. install.sh must fail cleanly before mutating when openvrpaths.vrpath is missing.
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install succeeded without initialized openvrpaths.vrpath" >&2
    exit 1
fi
[[ ! -e "$beyond/bin/bsb_launcher.exe" && ! -e "$pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: install mutated files before failing preflight" >&2
    exit 1
}

# 2. Corrupt openvrpaths.vrpath (including NaN) fails before mutating anything.
printf '{corrupt' > "$vrpath"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install accepted corrupt openvrpaths.vrpath" >&2
    exit 1
fi
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[],"x":NaN}\n' > "$vrpath"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install accepted non-standard NaN JSON in openvrpaths.vrpath" >&2
    exit 1
fi
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[],"x":1e400}\n' > "$vrpath"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install accepted non-finite 1e400 JSON in openvrpaths.vrpath" >&2
    exit 1
fi
[[ ! -e "$beyond/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: install mutated files on corrupt JSON" >&2
    exit 1
}

# 3. Valid openvrpaths.vrpath with external_drivers: null and Linux-only SteamVR (no bin/win64!).
cat > "$vrpath" <<'JSON'
{"jsonid": "vrpathreg", "version": 1, "runtime": ["/opt/steamvr"], "external_drivers": null}
JSON
install_out=$(HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh")
install_scripts="$home_dir/.local/share/beyond-eyetracking"
[[ "$install_out" == *"\"$install_scripts/launch-beyond.sh\" %command%"* ]] || {
    echo "FAIL: install did not print installed launch option hint: $install_out" >&2
    exit 1
}
for s in install.sh launch-beyond.sh fix-camera-registry.py openvrpaths.py uninstall.sh; do
    [[ -x "$install_scripts/$s" ]] || {
        echo "FAIL: install did not deploy $s to $install_scripts" >&2
        exit 1
    }
done
for b in bsb_launcher.exe et_bridge.exe vrpathreg.exe driver_BeyondEyetracking.so; do
    [[ -x "$install_scripts/bin/$b" ]] || {
        echo "FAIL: install did not deploy bin/$b to $install_scripts/bin" >&2
        exit 1
    }
done
[[ -f "$pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: shadow not created when SteamVR lacks bin/win64" >&2
    exit 1
}
[[ -L "$pfx/drive_c/bsb-steamvr/.dotfile" ]] || {
    echo "FAIL: shadow missed dotfile" >&2
    exit 1
}
python3 - "$vrpath" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
drivers = data.get("external_drivers") or []
assert any("ETDriver" in p for p in drivers), f"ETDriver not registered: {drivers}"
PY

# 4. Repeat install is a true inode-preserving no-op.
s1=$(stat -c '%i' "$beyond/bin/bsb_launcher.exe" "$pfx/drive_c/bsb-steamvr" "$vrpath" \
     "$install_scripts/install.sh" "$install_scripts/launch-beyond.sh" \
     "$install_scripts/uninstall.sh" "$install_scripts/bin/bsb_launcher.exe")
HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" >/dev/null
s2=$(stat -c '%i' "$beyond/bin/bsb_launcher.exe" "$pfx/drive_c/bsb-steamvr" "$vrpath" \
     "$install_scripts/install.sh" "$install_scripts/launch-beyond.sh" \
     "$install_scripts/uninstall.sh" "$install_scripts/bin/bsb_launcher.exe")
[[ "$s1" == "$s2" ]] || {
    echo "FAIL: repeat install modified inodes" >&2
    exit 1
}
# Re-running install.sh from its self-contained install_dir is also a clean no-op.
s3_before=$(stat -c '%i' "$beyond/bin/bsb_launcher.exe" "$pfx/drive_c/bsb-steamvr" "$vrpath" \
            "$install_scripts/install.sh" "$install_scripts/launch-beyond.sh" \
            "$install_scripts/uninstall.sh" "$install_scripts/bin/bsb_launcher.exe" \
            "$install_scripts/.bsb-eyetracking-scripts")
HOME="$home_dir" STEAM_ROOT="$steam" bash "$install_scripts/install.sh" >/dev/null
s3_after=$(stat -c '%i' "$beyond/bin/bsb_launcher.exe" "$pfx/drive_c/bsb-steamvr" "$vrpath" \
           "$install_scripts/install.sh" "$install_scripts/launch-beyond.sh" \
           "$install_scripts/uninstall.sh" "$install_scripts/bin/bsb_launcher.exe" \
           "$install_scripts/.bsb-eyetracking-scripts")
[[ "$s3_before" == "$s3_after" ]] || {
    echo "FAIL: self-contained repeat install modified inodes" >&2
    exit 1
}

# 5. launch-beyond.sh preflight, VID/PID dedup, umask 077, and BSB_DISABLE_WINEUSB.
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/launch-beyond.sh" env "$tmp/nope/BeyondHID.exe" 2>/dev/null; then
    echo "FAIL: launch-beyond accepted missing BeyondHID.exe" >&2
    exit 1
fi
if HOME="$home_dir" STEAM_ROOT="$steam" BSB_ET_BRIDGE_LINUX_PATH="/tmp/gaze.bin" \
    bash "$tmp/repo/scripts/launch-beyond.sh" env "$beyond/bin/BeyondHID.exe" 2>/dev/null; then
    echo "FAIL: launch-beyond accepted world-writable bridge directory /tmp" >&2
    exit 1
fi
mkdir -m 0770 "$tmp/group-dir"
if HOME="$home_dir" STEAM_ROOT="$steam" BSB_ET_BRIDGE_LINUX_PATH="$tmp/group-dir/gaze.bin" \
    bash "$tmp/repo/scripts/launch-beyond.sh" env "$beyond/bin/BeyondHID.exe" 2>/dev/null; then
    echo "FAIL: launch-beyond accepted 0770 bridge directory" >&2
    exit 1
fi
rmdir "$tmp/group-dir"
if HOME="$home_dir" STEAM_ROOT="$steam" BSB_ET_BRIDGE_LINUX_PATH="$tmp/a\\b.bin" \
    bash "$tmp/repo/scripts/launch-beyond.sh" env "$beyond/bin/BeyondHID.exe" 2>/dev/null; then
    echo "FAIL: launch-beyond accepted backslash in bridge path" >&2
    exit 1
fi
ln -s "$tmp/nope" "$tmp/sym-gaze.bin"
if HOME="$home_dir" STEAM_ROOT="$steam" BSB_ET_BRIDGE_LINUX_PATH="$tmp/sym-gaze.bin" \
    bash "$tmp/repo/scripts/launch-beyond.sh" env "$beyond/bin/BeyondHID.exe" 2>/dev/null; then
    echo "FAIL: launch-beyond accepted symlinked bridge path" >&2
    exit 1
fi
rm -f "$tmp/sym-gaze.bin"
# Missing system.reg emits prefix-not-initialized note (exit 4), not missing-headset warning.
uninit_err=$(HOME="$home_dir" STEAM_ROOT="$steam" \
    env -u BSB_DISABLE_WINEUSB -u WINEDLLOVERRIDES \
    bash "$install_scripts/launch-beyond.sh" \
    true "$beyond/bin/BeyondHID.exe" 2>&1 >/dev/null)
[[ "$uninit_err" == *"Proton prefix not initialized yet"* ]] || {
    echo "FAIL: missing system.reg did not emit prefix note: '$uninit_err'" >&2
    exit 1
}
# Existing blank system.reg + missing camera in sysfs emits missing-headset warning and still disables wineusb.
printf 'WINE REGISTRY Version 2\n' > "$pfx/system.reg"
unseeded_err=$(HOME="$home_dir" STEAM_ROOT="$steam" \
    env -u BSB_DISABLE_WINEUSB -u WINEDLLOVERRIDES \
    bash "$install_scripts/launch-beyond.sh" \
    true "$beyond/bin/BeyondHID.exe" 2>&1 >/dev/null)
[[ "$unseeded_err" == *"Bigeye camera not detected yet"* ]] || {
    echo "FAIL: missing camera did not emit warning: '$unseeded_err'" >&2
    exit 1
}
rm -f "$pfx/system.reg"
# Launch-time automatic self-heal restores wiped binaries, manifest, and C:\bsb-steamvr shadow.
rm -rf "$beyond/bin/bsb_launcher.exe" \
       "$beyond/bin/eyetracking/ETClient/et_bridge.exe" \
       "$beyond/bin/eyetracking/ETDriver/bin/linux64/driver_BeyondEyetracking.so" \
       "$beyond/bin/eyetracking/ETDriver/driver.vrdrivermanifest" \
       "$pfx/drive_c/bsb-steamvr"
HOME="$home_dir" STEAM_ROOT="$steam" \
    bash "$install_scripts/launch-beyond.sh" \
    true "$beyond/bin/BeyondHID.exe" 2>/dev/null
[[ -x "$beyond/bin/bsb_launcher.exe" && \
   -x "$beyond/bin/eyetracking/ETClient/et_bridge.exe" && \
   -x "$beyond/bin/eyetracking/ETDriver/bin/linux64/driver_BeyondEyetracking.so" && \
   -f "$beyond/bin/eyetracking/ETDriver/driver.vrdrivermanifest" && \
   -x "$pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: launch-beyond self-heal did not restore wiped artifacts" >&2
    exit 1
}
# Non-executable deployed binary (matching bytes, mode 0644) triggers self-heal to restore +x.
chmod 644 "$beyond/bin/bsb_launcher.exe"
HOME="$home_dir" STEAM_ROOT="$steam" \
    bash "$install_scripts/launch-beyond.sh" \
    true "$beyond/bin/BeyondHID.exe" 2>/dev/null
[[ -x "$beyond/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: launch-beyond self-heal did not restore execute bit on bsb_launcher.exe" >&2
    exit 1
}
# Untrusted symlinked payload inside install_dir/bin blocks automatic self-heal.
rm -f "$beyond/bin/bsb_launcher.exe"
mv "$install_scripts/bin/et_bridge.exe" "$tmp/real-et_bridge.exe"
ln -s "$tmp/real-et_bridge.exe" "$install_scripts/bin/et_bridge.exe"
if HOME="$home_dir" STEAM_ROOT="$steam" \
    bash "$install_scripts/launch-beyond.sh" \
    true "$beyond/bin/BeyondHID.exe" 2>/dev/null; then
    rm -f "$install_scripts/bin/et_bridge.exe"
    mv "$tmp/real-et_bridge.exe" "$install_scripts/bin/et_bridge.exe"
    echo "FAIL: launch-beyond ran self-heal with symlinked bin payload" >&2
    exit 1
fi
rm -f "$install_scripts/bin/et_bridge.exe"
mv "$tmp/real-et_bridge.exe" "$install_scripts/bin/et_bridge.exe"
# Untrusted group-writable install_dir/bin blocks automatic self-heal.
rm -f "$beyond/bin/bsb_launcher.exe"
chmod 775 "$install_scripts/bin"
if HOME="$home_dir" STEAM_ROOT="$steam" \
    bash "$install_scripts/launch-beyond.sh" \
    true "$beyond/bin/BeyondHID.exe" 2>/dev/null; then
    chmod 755 "$install_scripts/bin"
    echo "FAIL: launch-beyond ran self-heal from group-writable bin dir" >&2
    exit 1
fi
chmod 755 "$install_scripts/bin"
HOME="$home_dir" STEAM_ROOT="$steam" \
    bash "$install_scripts/launch-beyond.sh" \
    true "$beyond/bin/BeyondHID.exe" 2>/dev/null
[[ -x "$beyond/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: launch-beyond self-heal failed after restoring bin dir perms" >&2
    exit 1
}
cat > "$pfx/system.reg" <<'REG'
WINE REGISTRY Version 2

[System\\ControlSet001\\Enum\\USB\\VID_35BD&PID_0202\\seeded1] 1
"Service"="wineusb"
REG
# shellcheck disable=SC2016
out=$(umask 002; HOME="$home_dir" STEAM_ROOT="$steam" \
    env -u BSB_DISABLE_WINEUSB \
    WINEDLLOVERRIDES="wineusb.sys=b;foo=n" \
    PROTON_ENABLE_HIDRAW=" 0x35BD/0x0101 , 0x35bd/0x0101 , 0x1234/0x5678 " \
    SDL_GAMECONTROLLER_IGNORE_DEVICES_EXCEPT="0x35bd/0x0202" \
    bash "$install_scripts/launch-beyond.sh" \
    bash -c 'printf "%s|%s|%s|%s|%s\n" "$PROTON_ENABLE_HIDRAW" "$SDL_GAMECONTROLLER_IGNORE_DEVICES_EXCEPT" "${WINEDLLOVERRIDES:-}" "$(umask)" "$1"' _ \
    "$beyond/bin/BeyondHID.exe" 2>/dev/null)
exp="0x35BD/0x0101,0x1234/0x5678,0x35BD/0x0105,0x35BD/0x4004,0x35BD/0x0202|0x35bd/0x0202,0x35BD/0x0101,0x35BD/0x0105,0x35BD/0x4004|wineusb.sys=b;foo=n;wineusb.sys=d|0077|$beyond/bin/bsb_launcher.exe"
[[ "$out" == "$exp" ]] || {
    echo "FAIL: launch-beyond env mismatch: got '$out'" >&2
    exit 1
}
rm -f "$pfx/system.reg"
# shellcheck disable=SC2016
hidraw1_out=$(HOME="$home_dir" STEAM_ROOT="$steam" PROTON_ENABLE_HIDRAW="1" \
    bash "$tmp/repo/scripts/launch-beyond.sh" \
    bash -c 'printf "%s" "$PROTON_ENABLE_HIDRAW"' _ "$beyond/bin/BeyondHID.exe" 2>/dev/null)
[[ "$hidraw1_out" == "1" ]] || {
    echo "FAIL: PROTON_ENABLE_HIDRAW=1 was mangled to '$hidraw1_out'" >&2
    exit 1
}
# shellcheck disable=SC2016
wineusb_out=$(HOME="$home_dir" STEAM_ROOT="$steam" BSB_DISABLE_WINEUSB=0 \
    env -u WINEDLLOVERRIDES bash "$tmp/repo/scripts/launch-beyond.sh" \
    bash -c 'printf "%s" "${WINEDLLOVERRIDES:-}"' _ "$beyond/bin/BeyondHID.exe" 2>/dev/null)
[[ -z "$wineusb_out" ]] || {
    echo "FAIL: BSB_DISABLE_WINEUSB=0 still set WINEDLLOVERRIDES='$wineusb_out'" >&2
    exit 1
}
# Secondary Steam library auto-detection from BeyondHID.exe path when STEAM_ROOT/STEAM_COMPAT_DATA_PATH are unset.
alt_lib="$tmp/alt-steamlib"
mkdir -p "$alt_lib/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$alt_lib/steamapps/compatdata/2467050/pfx"
touch "$alt_lib/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" \
      "$alt_lib/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe"
cat > "$alt_lib/steamapps/compatdata/2467050/pfx/system.reg" <<'REG'
WINE REGISTRY Version 2

[System\\ControlSet001\\Enum\\USB\\VID_35BD&PID_0202\\altinst] 1
"Service"="wineusb"
REG
HOME="$home_dir" bash "$tmp/repo/scripts/launch-beyond.sh" \
    true "$alt_lib/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" 2>/dev/null
grep -q '"FriendlyName"="Bigeye"' "$alt_lib/steamapps/compatdata/2467050/pfx/system.reg" || {
    echo "FAIL: launch-beyond did not derive secondary Steam library compatdata prefix" >&2
    exit 1
}
rm -rf "$alt_lib"

# 6. uninstall.sh refuses to delete an unrelated file even if it begins with BSBE/EBSB,
#    removes a genuine 40-byte bridge file, and unregisters ETDriver from openvrpaths.vrpath.
keep_file="$tmp/bsbe-text.txt"
printf 'BSBE-not-a-bridge-file-do-not-delete-!!\n' > "$keep_file"
HOME="$home_dir" STEAM_ROOT="$steam" BSB_ET_BRIDGE_LINUX_PATH="$keep_file" \
    bash "$install_scripts/uninstall.sh" >/dev/null
[[ -f "$keep_file" ]] || {
    echo "FAIL: uninstall deleted unrelated BSBE-prefixed text file" >&2
    exit 1
}
[[ ! -e "$beyond/bin/bsb_launcher.exe" && ! -e "$pfx/drive_c/bsb-steamvr" && ! -e "$install_scripts" ]] || {
    echo "FAIL: uninstall left artifacts behind" >&2
    exit 1
}
python3 - "$vrpath" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
drivers = data.get("external_drivers") or []
assert not any("ETDriver" in p for p in drivers), f"ETDriver still registered: {drivers}"
PY

real_gaze="$tmp/real-gaze.bin"
python3 -c 'import struct, sys; open(sys.argv[1], "wb").write(struct.pack("<II", 0x42534245, 1) + b"\0" * 32)' "$real_gaze"
HOME="$home_dir" STEAM_ROOT="$steam" BSB_ET_BRIDGE_LINUX_PATH="$real_gaze" \
    bash "$tmp/repo/scripts/uninstall.sh" >/dev/null
[[ ! -e "$real_gaze" ]] || {
    echo "FAIL: uninstall did not remove genuine bridge file" >&2
    exit 1
}
mkdir -m 0770 "$tmp/group-uninst"
python3 -c 'import struct, sys; open(sys.argv[1], "wb").write(struct.pack("<II", 0x42534245, 1) + b"\0" * 32)' "$tmp/group-uninst/gaze.bin"
HOME="$home_dir" STEAM_ROOT="$steam" BSB_ET_BRIDGE_LINUX_PATH="$tmp/group-uninst/gaze.bin" \
    bash "$tmp/repo/scripts/uninstall.sh" >/dev/null
[[ -f "$tmp/group-uninst/gaze.bin" ]] || {
    echo "FAIL: uninstall removed bridge file inside 0770 directory" >&2
    exit 1
}
rm -rf "$tmp/group-uninst"
mkdir -m 0700 "$tmp/real-uninst"
python3 -c 'import struct, sys; open(sys.argv[1], "wb").write(struct.pack("<II", 0x42534245, 1) + b"\0" * 32)' "$tmp/real-uninst/gaze.bin"
ln -s "$tmp/real-uninst" "$tmp/sym-uninst"
HOME="$home_dir" STEAM_ROOT="$steam" BSB_ET_BRIDGE_LINUX_PATH="$tmp/sym-uninst/gaze.bin" \
    bash "$tmp/repo/scripts/uninstall.sh" >/dev/null
[[ -f "$tmp/real-uninst/gaze.bin" ]] || {
    echo "FAIL: uninstall removed bridge file through symlinked parent" >&2
    exit 1
}
rm -rf "$tmp/sym-uninst" "$tmp/real-uninst"

# 7. Unowned, symlinked, or symlink-marked shadow directory is refused by install & uninstall.
mkdir -p "$pfx/drive_c/bsb-steamvr"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install overwrote unowned shadow" >&2
    exit 1
fi
touch "$tmp/fake-marker-target"
ln -s "$tmp/fake-marker-target" "$pfx/drive_c/bsb-steamvr/.bsb-eyetracking-shadow"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install accepted symlinked shadow marker" >&2
    exit 1
fi
HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/uninstall.sh" >/dev/null
[[ -d "$pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: uninstall removed shadow with symlinked marker" >&2
    exit 1
}
rm -rf "$pfx/drive_c/bsb-steamvr" "$tmp/fake-marker-target"
ln -s "$tmp" "$pfx/drive_c/bsb-steamvr"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install overwrote symlinked shadow" >&2
    exit 1
fi
rm -f "$pfx/drive_c/bsb-steamvr"
rm -f "$beyond/bin/eyetracking/ETDriver/driver.vrdrivermanifest"
ln -s "$tmp/manifest-target" "$beyond/bin/eyetracking/ETDriver/driver.vrdrivermanifest"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install accepted symlinked driver manifest" >&2
    exit 1
fi
rm -f "$beyond/bin/eyetracking/ETDriver/driver.vrdrivermanifest"
rm -rf "$home_dir/.cache/beyond-et"
ln -s "$tmp" "$home_dir/.cache/beyond-et"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install accepted symlinked cache directory" >&2
    exit 1
fi
rm -f "$home_dir/.cache/beyond-et"
ln -s "$tmp" "$install_scripts"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install accepted symlinked scripts install directory" >&2
    exit 1
fi
rm -f "$install_scripts"
mkdir -p "$install_scripts"
touch "$install_scripts/user-keep.txt"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install adopted populated unmarked install_dir" >&2
    exit 1
fi
chmod 775 "$install_scripts"
rm -f "$install_scripts/user-keep.txt"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install accepted group-writable install_dir" >&2
    exit 1
fi
chmod 755 "$install_scripts"
touch "$install_scripts/user-keep.txt"
ln -s "$tmp/fake-scripts-marker" "$install_scripts/.bsb-eyetracking-scripts"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install accepted symlinked scripts marker" >&2
    exit 1
fi
HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/uninstall.sh" >/dev/null
[[ -f "$install_scripts/user-keep.txt" ]] || {
    echo "FAIL: uninstall removed scripts dir with symlinked marker" >&2
    exit 1
}
rm -rf "$install_scripts"

# 7b. beyond_settings.json preflight, auto-backup (0600), merge (incl. null eyetracking),
#     repeat no-op, BSB_CONFIGURE_SETTINGS=0 opt-out, and safe steamvr_path revert on uninstall.
settings="$beyond/bin/beyond_settings.json"
printf '{bad-json' > "$settings"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install accepted corrupt beyond_settings.json" >&2
    exit 1
fi
[[ ! -e "$beyond/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: install mutated files before failing beyond_settings.json preflight" >&2
    exit 1
}
rm -f "$settings"
ln -s "$tmp/settings-target" "$settings"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    echo "FAIL: install accepted symlinked beyond_settings.json" >&2
    exit 1
fi
rm -f "$settings"
cat > "$settings" <<'JSON'
{
    "steamvr_path": "D:\\Custom\\SteamVR",
    "brightness": 85,
    "eyetracking": null
}
JSON
# Prepend UTF-8 BOM and verify read-only settings directory fails preflight before mutating.
python3 -c 'import sys; p=sys.argv[1]; b=open(p,"rb").read(); open(p,"wb").write(b"\xef\xbb\xbf"+b)' "$settings"
chmod 555 "$beyond/bin"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" 2>/dev/null; then
    chmod 755 "$beyond/bin"
    echo "FAIL: install succeeded with read-only settings directory" >&2
    exit 1
fi
chmod 755 "$beyond/bin"
[[ ! -e "$pfx/drive_c/bsb-steamvr" && ! -e "$install_scripts" ]] || {
    echo "FAIL: install mutated shadow/scripts before failing writable settings preflight" >&2
    exit 1
}
HOME="$home_dir" STEAM_ROOT="$steam" BSB_CONFIGURE_SETTINGS=0 \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
grep -q 'D:\\\\Custom\\\\SteamVR' "$settings" || {
    echo "FAIL: BSB_CONFIGURE_SETTINGS=0 still modified beyond_settings.json" >&2
    exit 1
}
[[ ! -e "$settings.bsb-et-bak" ]] || {
    echo "FAIL: BSB_CONFIGURE_SETTINGS=0 created backup" >&2
    exit 1
}
HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ $(stat -c '%a' "$settings.bsb-et-bak") == "600" && $(stat -c '%a' "$settings") == "600" ]] || {
    echo "FAIL: beyond_settings.json or backup does not have mode 600" >&2
    exit 1
}
python3 - "$settings" "$settings.bsb-et-bak" <<'PY'
import json, sys
cur = json.load(open(sys.argv[1], encoding="utf-8"))
bak = json.load(open(sys.argv[2], encoding="utf-8-sig"))
assert bak["steamvr_path"] == r"D:\Custom\SteamVR" and bak["eyetracking"] is None
assert cur["steamvr_path"] == r"C:\bsb-steamvr"
assert cur["brightness"] == 85
et = cur["eyetracking"]
assert et["et_enabled"] is True and et["et_publish_vrcft"] is True
assert et["et_use_cpu"] is True and et["et_require_steamvr_presence"] is False
assert et["et_left_eye_enabled"] is True and et["et_right_eye_enabled"] is True
PY
set_ino1=$(stat -c '%i' "$settings")
bak_ino1=$(stat -c '%i' "$settings.bsb-et-bak")
HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ $(stat -c '%i' "$settings") == "$set_ino1" && $(stat -c '%i' "$settings.bsb-et-bak") == "$bak_ino1" ]] || {
    echo "FAIL: repeat install modified already-configured beyond_settings.json or backup" >&2
    exit 1
}
# User changes brightness after install; uninstall reverts only steamvr_path and keeps brightness + backup.
python3 - "$settings" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
d["brightness"] = 42
json.dump(d, open(sys.argv[1], "w", encoding="utf-8"), indent=4)
PY
HOME="$home_dir" STEAM_ROOT="$steam" bash "$install_scripts/uninstall.sh" >/dev/null
python3 - "$settings" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["steamvr_path"] == r"D:\Custom\SteamVR", f"steamvr_path not reverted: {d}"
assert d["brightness"] == 42, f"user post-install edit clobbered: {d}"
PY
[[ -f "$settings.bsb-et-bak" && ! -e "$install_scripts" ]] || {
    echo "FAIL: uninstall removed backup or left install_scripts behind" >&2
    exit 1
}
# Reinstall after editing settings refreshes backup; legacy backup holding C:\bsb-steamvr falls back to default SteamVR.
python3 - "$settings" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
d["steamvr_path"] = r"E:\New\SteamVR"
json.dump(d, open(sys.argv[1], "w", encoding="utf-8"), indent=4)
PY
HOME="$home_dir" STEAM_ROOT="$steam" bash "$tmp/repo/scripts/install.sh" >/dev/null
python3 - "$settings.bsb-et-bak" <<'PY'
import json, sys
bak = json.load(open(sys.argv[1], encoding="utf-8"))
assert bak["steamvr_path"] == r"E:\New\SteamVR", f"backup not refreshed: {bak}"
PY
printf '{"steamvr_path": "C:\\\\bsb-steamvr"}\n' > "$settings.bsb-et-bak"
# Failed openvrpaths remove must fail non-zero and retain install_scripts for retry.
cp -a "$vrpath" "$tmp/vrpath.good"
printf '{corrupt' > "$vrpath"
if HOME="$home_dir" STEAM_ROOT="$steam" bash "$install_scripts/uninstall.sh" >/dev/null 2>&1; then
    echo "FAIL: uninstall succeeded despite corrupt openvrpaths.vrpath" >&2
    exit 1
fi
[[ -x "$install_scripts/uninstall.sh" ]] || {
    echo "FAIL: uninstall deleted itself after openvrpaths removal failed" >&2
    exit 1
}
cp -a "$tmp/vrpath.good" "$vrpath"
HOME="$home_dir" STEAM_ROOT="$steam" bash "$install_scripts/uninstall.sh" >/dev/null
python3 - "$settings" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["steamvr_path"] == r"C:\Program Files (x86)\Steam\steamapps\common\SteamVR", f"restored shadow path from legacy backup: {d}"
PY
[[ ! -e "$install_scripts" ]] || {
    echo "FAIL: retry uninstall did not remove install_scripts" >&2
    exit 1
}
rm -f "$settings" "$settings.bsb-et-bak" "$tmp/vrpath.good"

# 8. fix-camera-registry.py: ControlSet002, #time= comment, case-sensitive Bigeye,
#    MI-only message, and multi-instance Linked repair in a single pass.
reg_mi="$tmp/mi_only.reg"
cat > "$reg_mi" <<'REG'
WINE REGISTRY Version 2

[System\\Select] 1
"Current"=dword:00000002

[System\\ControlSet002\\Enum\\USB\\VID_35BD&PID_0202&MI_00\\inst1] 1
"Service"="wineusb"
REG
mi_rc=0
mi_out=$(python3 "$tmp/repo/scripts/fix-camera-registry.py" "$reg_mi" 2>&1) || mi_rc=$?
[[ "$mi_rc" -eq 3 && "$mi_out" == *"MI_*"* ]] || {
    echo "FAIL: expected exit 3 + MI-only diagnostic, got rc=$mi_rc: $mi_out" >&2
    exit 1
}

reg_ok="$tmp/ok.reg"
cat > "$reg_ok" <<'REG'
WINE REGISTRY Version 2

[System\\Select] 1
"Current"=dword:00000002

[System\\ControlSet002\\Enum\\USB\\VID_35BD&PID_0202\\inst1] 1
#time=1234
  "FriendlyName"=hex:01,02,\
  03,04

[System\\ControlSet002\\Enum\\USB\\VID_35BD&PID_0202\\inst2] 1
"Service"="wineusb"

[System\\ControlSet002\\Control\\DeviceClasses\\{35BD0202-0000-0000-0000-000000000001}\\##?#USB#VID_35BD&PID_0202#inst2#{35BD0202-0000-0000-0000-000000000001}\\#\\Control] 1
REG
python3 -c 'import sys; p=sys.argv[1]; s=open(p,"rb").read().replace(b"\n",b"\r\n").rstrip(b"\r\n"); open(p,"wb").write(s)' "$reg_ok"
ln -s "$reg_ok" "$tmp/ok-link.reg"
python3 "$tmp/repo/scripts/fix-camera-registry.py" "$tmp/ok-link.reg" 2>/dev/null
[[ -L "$tmp/ok-link.reg" ]] || { echo "FAIL: fix-camera-registry replaced symlink" >&2; exit 1; }
python3 - "$reg_ok" <<'PY'
import sys
raw = open(sys.argv[1], "rb").read()
assert b"\r\n" in raw and b"\n" not in raw.replace(b"\r\n", b""), "CRLF not preserved"
text = raw.decode("utf-8")
sections = {}
cur = None
for line in text.splitlines():
    if line.startswith("["):
        cur = line.split("]", 1)[0][1:]
        sections[cur] = []
    elif cur is not None:
        sections[cur].append(line)
for inst in ("inst1", "inst2"):
    enum_key = f"System\\\\ControlSet002\\\\Enum\\\\USB\\\\VID_35BD&PID_0202\\\\{inst}"
    ctrl_key = (
        "System\\\\ControlSet002\\\\Control\\\\DeviceClasses\\\\"
        "{35BD0202-0000-0000-0000-000000000001}\\\\"
        f"##?#USB#VID_35BD&PID_0202#{inst}#{{35BD0202-0000-0000-0000-000000000001}}"
        "\\\\#\\\\Control"
    )
    assert '"FriendlyName"="Bigeye"' in sections[enum_key], f"missing FriendlyName in {inst}"
    assert not any(l.strip().lower().startswith('"friendlyname"="bigeye"') and l != '"FriendlyName"="Bigeye"' for l in sections[enum_key])
    assert not any(l.strip() == "03,04" for l in sections[enum_key]), "leftover continuation line"
    assert '"Linked"=dword:00000001' in sections[ctrl_key], f"missing Linked in {inst}"
PY
noop_out=$(python3 "$tmp/repo/scripts/fix-camera-registry.py" "$tmp/ok-link.reg" 2>&1)
[[ "$noop_out" == *"nothing to do"* ]] || { echo "FAIL: repeat registry fix not no-op" >&2; exit 1; }

# 9. fix-camera-registry.py: direct sysfs Bigeye synthesis (zero wineusb seeding) + revision refresh.
mock_sysfs="$tmp/mock-sysfs"
mkdir -p "$mock_sysfs/1-8.1.2" "$mock_sysfs/1-8.1.3"
printf '35bd\n' > "$mock_sysfs/1-8.1.2/idVendor"
printf '0202\n' > "$mock_sysfs/1-8.1.2/idProduct"
printf '0053\n' > "$mock_sysfs/1-8.1.2/bcdDevice"
printf '35bd\n' > "$mock_sysfs/1-8.1.3/idVendor"
printf '0101\n' > "$mock_sysfs/1-8.1.3/idProduct"
printf '0100\n' > "$mock_sysfs/1-8.1.3/bcdDevice"
reg_blank="$tmp/blank.reg"
cat > "$reg_blank" <<'REG'
WINE REGISTRY Version 2

[System\\Select] 1
"Current"=dword:00000001
REG
synth_out=$(python3 "$tmp/repo/scripts/fix-camera-registry.py" --sysfs-usb-dir "$mock_sysfs" "$reg_blank" 2>&1)
[[ "$synth_out" == *"synthesized Bigeye instance (REV_0053)"* ]] || {
    echo "FAIL: expected sysfs synthesis output, got: $synth_out" >&2
    exit 1
}
grep -qF '"HardwareId"=str(7):"USB\\VID_35BD&PID_0202&REV_0053\0USB\\VID_35BD&PID_0202\0"' "$reg_blank" || {
    echo "FAIL: synthesized HardwareId missing or malformed" >&2
    exit 1
}
grep -qF '"FriendlyName"="Bigeye"' "$reg_blank"
grep -qF '"Linked"=dword:00000001' "$reg_blank"
synth_noop=$(python3 "$tmp/repo/scripts/fix-camera-registry.py" --sysfs-usb-dir "$mock_sysfs" "$reg_blank" 2>&1)
[[ "$synth_noop" == *"nothing to do"* ]] || {
    echo "FAIL: repeat sysfs synthesis not no-op: $synth_noop" >&2
    exit 1
}
# Firmware revision bump in sysfs refreshes synthesized HardwareId automatically.
printf '0054\n' > "$mock_sysfs/1-8.1.2/bcdDevice"
python3 "$tmp/repo/scripts/fix-camera-registry.py" --sysfs-usb-dir "$mock_sysfs" "$reg_blank" 2>/dev/null
grep -qF '"HardwareId"=str(7):"USB\\VID_35BD&PID_0202&REV_0054\0USB\\VID_35BD&PID_0202\0"' "$reg_blank" || {
    echo "FAIL: firmware revision bump did not refresh synthesized HardwareId" >&2
    exit 1
}
# Non-ASCII sysfs bcdDevice must be rejected (no silent errors="ignore" corruption).
bad_sysfs="$tmp/bad-sysfs"
mkdir -p "$bad_sysfs/1-8.1.2"
printf '35bd\n' > "$bad_sysfs/1-8.1.2/idVendor"
printf '0202\n' > "$bad_sysfs/1-8.1.2/idProduct"
printf '00\xff53\n' > "$bad_sysfs/1-8.1.2/bcdDevice"
reg_bad="$tmp/bad_sysfs.reg"
printf 'WINE REGISTRY Version 2\n' > "$reg_bad"
bad_rc=0
python3 "$tmp/repo/scripts/fix-camera-registry.py" --sysfs-usb-dir "$bad_sysfs" "$reg_bad" 2>/dev/null || bad_rc=$?
[[ "$bad_rc" -eq 3 ]] || {
    echo "FAIL: non-ASCII sysfs bcdDevice was accepted (rc=$bad_rc)" >&2
    exit 1
}
# Phantom=1 Enum key must not block sysfs synthesis.
reg_phantom="$tmp/phantom.reg"
cat > "$reg_phantom" <<'REG'
WINE REGISTRY Version 2

[System\\ControlSet001\\Enum\\USB\\VID_35BD&PID_0202\\staleinst] 1
"Phantom"=dword:00000001
REG
ph_out=$(python3 "$tmp/repo/scripts/fix-camera-registry.py" --sysfs-usb-dir "$mock_sysfs" "$reg_phantom" 2>&1)
[[ "$ph_out" == *"synthesized Bigeye instance (REV_0054)"* ]] || {
    echo "FAIL: Phantom=1 key suppressed sysfs synthesis: $ph_out" >&2
    exit 1
}

# 10. Multi-library Steam auto-discovery via libraryfolders.vdf + Proton version note.
ml_home="$tmp/ml-home"
ml_main="$tmp/ml-main"
ml_sec="$tmp/ml-secondary"
mkdir -p "$ml_home/.config/openvr" \
         "$ml_main/steamapps/common/SteamVR/bin/linux64" \
         "$ml_main/steamapps/common/Bigscreen Beyond Driver" \
         "$ml_main/steamapps/compatdata/2467050" \
         "$ml_sec/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$ml_sec/steamapps/compatdata/2467050/pfx/drive_c"
touch "$ml_sec/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
printf 'hotfix-20260603\n' > "$ml_sec/steamapps/compatdata/2467050/version"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' \
    > "$ml_home/.config/openvr/openvrpaths.vrpath"
cat > "$ml_main/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$ml_main" // primary
	}
	"1"
	{
		"path"		"$ml_sec" // secondary
	}
}
VDF
# Stale ETDriver registration from an older Steam library is replaced rather than duplicated.
old_drv="$tmp/old-lib/steamapps/common/Bigscreen Beyond Driver/bin/eyetracking/ETDriver"
mkdir -p "$old_drv"
printf '{"name":"BeyondEyetracking"}\n' > "$old_drv/driver.vrdrivermanifest"
cat > "$ml_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid":"vrpathreg","version":1,"external_drivers":["/keep/other/driver","$old_drv"]}
JSON
ml_out=$(HOME="$ml_home" STEAM_ROOT="$ml_main" bash "$tmp/repo/scripts/install.sh")
python3 - "$ml_home/.config/openvr/openvrpaths.vrpath" "$ml_sec" <<'PY'
import json, os, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
drivers = data["external_drivers"]
want = os.path.realpath(os.path.join(sys.argv[2], "steamapps/common/Bigscreen Beyond Driver/bin/eyetracking/ETDriver"))
assert drivers == ["/keep/other/driver", want], f"stale ETDriver not replaced cleanly: {drivers}"
PY
rm -rf "$tmp/old-lib"
[[ "$ml_out" == *"Proton 10 is recommended"* ]] || {
    echo "FAIL: expected Proton 10 recommendation note, got: $ml_out" >&2
    exit 1
}
# GE-Proton10 variant must not trigger the Proton 10 warning.
printf 'GE-Proton10-4\n' > "$ml_sec/steamapps/compatdata/2467050/version"
ge_out=$(HOME="$ml_home" STEAM_ROOT="$ml_main" bash "$tmp/repo/scripts/install.sh")
[[ "$ge_out" != *"Proton 10 is recommended"* ]] || {
    echo "FAIL: GE-Proton10-4 triggered false Proton 10 warning: $ge_out" >&2
    exit 1
}
[[ -x "$ml_sec/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && \
   -x "$ml_sec/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: multi-library install did not auto-discover secondary Steam library" >&2
    exit 1
}
# Uninstall must target ml_sec (not the leftover empty dirs in ml_main).
HOME="$ml_home" STEAM_ROOT="$ml_main" bash "$ml_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$ml_sec/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && \
   ! -e "$ml_sec/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" && \
   ! -e "$ml_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: multi-library uninstall did not clean secondary Steam library" >&2
    exit 1
}

# 11. Steam library move self-heal (on launch) and unlaunched move uninstall + vrpath reset heal.
mv_home="$tmp/mv-home"
mv_lib1="$tmp/mv-lib1"
mv_lib2="$tmp/mv-lib2"
mv_lib3="$tmp/mv-lib3"
mkdir -p "$mv_home/.config/openvr" \
         "$mv_lib1/steamapps/common/SteamVR/bin/linux64" \
         "$mv_lib1/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$mv_lib1/steamapps/compatdata/2467050/pfx/drive_c" \
         "$mv_lib2/steamapps/common" "$mv_lib2/steamapps/compatdata" \
         "$mv_lib3/steamapps/common" "$mv_lib3/steamapps/compatdata"
touch "$mv_lib1/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
printf '{"steamvr_path":"C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\common\\\\SteamVR"}\n' \
    > "$mv_lib1/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' \
    > "$mv_home/.config/openvr/openvrpaths.vrpath"
cat > "$mv_lib1/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$mv_lib1"
	}
	"1"
	{
		"path"		"$mv_lib2"
	}
	"2"
	{
		"path"		"$mv_lib3"
	}
}
VDF
HOME="$mv_home" STEAM_ROOT="$mv_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null

# Simulate Steam moving the utility + compatdata from lib1 to lib2.
mv "$mv_lib1/steamapps/common/Bigscreen Beyond Driver" "$mv_lib2/steamapps/common/"
mv "$mv_lib1/steamapps/compatdata/2467050" "$mv_lib2/steamapps/compatdata/"
HOME="$mv_home" STEAM_ROOT="$mv_lib1" BSB_SYSFS_USB_DIR="" \
    bash "$mv_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$mv_lib2/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
python3 - "$mv_home/.config/openvr/openvrpaths.vrpath" "$mv_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts" "$mv_lib2" <<'PY'
import json, os, sys
vrp = json.load(open(sys.argv[1], encoding="utf-8"))
marker = json.load(open(sys.argv[2], encoding="utf-8"))
want_drv = os.path.realpath(os.path.join(sys.argv[3], "steamapps/common/Bigscreen Beyond Driver/bin/eyetracking/ETDriver"))
want_beyond = os.path.realpath(os.path.join(sys.argv[3], "steamapps/common/Bigscreen Beyond Driver"))
assert vrp["external_drivers"] == [want_drv], f"vrpath not updated after library move: {vrp}"
assert os.path.realpath(marker["beyond"]) == want_beyond, f"marker not updated after library move: {marker}"
PY

# Simulate SteamVR recreating an empty openvrpaths.vrpath; next launch heals ETDriver.
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' \
    > "$mv_home/.config/openvr/openvrpaths.vrpath"
HOME="$mv_home" STEAM_ROOT="$mv_lib1" BSB_SYSFS_USB_DIR="" \
    bash "$mv_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$mv_lib2/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
python3 - "$mv_home/.config/openvr/openvrpaths.vrpath" "$mv_lib2" <<'PY'
import json, os, sys
vrp = json.load(open(sys.argv[1], encoding="utf-8"))
want_drv = os.path.realpath(os.path.join(sys.argv[2], "steamapps/common/Bigscreen Beyond Driver/bin/eyetracking/ETDriver"))
assert vrp["external_drivers"] == [want_drv], f"vrpath reset not healed on launch: {vrp}"
PY

# Simulate Steam moving lib2 -> lib3 and user uninstalling immediately without launching first.
mv "$mv_lib2/steamapps/common/Bigscreen Beyond Driver" "$mv_lib3/steamapps/common/"
mv "$mv_lib2/steamapps/compatdata/2467050" "$mv_lib3/steamapps/compatdata/"
HOME="$mv_home" STEAM_ROOT="$mv_lib1" \
    bash "$mv_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$mv_lib3/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && \
   ! -e "$mv_lib3/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" && \
   ! -e "$mv_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: uninstall did not clean moved library without prior launch" >&2
    exit 1
}
python3 - "$mv_home/.config/openvr/openvrpaths.vrpath" "$mv_lib3/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json" <<'PY'
import json, sys
vrp = json.load(open(sys.argv[1], encoding="utf-8"))
cfg = json.load(open(sys.argv[2], encoding="utf-8"))
assert vrp["external_drivers"] == [], f"stale moved ETDriver remained after uninstall: {vrp}"
assert cfg["steamvr_path"] == r"C:\Program Files (x86)\Steam\steamapps\common\SteamVR", f"steamvr_path not reverted in moved library: {cfg}"
PY

# 12. Re-audit regression suite: SteamVR move, corrupt manifest, appmanifest priority,
#     backup 0600 hardening, shadow alias, surrogate JSON, phantom 0&0&0&0, '..' bridge path.
ra_home="$tmp/ra-home"
ra_lib1="$tmp/ra-lib1"
ra_lib2="$tmp/ra-lib2"
ra_svr1="$tmp/ra-steamvr-old"
ra_svr2="$tmp/ra-steamvr-new"
mkdir -p "$ra_home/.config/openvr" \
         "$ra_svr1/bin/linux64" "$ra_svr2/bin/linux64" \
         "$ra_lib1/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$ra_lib1/steamapps/compatdata/2467050/pfx/drive_c" \
         "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$ra_lib2/steamapps/compatdata/2467050/pfx/drive_c"
touch "$ra_svr1/steamvr.vrmanifest" "$ra_svr2/steamvr.vrmanifest"
touch "$ra_lib1/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
touch "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$ra_lib2/steamapps/appmanifest_2467050.acf"
printf '{"steamvr_path":"C:\\\\BSB-STEAMVR\\\\","serial":"\\ud800","eyetracking":{"et_enabled":false}}\n' \
    > "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json"
printf '{"steamvr_path":"C:\\\\BSB-STEAMVR\\\\"}\n' \
    > "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json.bsb-et-bak"
chmod 755 "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json.bsb-et-bak"
cat > "$ra_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid":"vrpathreg","version":1,"runtime":["$ra_svr1"],"external_drivers":[]}
JSON
cat > "$ra_lib1/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$ra_lib1"
	}
	"1"
	{
		"path"		"$ra_lib2"
	}
}
VDF

# appmanifest_2467050.acf selects lib2 over stale duplicate in lib1, tightens backup mode to 0600,
# and handles escaped unpaired surrogate without crashing.
HOME="$ra_home" STEAM_ROOT="$ra_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ ! -e "$ra_lib1/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && \
   -x "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: appmanifest_2467050.acf did not beat stale duplicate in primary library" >&2
    exit 1
}
bak_mode=$(stat -c '%a' "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json.bsb-et-bak")
[[ "$bak_mode" == "600" ]] || {
    echo "FAIL: pre-existing settings backup not tightened to 0600 (got $bak_mode)" >&2
    exit 1
}
# Repeat install also tightens a loosened backup even when settings are already up to date.
chmod 644 "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json.bsb-et-bak"
HOME="$ra_home" STEAM_ROOT="$ra_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ $(stat -c '%a' "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json.bsb-et-bak") == "600" ]] || {
    echo "FAIL: repeat install did not tighten loosened settings backup to 0600" >&2
    exit 1
}

# SteamVR runtime move + corrupt manifest heal on launch; non-shadow settings warn without mutating.
rm -rf "$ra_svr1"
cat > "$ra_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid":"vrpathreg","version":1,"runtime":["$ra_svr2"],"external_drivers":[]}
JSON
printf '{oops\n' > "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/eyetracking/ETDriver/driver.vrdrivermanifest"
HOME="$ra_home" STEAM_ROOT="$ra_lib1" BSB_SYSFS_USB_DIR="" \
    bash "$ra_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
[[ $(readlink "$ra_lib2/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/steamvr.vrmanifest") == "$ra_svr2/steamvr.vrmanifest" ]] || {
    printf '%s\n' 'FAIL: SteamVR move did not refresh C:\bsb-steamvr shadow links' >&2
    exit 1
}
python3 - "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/eyetracking/ETDriver/driver.vrdrivermanifest" <<'PY'
import json, sys
assert json.load(open(sys.argv[1], encoding="utf-8"))["name"] == "BeyondEyetracking"
PY

# Reject '..' in BSB_ET_BRIDGE_LINUX_PATH.
if HOME="$ra_home" BSB_ET_BRIDGE_LINUX_PATH="$ra_home/.cache/a/../beyond-et/gaze.bin" \
   bash "$ra_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
   true "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" 2>/dev/null; then
    echo "FAIL: launch-beyond accepted '..' segment in BSB_ET_BRIDGE_LINUX_PATH" >&2
    exit 1
fi

# Warn (without overwriting) when beyond_settings.json has non-shadow steamvr_path.
printf '{"steamvr_path":"D:\\\\Other\\\\SteamVR"}\n' > "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json"
ra_note=$(HOME="$ra_home" STEAM_ROOT="$ra_lib1" BSB_SYSFS_USB_DIR="" \
    bash "$ra_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" 2>&1)
[[ "$ra_note" == *"steamvr_path in beyond_settings.json is not C:\\bsb-steamvr"* ]] || {
    echo "FAIL: expected non-shadow settings note, got: $ra_note" >&2
    exit 1
}

# Uninstall reverts Win32 alias C:\BSB-STEAMVR\ to default SteamVR (not alias from backup) + preserves surrogate.
printf '{"steamvr_path":"C:\\\\BSB-STEAMVR\\\\","serial":"\\ud800"}\n' \
    > "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json"
HOME="$ra_home" STEAM_ROOT="$ra_lib1" \
    bash "$ra_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
python3 - "$ra_lib2/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8"))
assert cfg["steamvr_path"] == r"C:\Program Files (x86)\Steam\steamapps\common\SteamVR", f"alias restored: {cfg}"
assert cfg["serial"] == "\ud800"
PY

# Phantom=1 on 0&0&0&0 synthetic slot itself must be cleared when synthesized from sysfs.
reg_ph0="$tmp/phantom0.reg"
cat > "$reg_ph0" <<'REG'
WINE REGISTRY Version 2

[System\\ControlSet001\\Enum\\USB\\VID_35BD&PID_0202\\0&0&0&0] 1
"Phantom"=dword:00000001
REG
python3 "$tmp/repo/scripts/fix-camera-registry.py" --sysfs-usb-dir "$mock_sysfs" "$reg_ph0" >/dev/null 2>&1
if grep -qi '"Phantom"' "$reg_ph0"; then
    echo "FAIL: Phantom=1 remained on synthesized 0&0&0&0 slot" >&2
    exit 1
fi
ph0_noop=$(python3 "$tmp/repo/scripts/fix-camera-registry.py" --sysfs-usb-dir "$mock_sysfs" "$reg_ph0" 2>&1)
[[ "$ph0_noop" == *"nothing to do"* ]] || {
    echo "FAIL: repeat pass after clearing Phantom on 0&0&0&0 not no-op: $ph0_noop" >&2
    exit 1
}

# 13. Red-team regressions: umask 0002 (Ubuntu default), resourceOnly:true manifest heal,
#     uninitialized prefix preflight in secondary library, and appmanifest beating stale saved path on uninstall.
rt_home="$tmp/rt-home"
rt_lib1="$tmp/rt-lib1"
rt_lib2="$tmp/rt-lib2"
mkdir -p "$rt_home/.config/openvr" \
         "$rt_lib1/steamapps/common/SteamVR/bin/linux64" \
         "$rt_lib1/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$rt_lib1/steamapps/compatdata/2467050/pfx/drive_c" \
         "$rt_lib2/steamapps/common/Bigscreen Beyond Driver/bin"
touch "$rt_lib1/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
touch "$rt_lib2/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$rt_lib2/steamapps/appmanifest_2467050.acf"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' \
    > "$rt_home/.config/openvr/openvrpaths.vrpath"
cat > "$rt_lib1/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$rt_lib1"
	}
	"1"
	{
		"path"		"$rt_lib2"
	}
}
VDF

# Uninitialized prefix in lib2 must fail preflight rather than silently using stale compatdata in lib1.
if (umask 0002 && HOME="$rt_home" STEAM_ROOT="$rt_lib1" bash "$tmp/repo/scripts/install.sh" 2>/dev/null); then
    echo "FAIL: install silently used leftover compatdata in lib1 instead of requiring prefix in lib2" >&2
    exit 1
fi

# Now initialize lib2 prefix and run full install -> repeat install -> wipe/repair -> resourceOnly:true heal under umask 0002.
mkdir -p "$rt_lib2/steamapps/compatdata/2467050/pfx/drive_c"
printf '{"steamvr_path":"C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\common\\\\SteamVR"}\n' \
    > "$rt_lib2/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json"
(umask 0002 && HOME="$rt_home" STEAM_ROOT="$rt_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null)
(umask 0002 && HOME="$rt_home" STEAM_ROOT="$rt_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null)
[[ $(stat -c '%a' "$rt_home/.local/share/beyond-eyetracking") == "755" && \
   $(stat -c '%a' "$rt_home/.local/share/beyond-eyetracking/bin") == "755" ]] || {
    echo "FAIL: umask 0002 created group-writable install directories" >&2
    exit 1
}
rm -f "$rt_lib2/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe"
printf '{"alwaysActivate":true,"name":"BeyondEyetracking","directory":"","resourceOnly":true,"hmd_presence":[]}\n' \
    > "$rt_lib2/steamapps/common/Bigscreen Beyond Driver/bin/eyetracking/ETDriver/driver.vrdrivermanifest"
(umask 0002 && HOME="$rt_home" STEAM_ROOT="$rt_lib1" BSB_SYSFS_USB_DIR="" \
    bash "$rt_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$rt_lib2/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1)
[[ -x "$rt_lib2/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: launch-beyond did not repair after umask 0002 install" >&2
    exit 1
}
python3 - "$rt_lib2/steamapps/common/Bigscreen Beyond Driver/bin/eyetracking/ETDriver/driver.vrdrivermanifest" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
assert m["resourceOnly"] is False and m["alwaysActivate"] is True, f"manifest not repaired: {m}"
PY

# Simulate copied install + appmanifest moved to lib1 while stale lib2 executable & saved marker remain.
cp -a "$rt_lib2/steamapps/common/Bigscreen Beyond Driver/." "$rt_lib1/steamapps/common/Bigscreen Beyond Driver/"
mv "$rt_lib2/steamapps/appmanifest_2467050.acf" "$rt_lib1/steamapps/appmanifest_2467050.acf"
(umask 0002 && HOME="$rt_home" STEAM_ROOT="$rt_lib1" bash "$rt_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null)
[[ ! -e "$rt_lib1/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: uninstall did not prefer authoritative appmanifest over stale saved path" >&2
    exit 1
}
python3 - "$rt_lib1/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["steamvr_path"] == r"C:\Program Files (x86)\Steam\steamapps\common\SteamVR", f"active library settings not reverted: {d}"
PY

# 14. Convergence pass 1 regressions: symlinked game folder, BOM+// vrpath, offline unrelated driver,
#     synthetic camera retirement + Wine-style zero-write no-op, dual-shadow uninstall, XDG mismatch, POSIX ACL.
c1_home="$tmp/c1-home"
c1_libA="$tmp/c1-libA"
c1_libB="$tmp/c1-libB"
c1_ext="$tmp/c1-win-drive/steamapps/common/Bigscreen Beyond Driver"
mkdir -p "$c1_home/.config/openvr" "$c1_home/.local/share" \
         "$c1_libA/steamapps/common/SteamVR/bin/linux64" \
         "$c1_libA/steamapps/compatdata/2467050/pfx/drive_c" \
         "$c1_libB/steamapps/common" "$c1_libB/steamapps/compatdata" \
         "$c1_ext/bin"
touch "$c1_ext/bin/BeyondHID.exe"
ln -s "$c1_ext" "$c1_libA/steamapps/common/Bigscreen Beyond Driver"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c1_libA/steamapps/appmanifest_2467050.acf"
# UTF-8 BOM + // comment in openvrpaths.vrpath + offline unrelated driver with matching suffix.
offline_other="$tmp/unmounted-vol/bin/eyetracking/ETDriver"
python3 - "$c1_home/.config/openvr/openvrpaths.vrpath" "$c1_libA/steamapps/common/SteamVR" "$offline_other" <<'PY'
import json, sys
body = (
    "// SteamVR path registry\n"
    "{\n"
    '  "jsonid": "vrpathreg",\n'
    '  "version": 1,\n'
    f'  "runtime": [{json.dumps(sys.argv[2])},],\n'
    f'  "external_drivers": [{json.dumps(sys.argv[3])},],\n'
    "}\n"
)
with open(sys.argv[1], "wb") as f:
    f.write(b"\xef\xbb\xbf" + body.encode("utf-8"))
PY
cat > "$c1_libA/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c1_libA"
	}
	"1"
	{
		"path"		"$c1_libB"
	}
}
VDF
if command -v setfacl >/dev/null 2>&1; then
    setfacl -m d:u::rwx,d:g::rwx,d:o::rx "$c1_home/.local/share" 2>/dev/null || true
fi

# Symlinked game folder (with and without explicit BEYOND_DIR) + BOM+//+trailing-comma vrpath + default POSIX ACL.
HOME="$c1_home" STEAM_ROOT="$c1_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null
HOME="$c1_home" STEAM_ROOT="$c1_libA" BEYOND_DIR="$c1_libA/steamapps/common/Bigscreen Beyond Driver" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
HOME="$c1_home" STEAM_ROOT="$c1_libA" BEYOND_DIR="$c1_ext" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ $(stat -c '%a' "$c1_home/.local/share/beyond-eyetracking") == "755" && \
   $(stat -c '%a' "$c1_home/.local/share/beyond-eyetracking/bin") == "755" && \
   -x "$c1_libA/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: symlinked game folder / default ACL install failed" >&2
    exit 1
}
python3 - "$c1_home/.config/openvr/openvrpaths.vrpath" "$offline_other" "$c1_ext/bin/eyetracking/ETDriver" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
drivers = [os.path.realpath(x) for x in d["external_drivers"]]
assert os.path.realpath(sys.argv[2]) in drivers, f"offline unrelated driver was wrongly pruned: {drivers}"
assert os.path.realpath(sys.argv[3]) in drivers, f"Beyond ETDriver missing: {drivers}"
PY

# Copy game + compatdata to libB, move appmanifest to libB (leaving old shadow in libA), and uninstall under mismatched XDG_DATA_HOME.
cp -a "$c1_ext/." "$c1_libB/steamapps/common/Bigscreen Beyond Driver/"
cp -a "$c1_libA/steamapps/compatdata/2467050" "$c1_libB/steamapps/compatdata/2467050"
mv "$c1_libA/steamapps/appmanifest_2467050.acf" "$c1_libB/steamapps/appmanifest_2467050.acf"
# Move-repair while openvrpaths.vrpath is temporarily absent must NOT advance the marker before pruning old driver.
mv "$c1_home/.config/openvr/openvrpaths.vrpath" "$c1_home/.config/openvr/openvrpaths.vrpath.away"
HOME="$c1_home" STEAM_ROOT="$c1_libA" BSB_SYSFS_USB_DIR="" \
    bash "$c1_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c1_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
mv "$c1_home/.config/openvr/openvrpaths.vrpath.away" "$c1_home/.config/openvr/openvrpaths.vrpath"
HOME="$c1_home" XDG_DATA_HOME="$tmp/other-xdg" STEAM_ROOT="$c1_libA" \
    bash "$c1_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c1_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c1_libA/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c1_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: uninstall left active/saved shadow or install_dir behind" >&2
    exit 1
}
python3 - "$c1_home/.config/openvr/openvrpaths.vrpath" "$offline_other" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1], encoding="utf-8-sig"))
drivers = [os.path.realpath(x) for x in d["external_drivers"]]
assert drivers == [os.path.realpath(sys.argv[2])], f"stale symlinked ETDriver remained after uninstall: {drivers}"
PY

# Wine-style system.reg (no bare DeviceClasses parent header) must be a zero-write no-op,
# and adding a real service-backed instance must retire synthetic 0&0&0&0 (Linked=0).
reg_retire="$tmp/retire.reg"
printf 'WINE REGISTRY Version 2\n' > "$reg_retire"
python3 "$tmp/repo/scripts/fix-camera-registry.py" --sysfs-usb-dir "$mock_sysfs" "$reg_retire" >/dev/null 2>&1
if grep -qF '[System\\ControlSet001\\Control\\DeviceClasses\\{35BD0202-0000-0000-0000-000000000001}]' "$reg_retire"; then
    echo "FAIL: fix-camera-registry wrote bare value-less DeviceClasses parent header" >&2
    exit 1
fi
cat >> "$reg_retire" <<'REG'

[System\\ControlSet001\\Enum\\USB\\VID_35BD&PID_0202\\realinst] 2
"Service"="wineusb"
REG
python3 "$tmp/repo/scripts/fix-camera-registry.py" --sysfs-usb-dir "$mock_sysfs" "$reg_retire" >/dev/null 2>&1
python3 - "$reg_retire" <<'PY'
import sys
text = open(sys.argv[1], encoding="utf-8").read()
syn_hdr = r"[System\\ControlSet001\\Control\\DeviceClasses\\{35BD0202-0000-0000-0000-000000000001}\\##?#USB#VID_35BD&PID_0202#0&0&0&0#{35BD0202-0000-0000-0000-000000000001}\\#\\Control]"
real_hdr = r"[System\\ControlSet001\\Control\\DeviceClasses\\{35BD0202-0000-0000-0000-000000000001}\\##?#USB#VID_35BD&PID_0202#realinst#{35BD0202-0000-0000-0000-000000000001}\\#\\Control]"
def get_sec(hdr):
    i = text.index(hdr)
    j = text.find("\n[", i + 1)
    return text[i:] if j < 0 else text[i:j]
assert '"Linked"=dword:00000000' in get_sec(syn_hdr), "synthetic 0&0&0&0 not retired"
assert '"Linked"=dword:00000001' in get_sec(real_hdr), "real instance not linked"
PY

# 15. Convergence pass 4 regressions: explicit BEYOND_DIR under dual manifests, launch-time repair on
#     physical symlink target without STEAM_COMPAT_DATA_PATH, failed full-install move marker retention,
#     offline game directory uninstall retention (+ --force), and EACCES on openvr config dir.
c4_home="$tmp/c4-home"
c4_libA="$tmp/c4-libA"
c4_libB="$tmp/c4-libB"
c4_ext="$tmp/c4-ext/steamapps/common/Bigscreen Beyond Driver"
mkdir -p "$c4_home/.config/openvr" "$c4_home/.local/share" \
         "$c4_libA/steamapps/common/SteamVR/bin/linux64" \
         "$c4_libA/steamapps/compatdata" \
         "$c4_libB/steamapps/common" \
         "$c4_libB/steamapps/compatdata/2467050/pfx/drive_c" \
         "$c4_ext/bin"
touch "$c4_ext/bin/BeyondHID.exe"
printf 'WINE REGISTRY Version 2\n' > "$c4_libB/steamapps/compatdata/2467050/pfx/system.reg"
printf '{"steamvr_path":"C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\common\\\\SteamVR"}\n' \
    > "$c4_ext/bin/beyond_settings.json"
ln -s "$c4_ext" "$c4_libA/steamapps/common/Bigscreen Beyond Driver"
ln -s "$c4_ext" "$c4_libB/steamapps/common/Bigscreen Beyond Driver"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c4_libA/steamapps/appmanifest_2467050.acf"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c4_libB/steamapps/appmanifest_2467050.acf"
cat > "$c4_libA/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c4_libA"
	}
	"1"
	{
		"path"		"$c4_libB"
	}
}
VDF
cat > "$c4_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c4_libA/steamapps/common/SteamVR"], "external_drivers": []}
JSON

# 15a. Explicit BEYOND_DIR pointing to libB wins over earlier libA appmanifest sharing physical target.
HOME="$c4_home" STEAM_ROOT="$c4_libA" \
    BEYOND_DIR="$c4_libB/steamapps/common/Bigscreen Beyond Driver" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ -x "$c4_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: explicit BEYOND_DIR for libB did not select libB prefix" >&2
    exit 1
}
# Dual-manifest uninstall variant: with shadows in both libA and libB and marker naming libA,
# explicit BEYOND_DIR pointing to libB must remove libB's shadow (not leave it behind).
mkdir -p "$c4_libA/steamapps/compatdata/2467050/pfx/drive_c"
HOME="$c4_home" STEAM_ROOT="$c4_libA" \
    BEYOND_DIR="$c4_libA/steamapps/common/Bigscreen Beyond Driver" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
HOME="$c4_home" STEAM_ROOT="$c4_libA" \
    BEYOND_DIR="$c4_libB/steamapps/common/Bigscreen Beyond Driver" \
    bash "$c4_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c4_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c4_libA/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: explicit BEYOND_DIR uninstall under dual manifests left shadow behind" >&2
    exit 1
}
rm -rf "$c4_libA/steamapps/compatdata/2467050"
HOME="$c4_home" STEAM_ROOT="$c4_libA" \
    BEYOND_DIR="$c4_libB/steamapps/common/Bigscreen Beyond Driver" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null

# 15b. Launch-time repair with STEAM_COMPAT_DATA_PATH unset and physical target path resolves owning libB.
rm -f "$c4_libA/steamapps/appmanifest_2467050.acf"
rm -rf "$c4_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr"
HOME="$c4_home" STEAM_ROOT="$c4_libA" BSB_SYSFS_USB_DIR="$mock_sysfs" \
    bash "$c4_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c4_ext/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -x "$c4_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: launch-beyond repair via physical target did not restore libB shadow" >&2
    exit 1
}
grep -q '"FriendlyName"="Bigeye"' "$c4_libB/steamapps/compatdata/2467050/pfx/system.reg" || {
    echo "FAIL: launch-beyond via physical target did not update libB system.reg" >&2
    exit 1
}
python3 - "$c4_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts" \
          "$c4_libB/steamapps/compatdata/2467050" <<'PY'
import json, os, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
assert os.path.realpath(m["compat_data"]) == os.path.realpath(sys.argv[2]), f"marker compat overwritten: {m}"
PY

# 15c. Offline game volume during uninstall must fail and retain shadow, marker, and uninstaller for retry.
mv "$tmp/c4-ext" "$tmp/c4-ext-offline"
if HOME="$c4_home" STEAM_ROOT="$c4_libA" \
   bash "$c4_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    echo "FAIL: uninstall succeeded while recorded game directory was offline" >&2
    exit 1
fi
[[ -d "$c4_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" && \
   -x "$c4_home/.local/share/beyond-eyetracking/uninstall.sh" && \
   -f "$c4_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts" ]] || {
    echo "FAIL: offline uninstall deleted shadow or retry scripts" >&2
    exit 1
}
mv "$tmp/c4-ext-offline" "$tmp/c4-ext"
# Absent settings file inside an accessible game dir still uninstalls cleanly.
mv "$c4_ext/bin/beyond_settings.json" "$c4_ext/bin/beyond_settings.json.hold"
HOME="$c4_home" STEAM_ROOT="$c4_libA" bash "$c4_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c4_home/.local/share/beyond-eyetracking" && \
   ! -e "$c4_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: uninstall failed when settings file was absent inside accessible game dir" >&2
    exit 1
}
mv "$c4_ext/bin/beyond_settings.json.hold" "$c4_ext/bin/beyond_settings.json"
# Reinstall before testing inaccessible openvr dir.
HOME="$c4_home" STEAM_ROOT="$c4_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null

# 15d. Inaccessible openvr config dir (mode 000) must fail uninstall and retain retry state.
chmod 000 "$c4_home/.config/openvr"
if HOME="$c4_home" STEAM_ROOT="$c4_libA" \
   bash "$c4_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    chmod 755 "$c4_home/.config/openvr"
    echo "FAIL: uninstall succeeded despite inaccessible openvr config dir" >&2
    exit 1
fi
chmod 755 "$c4_home/.config/openvr"
[[ -x "$c4_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    echo "FAIL: uninstall removed retry scripts despite EACCES on openvr dir" >&2
    exit 1
}
# Retry uninstall now succeeds cleanly and clears openvrpaths.vrpath + beyond_settings.json + shadow.
HOME="$c4_home" STEAM_ROOT="$c4_libA" \
    bash "$c4_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c4_home/.local/share/beyond-eyetracking" && \
   ! -e "$c4_ext/bin/bsb_launcher.exe" && \
   ! -e "$c4_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: uninstall retry left artifacts behind" >&2
    exit 1
}
python3 - "$c4_home/.config/openvr/openvrpaths.vrpath" "$c4_ext/bin/beyond_settings.json" <<'PY'
import json, sys
vrp = json.load(open(sys.argv[1], encoding="utf-8"))
assert not (vrp.get("external_drivers") or []), f"driver still registered after retry: {vrp}"
cfg = json.load(open(sys.argv[2], encoding="utf-8"))
assert cfg["steamvr_path"] == r"C:\Program Files (x86)\Steam\steamapps\common\SteamVR", f"settings not reverted: {cfg}"
PY

# 15e. Failed full reinstall after a library move must preserve previous driver marker for retry & uninstall.
c4_moveA="$tmp/c4-moveA"
c4_moveB="$tmp/c4-moveB"
mkdir -p "$c4_moveA/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c4_moveA/steamapps/compatdata/2467050/pfx/drive_c" \
         "$c4_moveB/steamapps/common" "$c4_moveB/steamapps/compatdata"
touch "$c4_moveA/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c4_moveA/steamapps/appmanifest_2467050.acf"
cat > "$c4_moveA/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c4_moveA"
	}
	"1"
	{
		"path"		"$c4_moveB"
	}
}
VDF
HOME="$c4_home" STEAM_ROOT="$c4_moveA" STEAMVR_DIR="$c4_libA/steamapps/common/SteamVR" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c4_moveA/steamapps/common/Bigscreen Beyond Driver" "$c4_moveB/steamapps/common/"
mv "$c4_moveA/steamapps/compatdata/2467050" "$c4_moveB/steamapps/compatdata/"
mv "$c4_moveA/steamapps/appmanifest_2467050.acf" "$c4_moveB/steamapps/appmanifest_2467050.acf"
chmod 555 "$c4_home/.config/openvr"
if HOME="$c4_home" STEAM_ROOT="$c4_moveA" STEAMVR_DIR="$c4_libA/steamapps/common/SteamVR" \
   bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    chmod 755 "$c4_home/.config/openvr"
    echo "FAIL: install succeeded with read-only openvr dir" >&2
    exit 1
fi
chmod 755 "$c4_home/.config/openvr"
HOME="$c4_home" STEAM_ROOT="$c4_moveA" STEAMVR_DIR="$c4_libA/steamapps/common/SteamVR" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
python3 - "$c4_home/.config/openvr/openvrpaths.vrpath" \
          "$c4_moveB/steamapps/common/Bigscreen Beyond Driver/bin/eyetracking/ETDriver" <<'PY'
import json, os, sys
vrp = json.load(open(sys.argv[1], encoding="utf-8"))
drivers = [os.path.realpath(x) for x in vrp.get("external_drivers") or []]
assert drivers == [os.path.realpath(sys.argv[2])], f"old moveA driver was not pruned on retry: {drivers}"
PY
# Explicit --force uninstall still cleans up when game directory was permanently removed.
rm -rf "$c4_moveB/steamapps/common/Bigscreen Beyond Driver"
HOME="$c4_home" STEAM_ROOT="$c4_moveA" \
    bash "$c4_home/.local/share/beyond-eyetracking/uninstall.sh" --force >/dev/null
[[ ! -e "$c4_home/.local/share/beyond-eyetracking" && \
   ! -e "$c4_moveB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: uninstall --force did not clean up after game deletion" >&2
    exit 1
}

# 16. Convergence pass 5 regressions: offline secondary library under STEAM_ROOT, ambiguous physical
#     launch disambiguation, missing shadow symlink repair, phantom synthetic camera retirement,
#     unreadable settings backup, and dangling openvrpaths.vrpath symlink.
c5_home="$tmp/c5-home"
c5_libA="$tmp/c5-libA"
c5_libB="$tmp/c5-libB"
c5_ext="$tmp/c5-ext/steamapps/common/Bigscreen Beyond Driver"
c5_vrvol="$tmp/c5-vrvol"
mkdir -p "$c5_home/.config/openvr" "$c5_home/.local/share" "$c5_vrvol" \
         "$c5_libA/steamapps/common/SteamVR/bin/linux64" \
         "$c5_libA/steamapps/compatdata/2467050/pfx/drive_c" \
         "$c5_libB/steamapps/common" \
         "$c5_libB/steamapps/compatdata/2467050/pfx/drive_c" \
         "$c5_ext/bin"
touch "$c5_libA/steamapps/common/SteamVR/bin/linux64/vrserver"
touch "$c5_ext/bin/BeyondHID.exe"
printf 'WINE REGISTRY Version 2\n' > "$c5_libA/steamapps/compatdata/2467050/pfx/system.reg"
printf 'WINE REGISTRY Version 2\n' > "$c5_libB/steamapps/compatdata/2467050/pfx/system.reg"
printf '{"steamvr_path":"D:\\\\VR"}\n' > "$c5_ext/bin/beyond_settings.json"
ln -s "$c5_ext" "$c5_libA/steamapps/common/Bigscreen Beyond Driver"
ln -s "$c5_ext" "$c5_libB/steamapps/common/Bigscreen Beyond Driver"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c5_libA/steamapps/appmanifest_2467050.acf"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c5_libB/steamapps/appmanifest_2467050.acf"
cat > "$c5_libA/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c5_libA"
	}
	"1"
	{
		"path"		"$c5_libB"
	}
}
VDF
cat > "$c5_vrvol/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c5_libA/steamapps/common/SteamVR"], "external_drivers": []}
JSON
ln -s "$c5_vrvol/openvrpaths.vrpath" "$c5_home/.config/openvr/openvrpaths.vrpath"

# 16a. Dual manifests + physical path: without marker it is ambiguous (must fail); once installed to
#      libB, physical-path launch disambiguates via trusted marker and repairs libB (not libA).
if HOME="$c5_home" STEAM_ROOT="$c5_libA" \
   bash "$tmp/repo/scripts/launch-beyond.sh" true "$c5_ext/bin/BeyondHID.exe" >/dev/null 2>&1; then
    echo "FAIL: launch-beyond did not reject ambiguous physical path without marker" >&2
    exit 1
fi
HOME="$c5_home" STEAM_ROOT="$c5_libA" \
    BEYOND_DIR="$c5_libB/steamapps/common/Bigscreen Beyond Driver" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
rm -rf "$c5_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr"
HOME="$c5_home" STEAM_ROOT="$c5_libA" BSB_SYSFS_USB_DIR="$mock_sysfs" \
    bash "$c5_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c5_ext/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -x "$c5_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" && \
   ! -e "$c5_libA/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: physical-path launch with dual manifests repaired wrong library" >&2
    exit 1
}
grep -q '"FriendlyName"="Bigeye"' "$c5_libB/steamapps/compatdata/2467050/pfx/system.reg" || {
    echo "FAIL: physical-path launch with dual manifests missed libB system.reg" >&2
    exit 1
}

# 16b. Deleting a single expected link (bin/linux64) inside an otherwise intact shadow triggers repair.
rm -f "$c5_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/linux64"
HOME="$c5_home" STEAM_ROOT="$c5_libA" BSB_SYSFS_USB_DIR="" \
    bash "$c5_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c5_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -L "$c5_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/linux64" && \
   -f "$c5_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/linux64/vrserver" ]] || {
    echo "FAIL: launch-beyond did not restore deleted bin/linux64 shadow link" >&2
    exit 1
}

# 16c. Unreadable settings backup (mode 000) must fail uninstall without writing default steamvr_path.
chmod 000 "$c5_ext/bin/beyond_settings.json.bsb-et-bak"
if HOME="$c5_home" STEAM_ROOT="$c5_libA" \
   BEYOND_DIR="$c5_libB/steamapps/common/Bigscreen Beyond Driver" \
   bash "$c5_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    chmod 600 "$c5_ext/bin/beyond_settings.json.bsb-et-bak"
    echo "FAIL: uninstall succeeded despite unreadable settings backup" >&2
    exit 1
fi
chmod 600 "$c5_ext/bin/beyond_settings.json.bsb-et-bak"
[[ -x "$c5_home/.local/share/beyond-eyetracking/uninstall.sh" && \
   -d "$c5_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: unreadable backup uninstall deleted shadow or retry scripts" >&2
    exit 1
}
python3 - "$c5_ext/bin/beyond_settings.json" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8"))
assert cfg["steamvr_path"] == r"C:\bsb-steamvr", f"settings overwritten despite unreadable backup: {cfg}"
PY

# 16d. Dangling openvrpaths.vrpath symlink (offline volume) must fail uninstall and retain retry state.
mv "$c5_vrvol" "${c5_vrvol}.offline"
if HOME="$c5_home" STEAM_ROOT="$c5_libA" \
   BEYOND_DIR="$c5_libB/steamapps/common/Bigscreen Beyond Driver" \
   bash "$c5_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    mv "${c5_vrvol}.offline" "$c5_vrvol"
    echo "FAIL: uninstall succeeded despite dangling openvrpaths.vrpath symlink" >&2
    exit 1
fi
mv "${c5_vrvol}.offline" "$c5_vrvol"
[[ -x "$c5_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    echo "FAIL: dangling vrpath uninstall deleted retry scripts" >&2
    exit 1
}
# Restore and complete uninstall: must restore original D:\VR and remove driver registration.
HOME="$c5_home" STEAM_ROOT="$c5_libA" \
    BEYOND_DIR="$c5_libB/steamapps/common/Bigscreen Beyond Driver" \
    bash "$c5_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
python3 - "$c5_vrvol/openvrpaths.vrpath" "$c5_ext/bin/beyond_settings.json" <<'PY'
import json, sys
vrp = json.load(open(sys.argv[1], encoding="utf-8"))
assert not (vrp.get("external_drivers") or []), f"driver still registered: {vrp}"
cfg = json.load(open(sys.argv[2], encoding="utf-8"))
assert cfg["steamvr_path"] == r"D:\VR", f"original D:\\VR backup not restored: {cfg}"
PY

# 16e. Unmounting an entire secondary Steam library under explicit STEAM_ROOT must fail uninstall
#      and preserve install_dir, marker, openvrpaths registration, and offline files until remounted.
c5_secA="$tmp/c5-secA"
c5_secB="$tmp/c5-secB"
mkdir -p "$c5_secA/steamapps/common/SteamVR/bin/linux64" \
         "$c5_secB/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c5_secB/steamapps/compatdata/2467050/pfx/drive_c"
touch "$c5_secB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
printf '{"steamvr_path":"C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\common\\\\SteamVR"}\n' \
    > "$c5_secB/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c5_secB/steamapps/appmanifest_2467050.acf"
cat > "$c5_secA/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c5_secA"
	}
	"1"
	{
		"path"		"$c5_secB"
	}
}
VDF
HOME="$c5_home" STEAM_ROOT="$c5_secA" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c5_secB" "${c5_secB}.offline"
if HOME="$c5_home" STEAM_ROOT="$c5_secA" \
   bash "$c5_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    mv "${c5_secB}.offline" "$c5_secB"
    echo "FAIL: uninstall succeeded while entire secondary library was offline under STEAM_ROOT" >&2
    exit 1
fi
mv "${c5_secB}.offline" "$c5_secB"
[[ -x "$c5_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    echo "FAIL: offline secondary library uninstall removed retry scripts" >&2
    exit 1
}
python3 - "$c5_vrvol/openvrpaths.vrpath" \
          "$c5_secB/steamapps/common/Bigscreen Beyond Driver/bin/eyetracking/ETDriver" <<'PY'
import json, os, sys
vrp = json.load(open(sys.argv[1], encoding="utf-8"))
drivers = [os.path.realpath(x) for x in vrp.get("external_drivers") or []]
assert os.path.realpath(sys.argv[2]) in drivers, f"offline abort wrongly unregistered driver: {drivers}"
PY
HOME="$c5_home" STEAM_ROOT="$c5_secA" \
    bash "$c5_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c5_home/.local/share/beyond-eyetracking" && \
   ! -e "$c5_secB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: remounted secondary library uninstall retry left artifacts" >&2
    exit 1
}

# 16f. Phantom synthetic 0&0&0&0 camera Enum entry must still have its Linked=1 retired when real instance exists.
reg_phantom_syn="$tmp/phantom-syn.reg"
cat > "$reg_phantom_syn" <<'REG'
WINE REGISTRY Version 2

[System\\ControlSet001\\Enum\\USB\\VID_35BD&PID_0202\\0&0&0&0] 1
"FriendlyName"="Bigeye"
"Phantom"=dword:00000001

[System\\ControlSet001\\Control\\DeviceClasses\\{35BD0202-0000-0000-0000-000000000001}\\##?#USB#VID_35BD&PID_0202#0&0&0&0#{35BD0202-0000-0000-0000-000000000001}\\#\\Control] 1
"Linked"=dword:00000001

[System\\ControlSet001\\Enum\\USB\\VID_35BD&PID_0202\\realinst] 2
"Service"="wineusb"
REG
python3 -B "$tmp/repo/scripts/fix-camera-registry.py" --sysfs-usb-dir "$mock_sysfs" "$reg_phantom_syn" >/dev/null 2>&1
python3 - "$reg_phantom_syn" <<'PY'
import sys
text = open(sys.argv[1], encoding="utf-8").read()
syn_hdr = r"[System\\ControlSet001\\Control\\DeviceClasses\\{35BD0202-0000-0000-0000-000000000001}\\##?#USB#VID_35BD&PID_0202#0&0&0&0#{35BD0202-0000-0000-0000-000000000001}\\#\\Control]"
real_hdr = r"[System\\ControlSet001\\Control\\DeviceClasses\\{35BD0202-0000-0000-0000-000000000001}\\##?#USB#VID_35BD&PID_0202#realinst#{35BD0202-0000-0000-0000-000000000001}\\#\\Control]"
def get_sec(hdr):
    i = text.index(hdr)
    j = text.find("\n[", i + 1)
    return text[i:] if j < 0 else text[i:j]
assert '"Linked"=dword:00000000' in get_sec(syn_hdr), "phantom synthetic 0&0&0&0 not retired"
assert '"Linked"=dword:00000001' in get_sec(real_hdr), "real instance not linked"
PY

# 17. Convergence pass 6 regressions: openvrpaths symlink/.. preservation, stale copy vs offline
#     library guard, unlisted library under STEAM_ROOT fail-closed, offline symlinked compatdata,
#     previous prefix shadow cleanup on move repair, and corrupt/truncated .bsb-et-bak rejection.
c6_home="$tmp/c6-home"
c6_tree="$tmp/c6-vrpath-tree"
mkdir -p "$c6_home/.config/openvr" "$c6_home/.local/share" "$c6_tree/volume/sub"
ln -s "volume/sub" "$c6_tree/link"
printf '{"external_drivers":["%s/drv1"]}\n' "$c6_tree" > "$c6_tree/volume/openvrpaths.vrpath"
printf '{"external_drivers":[]}\n' > "$c6_tree/openvrpaths.vrpath"

# 17a. openvrpaths.py must not lexically collapse symlink/.. in VR_PATHREG_OVERRIDE.
VR_PATHREG_OVERRIDE="$c6_tree/link/../openvrpaths.vrpath" \
    python3 -B "$tmp/repo/scripts/openvrpaths.py" remove "$c6_tree/drv1"
VR_PATHREG_OVERRIDE="$c6_tree/link/../openvrpaths.vrpath" \
    python3 -B "$tmp/repo/scripts/openvrpaths.py" add "$c6_tree/drv2"
python3 - "$c6_tree/volume/openvrpaths.vrpath" "$c6_tree/openvrpaths.vrpath" "$c6_tree/drv2" <<'PY'
import json, os, sys
real_v = json.load(open(sys.argv[1], encoding="utf-8"))
sib_v = json.load(open(sys.argv[2], encoding="utf-8"))
assert real_v["external_drivers"] == [os.path.realpath(sys.argv[3])], f"kernel target untouched: {real_v}"
assert sib_v["external_drivers"] == [], f"wrong lexical sibling modified: {sib_v}"
PY

# 17b. Stale manifest-less copy in libA must NOT defeat offline-library guard when libB is unmounted,
#      and removing libB from libraryfolders.vdf under STEAM_ROOT must fail closed.
c6_libA="$tmp/c6-libA"
c6_libB="$tmp/c6-libB"
c6_pfxvol="$tmp/c6-pfxvol"
mkdir -p "$c6_libA/steamapps/common/SteamVR/bin/linux64" \
         "$c6_libA/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c6_libA/steamapps/compatdata/2467050/pfx/drive_c" \
         "$c6_libB/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c6_libB/steamapps/compatdata" \
         "$c6_pfxvol/2467050/pfx/drive_c"
touch "$c6_libA/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
touch "$c6_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
ln -s "$c6_pfxvol/2467050" "$c6_libB/steamapps/compatdata/2467050"
printf '{"steamvr_path":"D:/VR"}\n' > "$c6_libB/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c6_libB/steamapps/appmanifest_2467050.acf"
cat > "$c6_libA/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c6_libA"
	}
	"1"
	{
		"path"		"$c6_libB"
	}
}
VDF
cat > "$c6_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c6_libA/steamapps/common/SteamVR"], "external_drivers": []}
JSON
HOME="$c6_home" STEAM_ROOT="$c6_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null

# Unmount libB while stale manifest-less copy remains in libA -> uninstall MUST fail closed.
mv "$c6_libB" "${c6_libB}.offline"
if HOME="$c6_home" STEAM_ROOT="$c6_libA" \
   bash "$c6_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    mv "${c6_libB}.offline" "$c6_libB"
    echo "FAIL: stale manifest-less copy bypassed offline-library guard" >&2
    exit 1
fi
mv "${c6_libB}.offline" "$c6_libB"
[[ -x "$c6_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    echo "FAIL: offline uninstall with stale copy deleted retry scripts" >&2
    exit 1
}

# 17c. Removing libB from libraryfolders.vdf under STEAM_ROOT must fail closed instead of dropping marker.
cp "$c6_libA/steamapps/libraryfolders.vdf" "$c6_libA/steamapps/libraryfolders.vdf.bak"
cat > "$c6_libA/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c6_libA"
	}
}
VDF
if HOME="$c6_home" STEAM_ROOT="$c6_libA" \
   bash "$c6_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    mv "$c6_libA/steamapps/libraryfolders.vdf.bak" "$c6_libA/steamapps/libraryfolders.vdf"
    echo "FAIL: uninstall silently dropped marker for unlisted library under STEAM_ROOT" >&2
    exit 1
fi
mv "$c6_libA/steamapps/libraryfolders.vdf.bak" "$c6_libA/steamapps/libraryfolders.vdf"
[[ -x "$c6_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    echo "FAIL: unlisted library abort deleted retry scripts" >&2
    exit 1
}

# 17d. Offline symlinked compatdata/2467050 while game is online must fail uninstall and retain retry scripts.
mv "$c6_pfxvol" "${c6_pfxvol}.offline"
if HOME="$c6_home" STEAM_ROOT="$c6_libA" \
   bash "$c6_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    mv "${c6_pfxvol}.offline" "$c6_pfxvol"
    echo "FAIL: uninstall succeeded while symlinked Proton prefix was offline" >&2
    exit 1
fi
mv "${c6_pfxvol}.offline" "$c6_pfxvol"
[[ -x "$c6_home/.local/share/beyond-eyetracking/uninstall.sh" && \
   -x "$c6_pfxvol/2467050/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: offline symlinked prefix uninstall lost retry scripts or corrupted state" >&2
    exit 1
}

# 17e. Damaged/truncated .bsb-et-bak must fail uninstall without overwriting settings with default SteamVR.
cp "$c6_libB/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json.bsb-et-bak" \
   "$tmp/c6-bak-good"
printf '{"steamvr_path":"D:/VR"\n' > "$c6_libB/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json.bsb-et-bak"
if HOME="$c6_home" STEAM_ROOT="$c6_libA" \
   bash "$c6_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    echo "FAIL: uninstall succeeded despite truncated .bsb-et-bak" >&2
    exit 1
fi
python3 - "$c6_libB/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8"))
assert cfg["steamvr_path"] == r"C:\bsb-steamvr", f"settings overwritten despite damaged backup: {cfg}"
PY
mv "$tmp/c6-bak-good" "$c6_libB/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json.bsb-et-bak"

# 17f. Move repair from libB -> libA while libB's old prefix stays online must remove libB's old shadow.
mv "$c6_libB/steamapps/appmanifest_2467050.acf" "$c6_libA/steamapps/appmanifest_2467050.acf"
cp -a "$c6_libB/steamapps/common/Bigscreen Beyond Driver/." \
      "$c6_libA/steamapps/common/Bigscreen Beyond Driver/"
HOME="$c6_home" STEAM_ROOT="$c6_libA" BSB_SYSFS_USB_DIR="" \
    bash "$c6_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c6_libA/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -x "$c6_libA/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" && \
   ! -e "$c6_pfxvol/2467050/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: move repair did not clean previous idle prefix shadow" >&2
    exit 1
}
HOME="$c6_home" STEAM_ROOT="$c6_libA" \
    bash "$c6_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c6_libA/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c6_pfxvol/2467050/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c6_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: post-move uninstall left shadow or install_dir behind" >&2
    exit 1
}
python3 - "$c6_libA/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json" <<'PY'
import json, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8"))
assert cfg["steamvr_path"] == "D:/VR", f"custom D:/VR backup not restored after move: {cfg}"
PY

# 18. Convergence pass 7 regressions: shared-pfx move deadlock avoidance, deleted cwd safety,
#     BEYOND_DIR symlink/.. resolution, EACCES on old pfx / compatdata parent, stale dangling pfx,
#     busy stale prefix check, and STEAM_COMPAT_DATA_PATH matching active marker cleaning stale prefixes.
c7_home="$tmp/c7-home"
c7_libA="$tmp/c7-libA"
c7_libB="$tmp/c7-libB"
mkdir -p "$c7_home/.config/openvr" "$c7_home/.local/share" \
         "$c7_libA/steamapps/common/SteamVR/bin/linux64" \
         "$c7_libA/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c7_libA/steamapps/common/other" \
         "$c7_libA/steamapps/compatdata/2467050/pfx/drive_c" \
         "$c7_libB/steamapps/common" \
         "$c7_libB/steamapps/compatdata/2467050"
touch "$c7_libA/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c7_libA/steamapps/appmanifest_2467050.acf"
cat > "$c7_libA/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c7_libA"
	}
	"1"
	{
		"path"		"$c7_libB"
	}
}
VDF
cat > "$c7_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c7_libA/steamapps/common/SteamVR"], "external_drivers": []}
JSON

# 18a. BEYOND_DIR with symlink/.. must resolve through kernel target, not lexical sibling.
c7_f="$tmp/c7-F"
mkdir -p "$c7_f/Bigscreen Beyond Driver/bin"
touch "$c7_f/Bigscreen Beyond Driver/bin/BeyondHID.exe"
ln -s "$c7_libA/steamapps/common/other" "$c7_f/slot"
(
    cd "$tmp"
    HOME="$c7_home" STEAM_ROOT="$c7_libA" \
        BEYOND_DIR="c7-F/slot/../Bigscreen Beyond Driver" \
        bash "$tmp/repo/scripts/install.sh" >/dev/null
)
[[ -x "$c7_libA/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && \
   ! -e "$c7_f/Bigscreen Beyond Driver/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: BEYOND_DIR symlink/.. deployed to lexical sibling instead of kernel target" >&2
    exit 1
}

# 18b. Move repair across two compatdata dirs sharing one pfx symlink must not deadlock or delete shadow.
ln -s "$c7_libA/steamapps/compatdata/2467050/pfx" "$c7_libB/steamapps/compatdata/2467050/pfx"
mv "$c7_libA/steamapps/common/Bigscreen Beyond Driver" "$c7_libB/steamapps/common/"
mv "$c7_libA/steamapps/appmanifest_2467050.acf" "$c7_libB/steamapps/appmanifest_2467050.acf"
timeout 120 env HOME="$c7_home" STEAM_ROOT="$c7_libA" BSB_SYSFS_USB_DIR="" \
    bash "$c7_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c7_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -x "$c7_libA/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: shared-pfx move repair deadlocked or removed active shadow" >&2
    exit 1
}

# 18c. Running install/launch/uninstall from a deleted cwd must succeed.
(
    real_py_dir=$(dirname -- "$(python3 -c 'import sys; print(sys.executable)')")
    # shellcheck disable=SC2030
    export PATH="$real_py_dir:$PATH"
    c7_gone="$tmp/c7-gone-cwd"
    mkdir -p "$c7_gone"
    cd "$c7_gone"
    rmdir "$c7_gone"
    HOME="$c7_home" STEAM_ROOT="$c7_libA" bash "$c7_home/.local/share/beyond-eyetracking/install.sh" >/dev/null
    HOME="$c7_home" STEAM_ROOT="$c7_libA" BSB_SYSFS_USB_DIR="" \
        bash "$c7_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
        true "$c7_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
    HOME="$c7_home" STEAM_ROOT="$c7_libA" \
        STEAM_COMPAT_DATA_PATH="$c7_libB/steamapps/compatdata/2467050" \
        bash "$c7_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
)
[[ ! -e "$c7_home/.local/share/beyond-eyetracking" && \
   ! -e "$c7_libA/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: scripts failed from deleted cwd" >&2
    exit 1
}

# 18d. chmod 000 on compatdata parent must fail uninstall closed and retain shadow + retry scripts.
rm -f "$c7_libB/steamapps/compatdata/2467050/pfx"
mkdir -p "$c7_libB/steamapps/compatdata/2467050/pfx/drive_c"
HOME="$c7_home" STEAM_ROOT="$c7_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null
chmod 000 "$c7_libB/steamapps/compatdata"
if HOME="$c7_home" STEAM_ROOT="$c7_libA" \
   bash "$c7_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    chmod 755 "$c7_libB/steamapps/compatdata"
    echo "FAIL: uninstall succeeded despite chmod 000 compatdata parent" >&2
    exit 1
fi
chmod 755 "$c7_libB/steamapps/compatdata"
[[ -x "$c7_home/.local/share/beyond-eyetracking/uninstall.sh" && \
   -x "$c7_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: inaccessible compatdata parent uninstall removed retry scripts" >&2
    exit 1
}

# 18e. chmod 000 on old pfx during move must retain old compat in stale_compat_data,
#      dangling stale pfx must fail uninstall, and matching STEAM_COMPAT_DATA_PATH must clean stale prefix.
c7_old="$tmp/c7-old-compat"
c7_old_vol="$tmp/c7-old-vol"
mkdir -p "$c7_old" "$c7_old_vol/pfx/drive_c"
ln -s "$c7_old_vol/pfx" "$c7_old/pfx"
HOME="$c7_home" STEAM_ROOT="$c7_libA" STEAM_COMPAT_DATA_PATH="$c7_old" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
chmod 000 "$c7_old_vol/pfx"
HOME="$c7_home" STEAM_ROOT="$c7_libA" \
    STEAM_COMPAT_DATA_PATH="$c7_libB/steamapps/compatdata/2467050" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
chmod 755 "$c7_old_vol/pfx"
python3 - "$c7_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts" "$c7_old" <<'PY'
import json, os, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
stale = [os.path.realpath(x) for x in m.get("stale_compat_data") or []]
assert os.path.realpath(sys.argv[2]) in stale, f"uninspectable old prefix dropped from stale_compat_data: {m}"
PY
# Take stale pfx target offline -> uninstall must fail closed!
mv "$c7_old_vol" "${c7_old_vol}.offline"
if HOME="$c7_home" STEAM_ROOT="$c7_libA" \
   STEAM_COMPAT_DATA_PATH="$c7_libB/steamapps/compatdata/2467050" \
   bash "$c7_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    mv "${c7_old_vol}.offline" "$c7_old_vol"
    echo "FAIL: uninstall succeeded while stale_compat_data pfx symlink was offline" >&2
    exit 1
fi
mv "${c7_old_vol}.offline" "$c7_old_vol"
# Busy BeyondHID.exe in stale prefix must block uninstall before removing stale shadow!
c7_fake_bin="$tmp/c7-fake-bin"
mkdir -p "$c7_fake_bin"
ln -s "$(command -v sleep)" "$c7_fake_bin/BeyondHID.exe"
WINEPREFIX="$c7_old/pfx" "$c7_fake_bin/BeyondHID.exe" 30 &
c7_busy_pid=$!
sleep 0.1
if HOME="$c7_home" STEAM_ROOT="$c7_libA" \
   STEAM_COMPAT_DATA_PATH="$c7_libB/steamapps/compatdata/2467050" \
   bash "$c7_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    kill "$c7_busy_pid" 2>/dev/null || true
    wait "$c7_busy_pid" 2>/dev/null || true
    echo "FAIL: uninstall removed stale shadow while BeyondHID.exe was running in stale prefix" >&2
    exit 1
fi
kill "$c7_busy_pid" 2>/dev/null || true
wait "$c7_busy_pid" 2>/dev/null || true
[[ -x "$c7_old_vol/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" && \
   -x "$c7_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    echo "FAIL: busy stale prefix uninstall deleted shadow or retry scripts" >&2
    exit 1
}
# Now idle: uninstall with the SAME STEAM_COMPAT_DATA_PATH must clean BOTH active and stale shadows!
HOME="$c7_home" STEAM_ROOT="$c7_libA" \
    STEAM_COMPAT_DATA_PATH="$c7_libB/steamapps/compatdata/2467050" \
    bash "$c7_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c7_old_vol/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c7_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c7_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: uninstall with matching STEAM_COMPAT_DATA_PATH did not clean stale shadow" >&2
    exit 1
}

# 19. Convergence pass 8 regressions: EACCES on active game dir vs stale copy, marker-last partial
#     shadow deletion, nonblocking cross-prefix move repair lock, external STEAM_COMPAT_DATA_PATH
#     stale cleanup under STEAM_ROOT, dangling recorded symlink over empty mountpoint, drive_c
#     writability preflight, and fix-camera-registry dangling ancestor exit 1.
c8_home="$tmp/c8-home"
c8_libA="$tmp/c8-libA"
c8_libB="$tmp/c8-libB"
mkdir -p "$c8_home/.config/openvr" "$c8_home/.local/share" \
         "$c8_libA/steamapps/common/SteamVR/bin/linux64" \
         "$c8_libA/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c8_libA/steamapps/compatdata/2467050/pfx/drive_c" \
         "$c8_libB/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c8_libB/steamapps/compatdata/2467050/pfx/drive_c"
touch "$c8_libA/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
touch "$c8_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
printf '{"steamvr_path":"C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\common\\\\SteamVR"}\n' \
    > "$c8_libB/steamapps/common/Bigscreen Beyond Driver/bin/beyond_settings.json"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c8_libB/steamapps/appmanifest_2467050.acf"
cat > "$c8_libA/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c8_libA"
	}
	"1"
	{
		"path"		"$c8_libB"
	}
}
VDF
cat > "$c8_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c8_libA/steamapps/common/SteamVR"], "external_drivers": []}
JSON

# 19a. Read-only active drive_c fails fresh install BEFORE deploying launcher.
chmod 555 "$c8_libB/steamapps/compatdata/2467050/pfx/drive_c"
if HOME="$c8_home" STEAM_ROOT="$c8_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    chmod 755 "$c8_libB/steamapps/compatdata/2467050/pfx/drive_c"
    echo "FAIL: install succeeded with read-only drive_c" >&2
    exit 1
fi
chmod 755 "$c8_libB/steamapps/compatdata/2467050/pfx/drive_c"
[[ ! -e "$c8_libB/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: install deployed launcher despite read-only drive_c preflight" >&2
    exit 1
}

# 19b. EACCES on active game dir must NOT fall back to manifest-less stale copy in libA.
HOME="$c8_home" STEAM_ROOT="$c8_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null
chmod 000 "$c8_libB/steamapps/common/Bigscreen Beyond Driver"
if HOME="$c8_home" STEAM_ROOT="$c8_libA" \
   bash "$c8_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    chmod 755 "$c8_libB/steamapps/common/Bigscreen Beyond Driver"
    echo "FAIL: uninstall fell back to stale copy on chmod 000 active game dir" >&2
    exit 1
fi
chmod 755 "$c8_libB/steamapps/common/Bigscreen Beyond Driver"
[[ -x "$c8_home/.local/share/beyond-eyetracking/uninstall.sh" && \
   -d "$c8_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" && \
   -x "$c8_libB/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: EACCES active game dir abort mutated shadow, launcher, or retry scripts" >&2
    exit 1
}

# 19c. Partial shadow deletion (chmod 0555 bin/win64) must keep .bsb-eyetracking-shadow marker for retry.
c8_sh="$c8_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr"
chmod 555 "$c8_sh/bin/win64"
if HOME="$c8_home" STEAM_ROOT="$c8_libA" \
   bash "$c8_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    chmod 755 "$c8_sh/bin/win64"
    echo "FAIL: uninstall succeeded despite non-writable shadow/bin/win64" >&2
    exit 1
fi
chmod 755 "$c8_sh/bin/win64"
[[ -f "$c8_sh/.bsb-eyetracking-shadow" && -x "$c8_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    echo "FAIL: partial shadow deletion removed ownership marker or retry scripts" >&2
    exit 1
}
HOME="$c8_home" STEAM_ROOT="$c8_libA" \
    bash "$c8_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c8_sh" && ! -e "$c8_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: retry uninstall after restoring shadow/bin/win64 left shadow or install_dir" >&2
    exit 1
}

# 19d. External STEAM_COMPAT_DATA_PATH A -> B under STEAM_ROOT + concurrent cross-prefix repair deadlock test
#      + dangling recorded symlink over empty mountpoint dir.
c8_extA="$tmp/c8-extA"
c8_extB="$tmp/c8-extB"
mkdir -p "$c8_extA/pfx/drive_c" "$c8_extB/pfx/drive_c"
HOME="$c8_home" STEAM_ROOT="$c8_libA" STEAM_COMPAT_DATA_PATH="$c8_extA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
chmod 555 "$c8_extA/pfx/drive_c"
HOME="$c8_home" STEAM_ROOT="$c8_libA" STEAM_COMPAT_DATA_PATH="$c8_extB" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
chmod 755 "$c8_extA/pfx/drive_c"
# Concurrent --repair on A and B must never deadlock on flock.
c8_lock_ready="$tmp/c8-lock-ready"
python3 -B -c '
import fcntl, os, sys, time
fd = os.open(sys.argv[1], os.O_RDONLY | os.O_DIRECTORY)
fcntl.flock(fd, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
time.sleep(0.5)
os.close(fd)
' "$c8_home/.config/openvr" "$c8_lock_ready" &
c8_hold_pid=$!
while [[ ! -f "$c8_lock_ready" ]]; do sleep 0.02; done
(
    HOME="$c8_home" STEAM_ROOT="$c8_libA" STEAM_COMPAT_DATA_PATH="$c8_extA" \
        timeout 120 bash "$c8_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null 2>&1
) &
c8_p1=$!
(
    HOME="$c8_home" STEAM_ROOT="$c8_libA" STEAM_COMPAT_DATA_PATH="$c8_extB" \
        timeout 120 bash "$c8_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null 2>&1
) &
c8_p2=$!
wait "$c8_p1"
wait "$c8_p2"
wait "$c8_hold_pid"

# Recreate marker with compat_data=B and stale_compat_data=[A], then relocate A behind symlink to disk/old
# and unmount disk leaving an EMPTY disk directory.
HOME="$c8_home" STEAM_ROOT="$c8_libA" STEAM_COMPAT_DATA_PATH="$c8_extA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
chmod 555 "$c8_extA/pfx/drive_c"
HOME="$c8_home" STEAM_ROOT="$c8_libA" STEAM_COMPAT_DATA_PATH="$c8_extB" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
chmod 755 "$c8_extA/pfx/drive_c"
c8_disk="$tmp/c8-disk"
mkdir -p "$c8_disk"
mv "$c8_extA" "$c8_disk/old"
ln -s "$c8_disk/old" "$c8_extA"
mv "$c8_disk" "${c8_disk}.offline"
mkdir -p "$c8_disk"
# Reinstalling into B while A is dangling over empty mountpoint MUST retain A in stale_compat_data.
HOME="$c8_home" STEAM_ROOT="$c8_libA" STEAM_COMPAT_DATA_PATH="$c8_extB" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
python3 - "$c8_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts" "$c8_extA" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
assert sys.argv[2] in (m.get("stale_compat_data") or []), f"dangling recorded symlink dropped: {m}"
PY
# Uninstalling with explicit B while A is dangling MUST fail closed and retain retry scripts.
if HOME="$c8_home" STEAM_ROOT="$c8_libA" STEAM_COMPAT_DATA_PATH="$c8_extB" \
   bash "$c8_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    rmdir "$c8_disk"
    mv "${c8_disk}.offline" "$c8_disk"
    echo "FAIL: uninstall succeeded while stale recorded symlink was dangling over empty mountpoint" >&2
    exit 1
fi
rmdir "$c8_disk"
mv "${c8_disk}.offline" "$c8_disk"
[[ -x "$c8_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    echo "FAIL: dangling stale symlink abort deleted retry scripts" >&2
    exit 1
}
# Reconnected: uninstall with matching explicit external B MUST clean BOTH B and stale external A.
HOME="$c8_home" STEAM_ROOT="$c8_libA" STEAM_COMPAT_DATA_PATH="$c8_extB" \
    bash "$c8_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c8_extB/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c8_disk/old/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c8_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: matching external STEAM_COMPAT_DATA_PATH did not clean stale external shadow" >&2
    exit 1
}

# 19e. fix-camera-registry.py on dangling ancestor symlink must exit 1 (not 4) without traceback.
ln -s "$tmp/no-such-prefix-vol" "$tmp/c8-dangling-pfx"
c8_reg_rc=0
c8_reg_err=$(python3 -B "$tmp/repo/scripts/fix-camera-registry.py" "$tmp/c8-dangling-pfx/system.reg" 2>&1) || c8_reg_rc=$?
[[ $c8_reg_rc -eq 1 && "$c8_reg_err" != *"Traceback"* ]] || {
    echo "FAIL: dangling ancestor symlink in fix-camera-registry gave rc=$c8_reg_rc err=$c8_reg_err" >&2
    exit 1
}

# 20. Convergence pass 9 regressions: EACCES active game dir on reinstall, concurrent --repair
#     marker serialization, symlinked compatdata repoint & canonical-path repair spelling retention,
#     unreadable/null-byte install marker fail-closed on uninstall, dotfile shadow writability
#     preflight, marker-last shadow backup deletion on rebuild, and FIFO rejection.
c9_home="$tmp/c9-home"
c9_libA="$tmp/c9-libA"
c9_libB="$tmp/c9-libB"
mkdir -p "$c9_home/.config/openvr" "$c9_home/.local/share" \
         "$c9_libA/steamapps/common/SteamVR/bin/linux64" \
         "$c9_libA/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c9_libA/steamapps/compatdata/2467050/pfx/drive_c" \
         "$c9_libB/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c9_libB/steamapps/compatdata/2467050/pfx/drive_c"
touch "$c9_libA/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
touch "$c9_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c9_libB/steamapps/appmanifest_2467050.acf"
cat > "$c9_libA/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c9_libA"
	}
	"1"
	{
		"path"		"$c9_libB"
	}
}
VDF
cat > "$c9_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c9_libA/steamapps/common/SteamVR"], "external_drivers": []}
JSON

# 20a. Reinstall when active manifest-selected game bin is chmod 000 must abort instead of switching to libA.
HOME="$c9_home" STEAM_ROOT="$c9_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null
chmod 000 "$c9_libB/steamapps/common/Bigscreen Beyond Driver/bin"
if HOME="$c9_home" STEAM_ROOT="$c9_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    chmod 755 "$c9_libB/steamapps/common/Bigscreen Beyond Driver/bin"
    echo "FAIL: reinstall switched to stale copy on chmod 000 active game bin" >&2
    exit 1
fi
chmod 755 "$c9_libB/steamapps/common/Bigscreen Beyond Driver/bin"
[[ ! -e "$c9_libA/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && \
   -x "$c9_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: EACCES reinstall corrupted libA or deleted libB shadow" >&2
    exit 1
}

# 20b. Concurrent --repair targeting B and C must not lose either prefix from the install marker.
c9_pfxA="$tmp/c9-pfxA"
c9_pfxB="$tmp/c9-pfxB"
c9_pfxC="$tmp/c9-pfxC"
mkdir -p "$c9_pfxA/pfx/drive_c" "$c9_pfxB/pfx/drive_c" "$c9_pfxC/pfx/drive_c"
HOME="$c9_home" STEAM_ROOT="$c9_libA" STEAM_COMPAT_DATA_PATH="$c9_pfxA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
(
    HOME="$c9_home" STEAM_ROOT="$c9_libA" STEAM_COMPAT_DATA_PATH="$c9_pfxB" \
        bash "$c9_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null 2>&1
) &
c9_r1=$!
(
    HOME="$c9_home" STEAM_ROOT="$c9_libA" STEAM_COMPAT_DATA_PATH="$c9_pfxC" \
        bash "$c9_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null 2>&1
) &
c9_r2=$!
wait "$c9_r1"
wait "$c9_r2"
HOME="$c9_home" STEAM_ROOT="$c9_libA" \
    bash "$c9_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c9_pfxA/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c9_pfxB/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c9_pfxC/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c9_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: concurrent --repair lost a prefix shadow from marker" >&2
    exit 1
}

# 20c. Symlinked compatdata repointed A -> B must clean A's shadow on launch-repair,
#      and canonical-path repair must preserve symlink spelling in marker.
rm -rf "$c9_libB/steamapps/compatdata/2467050"
ln -s "$c9_pfxA" "$c9_libB/steamapps/compatdata/2467050"
HOME="$c9_home" STEAM_ROOT="$c9_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null
# Trigger repair with canonical path of A: marker must keep symlink spelling.
rm -f "$c9_libB/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe"
HOME="$c9_home" STEAM_ROOT="$c9_libA" STEAM_COMPAT_DATA_PATH="$c9_pfxA" \
    bash "$c9_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null
python3 - "$c9_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts" \
          "$c9_libB/steamapps/compatdata/2467050" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
assert m["compat_data"] == sys.argv[2], f"canonical repair erased logical symlink spelling: {m}"
PY
# Repoint symlink A -> B and run launch-beyond.sh: must repair B and remove A's shadow.
ln -sfn "$c9_pfxB" "$c9_libB/steamapps/compatdata/2467050"
HOME="$c9_home" STEAM_ROOT="$c9_libA" BSB_SYSFS_USB_DIR="" \
    bash "$c9_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c9_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -x "$c9_pfxB/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" && \
   ! -e "$c9_pfxA/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: symlinked compatdata repoint A -> B did not clean old target A shadow" >&2
    exit 1
}

# 20d. Unreadable (chmod 000) or NUL-byte install marker must fail uninstall closed unless --force.
chmod 000 "$c9_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts"
if HOME="$c9_home" STEAM_ROOT="$c9_libA" STEAM_COMPAT_DATA_PATH="$c9_pfxB" \
   bash "$c9_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    chmod 644 "$c9_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts"
    echo "FAIL: uninstall succeeded with chmod 000 install marker" >&2
    exit 1
fi
chmod 644 "$c9_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts"
cp "$c9_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts" "$tmp/c9-marker.good"
printf '{"beyond":"/tmp/a\\u0000b","compat_data":"/tmp/c","steamvr":"/tmp/s"}\n' \
    > "$c9_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts"
c9_nul_err=$(HOME="$c9_home" STEAM_ROOT="$c9_libA" \
    bash "$c9_home/.local/share/beyond-eyetracking/uninstall.sh" 2>&1) && {
    echo "FAIL: uninstall succeeded on NUL-byte marker without --force" >&2
    exit 1
}
[[ "$c9_nul_err" != *"Traceback"* ]] || {
    echo "FAIL: NUL-byte marker produced traceback: $c9_nul_err" >&2
    exit 1
}
mv "$tmp/c9-marker.good" "$c9_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts"

# 20e. Dotfile added to SteamVR with read-only drive_c must fail install BEFORE deploying launcher.
touch "$c9_libA/steamapps/common/SteamVR/.newdot"
rm -f "$c9_libB/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe"
chmod 555 "$c9_pfxB/pfx/drive_c"
if HOME="$c9_home" STEAM_ROOT="$c9_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    chmod 755 "$c9_pfxB/pfx/drive_c"
    echo "FAIL: install succeeded with new SteamVR dotfile and read-only drive_c" >&2
    exit 1
fi
chmod 755 "$c9_pfxB/pfx/drive_c"
[[ ! -e "$c9_libB/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: dotfile shadow preflight missed mismatch and deployed launcher" >&2
    exit 1
}

# 20f. Failing backup cleanup during shadow rebuild preserves marker in .bsb-steamvr.old.*/prev
#      and subsequent install/uninstall cleans it completely.
chmod 555 "$c9_pfxB/pfx/drive_c/bsb-steamvr/bin/win64"
if HOME="$c9_home" STEAM_ROOT="$c9_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    chmod 755 "$c9_pfxB/pfx/drive_c/bsb-steamvr/bin/win64" 2>/dev/null || true
    echo "FAIL: install succeeded despite unwritable old shadow/bin/win64" >&2
    exit 1
fi
c9_old_bk=$(find "$c9_pfxB/pfx/drive_c" -maxdepth 1 -name '.bsb-steamvr.old.*' | head -n 1)
[[ -n "$c9_old_bk" && -f "$c9_old_bk/prev/.bsb-eyetracking-shadow" ]] || {
    echo "FAIL: shadow rebuild deleted ownership marker on failed backup cleanup" >&2
    exit 1
}
chmod 755 "$c9_old_bk/prev/bin/win64"
HOME="$c9_home" STEAM_ROOT="$c9_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ ! -e "$c9_old_bk" ]] || {
    echo "FAIL: retry install did not clean leftover .bsb-steamvr.old.* backup" >&2
    exit 1
}
HOME="$c9_home" STEAM_ROOT="$c9_libA" \
    bash "$c9_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c9_pfxB/pfx/drive_c/bsb-steamvr" && ! -e "$c9_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: pass 9 final uninstall left artifacts" >&2
    exit 1
}

# 20g. FIFO planted at openvrpaths.vrpath or system.reg fails cleanly without hanging.
mkfifo "$tmp/c9-vrpath.fifo" "$tmp/c9-sysreg.fifo"
if VR_PATHREG_OVERRIDE="$tmp/c9-vrpath.fifo" \
   timeout 120 python3 -B "$tmp/repo/scripts/openvrpaths.py" check "$tmp/drv" >/dev/null 2>&1; then
    echo "FAIL: openvrpaths.py accepted FIFO" >&2
    exit 1
fi
c9_fifo_rc=0
timeout 120 python3 -B "$tmp/repo/scripts/fix-camera-registry.py" "$tmp/c9-sysreg.fifo" >/dev/null 2>&1 || c9_fifo_rc=$?
[[ $c9_fifo_rc -eq 1 ]] || {
    echo "FAIL: fix-camera-registry.py on FIFO returned $c9_fifo_rc (expected 1)" >&2
    exit 1
}

# 21. Convergence pass 10 regressions: unreadable libraryfolders.vdf, concurrent first-time install lock,
#     VR_PATHREG_OVERRIDE inside install_dir, strict marker validation, failed --repair shadow tracking,
#     repointed pfx symlink cleanup, 0111 SteamVR dir rejection, concurrent uninstall, and --force on 000/300 drive_c.
c10_home="$tmp/c10-home"
c10_libA="$tmp/c10-libA"
c10_libB="$tmp/c10-libB"
mkdir -p "$c10_home/.config/openvr" "$c10_home/.local/share" \
         "$c10_libA/steamapps/common/SteamVR/bin/linux64" \
         "$c10_libA/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c10_libA/steamapps/compatdata/2467050/pfx/drive_c" \
         "$c10_libB/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c10_libB/steamapps/compatdata/2467050/pfx/drive_c"
touch "$c10_libA/steamapps/common/SteamVR/bin/vrstartup.sh" \
      "$c10_libA/steamapps/common/SteamVR/bin/linux64/vrserver" \
      "$c10_libA/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" \
      "$c10_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c10_libB/steamapps/appmanifest_2467050.acf"
cat > "$c10_libA/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c10_libA"
	}
	"1"
	{
		"path"		"$c10_libB"
	}
}
VDF
cat > "$c10_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c10_libA/steamapps/common/SteamVR"], "external_drivers": []}
JSON

# 21a. Unreadable libraryfolders.vdf fails closed across install, uninstall, and launch-beyond.
HOME="$c10_home" STEAM_ROOT="$c10_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null
chmod 000 "$c10_libA/steamapps/libraryfolders.vdf"
if HOME="$c10_home" STEAM_ROOT="$c10_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    chmod 644 "$c10_libA/steamapps/libraryfolders.vdf"
    echo "FAIL: install succeeded with chmod 000 libraryfolders.vdf" >&2
    exit 1
fi
if HOME="$c10_home" STEAM_ROOT="$c10_libA" bash "$c10_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    chmod 644 "$c10_libA/steamapps/libraryfolders.vdf"
    echo "FAIL: uninstall succeeded without --force on chmod 000 libraryfolders.vdf" >&2
    exit 1
fi
if HOME="$c10_home" STEAM_ROOT="$c10_libA" BSB_SYSFS_USB_DIR="" \
   bash "$c10_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
   true "$c10_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1; then
    chmod 644 "$c10_libA/steamapps/libraryfolders.vdf"
    echo "FAIL: launch-beyond succeeded on chmod 000 libraryfolders.vdf" >&2
    exit 1
fi
chmod 644 "$c10_libA/steamapps/libraryfolders.vdf"
[[ ! -e "$c10_libA/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && \
   -x "$c10_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: chmod 000 libraryfolders.vdf corrupted libA or removed libB shadow" >&2
    exit 1
}
HOME="$c10_home" STEAM_ROOT="$c10_libA" bash "$c10_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 21b. Concurrent first-time installs (install_dir absent) serialize so neither prefix is lost.
c10_first_home="$tmp/c10-first-home"
c10_p1="$tmp/c10-p1"
c10_p2="$tmp/c10-p2"
mkdir -p "$c10_first_home/.config/openvr" "$c10_p1/pfx/drive_c" "$c10_p2/pfx/drive_c"
cat > "$c10_first_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c10_libA/steamapps/common/SteamVR"], "external_drivers": []}
JSON
(
    HOME="$c10_first_home" STEAM_ROOT="$c10_libA" STEAM_COMPAT_DATA_PATH="$c10_p1" \
        bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1
) &
c10_i1=$!
(
    HOME="$c10_first_home" STEAM_ROOT="$c10_libA" STEAM_COMPAT_DATA_PATH="$c10_p2" \
        bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1
) &
c10_i2=$!
wait "$c10_i1"
wait "$c10_i2"
[[ ! -e "$c10_first_home/.local/share/.beyond-eyetracking.lock" ]] || {
    echo "FAIL: install left lock file behind" >&2
    exit 1
}
HOME="$c10_first_home" STEAM_ROOT="$c10_libA" \
    bash "$c10_first_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c10_p1/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c10_p2/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c10_first_home/.local/share/beyond-eyetracking" && \
   ! -e "$c10_first_home/.local/share/.beyond-eyetracking.lock" ]] || {
    echo "FAIL: concurrent first-time install lost a prefix or left lock file" >&2
    exit 1
}

# 21c. VR_PATHREG_OVERRIDE inside install_dir must not deadlock install or uninstall.
HOME="$c10_home" STEAM_ROOT="$c10_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null
c10_in_vrp="$c10_home/.local/share/beyond-eyetracking/openvrpaths.vrpath"
cat > "$c10_in_vrp" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c10_libA/steamapps/common/SteamVR"], "external_drivers": []}
JSON
timeout 120 env HOME="$c10_home" STEAM_ROOT="$c10_libA" VR_PATHREG_OVERRIDE="$c10_in_vrp" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
timeout 120 env HOME="$c10_home" STEAM_ROOT="$c10_libA" VR_PATHREG_OVERRIDE="$c10_in_vrp" \
    bash "$c10_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
rm -rf "$c10_home/.local/share/beyond-eyetracking"

# 21d. Malformed relative compat_data in install marker fails closed in both install and uninstall.
HOME="$c10_home" STEAM_ROOT="$c10_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null
cp "$c10_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts" "$tmp/c10-marker.good"
printf '{"beyond":"/tmp/b","compat_data":"custom","steamvr":"/tmp/s"}\n' \
    > "$c10_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts"
if HOME="$c10_home" STEAM_ROOT="$c10_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    echo "FAIL: install accepted relative compat_data in marker" >&2
    exit 1
fi
c10_rel_err=$(HOME="$c10_home" STEAM_ROOT="$c10_libA" \
    bash "$c10_home/.local/share/beyond-eyetracking/uninstall.sh" 2>&1) && {
    echo "FAIL: uninstall accepted relative compat_data in marker without --force" >&2
    exit 1
}
[[ "$c10_rel_err" != *"Traceback"* ]] || {
    echo "FAIL: relative compat_data produced traceback: $c10_rel_err" >&2
    exit 1
}
mv "$tmp/c10-marker.good" "$c10_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts"

# 21e. Failed openvrpaths.py add during --repair targeting new prefix B tracks B in marker for uninstall.
c10_pA="$tmp/c10-pA"
c10_pB="$tmp/c10-pB"
mkdir -p "$c10_pA/pfx/drive_c" "$c10_pB/pfx/drive_c"
HOME="$c10_home" STEAM_ROOT="$c10_libA" STEAM_COMPAT_DATA_PATH="$c10_pA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
cat > "$c10_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c10_libA/steamapps/common/SteamVR"], "external_drivers": []}
JSON
chmod 555 "$c10_home/.config/openvr"
if HOME="$c10_home" STEAM_ROOT="$c10_libA" STEAM_COMPAT_DATA_PATH="$c10_pB" \
   bash "$c10_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null 2>&1; then
    chmod 755 "$c10_home/.config/openvr"
    echo "FAIL: --repair succeeded with read-only openvr dir" >&2
    exit 1
fi
chmod 755 "$c10_home/.config/openvr"
[[ -x "$c10_pB/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: expected B shadow to exist before uninstall test" >&2
    exit 1
}
HOME="$c10_home" STEAM_ROOT="$c10_libA" \
    bash "$c10_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c10_pA/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c10_pB/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c10_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: failed --repair left untracked B shadow after uninstall" >&2
    exit 1
}

# 21f. Repointing compatdata/2467050/pfx symlink A -> B cleans A's shadow on launch-repair and uninstall.
rm -rf "$c10_libB/steamapps/compatdata/2467050/pfx"
ln -s "$c10_pA/pfx" "$c10_libB/steamapps/compatdata/2467050/pfx"
HOME="$c10_home" STEAM_ROOT="$c10_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null
ln -sfn "$c10_pB/pfx" "$c10_libB/steamapps/compatdata/2467050/pfx"
HOME="$c10_home" STEAM_ROOT="$c10_libA" BSB_SYSFS_USB_DIR="" \
    bash "$c10_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c10_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -x "$c10_pB/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" && \
   ! -e "$c10_pA/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: repointed pfx symlink A -> B did not clean A's shadow on launch-repair" >&2
    exit 1
}
# Also test repointing pfx symlink B -> A followed directly by uninstall without launch-repair.
ln -sfn "$c10_pA/pfx" "$c10_libB/steamapps/compatdata/2467050/pfx"
HOME="$c10_home" STEAM_ROOT="$c10_libA" \
    bash "$c10_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c10_pB/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c10_pA/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c10_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: direct uninstall after pfx symlink repoint B -> A left B's shadow behind" >&2
    exit 1
}

# 21g. Mode 0111 SteamVR directory must fail install before deploying launcher or building empty shadow.
chmod 111 "$c10_libA/steamapps/common/SteamVR/bin"
if HOME="$c10_home" STEAM_ROOT="$c10_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    chmod 755 "$c10_libA/steamapps/common/SteamVR/bin"
    echo "FAIL: install succeeded with mode 0111 SteamVR/bin" >&2
    exit 1
fi
chmod 755 "$c10_libA/steamapps/common/SteamVR/bin"
[[ ! -e "$c10_libB/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && \
   ! -e "$c10_pA/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: 0111 SteamVR/bin deployed files or built incomplete shadow" >&2
    exit 1
}

# 21h. Concurrent uninstall.sh from install_dir both exit 0 cleanly with no openvrpaths.py error.
HOME="$c10_home" STEAM_ROOT="$c10_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null
c10_u1_out="$tmp/c10-u1.out"
c10_u2_out="$tmp/c10-u2.out"
(
    HOME="$c10_home" STEAM_ROOT="$c10_libA" \
        bash "$c10_home/.local/share/beyond-eyetracking/uninstall.sh" >"$c10_u1_out" 2>&1
) &
c10_u1=$!
(
    HOME="$c10_home" STEAM_ROOT="$c10_libA" \
        bash "$c10_home/.local/share/beyond-eyetracking/uninstall.sh" >"$c10_u2_out" 2>&1
) &
c10_u2=$!
c10_u1_rc=0
c10_u2_rc=0
wait "$c10_u1" || c10_u1_rc=$?
wait "$c10_u2" || c10_u2_rc=$?
[[ $c10_u1_rc -eq 0 && $c10_u2_rc -eq 0 && \
   ! -e "$c10_home/.local/share/beyond-eyetracking" && \
   ! -e "$c10_home/.local/share/.beyond-eyetracking.lock" ]] || {
    echo "FAIL: concurrent uninstall failed (rc1=$c10_u1_rc rc2=$c10_u2_rc): $(cat "$c10_u1_out") | $(cat "$c10_u2_out")" >&2
    exit 1
}

# 21i. uninstall.sh --force succeeds on chmod 000 and chmod 300 primary/stale drive_c.
HOME="$c10_home" STEAM_ROOT="$c10_libA" STEAM_COMPAT_DATA_PATH="$c10_pA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
chmod 000 "$c10_pA/pfx/drive_c"
HOME="$c10_home" STEAM_ROOT="$c10_libA" STEAM_COMPAT_DATA_PATH="$c10_pB" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
chmod 300 "$c10_pB/pfx/drive_c"
c10_f_rc=0
HOME="$c10_home" STEAM_ROOT="$c10_libA" \
    bash "$c10_home/.local/share/beyond-eyetracking/uninstall.sh" --force >/dev/null 2>&1 || c10_f_rc=$?
chmod 755 "$c10_pA/pfx/drive_c" "$c10_pB/pfx/drive_c"
[[ $c10_f_rc -eq 0 && \
   ! -e "$c10_pB/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c10_libB/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && \
   ! -e "$c10_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: uninstall --force failed on chmod 000/300 drive_c (rc=$c10_f_rc)" >&2
    exit 1
}

# 22. Convergence pass 11 regressions: offline shadow_drive_c retention across repair,
#     release-dir --repair marker updates, VR_PATHREG_OVERRIDE inside drive_c deadlock freedom,
#     broken/non-dir SteamVR/bin/win64 preflight, explicit compat VDF check, 0775 reinstall mode repair,
#     and interrupted first-time install residue recovery.
c11_home="$tmp/c11-home"
c11_lib="$tmp/c11-lib"
c11_pA="$tmp/c11-pA"
c11_pB="$tmp/c11-pB"
mkdir -p "$c11_home/.config/openvr" "$c11_home/.local/share" \
         "$c11_lib/steamapps/common/SteamVR/bin/linux64" \
         "$c11_lib/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c11_lib/steamapps/compatdata/2467050" \
         "$c11_pA/pfx/drive_c" "$c11_pB/pfx/drive_c"
touch "$c11_lib/steamapps/common/SteamVR/bin/vrstartup.sh" \
      "$c11_lib/steamapps/common/SteamVR/bin/linux64/vrserver" \
      "$c11_lib/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c11_lib/steamapps/appmanifest_2467050.acf"
cat > "$c11_lib/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c11_lib"
	}
}
VDF
cat > "$c11_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c11_lib/steamapps/common/SteamVR"], "external_drivers": []}
JSON

# 22a. Repair while symlinked pfx target A is offline must retain shadow_drive_c for later cleanup.
ln -s "$c11_pA/pfx" "$c11_lib/steamapps/compatdata/2467050/pfx"
HOME="$c11_home" STEAM_ROOT="$c11_lib" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c11_pA" "${c11_pA}.offline"
rm -f "$c11_lib/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe"
HOME="$c11_home" STEAM_ROOT="$c11_lib" BSB_SYSFS_USB_DIR="" \
    bash "$c11_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c11_lib/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
ln -sfn "$c11_pB/pfx" "$c11_lib/steamapps/compatdata/2467050/pfx"
mv "${c11_pA}.offline" "$c11_pA"
HOME="$c11_home" STEAM_ROOT="$c11_lib" BSB_SYSFS_USB_DIR="" \
    bash "$c11_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c11_lib/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
HOME="$c11_home" STEAM_ROOT="$c11_lib" \
    bash "$c11_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c11_pA/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c11_pB/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c11_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: offline repair forgot shadow_drive_c and orphaned A shadow" >&2
    exit 1
}

# 22b. --repair invoked from extracted release dir must update installed marker (both success and failed add).
HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pB" \
    bash "$tmp/repo/scripts/install.sh" --repair >/dev/null
HOME="$c11_home" STEAM_ROOT="$c11_lib" \
    bash "$c11_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c11_pA/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c11_pB/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c11_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: release-dir --repair did not update installed marker" >&2
    exit 1
}
HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
cat > "$c11_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c11_lib/steamapps/common/SteamVR"], "external_drivers": []}
JSON
chmod 555 "$c11_home/.config/openvr"
if HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pB" \
   bash "$tmp/repo/scripts/install.sh" --repair >/dev/null 2>&1; then
    chmod 755 "$c11_home/.config/openvr"
    echo "FAIL: release-dir --repair succeeded on read-only openvr dir" >&2
    exit 1
fi
chmod 755 "$c11_home/.config/openvr"
HOME="$c11_home" STEAM_ROOT="$c11_lib" \
    bash "$c11_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c11_pA/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c11_pB/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c11_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: failed release-dir --repair orphaned B shadow" >&2
    exit 1
}

# 22c. VR_PATHREG_OVERRIDE inside pfx/drive_c must not deadlock install or uninstall.
c11_dc_vrp="$c11_pA/pfx/drive_c/openvrpaths.vrpath"
cat > "$c11_dc_vrp" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c11_lib/steamapps/common/SteamVR"], "external_drivers": []}
JSON
timeout 120 env HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" \
    VR_PATHREG_OVERRIDE="$c11_dc_vrp" bash "$tmp/repo/scripts/install.sh" >/dev/null
timeout 120 env HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" \
    VR_PATHREG_OVERRIDE="$c11_dc_vrp" bash "$c11_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
rm -f "$c11_dc_vrp"
[[ ! -e "$c11_pA/pfx/drive_c/bsb-steamvr" && ! -e "$c11_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: VR_PATHREG_OVERRIDE inside drive_c did not install/uninstall cleanly" >&2
    exit 1
}

# 22d. Dangling symlink or regular file at SteamVR/bin/win64 must fail preflight before any deployment.
ln -s "$tmp/c11-missing-win64" "$c11_lib/steamapps/common/SteamVR/bin/win64"
if HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" \
   bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    rm -f "$c11_lib/steamapps/common/SteamVR/bin/win64"
    echo "FAIL: install accepted dangling SteamVR/bin/win64 symlink" >&2
    exit 1
fi
rm -f "$c11_lib/steamapps/common/SteamVR/bin/win64"
[[ ! -e "$c11_lib/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && \
   ! -e "$c11_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: dangling SteamVR/bin/win64 left partial deployment" >&2
    exit 1
}
touch "$c11_lib/steamapps/common/SteamVR/bin/win64"
if HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" \
   bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    rm -f "$c11_lib/steamapps/common/SteamVR/bin/win64"
    echo "FAIL: install accepted regular file SteamVR/bin/win64" >&2
    exit 1
fi
rm -f "$c11_lib/steamapps/common/SteamVR/bin/win64"
[[ ! -e "$c11_lib/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && \
   ! -e "$c11_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: regular file SteamVR/bin/win64 left partial deployment" >&2
    exit 1
}

# 22e. Explicit STEAM_COMPAT_DATA_PATH must still fail closed on chmod 000 libraryfolders.vdf.
HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
rm -f "$c11_lib/steamapps/common/Bigscreen Beyond Driver/bin/eyetracking/ETClient/et_bridge.exe"
chmod 000 "$c11_lib/steamapps/libraryfolders.vdf"
if HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" BSB_SYSFS_USB_DIR="" \
   bash "$c11_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
   true "$c11_lib/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1; then
    chmod 644 "$c11_lib/steamapps/libraryfolders.vdf"
    echo "FAIL: launch-beyond bypassed chmod 000 libraryfolders.vdf with explicit STEAM_COMPAT_DATA_PATH" >&2
    exit 1
fi
chmod 644 "$c11_lib/steamapps/libraryfolders.vdf"

# 22f. Reinstall must fix mode 0775 on installed repair binary so self-repair stays active.
chmod 775 "$c11_home/.local/share/beyond-eyetracking/bin/et_bridge.exe"
HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ $(stat -c '%a' "$c11_home/.local/share/beyond-eyetracking/bin/et_bridge.exe") == "755" ]] || {
    echo "FAIL: reinstall did not restore 0755 on group-writable et_bridge.exe" >&2
    exit 1
}
rm -f "$c11_lib/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe"
HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" BSB_SYSFS_USB_DIR="" \
    bash "$c11_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c11_lib/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -x "$c11_lib/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: self-repair stayed disabled after reinstalling over 0775 et_bridge.exe" >&2
    exit 1
}

# 22g. Interrupted install residue (marked .bsb-et-deploy.XXXXXX, unmarked empty bin/ + marker tmp) recovers cleanly.
touch "$c11_home/.local/share/beyond-eyetracking/.bsb-et-deploy.ab12CD" \
      "$c11_home/.local/share/beyond-eyetracking/bin/.bsb-et-deploy.ef34GH"
HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" \
    bash "$c11_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c11_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: uninstall left install_dir behind due to .deploy residue" >&2
    exit 1
}
# Simulate interrupted first-time install leaving markerless install_dir with empty bin/ + temp files.
mkdir -p "$c11_home/.local/share/beyond-eyetracking/bin"
touch "$c11_home/.local/share/beyond-eyetracking/..bsb-eyetracking-scripts.12345.tmp"
HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" \
    bash "$tmp/repo/scripts/uninstall.sh" >/dev/null
[[ ! -e "$c11_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: uninstall did not clean interrupted first-time install residue" >&2
    exit 1
}
mkdir -p "$c11_home/.local/share/beyond-eyetracking/bin"
touch "$c11_home/.local/share/beyond-eyetracking/..bsb-eyetracking-scripts.12345.tmp"
HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
HOME="$c11_home" STEAM_ROOT="$c11_lib" STEAM_COMPAT_DATA_PATH="$c11_pA" \
    bash "$c11_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c11_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: reinstall/uninstall failed after interrupted first-time install residue" >&2
    exit 1
}

# 23. Convergence pass 12 regressions: CWD json.py isolation (-I -B), unmarked .deploy.config protection,
#     non-shadow user file preservation in C:\bsb-steamvr, manifest-present incomplete game fail-closed,
#     empty-mountpoint offline prefix retention, dangling STEAMVR_DIR root repair preflight,
#     and offline openvrpaths.vrpath parent directory handling on uninstall.
c12_home="$tmp/c12-home"
c12_libA="$tmp/c12-libA"
c12_libB="$tmp/c12-libB"
c12_cwd="$tmp/c12-cwd"
c12_proof="$tmp/c12-cwd-pwned"
mkdir -p "$c12_home/.config/openvr" "$c12_home/.local/share" "$c12_cwd" \
         "$c12_libA/steamapps/common/SteamVR/bin/linux64" \
         "$c12_libA/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c12_libA/steamapps/compatdata/2467050/pfx/drive_c" \
         "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin" \
         "$c12_libB/steamapps/compatdata/2467050/pfx/drive_c"
touch "$c12_libA/steamapps/common/SteamVR/bin/vrstartup.sh" \
      "$c12_libA/steamapps/common/SteamVR/bin/linux64/vrserver" \
      "$c12_libA/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" \
      "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c12_libB/steamapps/appmanifest_2467050.acf"
cat > "$c12_libA/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c12_libA"
	}
	"1"
	{
		"path"		"$c12_libB"
	}
}
VDF
cat > "$c12_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c12_libA/steamapps/common/SteamVR"], "external_drivers": []}
JSON

# 23a. Poison json.py in CWD must never execute or break install, launch-beyond, or uninstall.
cat > "$c12_cwd/json.py" <<'PY'
import os
with open(os.environ["C12_PROOF"], "a", encoding="utf-8") as f:
    f.write("executed\n")
raise RuntimeError("CWD json.py was imported")
PY
(
    cd "$c12_cwd"
    C12_PROOF="$c12_proof" HOME="$c12_home" STEAM_ROOT="$c12_libA" BSB_SYSFS_USB_DIR="" \
        bash "$tmp/repo/scripts/install.sh" >/dev/null
    C12_PROOF="$c12_proof" HOME="$c12_home" STEAM_ROOT="$c12_libA" BSB_SYSFS_USB_DIR="" \
        bash "$c12_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
        true "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
    C12_PROOF="$c12_proof" HOME="$c12_home" STEAM_ROOT="$c12_libA" \
        STEAM_COMPAT_DATA_PATH="$c12_libB/steamapps/compatdata/2467050" BSB_SYSFS_USB_DIR="" \
        bash "$c12_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
        true "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
    C12_PROOF="$c12_proof" HOME="$c12_home" STEAM_ROOT="$c12_libA" \
        bash "$c12_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
)
[[ ! -e "$c12_proof" && ! -e "$c12_cwd/__pycache__" ]] || {
    echo "FAIL: embedded python imported CWD json.py or created __pycache__" >&2
    exit 1
}

# 23b. Pre-existing .deploy.config in unmarked install_dir must be preserved by install and uninstall.
mkdir -p "$c12_home/.local/share/beyond-eyetracking"
printf 'channel=stable\n' > "$c12_home/.local/share/beyond-eyetracking/.deploy.config"
if HOME="$c12_home" STEAM_ROOT="$c12_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    echo "FAIL: install overwrote unmarked dir containing .deploy.config" >&2
    exit 1
fi
HOME="$c12_home" STEAM_ROOT="$c12_libA" bash "$tmp/repo/scripts/uninstall.sh" >/dev/null
[[ -f "$c12_home/.local/share/beyond-eyetracking/.deploy.config" ]] || {
    echo "FAIL: install or uninstall deleted .deploy.config in unmarked dir" >&2
    exit 1
}
rm -rf "$c12_home/.local/share/beyond-eyetracking"

# 23c. Extra regular file in C:\bsb-steamvr must survive ordinary launch, shadow rebuild, and uninstall.
HOME="$c12_home" STEAM_ROOT="$c12_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null
c12_shadow="$c12_libB/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr"
printf 'session diagnostics\n' > "$c12_shadow/vr-diagnostics.txt"
HOME="$c12_home" STEAM_ROOT="$c12_libA" BSB_SYSFS_USB_DIR="" \
    bash "$c12_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -f "$c12_shadow/vr-diagnostics.txt" ]] || {
    echo "FAIL: ordinary launch deleted extra file in shadow directory" >&2
    exit 1
}
# Trigger genuine shadow rebuild (new SteamVR file) and verify user file is preserved in backup.
touch "$c12_libA/steamapps/common/SteamVR/new-runtime-file.txt"
HOME="$c12_home" STEAM_ROOT="$c12_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1
[[ -f "$c12_shadow/vr-diagnostics.txt" ]] || {
    echo "FAIL: shadow rebuild deleted user file vr-diagnostics.txt" >&2
    exit 1
}
# Also verify uninstall preserves extra user file while removing BSB shadow files and marker.
HOME="$c12_home" STEAM_ROOT="$c12_libA" \
    bash "$c12_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1
[[ -f "$c12_shadow/vr-diagnostics.txt" && \
   -f "$c12_shadow/.bsb-eyetracking-shadow" && \
   ! -e "$c12_shadow/bin/win64/vrpathreg.exe" && \
   ! -e "$c12_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: uninstall did not preserve user file or left shadow artifacts" >&2
    exit 1
}
python3 -I -B - "$c12_shadow/.bsb-eyetracking-shadow" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
assert m.get("preserved") is True, f"expected preserved marker: {m}"
PY
rm -rf "$c12_shadow"

# 23d. Temporarily missing BeyondHID.exe in manifest-selected library must fail closed, not switch to libA.
HOME="$c12_home" STEAM_ROOT="$c12_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe" \
   "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe.updating"
if HOME="$c12_home" STEAM_ROOT="$c12_libA" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    mv "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe.updating" \
       "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
    echo "FAIL: install fell back to manifest-less libA while libB manifest existed" >&2
    exit 1
fi
mv "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe.updating" \
   "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
[[ ! -e "$c12_libA/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && \
   -x "$c12_shadow/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: incomplete manifest library mutated libA or deleted libB shadow" >&2
    exit 1
}
HOME="$c12_home" STEAM_ROOT="$c12_libA" \
    bash "$c12_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 23e. Offline prefix with empty mountpoint retained across --repair and cleaned after remount.
c12_pA="$tmp/c12-pA"
c12_pB="$tmp/c12-pB"
mkdir -p "$c12_pA/pfx/drive_c" "$c12_pB/pfx/drive_c"
HOME="$c12_home" STEAM_ROOT="$c12_libA" STEAM_COMPAT_DATA_PATH="$c12_pA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c12_pA" "${c12_pA}.off"
mkdir -p "$c12_pA"
HOME="$c12_home" STEAM_ROOT="$c12_libA" STEAM_COMPAT_DATA_PATH="$c12_pB" \
    bash "$tmp/repo/scripts/install.sh" --repair >/dev/null
if HOME="$c12_home" STEAM_ROOT="$c12_libA" \
   bash "$c12_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    rmdir "$c12_pA"
    mv "${c12_pA}.off" "$c12_pA"
    echo "FAIL: uninstall succeeded while recorded prefix was an empty mountpoint" >&2
    exit 1
fi
rmdir "$c12_pA"
mv "${c12_pA}.off" "$c12_pA"
HOME="$c12_home" STEAM_ROOT="$c12_libA" \
    bash "$c12_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c12_pA/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c12_pB/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c12_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: empty-mountpoint prefix shadow was forgotten and survived uninstall" >&2
    exit 1
}

# 23f. Dangling STEAMVR_DIR symlink must fail --repair in preflight before deploying or registering.
ln -s "$c12_libA/steamapps/common/SteamVR" "$tmp/c12-rt-link"
HOME="$c12_home" STEAM_ROOT="$c12_libA" STEAMVR_DIR="$tmp/c12-rt-link" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
rm -f "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe"
mv "$c12_libA/steamapps/common/SteamVR" "$c12_libA/steamapps/common/SteamVR.off"
cat > "$c12_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "external_drivers": []}
JSON
if HOME="$c12_home" STEAM_ROOT="$c12_libA" STEAMVR_DIR="$tmp/c12-rt-link" \
   bash "$tmp/repo/scripts/install.sh" --repair >/dev/null 2>&1; then
    mv "$c12_libA/steamapps/common/SteamVR.off" "$c12_libA/steamapps/common/SteamVR"
    echo "FAIL: --repair accepted dangling STEAMVR_DIR root symlink" >&2
    exit 1
fi
mv "$c12_libA/steamapps/common/SteamVR.off" "$c12_libA/steamapps/common/SteamVR"
[[ ! -e "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: dangling STEAMVR_DIR root deployed bsb_launcher.exe before failing" >&2
    exit 1
}
python3 -I -B - "$c12_home/.config/openvr/openvrpaths.vrpath" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["external_drivers"] == [], f"dangling STEAMVR_DIR registered driver before failing: {d}"
PY
HOME="$c12_home" STEAM_ROOT="$c12_libA" \
    bash "$c12_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 23g. Offline VR_PATHREG_OVERRIDE volume fails uninstall incomplete until remounted (or --force).
c12_vrvol="$tmp/c12-vrvol"
mkdir -p "$c12_vrvol/openvr"
c12_vrp="$c12_vrvol/openvr/openvrpaths.vrpath"
cat > "$c12_vrp" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c12_libA/steamapps/common/SteamVR"], "external_drivers": []}
JSON
HOME="$c12_home" STEAM_ROOT="$c12_libA" VR_PATHREG_OVERRIDE="$c12_vrp" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c12_vrvol" "${c12_vrvol}.off"
mkdir -p "$c12_vrvol"
if HOME="$c12_home" STEAM_ROOT="$c12_libA" VR_PATHREG_OVERRIDE="$c12_vrp" \
   bash "$c12_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    rmdir "$c12_vrvol"
    mv "${c12_vrvol}.off" "$c12_vrvol"
    echo "FAIL: uninstall succeeded while VR_PATHREG_OVERRIDE volume was offline" >&2
    exit 1
fi
[[ -x "$c12_home/.local/share/beyond-eyetracking/uninstall.sh" && \
   -f "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/eyetracking/ETDriver/bin/linux64/driver_BeyondEyetracking.so" ]] || {
    rmdir "$c12_vrvol"
    mv "${c12_vrvol}.off" "$c12_vrvol"
    echo "FAIL: offline vrpath uninstall deleted driver or retry scripts" >&2
    exit 1
}
rmdir "$c12_vrvol"
mv "${c12_vrvol}.off" "$c12_vrvol"
HOME="$c12_home" STEAM_ROOT="$c12_libA" VR_PATHREG_OVERRIDE="$c12_vrp" \
    bash "$c12_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c12_home/.local/share/beyond-eyetracking" && \
   ! -e "$c12_libB/steamapps/common/Bigscreen Beyond Driver/bin/eyetracking/ETDriver/bin/linux64/driver_BeyondEyetracking.so" ]] || {
    echo "FAIL: retry uninstall after remounting vrpath volume failed" >&2
    exit 1
}
python3 -I -B - "$c12_vrp" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["external_drivers"] == [], f"ETDriver still registered after remount uninstall: {d}"
PY
# Also verify --force completes cleanly when vrpath volume is permanently offline.
HOME="$c12_home" STEAM_ROOT="$c12_libA" VR_PATHREG_OVERRIDE="$c12_vrp" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c12_vrvol" "${c12_vrvol}.off"
mkdir -p "$c12_vrvol"
HOME="$c12_home" STEAM_ROOT="$c12_libA" VR_PATHREG_OVERRIDE="$c12_vrp" \
    bash "$c12_home/.local/share/beyond-eyetracking/uninstall.sh" --force >/dev/null 2>&1
rmdir "$c12_vrvol"
mv "${c12_vrvol}.off" "$c12_vrvol"
[[ ! -e "$c12_home/.local/share/beyond-eyetracking" && ! -e "$c12_shadow" ]] || {
    echo "FAIL: uninstall --force failed on offline vrpath volume" >&2
    exit 1
}

# 24. Convergence pass 13 regressions: symlinked shadow/bin safety, preserved user-file reinstall/prefix-switch/rebuild,
#     empty immediate-parent vrpath mountpoint, user-created symlinks in shadow, empty drive_c mountpoint,
#     and implicitly selected dangling SteamVR runtime during --repair.
c13_home="$tmp/c13-home"
c13_lib="$tmp/c13-lib"
c13_sv="$c13_lib/steamapps/common/SteamVR"
c13_by="$c13_lib/steamapps/common/Bigscreen Beyond Driver"
c13_dc="$c13_lib/steamapps/compatdata/2467050/pfx/drive_c"
c13_sh="$c13_dc/bsb-steamvr"
mkdir -p "$c13_home/.config/openvr" "$c13_home/.local/share" \
         "$c13_sv/bin/win64" "$c13_sv/bin/linux64" \
         "$c13_by/bin" "$c13_dc"
touch "$c13_sv/steamvr.txt" "$c13_sv/bin/vrstartup.sh" "$c13_sv/bin/linux64/vrserver" \
      "$c13_by/bin/BeyondHID.exe"
printf 'REAL-VALVE-VRPATHREG\n' > "$c13_sv/bin/win64/vrpathreg.exe"
printf '"AppState"\n{\n\t"appid"\t\t"2467050"\n}\n' > "$c13_lib/steamapps/appmanifest_2467050.acf"
cat > "$c13_lib/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c13_lib"
	}
}
VDF
cat > "$c13_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c13_sv"], "external_drivers": []}
JSON

# 24a. Symlinked shadow/bin -> SteamVR/bin must never descend into or delete Valve's vrpathreg.exe.
HOME="$c13_home" STEAM_ROOT="$c13_lib" bash "$tmp/repo/scripts/install.sh" >/dev/null
rm -rf "${c13_sh:?}/bin"
ln -s "$c13_sv/bin" "$c13_sh/bin"
HOME="$c13_home" STEAM_ROOT="$c13_lib" BSB_SYSFS_USB_DIR="" \
    bash "$c13_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c13_by/bin/BeyondHID.exe" >/dev/null 2>&1
if [[ ! -f "$c13_sv/bin/win64/vrpathreg.exe" ]] || ! grep -q 'REAL-VALVE-VRPATHREG' "$c13_sv/bin/win64/vrpathreg.exe"; then
    echo "FAIL: launch-beyond repair followed symlinked shadow/bin and deleted Valve vrpathreg.exe" >&2
    exit 1
fi
rm -rf "$c13_dc"/.bsb-steamvr.old.*
rm -rf "${c13_sh:?}/bin"
ln -s "$c13_sv/bin" "$c13_sh/bin"
HOME="$c13_home" STEAM_ROOT="$c13_lib" \
    bash "$c13_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1
if [[ ! -f "$c13_sv/bin/win64/vrpathreg.exe" ]] || ! grep -q 'REAL-VALVE-VRPATHREG' "$c13_sv/bin/win64/vrpathreg.exe"; then
    echo "FAIL: uninstall followed symlinked shadow/bin and deleted Valve vrpathreg.exe" >&2
    exit 1
fi
rm -rf "$c13_sh"

# 24b. Preserved user files and user symlinks in shadow survive launch, rebuild (no backup buildup),
#      uninstall (accurate message + reinstall works), and prefix switch back.
c13_pA="$tmp/c13-pA"
c13_pB="$tmp/c13-pB"
c13_user_target="$tmp/c13-user-target.txt"
mkdir -p "$c13_pA/pfx/drive_c" "$c13_pB/pfx/drive_c"
printf 'outside-target\n' > "$c13_user_target"
HOME="$c13_home" STEAM_ROOT="$c13_lib" STEAM_COMPAT_DATA_PATH="$c13_pA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
printf 'app-data\n' > "$c13_pA/pfx/drive_c/bsb-steamvr/app.log"
ln -s "$c13_user_target" "$c13_pA/pfx/drive_c/bsb-steamvr/diagnostics-link"
# Ordinary launch preserves both user file and user symlink.
HOME="$c13_home" STEAM_ROOT="$c13_lib" STEAM_COMPAT_DATA_PATH="$c13_pA" BSB_SYSFS_USB_DIR="" \
    bash "$c13_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c13_by/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -f "$c13_pA/pfx/drive_c/bsb-steamvr/app.log" && -L "$c13_pA/pfx/drive_c/bsb-steamvr/diagnostics-link" ]] || {
    echo "FAIL: ordinary launch deleted user file or user symlink in shadow" >&2
    exit 1
}
# Two consecutive SteamVR updates carry user files/symlinks cleanly with zero .bsb-steamvr.old.* accumulation.
touch "$c13_sv/update1.txt"
HOME="$c13_home" STEAM_ROOT="$c13_lib" STEAM_COMPAT_DATA_PATH="$c13_pA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
touch "$c13_sv/update2.txt"
HOME="$c13_home" STEAM_ROOT="$c13_lib" STEAM_COMPAT_DATA_PATH="$c13_pA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
c13_old_count=$(find "$c13_pA/pfx/drive_c" -maxdepth 1 -name '.bsb-steamvr.old.*' | wc -l)
[[ $c13_old_count -eq 0 && \
   -f "$c13_pA/pfx/drive_c/bsb-steamvr/app.log" && \
   -L "$c13_pA/pfx/drive_c/bsb-steamvr/diagnostics-link" ]] || {
    echo "FAIL: shadow rebuilds accumulated backups ($c13_old_count) or lost user file/symlink" >&2
    exit 1
}
# Prefix switch A -> B preserves A's user files, then launching on A with missing launcher repairs cleanly.
HOME="$c13_home" STEAM_ROOT="$c13_lib" STEAM_COMPAT_DATA_PATH="$c13_pB" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1
rm -f "$c13_by/bin/bsb_launcher.exe"
HOME="$c13_home" STEAM_ROOT="$c13_lib" STEAM_COMPAT_DATA_PATH="$c13_pA" BSB_SYSFS_USB_DIR="" \
    bash "$c13_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c13_by/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -x "$c13_by/bin/bsb_launcher.exe" && \
   -x "$c13_pA/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" && \
   -f "$c13_pA/pfx/drive_c/bsb-steamvr/app.log" && \
   -L "$c13_pA/pfx/drive_c/bsb-steamvr/diagnostics-link" ]] || {
    echo "FAIL: prefix switch back to A failed to adopt preserved shadow dir" >&2
    exit 1
}
# Uninstall prints preserved message, keeps user file/symlink, and immediate reinstall succeeds.
c13_uninst_out=$(HOME="$c13_home" STEAM_ROOT="$c13_lib" STEAM_COMPAT_DATA_PATH="$c13_pA" \
    bash "$c13_home/.local/share/beyond-eyetracking/uninstall.sh" 2>&1)
[[ "$c13_uninst_out" == *"preserved non-shadow files"* && \
   -f "$c13_pA/pfx/drive_c/bsb-steamvr/app.log" && \
   -L "$c13_pA/pfx/drive_c/bsb-steamvr/diagnostics-link" && \
   ! -e "$c13_pA/pfx/drive_c/bsb-steamvr/bin" ]] || {
    echo "FAIL: uninstall did not preserve user file/symlink cleanly: $c13_uninst_out" >&2
    exit 1
}
HOME="$c13_home" STEAM_ROOT="$c13_lib" STEAM_COMPAT_DATA_PATH="$c13_pA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ -f "$c13_pA/pfx/drive_c/bsb-steamvr/app.log" && \
   -L "$c13_pA/pfx/drive_c/bsb-steamvr/diagnostics-link" && \
   -x "$c13_pA/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: reinstall over preserved shadow dir failed" >&2
    exit 1
}
rm -f "$c13_pA/pfx/drive_c/bsb-steamvr/app.log" "$c13_pA/pfx/drive_c/bsb-steamvr/diagnostics-link"
HOME="$c13_home" STEAM_ROOT="$c13_lib" STEAM_COMPAT_DATA_PATH="$c13_pA" \
    bash "$c13_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c13_pA/pfx/drive_c/bsb-steamvr" && ! -e "$c13_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: clean uninstall after deleting user files left shadow behind" >&2
    exit 1
}

# 24c. Empty immediate-parent mountpoint for VR_PATHREG_OVERRIDE must fail uninstall incomplete.
c13_vol="$tmp/c13-vrvol"
mkdir -p "$c13_vol"
c13_vrp="$c13_vol/openvrpaths.vrpath"
cat > "$c13_vrp" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c13_sv"], "external_drivers": []}
JSON
HOME="$c13_home" STEAM_ROOT="$c13_lib" VR_PATHREG_OVERRIDE="$c13_vrp" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c13_vol" "${c13_vol}.off"
mkdir -p "$c13_vol"
if HOME="$c13_home" STEAM_ROOT="$c13_lib" VR_PATHREG_OVERRIDE="$c13_vrp" \
   bash "$c13_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    rmdir "$c13_vol"
    mv "${c13_vol}.off" "$c13_vol"
    echo "FAIL: uninstall succeeded with empty immediate-parent vrpath mountpoint" >&2
    exit 1
fi
[[ -x "$c13_home/.local/share/beyond-eyetracking/uninstall.sh" && \
   -f "$c13_by/bin/eyetracking/ETDriver/bin/linux64/driver_BeyondEyetracking.so" ]] || {
    rmdir "$c13_vol"
    mv "${c13_vol}.off" "$c13_vol"
    echo "FAIL: empty immediate-parent vrpath abort dropped retry scripts or driver" >&2
    exit 1
}
rmdir "$c13_vol"
mv "${c13_vol}.off" "$c13_vol"
HOME="$c13_home" STEAM_ROOT="$c13_lib" VR_PATHREG_OVERRIDE="$c13_vrp" \
    bash "$c13_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
python3 -I -B - "$c13_vrp" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["external_drivers"] == [], f"ETDriver remained registered after restoring immediate-parent vrpath: {d}"
PY

# 24d. Empty mountpoint at pfx/drive_c itself fails uninstall closed and is retained across prefix switch.
HOME="$c13_home" STEAM_ROOT="$c13_lib" STEAM_COMPAT_DATA_PATH="$c13_pA" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c13_pA/pfx/drive_c" "$c13_pA/pfx/drive_c.off"
mkdir -p "$c13_pA/pfx/drive_c"
if HOME="$c13_home" STEAM_ROOT="$c13_lib" STEAM_COMPAT_DATA_PATH="$c13_pA" \
   bash "$c13_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    rmdir "$c13_pA/pfx/drive_c"
    mv "$c13_pA/pfx/drive_c.off" "$c13_pA/pfx/drive_c"
    echo "FAIL: uninstall succeeded while drive_c was replaced by an empty mountpoint" >&2
    exit 1
fi
HOME="$c13_home" STEAM_ROOT="$c13_lib" STEAM_COMPAT_DATA_PATH="$c13_pB" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
rmdir "$c13_pA/pfx/drive_c"
mv "$c13_pA/pfx/drive_c.off" "$c13_pA/pfx/drive_c"
HOME="$c13_home" STEAM_ROOT="$c13_lib" \
    bash "$c13_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c13_pA/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c13_pB/pfx/drive_c/bsb-steamvr" && \
   ! -e "$c13_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: empty drive_c mountpoint dropped A from marker and orphaned A's shadow" >&2
    exit 1
}

# 24e. Implicitly selected dangling runtime entry in openvrpaths.vrpath fails --repair before deploying/registering.
c13_alt_sv="$tmp/c13-alt-steamvr"
c13_rt_link="$tmp/c13-rt-symlink"
mkdir -p "$c13_alt_sv/bin/linux64"
touch "$c13_alt_sv/bin/vrstartup.sh" "$c13_alt_sv/bin/linux64/vrserver"
ln -s "$c13_alt_sv" "$c13_rt_link"
mv "$c13_sv" "${c13_sv}.absent"
cat > "$c13_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c13_rt_link"], "external_drivers": []}
JSON
HOME="$c13_home" STEAM_ROOT="$c13_lib" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c13_alt_sv" "${c13_alt_sv}.off"
rm -f "$c13_by/bin/bsb_launcher.exe"
cat > "$c13_home/.config/openvr/openvrpaths.vrpath" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c13_rt_link"], "external_drivers": []}
JSON
if HOME="$c13_home" STEAM_ROOT="$c13_lib" \
   bash "$c13_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null 2>&1; then
    mv "${c13_alt_sv}.off" "$c13_alt_sv"
    echo "FAIL: --repair accepted implicitly selected dangling runtime symlink" >&2
    exit 1
fi
mv "${c13_alt_sv}.off" "$c13_alt_sv"
[[ ! -e "$c13_by/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: dangling registered runtime deployed bsb_launcher.exe before failing" >&2
    exit 1
}
python3 -I -B - "$c13_home/.config/openvr/openvrpaths.vrpath" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["external_drivers"] == [], f"dangling registered runtime registered driver before failing: {d}"
PY
HOME="$c13_home" STEAM_ROOT="$c13_lib" \
    bash "$c13_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
mv "${c13_sv}.absent" "$c13_sv"

# 25. Convergence pass 14 regressions: legacy 0-byte shadow user symlinks, replacement
#     openvr registry dir, empty replacement drive_c during launch/repair, retry carry
#     from .bsb-steamvr.old.*/prev, unusable SteamVR residue fallback, and dangling
#     registered runtime/bin preflight.
c14_home="$tmp/c14-home"
c14_lib="$tmp/c14-lib"
c14_lib2="$tmp/c14-lib2"
c14_by="$c14_lib/steamapps/common/Bigscreen Beyond Driver"
c14_sv="$c14_lib/steamapps/common/SteamVR"
c14_dc="$c14_lib/steamapps/compatdata/2467050/pfx/drive_c"
c14_sh="$c14_dc/bsb-steamvr"
c14_vrp="$c14_home/.config/openvr/openvrpaths.vrpath"
mkdir -p "$c14_home/.config/openvr" "$c14_home/.local/share" \
         "$c14_by/bin" "$c14_sv/bin/linux64" "$c14_sv/bin/win64" \
         "$c14_dc/windows" "$c14_lib2/steamapps/common"
touch "$c14_by/bin/BeyondHID.exe" \
      "$c14_sv/steamvr.vrmanifest" \
      "$c14_sv/bin/vrstartup.sh" \
      "$c14_sv/bin/linux64/vrserver" \
      "$c14_sv/bin/win64/openvr_api.dll" \
      "$c14_lib/steamapps/appmanifest_2467050.acf"
printf '{"steamvr_path":"C:\\\\original"}\n' > "$c14_by/bin/beyond_settings.json"
cat > "$c14_vrp" <<JSON
{"jsonid": "vrpathreg", "version": 1, "external_drivers": []}
JSON

# 25a. Upgrading or uninstalling a legacy 0-byte shadow marker preserves user symlinks
#      while cleaning managed SteamVR links.
HOME="$c14_home" STEAM_ROOT="$c14_lib" bash "$tmp/repo/scripts/install.sh" >/dev/null
: > "$c14_sh/.bsb-eyetracking-shadow"
mkdir -p "$tmp/c14-user-res"
touch "$tmp/c14-user-dll"
ln -s "$tmp/c14-user-res" "$c14_sh/custom-resources"
ln -s "$tmp/c14-user-dll" "$c14_sh/bin/win64/custom-hook.dll"
HOME="$c14_home" STEAM_ROOT="$c14_lib" bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ -L "$c14_sh/custom-resources" && \
   $(readlink "$c14_sh/custom-resources") == "$tmp/c14-user-res" && \
   -L "$c14_sh/bin/win64/custom-hook.dll" && \
   $(readlink "$c14_sh/bin/win64/custom-hook.dll") == "$tmp/c14-user-dll" && \
   -z $(find "$c14_dc" -maxdepth 1 -name '.bsb-steamvr.old.*') ]] || {
    echo "FAIL: legacy 0-byte shadow upgrade deleted user symlinks or left backup dirs" >&2
    exit 1
}
# Also test uninstalling a legacy 0-byte shadow preserves user symlinks and deletes managed links.
: > "$c14_sh/.bsb-eyetracking-shadow"
HOME="$c14_home" STEAM_ROOT="$c14_lib" \
    bash "$c14_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1
[[ -L "$c14_sh/custom-resources" && \
   -L "$c14_sh/bin/win64/custom-hook.dll" && \
   ! -L "$c14_sh/steamvr.vrmanifest" && \
   ! -L "$c14_sh/bin/linux64" && \
   ! -L "$c14_sh/bin/win64/openvr_api.dll" && \
   ! -e "$c14_sh/bin/win64/vrpathreg.exe" && \
   -f "$c14_sh/.bsb-eyetracking-shadow" && \
   ! -e "$c14_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: legacy 0-byte shadow uninstall failed to preserve user symlinks or remove managed links" >&2
    exit 1
}
rm -rf "$c14_sh" "$tmp/c14-user-res" "$tmp/c14-user-dll"

# 25b. Replacement OpenVR registry dir with fresh openvrpaths.vrpath must fail uninstall
#      and retain retry state (while --force still cleans any driver entry in the replacement).
HOME="$c14_home" STEAM_ROOT="$c14_lib" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c14_home/.config/openvr" "$tmp/c14-openvr.off"
mkdir -p "$c14_home/.config/openvr"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c14_vrp"
if HOME="$c14_home" STEAM_ROOT="$c14_lib" \
   bash "$c14_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    echo "FAIL: uninstall accepted replacement OpenVR registry directory" >&2
    exit 1
fi
[[ -x "$c14_home/.local/share/beyond-eyetracking/uninstall.sh" && \
   -f "$c14_by/bin/bsb_launcher.exe" && \
   -d "$c14_sh" ]] || {
    echo "FAIL: failed uninstall on replacement OpenVR registry did not retain retry state" >&2
    exit 1
}
python3 -I -B - "$tmp/c14-openvr.off/openvrpaths.vrpath" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert len(d.get("external_drivers") or []) == 1, f"offline registry unexpectedly altered: {d}"
PY
rm -rf "$c14_home/.config/openvr"
mv "$tmp/c14-openvr.off" "$c14_home/.config/openvr"
HOME="$c14_home" STEAM_ROOT="$c14_lib" \
    bash "$c14_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
python3 -I -B - "$c14_vrp" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d.get("external_drivers") == [], f"reconnected registry still has ETDriver: {d}"
PY

# 25c. Launch-time repair and install.sh --repair must refuse an empty replacement drive_c
#      so uninstall's empty-drive_c guard cannot be defeated.
HOME="$c14_home" STEAM_ROOT="$c14_lib" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c14_dc" "$tmp/c14-dc.off"
mkdir -p "$c14_dc"
if HOME="$c14_home" STEAM_ROOT="$c14_lib" \
   bash "$c14_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    echo "FAIL: uninstall accepted empty replacement drive_c" >&2
    exit 1
fi
HOME="$c14_home" STEAM_ROOT="$c14_lib" BSB_SYSFS_USB_DIR="" \
    bash "$c14_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c14_by/bin/BeyondHID.exe" >/dev/null 2>&1 || true
if HOME="$c14_home" STEAM_ROOT="$c14_lib" \
   bash "$c14_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null 2>&1; then
    echo "FAIL: install.sh --repair accepted empty replacement drive_c" >&2
    exit 1
fi
[[ ! -e "$c14_sh" ]] || {
    echo "FAIL: launch-beyond or --repair staged shadow inside empty replacement drive_c" >&2
    exit 1
}
if HOME="$c14_home" STEAM_ROOT="$c14_lib" \
   bash "$c14_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    echo "FAIL: uninstall accepted empty replacement drive_c after launch attempt" >&2
    exit 1
fi
rmdir "$c14_dc"
mv "$tmp/c14-dc.off" "$c14_dc"

# 25d. Retrying a failed or interrupted shadow rebuild carries non-colliding user files
#      from .bsb-steamvr.old.*/prev back into active shadow and removes the backup dir.
printf 'overlay-cfg\n' > "$c14_sh/bin/overlay.ini"
chmod 555 "$c14_sh/bin"
touch "$c14_sv/new-runtime-file"
if HOME="$c14_home" STEAM_ROOT="$c14_lib" \
   bash "$c14_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null 2>&1; then
    chmod 755 "$c14_sh/bin" 2>/dev/null || true
    echo "FAIL: --repair succeeded despite chmod 0555 shadow/bin" >&2
    exit 1
fi
c14_bk_bin=$(find "$c14_dc" -path '*/.bsb-steamvr.old.*/prev/bin' -type d | head -n 1)
[[ -n "$c14_bk_bin" && -f "$c14_bk_bin/overlay.ini" ]] || {
    echo "FAIL: expected failed carry backup in .bsb-steamvr.old.*/prev/bin" >&2
    exit 1
}
chmod 755 "$c14_bk_bin"
HOME="$c14_home" STEAM_ROOT="$c14_lib" \
    bash "$c14_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null
[[ -f "$c14_sh/bin/overlay.ini" && \
   -z $(find "$c14_dc" -maxdepth 1 -name '.bsb-steamvr.old.*') ]] || {
    echo "FAIL: retry --repair did not carry overlay.ini back into shadow or left backup dir" >&2
    exit 1
}
# Also verify a backup stamped preserved (e.g., from an interrupted run) is carried back on rerun.
c14_bk_sim="$c14_dc/.bsb-steamvr.old.SIM001"
mkdir -p "$c14_bk_sim/prev/bin/win64"
printf '{"preserved": true, "version": 1}\n' > "$c14_bk_sim/prev/.bsb-eyetracking-shadow"
printf 'mine\n' > "$c14_bk_sim/prev/user-config.txt"
printf 'dll\n' > "$c14_bk_sim/prev/bin/win64/custom.dll"
HOME="$c14_home" STEAM_ROOT="$c14_lib" \
    bash "$c14_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null
[[ -f "$c14_sh/user-config.txt" && \
   -f "$c14_sh/bin/win64/custom.dll" && \
   ! -e "$c14_bk_sim" ]] || {
    echo "FAIL: preserved backup files were not carried back into active shadow on rerun" >&2
    exit 1
}
rm -f "$c14_sh/bin/overlay.ini" "$c14_sh/user-config.txt" "$c14_sh/bin/win64/custom.dll"
HOME="$c14_home" STEAM_ROOT="$c14_lib" \
    bash "$c14_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 25e. Unusable SteamVR residue dir (no bin/) must not be selected as fallback over an
#      offline registered runtime or a usable SteamVR installation in a later library.
c14_active_vr="$tmp/c14-active-vr"
mv "$c14_sv" "$c14_active_vr"
mkdir -p "$c14_sv"
touch "$c14_sv/old-log.txt"
ln -s "$c14_active_vr" "$tmp/c14-registered-vr"
cat > "$c14_vrp" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$tmp/c14-registered-vr"], "external_drivers": []}
JSON
HOME="$c14_home" STEAM_ROOT="$c14_lib" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c14_active_vr" "${c14_active_vr}.off"
if HOME="$c14_home" STEAM_ROOT="$c14_lib" \
   bash "$c14_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null 2>&1; then
    echo "FAIL: --repair fell back to unusable SteamVR residue directory" >&2
    exit 1
fi
[[ ! -e "$c14_sh/old-log.txt" ]] || {
    echo "FAIL: residue SteamVR file was linked into shadow" >&2
    exit 1
}
# With a usable SteamVR in a second Steam library and no registered runtime, skip residue in lib1.
mv "${c14_active_vr}.off" "$c14_lib2/steamapps/common/SteamVR"
cat > "$c14_lib/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
    "0"
    {
        "path" "$c14_lib"
    }
    "1"
    {
        "path" "$c14_lib2"
    }
}
VDF
cat > "$c14_vrp" <<JSON
{"jsonid": "vrpathreg", "version": 1, "external_drivers": []}
JSON
HOME="$c14_home" STEAM_ROOT="$c14_lib" \
    bash "$c14_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null
[[ -f "$c14_sh/bin/linux64/vrserver" && ! -e "$c14_sh/old-log.txt" ]] || {
    echo "FAIL: discovery selected residue SteamVR in lib1 over usable SteamVR in lib2" >&2
    exit 1
}
HOME="$c14_home" STEAM_ROOT="$c14_lib" \
    bash "$c14_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
rm -rf "$c14_sv" "$c14_lib/steamapps/libraryfolders.vdf" "$tmp/c14-registered-vr"
mv "$c14_lib2/steamapps/common/SteamVR" "$c14_sv"

# 25f. Dangling bin symlink under a registered runtime must fail --repair preflight
#      before deploying binaries or registering ETDriver.
c14_reg_dir="$tmp/c14-reg-dir"
mkdir -p "$c14_reg_dir"
mv "$c14_sv/bin" "$tmp/c14-rt-bin"
rm -rf "$c14_sv"
ln -s "$tmp/c14-rt-bin" "$c14_reg_dir/bin"
cat > "$c14_vrp" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c14_reg_dir"], "external_drivers": []}
JSON
HOME="$c14_home" STEAM_ROOT="$c14_lib" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$tmp/c14-rt-bin" "$tmp/c14-rt-bin.off"
rm -f "$c14_by/bin/bsb_launcher.exe"
cat > "$c14_vrp" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c14_reg_dir"], "external_drivers": []}
JSON
if HOME="$c14_home" STEAM_ROOT="$c14_lib" \
   bash "$c14_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null 2>&1; then
    echo "FAIL: --repair succeeded with dangling registered runtime/bin symlink" >&2
    exit 1
fi
[[ ! -e "$c14_by/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: dangling registered runtime/bin deployed bsb_launcher.exe before failing" >&2
    exit 1
}
python3 -I -B - "$c14_vrp" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d.get("external_drivers") == [], f"dangling runtime/bin registered ETDriver before failing: {d}"
PY
mv "$tmp/c14-rt-bin.off" "$tmp/c14-rt-bin"
HOME="$c14_home" STEAM_ROOT="$c14_lib" \
    bash "$c14_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
rm -rf "$c14_reg_dir" "$tmp/c14-rt-bin"

# 26. Convergence pass 15 regressions: registry identity with present driver,
#     relative symlink inside symlinked openvr dir, offline drive_c launch abort,
#     repair refusal to adopt replacement registry dir, retargeted registry symlink,
#     --force on offline symlinked registry volume, carry destination EACCES,
#     launch recovery of preserved active-drive backups, unreadable remembered
#     SteamVR override, dangling bin/win64 runtime fallback, appmanifest_250820
#     priority, and offline recorded game library guard.
c15_home="$tmp/c15-home"
c15_lib1="$tmp/c15-lib1"
c15_lib2="$tmp/c15-lib2"
c15_by1="$c15_lib1/steamapps/common/Bigscreen Beyond Driver"
c15_sv1="$c15_lib1/steamapps/common/SteamVR"
c15_dc1="$c15_lib1/steamapps/compatdata/2467050/pfx/drive_c"
c15_sh1="$c15_dc1/bsb-steamvr"
c15_vrp="$c15_home/.config/openvr/openvrpaths.vrpath"
mkdir -p "$c15_home/.config/openvr" "$c15_home/.local/share" \
         "$c15_by1/bin" "$c15_sv1/bin/linux64" "$c15_sv1/bin/win64" \
         "$c15_dc1/windows" "$c15_lib2/steamapps/common" "$c15_lib2/steamapps/compatdata"
touch "$c15_by1/bin/BeyondHID.exe" \
      "$c15_sv1/steamvr.vrmanifest" \
      "$c15_sv1/bin/vrstartup.sh" \
      "$c15_sv1/bin/linux64/vrserver" \
      "$c15_sv1/bin/win64/openvr_api.dll" \
      "$c15_lib1/steamapps/appmanifest_2467050.acf"
printf '{"steamvr_path":"C:\\\\original"}\n' > "$c15_by1/bin/beyond_settings.json"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c15_vrp"

# 26a. Uninstall succeeds when ETDriver IS present even if openvr dir identity changed (e.g. st_dev change).
HOME="$c15_home" STEAM_ROOT="$c15_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
cp -a "$c15_vrp" "$tmp/c15-vrp-copy"
rm -rf "$c15_home/.config/openvr"
mkdir -p "$c15_home/.config/openvr"
mv "$tmp/c15-vrp-copy" "$c15_vrp"
HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
    bash "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
python3 -I -B - "$c15_vrp" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d.get("external_drivers") == [], f"ETDriver not removed when present in changed-id dir: {d}"
PY

# 26b. Relative ../shared/openvrpaths.vrpath symlink inside symlinked ~/.config/openvr works on uninstall.
c15_cfg_data="$tmp/c15-cfg-data"
mkdir -p "$c15_cfg_data/shared" "$c15_cfg_data/openvr"
mv "$c15_vrp" "$c15_cfg_data/shared/openvrpaths.vrpath"
rmdir "$c15_home/.config/openvr"
ln -s "$c15_cfg_data/openvr" "$c15_home/.config/openvr"
ln -s "../shared/openvrpaths.vrpath" "$c15_cfg_data/openvr/openvrpaths.vrpath"
HOME="$c15_home" STEAM_ROOT="$c15_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
    bash "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
python3 -I -B - "$c15_cfg_data/shared/openvrpaths.vrpath" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d.get("external_drivers") == [], f"relative symlinked registry still has ETDriver: {d}"
PY
rm -f "$c15_home/.config/openvr"
mkdir -p "$c15_home/.config/openvr"
mv "$c15_cfg_data/shared/openvrpaths.vrpath" "$c15_vrp"
rm -rf "$c15_cfg_data"

# 26c. Launch with bridge path inside drive_c aborts before mkdir when repair detects offline empty drive_c.
HOME="$c15_home" STEAM_ROOT="$c15_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c15_dc1" "$tmp/c15-dc1.off"
mkdir -p "$c15_dc1"
if HOME="$c15_home" STEAM_ROOT="$c15_lib1" BSB_SYSFS_USB_DIR="" \
   BSB_ET_BRIDGE_LINUX_PATH="$c15_dc1/private/gaze.bin" \
   bash "$c15_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
   true "$c15_by1/bin/BeyondHID.exe" >/dev/null 2>&1; then
    echo "FAIL: launch succeeded into offline empty replacement drive_c" >&2
    exit 1
fi
[[ ! -e "$c15_dc1/private" && ! -e "$c15_sh1" ]] || {
    echo "FAIL: launch wrote bridge dir or shadow into offline empty replacement drive_c" >&2
    exit 1
}
if HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
   bash "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    echo "FAIL: uninstall accepted empty drive_c after aborted launch" >&2
    exit 1
fi
rmdir "$c15_dc1"
mv "$tmp/c15-dc1.off" "$c15_dc1"

# 26d. Automatic repair must not adopt a replacement registry dir or overwrite vrpath_dir_id.
mv "$c15_home/.config/openvr" "$tmp/c15-reg.off"
mkdir -p "$c15_home/.config/openvr"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c15_vrp"
rm -f "$c15_by1/bin/bsb_launcher.exe"
HOME="$c15_home" STEAM_ROOT="$c15_lib1" BSB_SYSFS_USB_DIR="" \
    bash "$c15_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c15_by1/bin/BeyondHID.exe" >/dev/null 2>&1
if HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
   bash "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    echo "FAIL: uninstall succeeded after launch-repair saw replacement registry dir" >&2
    exit 1
fi
[[ -x "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    echo "FAIL: uninstall discarded retry scripts after replacement registry repair" >&2
    exit 1
}
python3 -I -B - "$c15_vrp" "$tmp/c15-reg.off/openvrpaths.vrpath" <<'PY'
import json, sys
rep = json.load(open(sys.argv[1], encoding="utf-8"))
orig = json.load(open(sys.argv[2], encoding="utf-8"))
assert rep.get("external_drivers") == [], f"repair adopted replacement registry: {rep}"
assert len(orig.get("external_drivers") or []) == 1, f"original offline registry altered: {orig}"
PY
rm -rf "$c15_home/.config/openvr"
mv "$tmp/c15-reg.off" "$c15_home/.config/openvr"
HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
    bash "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 26e. Retargeting a registry symlink to a new valid empty registry fails uninstall and retains retry state.
mkdir -p "$tmp/c15-old-reg" "$tmp/c15-new-reg"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$tmp/c15-old-reg/reg"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$tmp/c15-new-reg/reg"
rm -f "$c15_vrp"
ln -s "$tmp/c15-old-reg/reg" "$c15_vrp"
HOME="$c15_home" STEAM_ROOT="$c15_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
ln -sfn "$tmp/c15-new-reg/reg" "$c15_vrp"
if HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
   bash "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    echo "FAIL: uninstall accepted retargeted registry symlink" >&2
    exit 1
fi
[[ -x "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    echo "FAIL: retargeted registry symlink uninstall dropped retry scripts" >&2
    exit 1
}
ln -sfn "$tmp/c15-old-reg/reg" "$c15_vrp"

# 26f. uninstall --force finishes when symlinked registry volume is offline (while ordinary uninstall refuses).
mv "$tmp/c15-old-reg" "$tmp/c15-old-reg.off"
if HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
   bash "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    mv "$tmp/c15-old-reg.off" "$tmp/c15-old-reg"
    echo "FAIL: ordinary uninstall succeeded on offline symlinked registry volume" >&2
    exit 1
fi
HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
    bash "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" --force >/dev/null 2>&1
[[ ! -e "$c15_home/.local/share/beyond-eyetracking" && ! -e "$c15_sh1" ]] || {
    echo "FAIL: uninstall --force failed to finish with offline symlinked registry volume" >&2
    exit 1
}
rm -rf "$tmp/c15-old-reg.off" "$tmp/c15-new-reg" "$c15_vrp"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c15_vrp"

# 26g. Permission error on carry destination fails repair and keeps backup marker; retry restores file.
HOME="$c15_home" STEAM_ROOT="$c15_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
c15_bk="$c15_dc1/.bsb-steamvr.old.SIM001"
mkdir -p "$c15_bk/prev/bin"
printf '{"preserved": true, "version": 1}\n' > "$c15_bk/prev/.bsb-eyetracking-shadow"
printf 'overlay\n' > "$c15_bk/prev/bin/overlay.ini"
chmod 555 "$c15_sh1/bin"
if HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
   bash "$c15_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null 2>&1; then
    chmod 755 "$c15_sh1/bin"
    echo "FAIL: repair succeeded despite chmod 0555 carry destination shadow/bin" >&2
    exit 1
fi
chmod 755 "$c15_sh1/bin"
[[ -f "$c15_bk/prev/.bsb-eyetracking-shadow" && -f "$c15_bk/prev/bin/overlay.ini" ]] || {
    echo "FAIL: carry destination EACCES deleted backup marker or lost overlay.ini" >&2
    exit 1
}
HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
    bash "$c15_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null
[[ -f "$c15_sh1/bin/overlay.ini" && ! -e "$c15_bk" ]] || {
    echo "FAIL: retry repair after restoring destination permissions did not carry overlay.ini" >&2
    exit 1
}
rm -f "$c15_sh1/bin/overlay.ini"

# 26h. Normal launch triggers repair and recovers files from a preserved active-drive backup.
c15_bk2="$c15_dc1/.bsb-steamvr.old.SIM002"
mkdir -p "$c15_bk2/prev"
printf '{"preserved": true, "version": 1}\n' > "$c15_bk2/prev/.bsb-eyetracking-shadow"
printf 'cfg\n' > "$c15_bk2/prev/config.ini"
HOME="$c15_home" STEAM_ROOT="$c15_lib1" BSB_SYSFS_USB_DIR="" \
    bash "$c15_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c15_by1/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -f "$c15_sh1/config.ini" && ! -e "$c15_bk2" ]] || {
    echo "FAIL: normal launch skipped recoverable preserved backup on active drive" >&2
    exit 1
}
rm -f "$c15_sh1/config.ini"
HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
    bash "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 26i. Unreadable remembered STEAMVR_DIR is not promoted as explicit override on launch repair.
c15_custom_sv="$tmp/c15-custom-sv"
cp -a "$c15_sv1" "$c15_custom_sv"
HOME="$c15_home" STEAM_ROOT="$c15_lib1" STEAMVR_DIR="$c15_custom_sv" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
chmod 111 "$c15_custom_sv/bin"
rm -f "$c15_by1/bin/bsb_launcher.exe"
HOME="$c15_home" STEAM_ROOT="$c15_lib1" BSB_SYSFS_USB_DIR="" \
    bash "$c15_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c15_by1/bin/BeyondHID.exe" >/dev/null 2>&1
chmod 755 "$c15_custom_sv/bin"
[[ -x "$c15_by1/bin/bsb_launcher.exe" && \
   $(readlink "$c15_sh1/steamvr.vrmanifest") == "$c15_sv1/steamvr.vrmanifest" ]] || {
    echo "FAIL: unreadable remembered SteamVR blocked launch repair despite working SteamVR" >&2
    exit 1
}
HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
    bash "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 26j. Dangling bin/win64 in first registered runtime advances discovery to healthy second runtime.
rm -rf "$c15_custom_sv/bin/win64"
ln -s "$tmp/c15-missing-win64" "$c15_custom_sv/bin/win64"
cat > "$c15_vrp" <<JSON
{"jsonid": "vrpathreg", "version": 1, "runtime": ["$c15_custom_sv", "$c15_sv1"], "external_drivers": []}
JSON
HOME="$c15_home" STEAM_ROOT="$c15_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ $(readlink "$c15_sh1/steamvr.vrmanifest") == "$c15_sv1/steamvr.vrmanifest" ]] || {
    echo "FAIL: dangling bin/win64 in first runtime did not advance to second healthy runtime" >&2
    exit 1
}
HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
    bash "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
rm -rf "$c15_custom_sv"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c15_vrp"

# 26k. appmanifest_250820.acf-backed SteamVR in lib2 beats leftover SteamVR/bin residue in lib1.
mv "$c15_sv1" "$c15_lib2/steamapps/common/SteamVR"
touch "$c15_lib2/steamapps/appmanifest_250820.acf"
mkdir -p "$c15_sv1/bin"
touch "$c15_sv1/bin/obsolete.log"
cat > "$c15_lib1/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
    "0"
    {
        "path" "$c15_lib1"
    }
    "1"
    {
        "path" "$c15_lib2"
    }
}
VDF
HOME="$c15_home" STEAM_ROOT="$c15_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ -f "$c15_sh1/bin/linux64/vrserver" && ! -e "$c15_sh1/bin/obsolete.log" ]] || {
    echo "FAIL: leftover SteamVR/bin beat appmanifest_250820-backed SteamVR in lib2" >&2
    exit 1
}
HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
    bash "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
rm -rf "$c15_sv1" "$c15_lib2/steamapps/appmanifest_250820.acf"
mv "$c15_lib2/steamapps/common/SteamVR" "$c15_sv1"

# 26l. Reinstall refuses to fall back to stale unmanifested game copy in lib1 when recorded lib2 is offline.
c15_by2="$c15_lib2/steamapps/common/Bigscreen Beyond Driver"
c15_dc2="$c15_lib2/steamapps/compatdata/2467050/pfx/drive_c"
mkdir -p "$c15_by2/bin" "$c15_dc2/windows"
touch "$c15_by2/bin/BeyondHID.exe"
printf '{"steamvr_path":"C:\\\\original"}\n' > "$c15_by2/bin/beyond_settings.json"
mv "$c15_lib1/steamapps/appmanifest_2467050.acf" "$c15_lib2/steamapps/appmanifest_2467050.acf"
HOME="$c15_home" STEAM_ROOT="$c15_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ -x "$c15_by2/bin/bsb_launcher.exe" && ! -e "$c15_by1/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: initial install did not select manifest-backed lib2" >&2
    exit 1
}
mv "$c15_lib2" "${c15_lib2}.off"
if HOME="$c15_home" STEAM_ROOT="$c15_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    mv "${c15_lib2}.off" "$c15_lib2"
    echo "FAIL: reinstall silently switched to stale unmanifested lib1 while recorded lib2 was offline" >&2
    exit 1
fi
[[ ! -e "$c15_by1/bin/bsb_launcher.exe" ]] || {
    mv "${c15_lib2}.off" "$c15_lib2"
    echo "FAIL: failed reinstall deployed launcher into stale lib1" >&2
    exit 1
}
mv "${c15_lib2}.off" "$c15_lib2"
HOME="$c15_home" STEAM_ROOT="$c15_lib1" \
    bash "$c15_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 27. Convergence pass 16 regressions: offline drive_c + missing SteamVR abort,
#     same-directory registry symlink retarget, st_dev renumbering via f_fsid,
#     single-call multi-driver uninstall after game move + recreated registry dir,
#     remembered SteamVR as fallback behind appmanifest_250820, empty replacement
#     game dir on uninstall, and lazy SteamVR manifest probing past healthy lib1.
c16_home="$tmp/c16-home"
c16_lib1="$tmp/c16-lib1"
c16_lib2="$tmp/c16-lib2"
c16_by1="$c16_lib1/steamapps/common/Bigscreen Beyond Driver"
c16_sv1="$c16_lib1/steamapps/common/SteamVR"
c16_dc1="$c16_lib1/steamapps/compatdata/2467050/pfx/drive_c"
c16_sh1="$c16_dc1/bsb-steamvr"
c16_vrp="$c16_home/.config/openvr/openvrpaths.vrpath"
mkdir -p "$c16_home/.config/openvr" "$c16_home/.local/share" \
         "$c16_by1/bin" "$c16_sv1/bin/linux64" "$c16_sv1/bin/win64" \
         "$c16_dc1/windows" "$c16_lib2/steamapps/common" "$c16_lib2/steamapps/compatdata"
touch "$c16_by1/bin/BeyondHID.exe" \
      "$c16_sv1/steamvr.vrmanifest" \
      "$c16_sv1/bin/vrstartup.sh" \
      "$c16_sv1/bin/linux64/vrserver" \
      "$c16_sv1/bin/win64/openvr_api.dll" \
      "$c16_lib1/steamapps/appmanifest_2467050.acf"
printf '{"steamvr_path":"C:\\\\original"}\n' > "$c16_by1/bin/beyond_settings.json"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c16_vrp"
cat > "$c16_lib1/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
    "0"
    {
        "path" "$c16_lib1"
    }
    "1"
    {
        "path" "$c16_lib2"
    }
}
VDF

# 27a. Offline empty replacement drive_c + missing SteamVR/bin must still abort launch before writing.
HOME="$c16_home" STEAM_ROOT="$c16_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c16_dc1" "$tmp/c16-dc1.off"
mkdir -p "$c16_dc1"
mv "$c16_sv1/bin" "$tmp/c16-sv1-bin.off"
c16_ran="$tmp/c16-game-ran"
if HOME="$c16_home" STEAM_ROOT="$c16_lib1" BSB_SYSFS_USB_DIR="" \
   BSB_ET_BRIDGE_LINUX_PATH="$c16_dc1/private/gaze.bin" \
   bash "$c16_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
   sh -c 'touch "$1"' -- "$c16_ran" "$c16_by1/bin/BeyondHID.exe" >/dev/null 2>&1; then
    mv "$tmp/c16-sv1-bin.off" "$c16_sv1/bin"
    echo "FAIL: launch succeeded into offline drive_c when SteamVR/bin was also absent" >&2
    exit 1
fi
mv "$tmp/c16-sv1-bin.off" "$c16_sv1/bin"
[[ ! -e "$c16_ran" && ! -e "$c16_dc1/private" && ! -e "$c16_sh1" ]] || {
    echo "FAIL: launch wrote into offline drive_c or ran game when SteamVR/bin failed first" >&2
    exit 1
}
rmdir "$c16_dc1"
mv "$tmp/c16-dc1.off" "$c16_dc1"
HOME="$c16_home" STEAM_ROOT="$c16_lib1" \
    bash "$c16_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 27b. Retargeting a registry symlink to a sibling file in the same dir fails ordinary uninstall.
c16_reg_dir="$tmp/c16-reg-same"
mkdir -p "$c16_reg_dir"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c16_reg_dir/a.vrpath"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c16_reg_dir/b.vrpath"
ln -s "$c16_reg_dir/a.vrpath" "$c16_reg_dir/link.vrpath"
HOME="$c16_home" STEAM_ROOT="$c16_lib1" VR_PATHREG_OVERRIDE="$c16_reg_dir/link.vrpath" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
ln -sfn "$c16_reg_dir/b.vrpath" "$c16_reg_dir/link.vrpath"
if HOME="$c16_home" STEAM_ROOT="$c16_lib1" VR_PATHREG_OVERRIDE="$c16_reg_dir/link.vrpath" \
   bash "$c16_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    echo "FAIL: uninstall accepted same-directory registry symlink retarget" >&2
    exit 1
fi
[[ -x "$c16_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    echo "FAIL: same-directory symlink retarget dropped retry scripts" >&2
    exit 1
}
ln -sfn "$c16_reg_dir/a.vrpath" "$c16_reg_dir/link.vrpath"
HOME="$c16_home" STEAM_ROOT="$c16_lib1" VR_PATHREG_OVERRIDE="$c16_reg_dir/link.vrpath" \
    bash "$c16_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
python3 -I -B - "$c16_reg_dir/a.vrpath" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d.get("external_drivers") == [], f"restored sibling registry still has ETDriver: {d}"
PY
rm -rf "$c16_reg_dir"

# 27c. Simulated st_dev renumbering (vrpath_dir_id[0] changed while f_fsid + st_ino match)
#      still allows launch-time ETDriver re-registration and clean uninstall.
HOME="$c16_home" STEAM_ROOT="$c16_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
python3 -I -B - "$c16_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts" <<'PY'
import json, sys
p = sys.argv[1]
o = json.load(open(p, encoding="utf-8"))
if o.get("vrpath_dir_fsid", 0) > 0:
    o["vrpath_dir_id"][0] += 1
    with open(p, "w", encoding="utf-8") as f:
        f.write(json.dumps(o, indent=2, sort_keys=True) + "\n")
PY
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c16_vrp"
HOME="$c16_home" STEAM_ROOT="$c16_lib1" BSB_SYSFS_USB_DIR="" \
    bash "$c16_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c16_by1/bin/BeyondHID.exe" >/dev/null 2>&1
python3 -I -B - "$c16_vrp" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert len(d.get("external_drivers") or []) == 1, f"launch did not re-register after st_dev renumber: {d}"
PY
HOME="$c16_home" STEAM_ROOT="$c16_lib1" \
    bash "$c16_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 27d. Game moved to lib2 with appmanifest + recreated registry parent holding old entry
#      completes uninstall in a single run without failing on the new path.
HOME="$c16_home" STEAM_ROOT="$c16_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c16_by1" "$c16_lib2/steamapps/common/"
mv "$c16_lib1/steamapps/compatdata/2467050" "$c16_lib2/steamapps/compatdata/"
mv "$c16_lib1/steamapps/appmanifest_2467050.acf" "$c16_lib2/steamapps/appmanifest_2467050.acf"
cp -a "$c16_vrp" "$tmp/c16-vrp-saved"
rm -rf "$c16_home/.config/openvr"
mkdir -p "$c16_home/.config/openvr"
mv "$tmp/c16-vrp-saved" "$c16_vrp"
HOME="$c16_home" STEAM_ROOT="$c16_lib1" \
    bash "$c16_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c16_home/.local/share/beyond-eyetracking" && \
   ! -e "$c16_lib2/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && \
   ! -e "$c16_lib2/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: uninstall failed after game move + recreated registry dir holding old driver" >&2
    exit 1
}
python3 -I -B - "$c16_vrp" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d.get("external_drivers") == [], f"old driver remained after single-call uninstall: {d}"
PY
mv "$c16_lib2/steamapps/common/Bigscreen Beyond Driver" "$c16_by1"
mv "$c16_lib2/steamapps/compatdata/2467050" "$c16_lib1/steamapps/compatdata/"
mv "$c16_lib2/steamapps/appmanifest_2467050.acf" "$c16_lib1/steamapps/appmanifest_2467050.acf"

# 27e. Launch repair prefers appmanifest_250820-backed SteamVR in lib2 over empty remembered SteamVR/bin.
HOME="$c16_home" STEAM_ROOT="$c16_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c16_sv1" "$c16_lib2/steamapps/common/SteamVR"
touch "$c16_lib2/steamapps/appmanifest_250820.acf"
mkdir -p "$c16_sv1/bin"
rm -f "$c16_by1/bin/bsb_launcher.exe"
HOME="$c16_home" STEAM_ROOT="$c16_lib1" BSB_SYSFS_USB_DIR="" \
    bash "$c16_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c16_by1/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -L "$c16_sh1/bin/linux64" && -f "$c16_sh1/bin/linux64/vrserver" ]] || {
    echo "FAIL: launch repair selected empty remembered SteamVR/bin over appmanifest_250820 lib2" >&2
    exit 1
}
HOME="$c16_home" STEAM_ROOT="$c16_lib1" \
    bash "$c16_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
rm -rf "$c16_sv1" "$c16_lib2/steamapps/appmanifest_250820.acf"
mv "$c16_lib2/steamapps/common/SteamVR" "$c16_sv1"

# 27f. Ordinary uninstall refuses unmanifested fallback when recorded game dir is an empty mountpoint.
rm -f "$c16_lib1/steamapps/appmanifest_2467050.acf"
mkdir -p "$c16_lib2/steamapps/common/Bigscreen Beyond Driver/bin"
touch "$c16_lib2/steamapps/common/Bigscreen Beyond Driver/bin/BeyondHID.exe"
HOME="$c16_home" STEAM_ROOT="$c16_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c16_by1" "$tmp/c16-by1.off"
mkdir -p "$c16_by1"
if HOME="$c16_home" STEAM_ROOT="$c16_lib1" \
   bash "$c16_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    rmdir "$c16_by1"
    mv "$tmp/c16-by1.off" "$c16_by1"
    echo "FAIL: uninstall adopted unmanifested lib2 copy when recorded game dir was empty mountpoint" >&2
    exit 1
fi
[[ -x "$c16_home/.local/share/beyond-eyetracking/uninstall.sh" && \
   -f "$tmp/c16-by1.off/bin/bsb_launcher.exe" ]] || {
    rmdir "$c16_by1"
    mv "$tmp/c16-by1.off" "$c16_by1"
    echo "FAIL: failed uninstall on empty game mountpoint dropped retry scripts" >&2
    exit 1
}
rmdir "$c16_by1"
mv "$tmp/c16-by1.off" "$c16_by1"
HOME="$c16_home" STEAM_ROOT="$c16_lib1" \
    bash "$c16_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
rm -rf "$c16_lib2/steamapps/common/Bigscreen Beyond Driver"

# 27g. Inaccessible lower-priority library steamapps does not block install when lib1 wins both manifests.
touch "$c16_lib1/steamapps/appmanifest_2467050.acf" "$c16_lib1/steamapps/appmanifest_250820.acf"
chmod 000 "$c16_lib2/steamapps"
c16_g_rc=0
HOME="$c16_home" STEAM_ROOT="$c16_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1 || c16_g_rc=$?
chmod 755 "$c16_lib2/steamapps"
[[ $c16_g_rc -eq 0 && -x "$c16_by1/bin/bsb_launcher.exe" && -f "$c16_sh1/bin/linux64/vrserver" ]] || {
    echo "FAIL: inaccessible lower-priority lib2 blocked install despite winning manifests in lib1 (rc=$c16_g_rc)" >&2
    exit 1
}
HOME="$c16_home" STEAM_ROOT="$c16_lib1" \
    bash "$c16_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 28. Convergence pass 17 regressions: offline-prefix guard with missing cached binary,
#     same-directory registry symlink retarget to sibling containing driver, empty
#     SteamVR/bin rejection in preflight, empty replacement game/bin on uninstall,
#     and normal launch following moved appmanifest_250820.acf.
c17_home="$tmp/c17-home"
c17_lib1="$tmp/c17-lib1"
c17_lib2="$tmp/c17-lib2"
c17_by1="$c17_lib1/steamapps/common/Bigscreen Beyond Driver"
c17_sv1="$c17_lib1/steamapps/common/SteamVR"
c17_sv2="$c17_lib2/steamapps/common/SteamVR"
c17_dc1="$c17_lib1/steamapps/compatdata/2467050/pfx/drive_c"
c17_sh1="$c17_dc1/bsb-steamvr"
c17_vrp="$c17_home/.config/openvr/openvrpaths.vrpath"
mkdir -p "$c17_home/.config/openvr" "$c17_home/.local/share" \
         "$c17_by1/bin" "$c17_sv1/bin/linux64" "$c17_sv1/bin/win64" \
         "$c17_sv2/bin/linux64" "$c17_sv2/bin/win64" \
         "$c17_dc1/windows"
touch "$c17_by1/bin/BeyondHID.exe" \
      "$c17_sv1/steamvr.vrmanifest" "$c17_sv1/bin/win64/openvr_api.dll" \
      "$c17_sv2/steamvr.vrmanifest" "$c17_sv2/bin/win64/openvr_api.dll" \
      "$c17_lib1/steamapps/appmanifest_2467050.acf"
printf 'vrserver-A\n' > "$c17_sv1/bin/linux64/vrserver"
printf 'vrserver-B\n' > "$c17_sv2/bin/linux64/vrserver"
printf '{"steamvr_path":"C:\\\\original"}\n' > "$c17_by1/bin/beyond_settings.json"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c17_vrp"
cat > "$c17_lib1/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
    "0"
    {
        "path" "$c17_lib1"
    }
    "1"
    {
        "path" "$c17_lib2"
    }
}
VDF

# 28a. Missing cached binary in install_dir must NOT disable the offline-prefix guard in launch-beyond.sh.
HOME="$c17_home" STEAM_ROOT="$c17_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c17_dc1" "$tmp/c17-dc1.off"
mkdir -p "$c17_dc1"
rm -f "$c17_home/.local/share/beyond-eyetracking/bin/et_bridge.exe"
c17_ran="$tmp/c17-ran"
if HOME="$c17_home" STEAM_ROOT="$c17_lib1" BSB_SYSFS_USB_DIR="" \
   BSB_ET_BRIDGE_LINUX_PATH="$c17_dc1/private/gaze.bin" \
   bash "$c17_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
   touch "$c17_ran" "$c17_by1/bin/BeyondHID.exe" >/dev/null 2>&1; then
    echo "FAIL: launch succeeded with offline drive_c after cached et_bridge.exe was removed" >&2
    exit 1
fi
[[ ! -e "$c17_ran" && ! -e "$c17_dc1/private" ]] || {
    echo "FAIL: missing cached binary let launch write into offline drive_c or execute command" >&2
    exit 1
}
rmdir "$c17_dc1"
mv "$tmp/c17-dc1.off" "$c17_dc1"
HOME="$c17_home" STEAM_ROOT="$c17_lib1" \
    bash "$c17_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 28b. Retargeting a registry symlink to a sibling file that ALSO contains ETDriver must fail ordinary uninstall.
c17_reg="$tmp/c17-reg"
mkdir -p "$c17_reg"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c17_reg/a.vrpath"
ln -s "$c17_reg/a.vrpath" "$c17_reg/link.vrpath"
HOME="$c17_home" STEAM_ROOT="$c17_lib1" VR_PATHREG_OVERRIDE="$c17_reg/link.vrpath" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
cp -a "$c17_reg/a.vrpath" "$c17_reg/b.vrpath"
ln -sfn "$c17_reg/b.vrpath" "$c17_reg/link.vrpath"
if HOME="$c17_home" STEAM_ROOT="$c17_lib1" VR_PATHREG_OVERRIDE="$c17_reg/link.vrpath" \
   bash "$c17_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    echo "FAIL: ordinary uninstall accepted sibling registry symlink retarget containing driver" >&2
    exit 1
fi
[[ -x "$c17_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    echo "FAIL: sibling retarget with matching driver dropped retry scripts" >&2
    exit 1
}
python3 -I -B - "$c17_reg/a.vrpath" "$c17_reg/b.vrpath" <<'PY'
import json, sys
a = json.load(open(sys.argv[1], encoding="utf-8"))
b = json.load(open(sys.argv[2], encoding="utf-8"))
assert len(a.get("external_drivers") or []) == 1, f"a.vrpath altered: {a}"
assert len(b.get("external_drivers") or []) == 1, f"b.vrpath altered on refused retarget: {b}"
PY
ln -sfn "$c17_reg/a.vrpath" "$c17_reg/link.vrpath"
HOME="$c17_home" STEAM_ROOT="$c17_lib1" VR_PATHREG_OVERRIDE="$c17_reg/link.vrpath" \
    bash "$c17_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
rm -rf "$c17_reg"

# 28c. Empty SteamVR/bin must fail both install.sh --repair (preserving shadow links) and fresh install.
mv "$c17_sv2" "$tmp/c17-sv2.off"
HOME="$c17_home" STEAM_ROOT="$c17_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c17_sv1/bin" "$tmp/c17-sv1-bin.off"
mkdir -p "$c17_sv1/bin"
if HOME="$c17_home" STEAM_ROOT="$c17_lib1" \
   bash "$c17_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null 2>&1; then
    echo "FAIL: --repair accepted empty SteamVR/bin" >&2
    exit 1
fi
[[ -L "$c17_sh1/bin/linux64" ]] || {
    echo "FAIL: empty SteamVR/bin wiped existing working shadow links during repair" >&2
    exit 1
}
HOME="$c17_home" STEAM_ROOT="$c17_lib1" \
    bash "$c17_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
if HOME="$c17_home" STEAM_ROOT="$c17_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    echo "FAIL: fresh install accepted empty SteamVR/bin" >&2
    exit 1
fi
[[ ! -e "$c17_by1/bin/bsb_launcher.exe" && ! -e "$c17_home/.local/share/beyond-eyetracking" ]] || {
    echo "FAIL: failed fresh install on empty SteamVR/bin deployed files" >&2
    exit 1
}
rmdir "$c17_sv1/bin"
mv "$tmp/c17-sv1-bin.off" "$c17_sv1/bin"
mv "$tmp/c17-sv2.off" "$c17_sv2"

# 28d. Empty replacement game/bin must fail ordinary uninstall and preserve shadow, registry, and retry state.
HOME="$c17_home" STEAM_ROOT="$c17_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c17_by1/bin" "$tmp/c17-by1-bin.off"
mkdir -p "$c17_by1/bin"
if HOME="$c17_home" STEAM_ROOT="$c17_lib1" \
   bash "$c17_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    rmdir "$c17_by1/bin"
    mv "$tmp/c17-by1-bin.off" "$c17_by1/bin"
    echo "FAIL: ordinary uninstall accepted empty replacement game/bin" >&2
    exit 1
fi
[[ -x "$c17_home/.local/share/beyond-eyetracking/uninstall.sh" && \
   -d "$c17_sh1" && \
   -f "$tmp/c17-by1-bin.off/bsb_launcher.exe" ]] || {
    rmdir "$c17_by1/bin"
    mv "$tmp/c17-by1-bin.off" "$c17_by1/bin"
    echo "FAIL: empty replacement game/bin uninstall removed retry scripts or shadow" >&2
    exit 1
}
rmdir "$c17_by1/bin"
mv "$tmp/c17-by1-bin.off" "$c17_by1/bin"
HOME="$c17_home" STEAM_ROOT="$c17_lib1" \
    bash "$c17_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 28e. Normal launch updates shadow when appmanifest_250820.acf moves to lib2 while lib1 SteamVR stays readable.
touch "$c17_lib1/steamapps/appmanifest_250820.acf"
HOME="$c17_home" STEAM_ROOT="$c17_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ $(cat "$c17_sh1/bin/linux64/vrserver") == "vrserver-A" ]] || {
    echo "FAIL: initial install did not link lib1 SteamVR" >&2
    exit 1
}
mv "$c17_lib1/steamapps/appmanifest_250820.acf" "$c17_lib2/steamapps/appmanifest_250820.acf"
HOME="$c17_home" STEAM_ROOT="$c17_lib1" BSB_SYSFS_USB_DIR="" \
    bash "$c17_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c17_by1/bin/BeyondHID.exe" >/dev/null 2>&1
[[ $(cat "$c17_sh1/bin/linux64/vrserver") == "vrserver-B" ]] || {
    echo "FAIL: normal launch ignored moved appmanifest_250820.acf while old SteamVR remained readable" >&2
    exit 1
}
HOME="$c17_home" STEAM_ROOT="$c17_lib1" \
    bash "$c17_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 29. Convergence pass 18 regressions: cross-directory registry symlink retarget with
#     same basename + matching driver, unreadable replacement drive_c (mode 0300),
#     empty recorded game/bin on reinstall, missing bin under non-empty recorded game
#     root on uninstall, and explicit STEAMVR_DIR launch convergence.
c18_home="$tmp/c18-home"
c18_lib1="$tmp/c18-lib1"
c18_lib2="$tmp/c18-lib2"
c18_by1="$c18_lib1/steamapps/common/Bigscreen Beyond Driver"
c18_by2="$c18_lib2/steamapps/common/Bigscreen Beyond Driver"
c18_sv1="$c18_lib1/steamapps/common/SteamVR"
c18_sv2="$c18_lib2/steamapps/common/SteamVR"
c18_dc1="$c18_lib1/steamapps/compatdata/2467050/pfx/drive_c"
c18_dc2="$c18_lib2/steamapps/compatdata/2467050/pfx/drive_c"
c18_vrp="$c18_home/.config/openvr/openvrpaths.vrpath"
mkdir -p "$c18_home/.config/openvr" "$c18_home/.local/share" \
         "$c18_by1/bin" "$c18_by2/bin" \
         "$c18_sv1/bin/linux64" "$c18_sv2/bin/linux64" \
         "$c18_dc1/windows" "$c18_dc2/windows"
touch "$c18_by1/bin/BeyondHID.exe" "$c18_by2/bin/BeyondHID.exe" \
      "$c18_sv1/bin/linux64/vrserver" "$c18_sv2/bin/linux64/vrserver"
printf '{"steamvr_path":"C:\\\\original"}\n' > "$c18_by1/bin/beyond_settings.json"
printf '{"steamvr_path":"C:\\\\original"}\n' > "$c18_by2/bin/beyond_settings.json"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c18_vrp"
cat > "$c18_lib1/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
    "0"
    {
        "path" "$c18_lib1"
    }
    "1"
    {
        "path" "$c18_lib2"
    }
}
VDF

# 29a. Cross-directory registry symlink retarget to same basename containing ETDriver copy fails ordinary uninstall.
mkdir -p "$tmp/c18-regA" "$tmp/c18-regB"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$tmp/c18-regA/reg"
ln -s "$tmp/c18-regA/reg" "$tmp/c18-reg-link"
HOME="$c18_home" STEAM_ROOT="$c18_lib1" VR_PATHREG_OVERRIDE="$tmp/c18-reg-link" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
cp -a "$tmp/c18-regA/reg" "$tmp/c18-regB/reg"
ln -sfn "$tmp/c18-regB/reg" "$tmp/c18-reg-link"
if HOME="$c18_home" STEAM_ROOT="$c18_lib1" VR_PATHREG_OVERRIDE="$tmp/c18-reg-link" \
   bash "$c18_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    echo "FAIL: uninstall accepted cross-directory same-basename registry symlink retarget" >&2
    exit 1
fi
[[ -x "$c18_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    echo "FAIL: cross-directory same-basename retarget dropped retry scripts" >&2
    exit 1
}
python3 -I -B - "$tmp/c18-regA/reg" "$tmp/c18-regB/reg" <<'PY'
import json, sys
a = json.load(open(sys.argv[1], encoding="utf-8"))
b = json.load(open(sys.argv[2], encoding="utf-8"))
assert len(a.get("external_drivers") or []) == 1, f"regA altered: {a}"
assert len(b.get("external_drivers") or []) == 1, f"regB altered on refused retarget: {b}"
PY
ln -sfn "$tmp/c18-regA/reg" "$tmp/c18-reg-link"
HOME="$c18_home" STEAM_ROOT="$c18_lib1" VR_PATHREG_OVERRIDE="$tmp/c18-reg-link" \
    bash "$c18_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
rm -rf "$tmp/c18-regA" "$tmp/c18-regB" "$tmp/c18-reg-link"

# 29b. Unreadable replacement drive_c (mode 0300) aborts launch before mkdir or exec (even without cached binaries).
HOME="$c18_home" STEAM_ROOT="$c18_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c18_dc1" "$tmp/c18-dc1.off"
mkdir -m 300 "$c18_dc1"
rm -f "$c18_home/.local/share/beyond-eyetracking/bin/et_bridge.exe"
c18_ran="$tmp/c18-ran"
if HOME="$c18_home" STEAM_ROOT="$c18_lib1" BSB_SYSFS_USB_DIR="" \
   BSB_ET_BRIDGE_LINUX_PATH="$c18_dc1/cache/gaze.bin" \
   bash "$c18_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
   sh -c 'touch "$1"' -- "$c18_ran" "$c18_by1/bin/BeyondHID.exe" >/dev/null 2>&1; then
    chmod 700 "$c18_dc1"
    echo "FAIL: launch succeeded into mode 0300 replacement drive_c" >&2
    exit 1
fi
chmod 700 "$c18_dc1"
[[ ! -e "$c18_ran" && ! -e "$c18_dc1/cache" ]] || {
    echo "FAIL: launch created cache dir or ran game on mode 0300 replacement drive_c" >&2
    exit 1
}
rmdir "$c18_dc1"
mv "$tmp/c18-dc1.off" "$c18_dc1"
HOME="$c18_home" STEAM_ROOT="$c18_lib1" \
    bash "$c18_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 29c. Reinstall refuses unmanifested fallback to lib2 when recorded lib1 game/bin is empty.
HOME="$c18_home" STEAM_ROOT="$c18_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c18_by1/bin" "$tmp/c18-by1-bin.off"
mkdir -p "$c18_by1/bin"
if HOME="$c18_home" STEAM_ROOT="$c18_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    rmdir "$c18_by1/bin"
    mv "$tmp/c18-by1-bin.off" "$c18_by1/bin"
    echo "FAIL: reinstall switched to unmanifested lib2 when recorded lib1 game/bin was empty" >&2
    exit 1
fi
[[ ! -e "$c18_by2/bin/bsb_launcher.exe" ]] || {
    rmdir "$c18_by1/bin"
    mv "$tmp/c18-by1-bin.off" "$c18_by1/bin"
    echo "FAIL: failed reinstall deployed launcher to unmanifested lib2" >&2
    exit 1
}
rmdir "$c18_by1/bin"
mv "$tmp/c18-by1-bin.off" "$c18_by1/bin"

# 29d. Ordinary uninstall refuses unmanifested lib2 copy when recorded lib1 root exists (non-empty) but bin is missing.
touch "$c18_by1/readme.txt"
cp -a "$c18_by1/bin/bsb_launcher.exe" "$c18_by2/bin/bsb_launcher.exe"
mv "$c18_by1/bin" "$tmp/c18-by1-bin2.off"
if HOME="$c18_home" STEAM_ROOT="$c18_lib1" \
   bash "$c18_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
    mv "$tmp/c18-by1-bin2.off" "$c18_by1/bin"
    echo "FAIL: ordinary uninstall adopted unmanifested lib2 when recorded lib1 bin was missing" >&2
    exit 1
fi
[[ -f "$c18_by2/bin/bsb_launcher.exe" && -x "$c18_home/.local/share/beyond-eyetracking/uninstall.sh" ]] || {
    mv "$tmp/c18-by1-bin2.off" "$c18_by1/bin"
    echo "FAIL: ordinary uninstall deleted lib2 launcher or dropped retry scripts when lib1 bin was missing" >&2
    exit 1
}
mv "$tmp/c18-by1-bin2.off" "$c18_by1/bin"
rm -f "$c18_by2/bin/bsb_launcher.exe" "$c18_by1/readme.txt"
HOME="$c18_home" STEAM_ROOT="$c18_lib1" \
    bash "$c18_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 29e. Explicit STEAMVR_DIR matching installed shadow converges with zero redundant repairs on launch.
touch "$c18_lib1/steamapps/appmanifest_250820.acf"
HOME="$c18_home" STEAM_ROOT="$c18_lib1" STEAMVR_DIR="$c18_sv2" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
c18_trace="$tmp/c18-launch.trace"
HOME="$c18_home" STEAM_ROOT="$c18_lib1" STEAMVR_DIR="$c18_sv2" BSB_SYSFS_USB_DIR="" \
    bash -x "$c18_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c18_by1/bin/BeyondHID.exe" 2>"$c18_trace"
if grep -q 'install\.sh --repair' "$c18_trace"; then
    echo "FAIL: launch with matching explicit STEAMVR_DIR triggered redundant repair" >&2
    exit 1
fi
rm -f "$c18_trace"
HOME="$c18_home" STEAM_ROOT="$c18_lib1" \
    bash "$c18_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 30. Convergence pass 19 regressions: repair after game move with retargeted registry
#     symlink copy, equivalent VR_PATHREG_OVERRIDE path spellings (//, /./, sub/..),
#     chmod 0400 recorded game/bin on reinstall, and same-inode chmod 000 drive_c abort.
c19_home="$tmp/c19-home"
c19_lib1="$tmp/c19-lib1"
c19_lib2="$tmp/c19-lib2"
c19_by1="$c19_lib1/steamapps/common/Bigscreen Beyond Driver"
c19_by2="$c19_lib2/steamapps/common/Bigscreen Beyond Driver"
c19_sv1="$c19_lib1/steamapps/common/SteamVR"
c19_dc1="$c19_lib1/steamapps/compatdata/2467050/pfx/drive_c"
c19_dc2="$c19_lib2/steamapps/compatdata/2467050/pfx/drive_c"
c19_vrp="$c19_home/.config/openvr/openvrpaths.vrpath"
mkdir -p "$c19_home/.config/openvr" "$c19_home/.local/share" \
         "$c19_by1/bin" "$c19_by2/bin" "$c19_sv1/bin/linux64" \
         "$c19_dc1/windows" "$c19_dc2/windows"
touch "$c19_by1/bin/BeyondHID.exe" "$c19_by2/bin/BeyondHID.exe" \
      "$c19_sv1/bin/linux64/vrserver"
printf '{"steamvr_path":"C:\\\\original"}\n' > "$c19_by1/bin/beyond_settings.json"
printf '{"steamvr_path":"C:\\\\original"}\n' > "$c19_by2/bin/beyond_settings.json"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c19_vrp"
cat > "$c19_lib1/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
    "0"
    {
        "path" "$c19_lib1"
    }
    "1"
    {
        "path" "$c19_lib2"
    }
}
VDF

# 30a. Repair after game move must not rewrite a retargeted registry copy or drop old driver from marker.
mkdir -p "$tmp/c19-regA" "$tmp/c19-regB" "$tmp/c19-sub"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$tmp/c19-regA/reg"
ln -s "$tmp/c19-regA/reg" "$tmp/c19-link"
touch "$c19_lib1/steamapps/appmanifest_2467050.acf"
HOME="$c19_home" STEAM_ROOT="$c19_lib1" VR_PATHREG_OVERRIDE="$tmp/c19-link" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
cp -a "$tmp/c19-regA/reg" "$tmp/c19-regB/reg"
ln -sfn "$tmp/c19-regB/reg" "$tmp/c19-link"
mv "$c19_lib1/steamapps/appmanifest_2467050.acf" "$c19_lib2/steamapps/appmanifest_2467050.acf"
HOME="$c19_home" STEAM_ROOT="$c19_lib1" VR_PATHREG_OVERRIDE="$tmp/c19-link" BSB_SYSFS_USB_DIR="" \
    bash "$c19_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$c19_by2/bin/BeyondHID.exe" >/dev/null 2>&1
python3 -I -B - "$tmp/c19-regB/reg" "$c19_by1" <<'PY'
import json, os, sys
b = json.load(open(sys.argv[1], encoding="utf-8"))
want1 = os.path.realpath(os.path.join(sys.argv[2], "bin/eyetracking/ETDriver"))
assert b.get("external_drivers") == [want1], f"repair rewrote retargeted registry copy B: {b}"
PY
ln -sfn "$tmp/c19-regA/reg" "$tmp/c19-link"
HOME="$c19_home" STEAM_ROOT="$c19_lib1" VR_PATHREG_OVERRIDE="$tmp/c19-link" \
    bash "$c19_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
python3 -I -B - "$tmp/c19-regA/reg" <<'PY'
import json, sys
a = json.load(open(sys.argv[1], encoding="utf-8"))
assert a.get("external_drivers") == [], f"original registry A still held lib1 driver after uninstall: {a}"
PY

# 30b. Equivalent VR_PATHREG_OVERRIDE spellings (//, /./, sub/..) still trigger the retargeted-symlink guard.
HOME="$c19_home" STEAM_ROOT="$c19_lib1" VR_PATHREG_OVERRIDE="$tmp/c19-link" \
    bash "$tmp/repo/scripts/install.sh" >/dev/null
cp -a "$tmp/c19-regA/reg" "$tmp/c19-regB/reg"
ln -sfn "$tmp/c19-regB/reg" "$tmp/c19-link"
for c19_alias in "$tmp//c19-link" "$tmp/./c19-link" "$tmp/c19-sub/../c19-link"; do
    if HOME="$c19_home" STEAM_ROOT="$c19_lib1" VR_PATHREG_OVERRIDE="$c19_alias" \
       bash "$c19_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null 2>&1; then
        echo "FAIL: alias spelling $c19_alias bypassed retargeted registry symlink guard" >&2
        exit 1
    fi
done
ln -sfn "$tmp/c19-regA/reg" "$tmp/c19-link"
HOME="$c19_home" STEAM_ROOT="$c19_lib1" VR_PATHREG_OVERRIDE="$tmp/./c19-link" \
    bash "$c19_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
rm -rf "$tmp/c19-regA" "$tmp/c19-regB" "$tmp/c19-link" "$tmp/c19-sub"

# 30c. Reinstall refuses unmanifested fallback to stale lib1 when recorded lib2 game/bin is chmod 0400.
rm -f "$c19_by1/bin/bsb_launcher.exe" "$c19_by2/bin/bsb_launcher.exe"
HOME="$c19_home" STEAM_ROOT="$c19_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ -x "$c19_by2/bin/bsb_launcher.exe" && ! -e "$c19_by1/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: initial install did not select manifest-backed lib2" >&2
    exit 1
}
rm -f "$c19_lib2/steamapps/appmanifest_2467050.acf"
chmod 400 "$c19_by2/bin"
if HOME="$c19_home" STEAM_ROOT="$c19_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    chmod 755 "$c19_by2/bin"
    echo "FAIL: reinstall switched to stale lib1 when recorded lib2 game/bin was chmod 0400" >&2
    exit 1
fi
chmod 755 "$c19_by2/bin"
[[ ! -e "$c19_by1/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: failed reinstall deployed launcher to stale lib1 despite chmod 0400 lib2 bin" >&2
    exit 1
}

# 30d. Same-inode chmod 000 drive_c aborts launch-beyond.sh before bridge mkdir or command execution.
chmod 000 "$c19_dc2"
c19_bridge_dir="$tmp/c19-bridge"
c19_ran="$tmp/c19-ran"
if HOME="$c19_home" STEAM_ROOT="$c19_lib1" BSB_SYSFS_USB_DIR="" \
   BSB_ET_BRIDGE_LINUX_PATH="$c19_bridge_dir/gaze.bin" \
   bash "$c19_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
   sh -c 'touch "$1"' _ "$c19_ran" "$c19_by2/bin/BeyondHID.exe" >/dev/null 2>&1; then
    chmod 755 "$c19_dc2"
    echo "FAIL: launch succeeded despite same-inode chmod 000 drive_c" >&2
    exit 1
fi
chmod 755 "$c19_dc2"
[[ ! -e "$c19_bridge_dir" && ! -e "$c19_ran" ]] || {
    echo "FAIL: launch created bridge dir or ran command on chmod 000 drive_c" >&2
    exit 1
}
HOME="$c19_home" STEAM_ROOT="$c19_lib1" \
    bash "$c19_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null

# 31. Convergence pass 20 regressions: inaccessible recorded game parent during unmanifested
#     reinstall fallback, and non-searchable drive_c / unreadable prefix parent on launch.
c20_home="$tmp/c20-home"
c20_lib1="$tmp/c20-lib1"
c20_lib2="$tmp/c20-lib2"
c20_by1="$c20_lib1/steamapps/common/Bigscreen Beyond Driver"
c20_by2="$c20_lib2/steamapps/common/Bigscreen Beyond Driver"
c20_sv1="$c20_lib1/steamapps/common/SteamVR"
c20_compat2="$c20_lib2/steamapps/compatdata/2467050"
c20_pfx2="$c20_compat2/pfx"
c20_dc1="$c20_lib1/steamapps/compatdata/2467050/pfx/drive_c"
c20_dc2="$c20_pfx2/drive_c"
mkdir -p "$c20_home/.config/openvr" \
         "$c20_by1/bin" "$c20_by2/bin" "$c20_sv1/bin/linux64" \
         "$c20_dc1/windows" "$c20_dc2/windows"
touch "$c20_by1/bin/BeyondHID.exe" "$c20_by2/bin/BeyondHID.exe" "$c20_sv1/bin/linux64/vrserver"
printf '{"steamvr_path":"C:\\\\original"}\n' > "$c20_by1/bin/beyond_settings.json"
printf '{"steamvr_path":"C:\\\\original"}\n' > "$c20_by2/bin/beyond_settings.json"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' \
    > "$c20_home/.config/openvr/openvrpaths.vrpath"
cat > "$c20_lib1/steamapps/libraryfolders.vdf" <<VDF
"libraryfolders"
{
	"0"
	{
		"path"		"$c20_lib1"
	}
	"1"
	{
		"path"		"$c20_lib2"
	}
}
VDF
touch "$c20_lib2/steamapps/appmanifest_2467050.acf"
HOME="$c20_home" STEAM_ROOT="$c20_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null

# 31a. Modes 000, 400, 600 on recorded lib2 steamapps/common refuse unmanifested fallback;
#      intact unmanifested lib2 (search-only 0100 or 0755 parent) stays on lib2.
rm -f "$c20_lib2/steamapps/appmanifest_2467050.acf"
for c20_mode in 000 400 600; do
    chmod "$c20_mode" "$c20_lib2/steamapps/common"
    if HOME="$c20_home" STEAM_ROOT="$c20_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
        chmod 755 "$c20_lib2/steamapps/common"
        echo "FAIL: reinstall switched to stale lib1 when lib2/steamapps/common was mode $c20_mode" >&2
        exit 1
    fi
    chmod 755 "$c20_lib2/steamapps/common"
    [[ ! -e "$c20_by1/bin/bsb_launcher.exe" ]] || {
        echo "FAIL: failed reinstall deployed launcher to stale lib1 on mode $c20_mode common" >&2
        exit 1
    }
    python3 -I -B - "$c20_home/.local/share/beyond-eyetracking/.bsb-eyetracking-scripts" \
        "$c20_home/.config/openvr/openvrpaths.vrpath" "$c20_by2" <<'PY'
import json, os, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
reg = json.load(open(sys.argv[2], encoding="utf-8"))
want = os.path.realpath(sys.argv[3])
assert os.path.realpath(m["beyond"]) == want, f"marker beyond altered: {m}"
assert reg.get("external_drivers") == [os.path.join(want, "bin/eyetracking/ETDriver")], f"registry altered: {reg}"
PY
done
chmod 100 "$c20_lib2/steamapps/common"
if ! HOME="$c20_home" STEAM_ROOT="$c20_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    chmod 755 "$c20_lib2/steamapps/common"
    echo "FAIL: reinstall refused intact recorded lib2 behind search-only steamapps/common" >&2
    exit 1
fi
chmod 755 "$c20_lib2/steamapps/common"
# Intact 0755 unmanifested lib2 must keep lib2 selected rather than jumping to stale lib1.
HOME="$c20_home" STEAM_ROOT="$c20_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ -x "$c20_by2/bin/bsb_launcher.exe" && ! -e "$c20_by1/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: unmanifested reinstall jumped from intact lib2 to stale lib1" >&2
    exit 1
}

# 31b. Non-searchable drive_c (400/600, same-inode or replaced) and unreadable prefix parents
#      (pfx 000/400, compatdata 000/400) abort launch before bridge mkdir or command execution;
#      --repair fails closed on pfx 000; mode 500 drive_c still launches.
c20_bridge_dir="$tmp/c20-bridge"
c20_ran="$tmp/c20-ran"
for c20_case in "drive_c:400:$c20_dc2" "drive_c:600:$c20_dc2" "pfx:000:$c20_pfx2" "pfx:400:$c20_pfx2" "compat:000:$c20_compat2" "compat:400:$c20_compat2"; do
    c20_label=${c20_case%%:*}
    c20_rest=${c20_case#*:}
    c20_m=${c20_rest%%:*}
    c20_target=${c20_rest#*:}
    chmod "$c20_m" "$c20_target"
    if HOME="$c20_home" STEAM_ROOT="$c20_lib1" BSB_SYSFS_USB_DIR="" \
       BSB_ET_BRIDGE_LINUX_PATH="$c20_bridge_dir/gaze.bin" \
       bash "$c20_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
       sh -c 'touch "$1"' _ "$c20_ran" "$c20_by2/bin/BeyondHID.exe" >/dev/null 2>&1; then
        chmod 755 "$c20_target"
        echo "FAIL: launch succeeded despite $c20_label mode $c20_m" >&2
        exit 1
    fi
    chmod 755 "$c20_target"
    [[ ! -e "$c20_bridge_dir" && ! -e "$c20_ran" ]] || {
        echo "FAIL: launch created bridge dir or ran command on $c20_label mode $c20_m" >&2
        exit 1
    }
done
# Replaced non-empty drive_c at mode 400 must also abort launch.
mv "$c20_dc2" "${c20_dc2}.orig"
mkdir -p "$c20_dc2/windows"
chmod 400 "$c20_dc2"
if HOME="$c20_home" STEAM_ROOT="$c20_lib1" BSB_SYSFS_USB_DIR="" \
   BSB_ET_BRIDGE_LINUX_PATH="$c20_bridge_dir/gaze.bin" \
   bash "$c20_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
   sh -c 'touch "$1"' _ "$c20_ran" "$c20_by2/bin/BeyondHID.exe" >/dev/null 2>&1; then
    chmod 755 "$c20_dc2"
    echo "FAIL: launch succeeded despite replaced non-empty drive_c mode 400" >&2
    exit 1
fi
chmod 755 "$c20_dc2"
rm -rf "$c20_dc2"
mv "${c20_dc2}.orig" "$c20_dc2"
[[ ! -e "$c20_bridge_dir" && ! -e "$c20_ran" ]] || {
    echo "FAIL: launch created bridge dir or ran command on replaced mode 400 drive_c" >&2
    exit 1
}
# Direct install.sh --repair must fail closed when pfx is chmod 000.
chmod 000 "$c20_pfx2"
if HOME="$c20_home" STEAM_ROOT="$c20_lib1" BEYOND_DIR="$c20_by2" STEAM_COMPAT_DATA_PATH="$c20_compat2" \
   bash "$c20_home/.local/share/beyond-eyetracking/install.sh" --repair >/dev/null 2>&1; then
    chmod 755 "$c20_pfx2"
    echo "FAIL: install.sh --repair succeeded despite chmod 000 pfx" >&2
    exit 1
fi
chmod 755 "$c20_pfx2"
# Mode 500 drive_c with healthy shadow must still launch cleanly.
chmod 500 "$c20_dc2"
HOME="$c20_home" STEAM_ROOT="$c20_lib1" BSB_SYSFS_USB_DIR="" \
    BSB_ET_BRIDGE_LINUX_PATH="$c20_bridge_dir/gaze.bin" \
    bash "$c20_home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    sh -c 'touch "$1"' _ "$c20_ran" "$c20_by2/bin/BeyondHID.exe" >/dev/null 2>&1
chmod 755 "$c20_dc2"
[[ -f "$c20_ran" ]] || {
    echo "FAIL: launch failed on mode 500 drive_c with healthy shadow" >&2
    exit 1
}
rm -rf "$c20_bridge_dir" "$c20_ran"
# Without an appmanifest, a removed recorded lib2 game is never replaced by the lib1 copy; when lib2
# is offline, an explicit BEYOND_DIR switches and keeps lib2 tracked so uninstall cleans both once
# lib2 returns.
mv "$c20_by2" "${c20_by2}.moved"
if HOME="$c20_home" STEAM_ROOT="$c20_lib1" bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    echo "FAIL: reinstall replaced removed recorded lib2 game with unmanifested lib1 copy" >&2
    exit 1
fi
[[ ! -e "$c20_by1/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: refused reinstall deployed launcher to unmanifested lib1" >&2
    exit 1
}
mv "${c20_by2}.moved" "$c20_by2"
mv "$c20_lib2/steamapps/common" "$c20_lib2/steamapps/common.off"
HOME="$c20_home" STEAM_ROOT="$c20_lib1" BEYOND_DIR="$c20_by1" bash "$tmp/repo/scripts/install.sh" >/dev/null
mv "$c20_lib2/steamapps/common.off" "$c20_lib2/steamapps/common"
HOME="$c20_home" STEAM_ROOT="$c20_lib1" \
    bash "$c20_home/.local/share/beyond-eyetracking/uninstall.sh" >/dev/null
[[ ! -e "$c20_by1/bin/bsb_launcher.exe" && ! -e "$c20_by2/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: uninstall left a launcher in the current or superseded game location" >&2
    exit 1
}

# 32. Convergence pass 21 regressions: without an appmanifest, reinstall keeps only the recorded
#     game (aliased libraries, hidden library path, replaced steamapps/common, dangling BeyondHID.exe),
#     and uninstall cleans the recorded game instead of another library's copy, including a game
#     location superseded by a Steam reinstall elsewhere (with or without a launch in between).
c21_new() {
    c21=$tmp/c21-$1
    c21_home=$c21/home
    c21_a=$c21/libA
    c21_b=$c21/libB
    c21_ga="$c21_a/steamapps/common/Bigscreen Beyond Driver"
    c21_gb="$c21_b/steamapps/common/Bigscreen Beyond Driver"
    c21_pa=$c21_a/steamapps/compatdata/2467050/pfx/drive_c
    c21_pb=$c21_b/steamapps/compatdata/2467050/pfx/drive_c
    c21_inst=$c21_home/.local/share/beyond-eyetracking
    mkdir -p "$c21_home/.config/openvr" "$c21_ga/bin" "$c21_gb/bin" \
             "$c21_a/steamapps/common/SteamVR/bin/linux64" "$c21_pa/windows" "$c21_pb/windows"
    touch "$c21_ga/bin/BeyondHID.exe" "$c21_gb/bin/BeyondHID.exe" \
          "$c21_a/steamapps/common/SteamVR/bin/linux64/vrserver" \
          "$c21_b/steamapps/appmanifest_2467050.acf"
    printf '{"steamvr_path":"C:\\\\original"}\n' > "$c21_ga/bin/beyond_settings.json"
    printf '{"steamvr_path":"C:\\\\original"}\n' > "$c21_gb/bin/beyond_settings.json"
    printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' \
        > "$c21_home/.config/openvr/openvrpaths.vrpath"
    printf '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n\t"1"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n}\n' \
        "$c21_a" "$c21_b" > "$c21_a/steamapps/libraryfolders.vdf"
}
c21_install() {
    HOME="$c21_home" STEAM_ROOT="$c21_a" bash "$tmp/repo/scripts/install.sh"
}
c21_uninstall() {
    HOME="$c21_home" STEAM_ROOT="$c21_a" bash "$c21_inst/uninstall.sh"
}
c21_settings_reverted() {
    python3 -I -B - "$1/bin/beyond_settings.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["steamvr_path"] == "C:\\original", f"settings not reverted: {d}"
PY
}

# 32a. Libraries A and B alias one game but own separate prefixes; reinstall keeps B's prefix.
c21_new alias
mv "$c21_gb" "$c21/game"
ln -s "$c21/game" "$c21_gb"
rm -rf "$c21_ga"
ln -s "$c21/game" "$c21_ga"
c21_install >/dev/null
rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
c21_install >/dev/null
[[ -d "$c21_pb/bsb-steamvr" && ! -e "$c21_pa/bsb-steamvr" ]] || {
    echo "FAIL: unmanifested reinstall moved aliased game from libB's prefix to libA's" >&2
    exit 1
}

# 32b. B's game is a symlink to an intact external dir, but B's steamapps/common is unreadable.
c21_new hidden
mv "$c21_gb" "$c21/game"
ln -s "$c21/game" "$c21_gb"
c21_install >/dev/null
rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
chmod 000 "$c21_b/steamapps/common"
if c21_install >/dev/null 2>&1; then
    chmod 755 "$c21_b/steamapps/common"
    echo "FAIL: reinstall switched to libA while libB's game path was inaccessible" >&2
    exit 1
fi
chmod 755 "$c21_b/steamapps/common"
[[ ! -e "$c21_ga/bin/bsb_launcher.exe" && -d "$c21_pb/bsb-steamvr" ]] || {
    echo "FAIL: refused reinstall deployed to libA or removed libB's shadow" >&2
    exit 1
}

# 32c/32d. Replaced (empty) steamapps/common or a regular file at B's recorded game path:
#          reinstall and ordinary uninstall refuse without touching A's copy or the retry marker.
for c21_case in common root; do
    c21_new "$c21_case"
    c21_install >/dev/null
    rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
    if [[ $c21_case == common ]]; then
        mv "$c21_b/steamapps/common" "$c21/common.off"
        mkdir "$c21_b/steamapps/common"
    else
        mv "$c21_gb" "$c21/game.off"
        touch "$c21_gb"
    fi
    printf 'unrelated copy\n' > "$c21_ga/bin/bsb_launcher.exe"
    if c21_install >/dev/null 2>&1; then
        echo "FAIL: reinstall adopted libA after $c21_case obstruction of recorded libB game" >&2
        exit 1
    fi
    if c21_uninstall >/dev/null 2>&1; then
        echo "FAIL: ordinary uninstall succeeded after $c21_case obstruction of recorded libB game" >&2
        exit 1
    fi
    [[ $(cat "$c21_ga/bin/bsb_launcher.exe") == "unrelated copy" && \
       -f "$c21_inst/.bsb-eyetracking-scripts" && -d "$c21_pb/bsb-steamvr" ]] || {
        echo "FAIL: $c21_case obstruction touched libA, the retry marker, or libB's shadow" >&2
        exit 1
    }
done

# 32e/32f. B's BeyondHID.exe is a dangling symlink, or Steam removed it but left our files:
#          reinstall refuses, and uninstall cleans B while leaving A's copy alone.
for c21_case in exe leftover; do
    c21_new "$c21_case"
    if [[ $c21_case == exe ]]; then
        mkdir "$c21/volume"
        mv "$c21_gb/bin/BeyondHID.exe" "$c21/volume/"
        ln -s "$c21/volume/BeyondHID.exe" "$c21_gb/bin/BeyondHID.exe"
    fi
    c21_install >/dev/null
    rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
    if [[ $c21_case == exe ]]; then
        mv "$c21/volume" "$c21/volume.off"
    else
        rm -f "$c21_gb/bin/BeyondHID.exe"
    fi
    printf 'unrelated copy\n' > "$c21_ga/bin/bsb_launcher.exe"
    if c21_install >/dev/null 2>&1; then
        echo "FAIL: reinstall adopted libA when recorded libB BeyondHID.exe was missing ($c21_case)" >&2
        exit 1
    fi
    c21_uninstall >/dev/null
    [[ $(cat "$c21_ga/bin/bsb_launcher.exe") == "unrelated copy" && \
       ! -e "$c21_gb/bin/bsb_launcher.exe" && ! -e "$c21_gb/bin/eyetracking/ETClient/et_bridge.exe" && \
       ! -e "$c21_inst" ]] || {
        echo "FAIL: uninstall did not clean recorded libB or touched libA ($c21_case)" >&2
        exit 1
    }
    c21_settings_reverted "$c21_gb"
done

# 32g/32h. Steam reinstalls the game into A (manifest + exe) while B keeps our files; uninstall
#          cleans B both directly and after a launch-time repair has re-recorded the game in A.
for c21_case in moved relaunched; do
    c21_new "$c21_case"
    c21_install >/dev/null
    rm -f "$c21_b/steamapps/appmanifest_2467050.acf" "$c21_gb/bin/BeyondHID.exe"
    touch "$c21_a/steamapps/appmanifest_2467050.acf"
    if [[ $c21_case == relaunched ]]; then
        HOME="$c21_home" STEAM_ROOT="$c21_a" BSB_SYSFS_USB_DIR="" \
            bash "$c21_inst/launch-beyond.sh" true "$c21_ga/bin/BeyondHID.exe" >/dev/null 2>&1
        python3 -I -B - "$c21_inst/.bsb-eyetracking-scripts" "$c21_ga" "$c21_gb" <<'PY'
import json, os, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
assert m["beyond"] == os.path.realpath(sys.argv[2]), f"repair did not record libA: {m}"
stale = m.get("stale_beyond") or []
assert [e["path"] for e in stale] == [os.path.realpath(sys.argv[3])], f"superseded libB not recorded: {m}"
assert all(len(e.get("parent_id") or []) == 2 for e in stale), f"superseded libB lacks parent identity: {m}"
PY
    fi
    c21_uninstall >/dev/null
    [[ ! -e "$c21_gb/bin/bsb_launcher.exe" && ! -e "$c21_ga/bin/bsb_launcher.exe" && ! -e "$c21_inst" ]] || {
        echo "FAIL: uninstall left our files in superseded libB or current libA ($c21_case)" >&2
        exit 1
    }
    c21_settings_reverted "$c21_gb"
done

# 33. Convergence pass 22 regressions: replaced library folders behind recorded current or superseded
#     games, aliased game and prefix, untrusted marker, deferred registry sync during repair,
#     unsearchable superseded bin (+ --force), canonical external launch path, and a symlinked
#     BeyondHID.exe with sibling launcher self-repair.
c22_launch() {
    HOME="$c21_home" STEAM_ROOT="$c21_a" BSB_SYSFS_USB_DIR="" bash "$c21_inst/launch-beyond.sh" true "$1"
}
c22_unrelated_kept() {
    [[ $(cat "$c21_gb/bin/bsb_launcher.exe") == "separate" && -f "$c21_inst/.bsb-eyetracking-scripts" ]] || {
        echo "FAIL: $1 touched the replacement library's launcher or dropped the retry marker" >&2
        exit 1
    }
}

# 33a. The recorded current game's library folder is replaced by a populated copy: reinstall and
#      ordinary uninstall refuse without touching the replacement.
c21_new p22-current
c21_install >/dev/null
rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
mv "$c21_b/steamapps/common" "$c21/common.off"
mkdir -p "$c21_gb/bin"
touch "$c21_gb/bin/BeyondHID.exe"
printf 'separate\n' > "$c21_gb/bin/bsb_launcher.exe"
if c21_install >/dev/null 2>&1; then
    echo "FAIL: reinstall accepted a replaced library folder behind the recorded game" >&2
    exit 1
fi
c22_unrelated_kept "reinstall over a replaced current library"
if c21_uninstall >/dev/null 2>&1; then
    echo "FAIL: uninstall accepted a replaced library folder behind the recorded game" >&2
    exit 1
fi
c22_unrelated_kept "uninstall over a replaced current library"

# 33b. A superseded game's library folder is replaced (populated or empty): uninstall refuses.
for c22_fill in populated empty; do
    c21_new "p22-stale-$c22_fill"
    c21_install >/dev/null
    mv "$c21_b/steamapps/appmanifest_2467050.acf" "$c21_a/steamapps/"
    c21_install >/dev/null
    mv "$c21_b/steamapps/common" "$c21/common.off"
    mkdir -p "$c21_b/steamapps/common"
    if [[ $c22_fill == populated ]]; then
        mkdir -p "$c21_gb/bin"
        printf 'separate\n' > "$c21_gb/bin/bsb_launcher.exe"
    fi
    if c21_uninstall >/dev/null 2>&1; then
        echo "FAIL: uninstall accepted a replaced ($c22_fill) library folder behind a superseded game" >&2
        exit 1
    fi
    [[ -f "$c21_inst/.bsb-eyetracking-scripts" && -f "$c21/common.off/Bigscreen Beyond Driver/bin/bsb_launcher.exe" ]] || {
        echo "FAIL: refused uninstall dropped the retry marker or the superseded deployment ($c22_fill)" >&2
        exit 1
    }
    if [[ $c22_fill == populated ]]; then
        c22_unrelated_kept "uninstall over a replaced superseded library"
    fi
done

# 33c. Game and prefix are both aliased across libraries: reinstall keeps the recorded logical prefix,
#      even after libA's alias becomes an independent prefix.
c21_new p22-alias
mv "$c21_gb" "$c21/game"
rm -rf "$c21_ga"
ln -s "$c21/game" "$c21_ga"
ln -s "$c21/game" "$c21_gb"
mv "$c21_b/steamapps/compatdata/2467050" "$c21/shared"
rm -rf "$c21_a/steamapps/compatdata/2467050"
ln -s "$c21/shared" "$c21_a/steamapps/compatdata/2467050"
ln -s "$c21/shared" "$c21_b/steamapps/compatdata/2467050"
c21_install >/dev/null
rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
c21_install >/dev/null
rm -f "$c21_a/steamapps/compatdata/2467050"
mkdir -p "$c21_pa/windows"
c21_install >/dev/null
python3 -I -B - "$c21_inst/.bsb-eyetracking-scripts" "$c21_b/steamapps/compatdata/2467050" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
assert m["compat_data"] == sys.argv[2], f"aliased reinstall changed the recorded logical prefix: {m}"
PY
[[ -d "$c21/shared/pfx/drive_c/bsb-steamvr" && ! -e "$c21_pa/bsb-steamvr" ]] || {
    echo "FAIL: aliased reinstall moved the shadow out of the recorded shared prefix" >&2
    exit 1
}

# 33d. A present but untrusted install marker (group-writable directory or file) blocks the
#      unmanifested library scan instead of deploying to another library.
for c22_target in dir file; do
    c21_new "p22-weak-$c22_target"
    c21_install >/dev/null
    rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
    if [[ $c22_target == dir ]]; then
        chmod 775 "$c21_inst"
    else
        chmod 664 "$c21_inst/.bsb-eyetracking-scripts"
    fi
    if c21_install >/dev/null 2>&1; then
        echo "FAIL: reinstall scanned libraries past an untrusted install marker ($c22_target)" >&2
        exit 1
    fi
    chmod 755 "$c21_inst"
    chmod 644 "$c21_inst/.bsb-eyetracking-scripts"
    [[ ! -e "$c21_ga/bin/bsb_launcher.exe" ]] || {
        echo "FAIL: reinstall deployed to libA past an untrusted install marker ($c22_target)" >&2
        exit 1
    }
done

# 33e. Launch-time repair into libA while the OpenVR registry directory is unavailable keeps the
#      marker on libB but records libA as pending, so a later uninstall still cleans libA.
c21_new p22-pending
c21_install >/dev/null
mv "$c21_b/steamapps/appmanifest_2467050.acf" "$c21_a/steamapps/"
mv "$c21_home/.config/openvr" "$c21/openvr.off"
c22_launch "$c21_ga/bin/BeyondHID.exe" >/dev/null 2>&1 || true
mv "$c21/openvr.off" "$c21_home/.config/openvr"
[[ -x "$c21_ga/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: expected deferred-registry repair to deploy into libA" >&2
    exit 1
}
mv "$c21_a/steamapps/appmanifest_2467050.acf" "$c21_b/steamapps/"
c21_uninstall >/dev/null
[[ ! -e "$c21_ga/bin/bsb_launcher.exe" && ! -e "$c21_gb/bin/bsb_launcher.exe" && ! -e "$c21_inst" ]] || {
    echo "FAIL: uninstall forgot libA deployed by a repair with deferred registry sync" >&2
    exit 1
}

# 33f. An unsearchable superseded bin refuses ordinary uninstall before touching the current game,
#      and --force completes while skipping it.
c21_new p22-force
c21_install >/dev/null
mv "$c21_b/steamapps/appmanifest_2467050.acf" "$c21_a/steamapps/"
c21_install >/dev/null
chmod 000 "$c21_gb/bin"
if c21_uninstall >/dev/null 2>&1; then
    chmod 755 "$c21_gb/bin"
    echo "FAIL: uninstall accepted an unsearchable superseded game bin" >&2
    exit 1
fi
[[ -x "$c21_ga/bin/bsb_launcher.exe" && -f "$c21_inst/.bsb-eyetracking-scripts" ]] || {
    chmod 755 "$c21_gb/bin"
    echo "FAIL: refused uninstall partially dismantled the current game or dropped the marker" >&2
    exit 1
}
if ! HOME="$c21_home" STEAM_ROOT="$c21_a" bash "$c21_inst/uninstall.sh" --force >/dev/null 2>&1; then
    chmod 755 "$c21_gb/bin"
    echo "FAIL: uninstall --force did not complete past an unsearchable superseded game bin" >&2
    exit 1
fi
chmod 755 "$c21_gb/bin"
[[ ! -e "$c21_ga/bin/bsb_launcher.exe" && ! -e "$c21_inst" ]] || {
    echo "FAIL: uninstall --force left the current game or the install directory behind" >&2
    exit 1
}

# 33g. Launching through the canonical external game path keeps libB's recorded prefix.
c21_new p22-external
mv "$c21_gb" "$c21/game"
rm -rf "$c21_ga"
ln -s "$c21/game" "$c21_ga"
ln -s "$c21/game" "$c21_gb"
c21_install >/dev/null
rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
c22_launch "$c21/game/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -d "$c21_pb/bsb-steamvr" && ! -e "$c21_pa/bsb-steamvr" ]] || {
    echo "FAIL: launch through the canonical game path re-homed libB's prefix to libA" >&2
    exit 1
}

# 33h. A symlinked BeyondHID.exe still finds and self-repairs its sibling bsb_launcher.exe.
c21_new p22-exe-link
mkdir "$c21/volume"
mv "$c21_gb/bin/BeyondHID.exe" "$c21/volume/"
ln -s "$c21/volume/BeyondHID.exe" "$c21_gb/bin/BeyondHID.exe"
c21_install >/dev/null
rm -f "$c21_gb/bin/bsb_launcher.exe"
if ! c22_launch "$c21_gb/bin/BeyondHID.exe" >/dev/null 2>&1; then
    echo "FAIL: launch through a symlinked BeyondHID.exe failed sibling launcher self-repair" >&2
    exit 1
fi
[[ -x "$c21_gb/bin/bsb_launcher.exe" && ! -e "$c21/bin" ]] || {
    echo "FAIL: symlinked BeyondHID.exe repair did not restore the sibling launcher" >&2
    exit 1
}

# 34. Convergence pass 23 regressions: an appmanifest reselecting a superseded game on a replaced
#     library, several copies after a genuine unmanifested move, an empty superseded bin, a marker
#     missing its game path, a regular file obstructing the recorded drive_c, and a canonical launch
#     path inside an unconfigured external steamapps/common.
c23_switch_to_a() {
    mv "$c21_b/steamapps/appmanifest_2467050.acf" "$c21_a/steamapps/"
    c21_install >/dev/null
}
c23_refused() {
    if c21_uninstall >/dev/null 2>&1; then
        echo "FAIL: uninstall succeeded despite $1" >&2
        exit 1
    fi
    [[ -f "$c21_inst/.bsb-eyetracking-scripts" ]] || {
        echo "FAIL: refused uninstall dropped the retry marker ($1)" >&2
        exit 1
    }
}

# 34a. The manifest returns to libB, whose library folder was replaced after libB was superseded.
c21_new p23-reselect
c21_install >/dev/null
c23_switch_to_a
mv "$c21_b/steamapps/common" "$c21/common.off"
mkdir -p "$c21_gb/bin"
touch "$c21_gb/bin/BeyondHID.exe"
printf 'separate\n' > "$c21_gb/bin/bsb_launcher.exe"
mv "$c21_a/steamapps/appmanifest_2467050.acf" "$c21_b/steamapps/"
c23_refused "a manifest reselecting a superseded game on a replaced library"
[[ $(cat "$c21_gb/bin/bsb_launcher.exe") == "separate" && \
   -x "$c21/common.off/Bigscreen Beyond Driver/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: uninstall touched the replacement launcher or the original deployment" >&2
    exit 1
}

# 34b. libB genuinely moved to libC without a manifest while libA holds another copy: ambiguous.
c21_new p23-ambiguous
c21_install >/dev/null
c23_c="$c21/libC"
mkdir -p "$c23_c/steamapps/common" "$c23_c/steamapps/compatdata"
printf '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n\t"1"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n\t"2"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n}\n' \
    "$c21_a" "$c21_b" "$c23_c" > "$c21_a/steamapps/libraryfolders.vdf"
rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
mv "$c21_gb" "$c23_c/steamapps/common/"
mv "$c21_b/steamapps/compatdata/2467050" "$c23_c/steamapps/compatdata/"
printf 'independent\n' > "$c21_ga/bin/bsb_launcher.exe"
c23_refused "several unmanifested copies after a genuine move"
[[ $(cat "$c21_ga/bin/bsb_launcher.exe") == "independent" && \
   -x "$c23_c/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: ambiguous uninstall touched libA's copy or the moved libC deployment" >&2
    exit 1
}

# 34c. A superseded game's bin replaced by an empty directory (empty mountpoint).
c21_new p23-empty-bin
c21_install >/dev/null
c23_switch_to_a
mv "$c21_gb/bin" "$c21/bin.off"
mkdir "$c21_gb/bin"
c23_refused "an empty superseded game bin"

# 34d. A trusted marker that lacks its game path does not authorize the unmanifested library scan.
c21_new p23-no-beyond
c21_install >/dev/null
rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
python3 -I -B - "$c21_inst/.bsb-eyetracking-scripts" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
del m["beyond"]
json.dump(m, open(sys.argv[1], "w", encoding="utf-8"))
PY
if c21_install >/dev/null 2>&1; then
    echo "FAIL: reinstall scanned libraries with a marker that lacks its game path" >&2
    exit 1
fi
[[ ! -e "$c21_ga/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: reinstall deployed to libA with a marker that lacks its game path" >&2
    exit 1
}

# 34e. A regular file obstructing the recorded drive_c refuses ordinary uninstall.
c21_new p23-drive-c
c21_install >/dev/null
mv "$c21_pb" "$c21/drive_c.off"
touch "$c21_pb"
c23_refused "a regular file obstructing the recorded drive_c"
[[ -f "$c21/drive_c.off/bsb-steamvr/.bsb-eyetracking-shadow" ]] || {
    echo "FAIL: obstructed drive_c lost the original shadow" >&2
    exit 1
}

# 34f. A canonical launch path inside an unconfigured external steamapps/common keeps libB's prefix.
c21_new p23-archive
c23_e="$c21/archive/steamapps"
mkdir -p "$c23_e/common" "$c23_e/compatdata/2467050/pfx/drive_c/windows"
mv "$c21_gb" "$c23_e/common/Archived Utility"
ln -s "$c23_e/common/Archived Utility" "$c21_gb"
c21_install >/dev/null
rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
c22_launch "$c23_e/common/Archived Utility/bin/BeyondHID.exe" >/dev/null 2>&1
[[ -d "$c21_pb/bsb-steamvr" && ! -e "$c23_e/compatdata/2467050/pfx/drive_c/bsb-steamvr" ]] || {
    echo "FAIL: canonical external launch path re-homed libB's prefix to an unconfigured library" >&2
    exit 1
}

# 35. Convergence pass 24 regressions: an unsearchable subfolder in a superseded game refuses
#     before any edit, a regular file at the old drive_c during a library switch keeps the old
#     prefix recorded, and the --force contract for a manifest-selected game on a replaced
#     (for example cloned) library: ordinary uninstall refuses, --force cleans the selected game.
c24_registry_has() {
    python3 -I -B - "$c21_home/.config/openvr/openvrpaths.vrpath" "$1" <<'PY'
import json, os, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
want = os.path.realpath(os.path.join(sys.argv[2], "bin/eyetracking/ETDriver"))
assert want in [os.path.realpath(x) for x in d.get("external_drivers") or []], f"driver not registered: {d}"
PY
}

# 35a. Unsearchable ETClient in superseded libB: ordinary uninstall refuses before touching libA.
c21_new p24-subdir
c21_install >/dev/null
c23_switch_to_a
chmod 000 "$c21_gb/bin/eyetracking/ETClient"
if c21_uninstall >/dev/null 2>&1; then
    chmod 755 "$c21_gb/bin/eyetracking/ETClient"
    echo "FAIL: uninstall accepted an unsearchable subfolder in a superseded game" >&2
    exit 1
fi
chmod 755 "$c21_gb/bin/eyetracking/ETClient"
[[ -x "$c21_ga/bin/bsb_launcher.exe" && -f "$c21_inst/.bsb-eyetracking-scripts" ]] || {
    echo "FAIL: refused uninstall removed libA's launcher or the retry marker" >&2
    exit 1
}
c24_registry_has "$c21_ga"
c21_uninstall >/dev/null

# 35b. A regular file at libB's drive_c during the switch to libA keeps libB's prefix recorded.
c21_new p24-old-dc
c21_install >/dev/null
mv "$c21_pb" "$c21/drive_c.off"
touch "$c21_pb"
c23_switch_to_a
rm -f "$c21_pb"
mv "$c21/drive_c.off" "$c21_pb"
c21_uninstall >/dev/null
[[ ! -e "$c21_pb/bsb-steamvr" && ! -e "$c21_inst" ]] || {
    echo "FAIL: switch past an obstructed old drive_c forgot libB's shadow" >&2
    exit 1
}

# 35c. With the manifest back on a cloned libB library, ordinary uninstall refuses; --force cleans the
#      manifest-selected clone and libA but leaves the original folder that was moved aside alone.
c21_new p24-force-copy
c21_install >/dev/null
c23_switch_to_a
mv "$c21_b/steamapps/common" "$c21_b/steamapps/common.off"
cp -a "$c21_b/steamapps/common.off" "$c21_b/steamapps/common"
mv "$c21_a/steamapps/appmanifest_2467050.acf" "$c21_b/steamapps/"
c23_refused "a manifest-selected game on a cloned library"
HOME="$c21_home" STEAM_ROOT="$c21_a" bash "$c21_inst/uninstall.sh" --force >/dev/null 2>&1
[[ ! -e "$c21_gb/bin/bsb_launcher.exe" && ! -e "$c21_ga/bin/bsb_launcher.exe" && ! -e "$c21_inst" && \
   -x "$c21_b/steamapps/common.off/Bigscreen Beyond Driver/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: --force did not clean the manifest-selected clone and libA, or touched the moved-aside original" >&2
    exit 1
}
c21_settings_reverted "$c21_gb"

# 36. Convergence pass 25 regressions: an unsearchable library while counting unmanifested copies,
#     an explicit canonical BEYOND_DIR keeping the recorded prefix, symlinked managed game subfolders,
#     a non-empty replacement drive_c, and settings or registry preflight failures before any edit.
c25_intact() {
    [[ -x "$c21_gb/bin/bsb_launcher.exe" && -f "$c21_inst/.bsb-eyetracking-scripts" ]] || {
        echo "FAIL: refused uninstall removed libB's launcher or the retry marker ($1)" >&2
        exit 1
    }
    c24_registry_has "$c21_gb"
    python3 -I -B - "$c21_gb/bin/beyond_settings.json" "$1" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["steamvr_path"] == "C:\\bsb-steamvr", f"refused uninstall reverted settings ({sys.argv[2]}): {d}"
PY
}

# 36a. The moved game sits behind an unsearchable library folder: counting copies refuses.
c21_new p25-count
c25_c="$c21/libC"
mkdir -p "$c25_c/steamapps/common"
printf '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n\t"1"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n\t"2"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n}\n' \
    "$c21_a" "$c21_b" "$c25_c" > "$c21_a/steamapps/libraryfolders.vdf"
c21_install >/dev/null
rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
mv "$c21_gb" "$c25_c/steamapps/common/"
printf 'independent\n' > "$c21_ga/bin/bsb_launcher.exe"
chmod 000 "$c25_c/steamapps/common"
if c21_uninstall >/dev/null 2>&1; then
    chmod 755 "$c25_c/steamapps/common"
    echo "FAIL: uninstall counted copies past an unsearchable library folder" >&2
    exit 1
fi
chmod 755 "$c25_c/steamapps/common"
[[ $(cat "$c21_ga/bin/bsb_launcher.exe") == "independent" && -f "$c21_inst/.bsb-eyetracking-scripts" ]] || {
    echo "FAIL: refused uninstall touched libA's copy or dropped the retry marker" >&2
    exit 1
}

# 36b. An explicit canonical BEYOND_DIR for libB's aliased game keeps libB's prefix.
c21_new p25-explicit
mv "$c21_gb" "$c21/game"
ln -s "$c21/game" "$c21_gb"
c21_install >/dev/null
rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
HOME="$c21_home" STEAM_ROOT="$c21_a" BEYOND_DIR="$c21/game" bash "$tmp/repo/scripts/install.sh" >/dev/null
[[ -d "$c21_pb/bsb-steamvr" && ! -e "$c21_pa/bsb-steamvr" ]] || {
    echo "FAIL: explicit canonical BEYOND_DIR moved libB's prefix to libA" >&2
    exit 1
}

# 36c. Symlinked managed subfolders are refused by install, and an installed layout whose ETClient
#      became a symlink to an offline folder refuses ordinary uninstall.
for c25_sub in ETClient ETDriver; do
    c21_new "p25-link-$c25_sub"
    mkdir -p "$c21_gb/bin/eyetracking" "$c21/online-$c25_sub"
    ln -s "$c21/online-$c25_sub" "$c21_gb/bin/eyetracking/$c25_sub"
    if c21_install >/dev/null 2>&1; then
        echo "FAIL: install accepted a symlinked $c25_sub game subfolder" >&2
        exit 1
    fi
done
c21_new p25-link-late
c21_install >/dev/null
mv "$c21_gb/bin/eyetracking/ETClient" "$c21/online"
ln -s "$c21/online" "$c21_gb/bin/eyetracking/ETClient"
mv "$c21/online" "$c21/offline"
c23_refused "a managed subfolder symlinked to an offline folder"

# 36d. A non-empty replacement drive_c without our shadow refuses ordinary uninstall.
c21_new p25-dc-replaced
c21_install >/dev/null
mv "$c21_pb" "$c21/drive_c.off"
mkdir -p "$c21_pb/windows"
c23_refused "a non-empty replacement drive_c"
[[ -x "$c21/drive_c.off/bsb-steamvr/bin/win64/vrpathreg.exe" ]] || {
    echo "FAIL: replacement drive_c refusal lost the original shadow" >&2
    exit 1
}

# 36e. An unreadable settings backup or a replaced registry directory refuses before any edit.
for c25_case in backup registry; do
    c21_new "p25-pre-$c25_case"
    c21_install >/dev/null
    c25_vrp_dir="$c21_home/.config/openvr"
    if [[ $c25_case == backup ]]; then
        chmod 000 "$c21_gb/bin/beyond_settings.json.bsb-et-bak"
    else
        mv "$c25_vrp_dir" "$c21/openvr.off"
        mkdir -p "$c25_vrp_dir"
        printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' > "$c25_vrp_dir/openvrpaths.vrpath"
    fi
    c25_rc=0
    c21_uninstall >/dev/null 2>&1 || c25_rc=$?
    chmod 600 "$c21_gb/bin/beyond_settings.json.bsb-et-bak"
    if [[ $c25_case == registry ]]; then
        rm -rf "$c25_vrp_dir"
        mv "$c21/openvr.off" "$c25_vrp_dir"
    fi
    if (( c25_rc == 0 )); then
        echo "FAIL: uninstall succeeded despite a $c25_case preflight failure" >&2
        exit 1
    fi
    c25_intact "$c25_case preflight"
done

# 36f. A superseded location that is already gone (Steam moved the game away) is deregistered and
#      not recorded, so later retiring that library does not block ordinary uninstall; a gone stale
#      driver left in openvrpaths.vrpath from an interrupted switch is also deregistered before pruning.
c21_new p25-gone
rm -rf "$c21_ga"
c21_install >/dev/null
mv "$c21_gb" "$c21_ga"
mv "$c21_b/steamapps/appmanifest_2467050.acf" "$c21_a/steamapps/"
c21_install >/dev/null
python3 -I -B - "$c21_inst/.bsb-eyetracking-scripts" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
assert not m.get("stale_beyond"), f"gone superseded location was recorded: {m}"
PY
python3 -I -B - "$c21_home/.config/openvr/openvrpaths.vrpath" "$c21_inst/.bsb-eyetracking-scripts" "$c21_gb" "$c21_ga" <<'PY'
import json, os, sys
vp_path, m_path, old_g, cur_g = sys.argv[1:5]
vp = json.load(open(vp_path, encoding="utf-8"))
old_drv = os.path.realpath(old_g) + "/bin/eyetracking/ETDriver"
assert old_drv not in vp["external_drivers"], f"stale driver left in openvrpaths: {vp}"
vp["external_drivers"].append(old_drv)
json.dump(vp, open(vp_path, "w", encoding="utf-8"))
m = json.load(open(m_path, encoding="utf-8"))
st = os.stat(os.path.dirname(old_g))
m["stale_beyond"] = [{"path": os.path.realpath(old_g), "parent_id": [st.st_dev, st.st_ino]}]
json.dump(m, open(m_path, "w", encoding="utf-8"))
PY
c21_install >/dev/null
python3 -I -B - "$c21_home/.config/openvr/openvrpaths.vrpath" "$c21_inst/.bsb-eyetracking-scripts" "$c21_ga" <<'PY'
import json, os, sys
vp = json.load(open(sys.argv[1], encoding="utf-8"))
m = json.load(open(sys.argv[2], encoding="utf-8"))
assert vp["external_drivers"] == [os.path.realpath(sys.argv[3]) + "/bin/eyetracking/ETDriver"], f"stale gone driver not deregistered: {vp}"
assert not m.get("stale_beyond"), f"gone stale_beyond not pruned after deregister: {m}"
PY
rm -rf "$c21_b/steamapps/common"
c21_uninstall >/dev/null
[[ ! -e "$c21_inst" && ! -e "$c21_ga/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: uninstall after retiring a library with a gone superseded location did not complete" >&2
    exit 1
}

# 36g. Following an unmanifested move refuses while another configured library is offline.
c21_new p25-offline-lib
rm -rf "$c21_ga"
c25_c="$c21/libC"
printf '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n\t"1"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n\t"2"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n}\n' \
    "$c21_a" "$c21_b" "$c25_c" > "$c21_a/steamapps/libraryfolders.vdf"
c21_install >/dev/null
rm -f "$c21_b/steamapps/appmanifest_2467050.acf"
mv "$c21_gb" "$c21_ga"
c23_refused "an unmanifested move while another configured library is offline"
mkdir -p "$c25_c/steamapps"
c21_uninstall >/dev/null
[[ ! -e "$c21_inst" && ! -e "$c21_ga/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: uninstall did not follow the unmanifested move once every library was online" >&2
    exit 1
}

# 37. Convergence pass 26 regressions: empty mountpoint offline check during unmanifested moves,
#     dry-run writability preflight on the OpenVR registry dir, initial marker before first game
#     deployment, temporary library alias preservation and canonical registry rewrite, superseded
#     prefix identity preservation across switches, and hard-kill staging/deploy residue cleanup.

# 37a. An existing empty library mountpoint (no steamapps/) must block following an unmanifested move.
c21_new p26-empty-mnt
c26_c="$c21/libC"
mkdir -p "$c26_c/steamapps/common"
printf '"libraryfolders"\n{\n\t"0"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n\t"1"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n\t"2"\n\t{\n\t\t"path"\t\t"%s"\n\t}\n}\n' \
    "$c21_a" "$c21_b" "$c26_c" > "$c21_a/steamapps/libraryfolders.vdf"
c21_install >/dev/null
mv "$c21_gb" "$c26_c/steamapps/common/"
mv "$c21_b/steamapps/appmanifest_2467050.acf" "$c26_c/steamapps/"
mv "$c26_c" "${c26_c}.off"
mkdir "$c26_c"
printf 'independent\n' > "$c21_ga/bin/bsb_launcher.exe"
c23_refused "an unmanifested move with an empty configured library mountpoint"
[[ $(cat "$c21_ga/bin/bsb_launcher.exe") == "independent" && -f "$c21_inst/.bsb-eyetracking-scripts" ]] || {
    echo "FAIL: empty mountpoint check deleted independent copy or removed retry marker" >&2
    exit 1
}
rmdir "$c26_c"
mv "${c26_c}.off" "$c26_c"
c21_uninstall >/dev/null
[[ $(cat "$c21_ga/bin/bsb_launcher.exe") == "independent" && \
   ! -e "$c26_c/steamapps/common/Bigscreen Beyond Driver/bin/bsb_launcher.exe" && ! -e "$c21_inst" ]] || {
    echo "FAIL: uninstall after remounting libC did not clean libC or touched libA" >&2
    exit 1
}

# 37b. Mode 0555 OpenVR registry dir with a matching entry fails dry-run before reverting settings.
c21_new p26-ro-reg
c21_install >/dev/null
chmod 555 "$c21_home/.config/openvr"
if c21_uninstall >/dev/null 2>&1; then
    chmod 755 "$c21_home/.config/openvr"
    echo "FAIL: uninstall succeeded despite mode 0555 OpenVR registry dir" >&2
    exit 1
fi
chmod 755 "$c21_home/.config/openvr"
python3 -I -B - "$c21_gb/bin/beyond_settings.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["steamvr_path"] == r"C:\bsb-steamvr", f"settings reverted before unwritable registry check: {d}"
PY
[[ -x "$c21_gb/bin/bsb_launcher.exe" && -f "$c21_inst/.bsb-eyetracking-scripts" ]] || {
    echo "FAIL: unwritable registry refusal dismantled launcher or marker" >&2
    exit 1
}
c24_registry_has "$c21_gb" || {
    echo "FAIL: unwritable registry refusal modified registration" >&2
    exit 1
}
c21_uninstall >/dev/null
[[ ! -e "$c21_gb/bin/bsb_launcher.exe" && ! -e "$c21_inst" ]] || {
    echo "FAIL: retry uninstall after restoring OpenVR dir permissions did not complete" >&2
    exit 1
}

# 37c. Failed first install after deploying bsb_launcher.exe still tracks the game for later uninstall.
c21_new p26-first-fail
mkdir -p "$c21_gb/bin/eyetracking/ETClient"
chmod 555 "$c21_gb/bin/eyetracking/ETClient"
if c21_install >/dev/null 2>&1; then
    chmod 755 "$c21_gb/bin/eyetracking/ETClient"
    echo "FAIL: first install succeeded despite mode 555 ETClient" >&2
    exit 1
fi
chmod 755 "$c21_gb/bin/eyetracking/ETClient"
[[ -x "$c21_gb/bin/bsb_launcher.exe" && -f "$c21_inst/.bsb-eyetracking-scripts" ]] || {
    echo "FAIL: failed first install did not persist marker before game deployment" >&2
    exit 1
}
rm -f "$c21_gb/bin/BeyondHID.exe"
mv "$c21_b/steamapps/appmanifest_2467050.acf" "$c21_a/steamapps/"
c21_install >/dev/null
c21_uninstall >/dev/null
[[ ! -e "$c21_ga/bin/bsb_launcher.exe" && ! -e "$c21_gb/bin/bsb_launcher.exe" && ! -e "$c21_inst" ]] || {
    echo "FAIL: uninstall after failed first install + switch left launcher in libB or libA" >&2
    exit 1
}

# 37d. Temporary symlink alias of libB/steamapps/common to libA during reinstall preserves libB in
#      stale_beyond and rewrites openvrpaths.vrpath to libA's canonical path.
c21_new p26-alias
c21_install >/dev/null
mv "$c21_b/steamapps/appmanifest_2467050.acf" "$c21_a/steamapps/"
mv "$c21_b/steamapps/common" "$c21_b/steamapps/common.off"
ln -s "$c21_a/steamapps/common" "$c21_b/steamapps/common"
c21_install >/dev/null
python3 -I -B - "$c21_home/.config/openvr/openvrpaths.vrpath" "$c21_inst/.bsb-eyetracking-scripts" "$c21_ga" "$c21_gb" <<'PY'
import json, os, sys
vp = json.load(open(sys.argv[1], encoding="utf-8"))
m = json.load(open(sys.argv[2], encoding="utf-8"))
want_a = os.path.realpath(sys.argv[3]) + "/bin/eyetracking/ETDriver"
assert vp["external_drivers"] == [want_a], f"registry kept aliased libB path: {vp}"
stale_paths = [g["path"] if isinstance(g, dict) else g for g in (m.get("stale_beyond") or [])]
assert sys.argv[4] in stale_paths, f"temporarily aliased libB dropped from stale_beyond: {m}"
PY
c23_refused "uninstall while libB is still hidden by temporary alias"
rm -f "$c21_b/steamapps/common"
mv "$c21_b/steamapps/common.off" "$c21_b/steamapps/common"
c21_uninstall >/dev/null
[[ ! -e "$c21_ga/bin/bsb_launcher.exe" && ! -e "$c21_gb/bin/bsb_launcher.exe" && ! -e "$c21_inst" ]] || {
    echo "FAIL: uninstall after restoring temporarily aliased libB left launcher behind" >&2
    exit 1
}
python3 -I -B - "$c21_home/.config/openvr/openvrpaths.vrpath" <<'PY'
import json, sys
vp = json.load(open(sys.argv[1], encoding="utf-8"))
assert vp.get("external_drivers") == [], f"registry retained stale entry: {vp}"
PY

# 37e. Switching prefixes while the old drive_c is hidden by a nonempty replacement retains the old
#      prefix and its recorded identity across reinstalls and refuses uninstall until restored.
c21_new p26-replaced-dc
c21_install >/dev/null
mv "$c21_pb" "${c21_pb}.off"
mkdir -p "$c21_pb/windows"
mv "$c21_b/steamapps/appmanifest_2467050.acf" "$c21_a/steamapps/"
c21_install >/dev/null
c21_install >/dev/null
c23_refused "uninstall while superseded drive_c is hidden behind nonempty replacement"
rmdir "$c21_pb/windows" "$c21_pb"
mv "${c21_pb}.off" "$c21_pb"
c21_uninstall >/dev/null
[[ ! -e "$c21_pb/bsb-steamvr" && ! -e "$c21_pa/bsb-steamvr" && ! -e "$c21_inst" ]] || {
    echo "FAIL: uninstall after restoring superseded drive_c left shadow or install_dir behind" >&2
    exit 1
}

# 37f. Hard-killed staging and deploy residue in drive_c and game subfolders is cleaned by install,
#      repair, and uninstall, while unexpected user files inside a .bsb-steamvr.new.* dir stay intact.
c21_new p26-residue
c21_install >/dev/null
mkdir -p "$c21_pb/.bsb-steamvr.new.ab12CD/bin/win64" "$c21_pb/.bsb-steamvr.old.ef34GH" \
         "$c21_pb/.bsb-steamvr.new.user99"
ln -s "$c21_a/steamapps/common/SteamVR/bin" "$c21_pb/.bsb-steamvr.new.ab12CD/stale-link"
printf '{"version":1}\n' > "$c21_pb/.bsb-steamvr.new.ab12CD/.bsb-eyetracking-shadow"
printf 'stub\n' > "$c21_pb/.bsb-steamvr.new.ab12CD/bin/win64/vrpathreg.exe"
printf 'tmp\n' > "$c21_pb/.bsb-steamvr.new.ab12CD/bin/win64/.bsb-et-deploy.xy78ZW"
printf 'keep-me\n' > "$c21_pb/.bsb-steamvr.new.user99/notes.txt"
printf 'tmp\n' > "$c21_gb/bin/.bsb-et-deploy.aa11BB"
printf 'tmp\n' > "$c21_gb/bin/eyetracking/ETClient/.bsb-et-deploy.cc22DD"
printf 'tmp\n' > "$c21_gb/bin/eyetracking/ETDriver/bin/linux64/.bsb-et-deploy.ee33FF"
printf 'tmp\n' > "$c21_gb/bin/eyetracking/ETDriver/.driver.vrdrivermanifest.tmp.gg44HH"
HOME="$c21_home" STEAM_ROOT="$c21_a" BSB_SYSFS_USB_DIR="" \
    bash "$c21_inst/install.sh" --repair >/dev/null
[[ ! -e "$c21_pb/.bsb-steamvr.new.ab12CD" && ! -e "$c21_pb/.bsb-steamvr.old.ef34GH" && \
   ! -e "$c21_gb/bin/.bsb-et-deploy.aa11BB" && \
   ! -e "$c21_gb/bin/eyetracking/ETClient/.bsb-et-deploy.cc22DD" && \
   ! -e "$c21_gb/bin/eyetracking/ETDriver/bin/linux64/.bsb-et-deploy.ee33FF" && \
   ! -e "$c21_gb/bin/eyetracking/ETDriver/.driver.vrdrivermanifest.tmp.gg44HH" && \
   $(cat "$c21_pb/.bsb-steamvr.new.user99/notes.txt") == "keep-me" ]] || {
    echo "FAIL: repair did not clean tool staging/deploy residue or touched user file" >&2
    exit 1
}
mkdir -p "$c21_pb/.bsb-steamvr.new.zz99YY/bin/win64" "$c21_pb/.bsb-steamvr.old.yy88XX"
printf 'tmp\n' > "$c21_pb/.bsb-steamvr.new.zz99YY/bin/win64/.bsb-et-deploy.mm55NN"
printf 'tmp\n' > "$c21_gb/bin/.bsb-et-deploy.pp66QQ"
c21_uninstall >/dev/null
[[ ! -e "$c21_pb/.bsb-steamvr.new.zz99YY" && ! -e "$c21_pb/.bsb-steamvr.old.yy88XX" && \
   ! -e "$c21_gb/bin/.bsb-et-deploy.pp66QQ" && ! -e "$c21_inst" && \
   $(cat "$c21_pb/.bsb-steamvr.new.user99/notes.txt") == "keep-me" ]] || {
    echo "FAIL: uninstall did not clean tool staging/deploy residue or touched user file" >&2
    exit 1
}

# 38. Convergence pass 27 + CLI help regressions: pending prefix journaling records drive_c identity
#     and runs before shadow stage creation, and install.sh/uninstall.sh support -h/--help.

# 38a. Switching to a new prefix B that aborts after stage rename records B's drive_c identity in
#      stale_drive_c_ids so a nonempty replacement B/drive_c still blocks ordinary uninstall, and
#      aborting before stage rename still tracks B so uninstall cleans B's .bsb-steamvr.new.* stage.
c21_new p27-pending-id
c21_install >/dev/null
c27_shim="$c21/shim"
mkdir -p "$c27_shim"
cat > "$c27_shim/mv" <<'SH'
#!/bin/sh
real_mv=$(command -v -p mv)
"$real_mv" "$@"
rc=$?
case "$*" in
    *"$KILL_AFTER"*) kill -9 "$PPID"; exit 137 ;;
esac
exit "$rc"
SH
chmod 755 "$c27_shim/mv"
# shellcheck disable=SC2031
if HOME="$c21_home" STEAM_ROOT="$c21_a" STEAM_COMPAT_DATA_PATH="$c21_a/steamapps/compatdata/2467050" \
   PATH="$c27_shim:$PATH" KILL_AFTER="$c21_pa/bsb-steamvr" \
   bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    echo "FAIL: killed prefix-switch install unexpectedly succeeded" >&2
    exit 1
fi
[[ -d "$c21_pa/bsb-steamvr" ]] || {
    echo "FAIL: test setup did not reach post-rename kill on prefix A" >&2
    exit 1
}
mv "$c21_pa" "${c21_pa}.off"
mkdir -p "$c21_pa/windows"
c23_refused "uninstall after interrupted prefix switch while pending drive_c is replaced"
rmdir "$c21_pa/windows" "$c21_pa"
mv "${c21_pa}.off" "$c21_pa"
c21_uninstall >/dev/null
[[ ! -e "$c21_pa/bsb-steamvr" && ! -e "$c21_pb/bsb-steamvr" && ! -e "$c21_inst" ]] || {
    echo "FAIL: uninstall after restoring interrupted pending drive_c left shadow behind" >&2
    exit 1
}

c21_new p27-pending-pre
c21_install >/dev/null
c27_shim2="$c21/shim"
mkdir -p "$c27_shim2"
cat > "$c27_shim2/mv" <<'SH'
#!/bin/sh
case "$*" in
    *"$KILL_BEFORE"*) kill -9 "$PPID"; exit 137 ;;
esac
real_mv=$(command -v -p mv)
exec "$real_mv" "$@"
SH
chmod 755 "$c27_shim2/mv"
# shellcheck disable=SC2031
if HOME="$c21_home" STEAM_ROOT="$c21_a" STEAM_COMPAT_DATA_PATH="$c21_a/steamapps/compatdata/2467050" \
   PATH="$c27_shim2:$PATH" KILL_BEFORE="vrpathreg.exe" \
   bash "$tmp/repo/scripts/install.sh" >/dev/null 2>&1; then
    echo "FAIL: pre-rename killed prefix-switch install unexpectedly succeeded" >&2
    exit 1
fi
[[ -n $(find "$c21_pa" -maxdepth 1 -name '.bsb-steamvr.new.*') ]] || {
    echo "FAIL: test setup did not leave .bsb-steamvr.new.* stage in prefix A" >&2
    exit 1
}
c21_uninstall >/dev/null
[[ -z $(find "$c21_pa" -maxdepth 1 -name '.bsb-steamvr.new.*') && ! -e "$c21_pb/bsb-steamvr" && ! -e "$c21_inst" ]] || {
    echo "FAIL: uninstall after pre-rename kill on new prefix left stage residue behind" >&2
    exit 1
}

# 38b. install.sh and uninstall.sh accept -h/--help cleanly and still reject unknown flags with exit 2.
for flag in -h --help; do
    HOME="$tmp/help-home" bash "$tmp/repo/scripts/install.sh" "$flag" | grep -q '^usage: install.sh'
    HOME="$tmp/help-home" bash "$tmp/repo/scripts/uninstall.sh" "$flag" | grep -q '^usage: uninstall.sh'
done
[[ ! -e "$tmp/help-home" ]] || {
    echo "FAIL: --help created files under HOME" >&2
    exit 1
}
for bad_script in install.sh uninstall.sh; do
    rc=0
    HOME="$tmp/help-home" bash "$tmp/repo/scripts/$bad_script" --nope >/dev/null 2>&1 || rc=$?
    [[ $rc -eq 2 ]] || {
        echo "FAIL: $bad_script --nope exited $rc instead of 2" >&2
        exit 1
    }
done

# 38c. Recorded prefix under an empty mountpoint (compatdata symlinked to an unmounted volume)
#      fails closed on both ordinary uninstall and prefix-switch reinstall; settings temp files
#      from a hard kill are also cleaned.
c21_new p27-compat-mnt
c27_vol="$c21/compat-vol"
mv "$c21_b/steamapps/compatdata" "$c27_vol"
ln -s "$c27_vol" "$c21_b/steamapps/compatdata"
c21_install >/dev/null
printf 'tmp-secret\n' > "$c21_gb/bin/.beyond_settings.json.12345.0123456789ab"
printf 'tmp-bak\n' > "$c21_gb/bin/.beyond_settings.json.bsb-et-bak.12345.abcdef012345"
mv "$c27_vol" "${c27_vol}.off"
mkdir "$c27_vol"
c23_refused "uninstall while compatdata volume is unmounted (empty mountpoint)"
mv "$c21_b/steamapps/appmanifest_2467050.acf" "$c21_a/steamapps/"
c21_install >/dev/null
c23_refused "uninstall after switching prefix while old compatdata volume is still unmounted"
rmdir "$c27_vol"
mv "${c27_vol}.off" "$c27_vol"
c21_uninstall >/dev/null
[[ ! -e "$c27_vol/2467050/pfx/drive_c/bsb-steamvr" && ! -e "$c21_pa/bsb-steamvr" && \
   ! -e "$c21_gb/bin/.beyond_settings.json.12345.0123456789ab" && \
   ! -e "$c21_gb/bin/.beyond_settings.json.bsb-et-bak.12345.abcdef012345" && ! -e "$c21_inst" ]] || {
    echo "FAIL: uninstall after remounting compatdata volume left shadow or settings temp files behind" >&2
    exit 1
}

# Deleting both a symlinked compatdata/2467050 and its external target must still uninstall cleanly.
c21_new p27-compat-sym-del
mkdir -p "$c21/ext-prefixes"
mv "$c21_b/steamapps/compatdata/2467050" "$c21/ext-prefixes/my-pfx"
ln -s "$c21/ext-prefixes/my-pfx" "$c21_b/steamapps/compatdata/2467050"
c21_install >/dev/null
rm -rf "$c21_b/steamapps/compatdata/2467050" "$c21/ext-prefixes/my-pfx"
c21_uninstall >/dev/null
[[ ! -e "$c21_inst" && ! -e "$c21_gb/bin/bsb_launcher.exe" ]] || {
    echo "FAIL: uninstall refused after deleting symlinked compatdata/2467050 and its target" >&2
    exit 1
}

echo "test_scripts: all tests passed"
