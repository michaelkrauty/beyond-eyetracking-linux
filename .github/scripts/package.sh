#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

if [[ $# -ne 2 ]]; then
    echo "usage: package.sh <tag> <openvr-license>" >&2
    exit 2
fi

tag=$1
openvr_license=$2
if [[ ! $tag =~ ^v[0-9A-Za-z._+-]+$ ]]; then
    echo "FAIL: invalid release tag format: $tag" >&2
    exit 1
fi
if [[ ! -f $openvr_license ]]; then
    echo "FAIL: OpenVR LICENSE not found: $openvr_license" >&2
    exit 1
fi

syms=$(LC_ALL=C readelf --dyn-syms -W driver_BeyondEyetracking.so)
python3 -I -B - "$syms" <<'PY'
import sys
defined = []
for line in sys.argv[1].splitlines():
    parts = line.split()
    if len(parts) < 8 or not parts[0].endswith(":"):
        continue
    sym_type, bind, ndx, name = parts[3], parts[4], parts[6], parts[7].split("@", 1)[0]
    if bind == "UNIQUE":
        raise SystemExit(f"unexpected UNIQUE dynamic symbol: {name}")
    if ndx != "UND" and bind in ("GLOBAL", "WEAK") and name:
        defined.append((sym_type, bind, name))
if defined != [("FUNC", "GLOBAL", "HmdDriverFactory")]:
    raise SystemExit(f"unexpected defined dynamic exports: {defined}")
PY
dyn=$(LC_ALL=C readelf -d driver_BeyondEyetracking.so)
python3 -I -B - "$dyn" <<'PY'
import re, sys
needed = re.findall(r"\(NEEDED\)\s+Shared library:\s+\[([^\]]+)\]", sys.argv[1])
if needed != ["libc.so.6"]:
    raise SystemExit(f"unexpected DT_NEEDED libraries: {needed}")
PY
vers=$(LC_ALL=C readelf -V driver_BeyondEyetracking.so)
python3 -I -B - "$vers" <<'PY'
import re, sys
for name, ver in re.findall(r"Name:\s+(GLIBC|GLIBCXX)_([0-9.]+)", sys.argv[1]):
    parts = tuple(int(x) for x in ver.split("."))
    print(f"ABI requirement: {name}_{ver}")
    if name == "GLIBC" and parts > (2, 31):
        raise SystemExit(f"GLIBC requirement too new: {ver}")
    if name == "GLIBCXX":
        raise SystemExit(f"unexpected libstdc++ dependency: GLIBCXX_{ver}")
PY

stage="beyond-eyetracking-linux-${tag}"
archive="${stage}-linux-x86_64.tar.gz"
rm -rf "dist/${stage}" "dist/${archive}" dist/SHA256SUMS
mkdir -p "dist/${stage}/scripts" "dist/${stage}/udev"
cp et_bridge.exe bsb_launcher.exe vrpathreg.exe driver_BeyondEyetracking.so "dist/${stage}/"
cp scripts/install.sh scripts/uninstall.sh scripts/launch-beyond.sh \
   scripts/fix-camera-registry.py scripts/openvrpaths.py "dist/${stage}/scripts/"
cp udev/70-bigscreen-beyond.rules "dist/${stage}/udev/"
cp README.md LICENSE "dist/${stage}/"
cp "$openvr_license" "dist/${stage}/THIRD_PARTY_NOTICES"
chmod 755 "dist/${stage}" "dist/${stage}/scripts" "dist/${stage}/udev" \
          "dist/${stage}/et_bridge.exe" "dist/${stage}/bsb_launcher.exe" \
          "dist/${stage}/vrpathreg.exe" "dist/${stage}/driver_BeyondEyetracking.so" \
          "dist/${stage}/scripts/"*
chmod 644 "dist/${stage}/udev/70-bigscreen-beyond.rules" \
          "dist/${stage}/README.md" "dist/${stage}/LICENSE" \
          "dist/${stage}/THIRD_PARTY_NOTICES"

mtime=$(git log -1 --format=%ct 2>/dev/null || date -u +%s)
tar --sort=name --owner=0 --group=0 --numeric-owner --mtime="@${mtime}" \
    -C dist -cf - "${stage}" | gzip -n > "dist/${archive}"
(cd dist && sha256sum "${archive}" > SHA256SUMS && sha256sum -c SHA256SUMS)

# Verify extracted tarball installs, self-heals, and uninstalls cleanly with zero repo files.
unset VR_PATHREG_OVERRIDE XDG_CONFIG_HOME XDG_DATA_HOME STEAM_ROOT BSB_APP_ID \
      BEYOND_DIR STEAMVR_DIR STEAM_COMPAT_DATA_PATH BSB_ET_BRIDGE_LINUX_PATH \
      BSB_ET_BRIDGE_PATH BSB_DISABLE_WINEUSB BSB_CONFIGURE_SETTINGS BSB_SYSFS_USB_DIR
smoke=$(mktemp -d)
trap 'rm -rf "$smoke"' EXIT
tar -C "$smoke" -xzf "dist/${archive}"
home="$smoke/home"
steam="$smoke/steam"
beyond="$steam/steamapps/common/Bigscreen Beyond Driver"
mkdir -p "$home/.config/openvr" "$beyond/bin" \
         "$steam/steamapps/common/SteamVR/bin/linux64" \
         "$steam/steamapps/compatdata/2467050/pfx/drive_c"
touch "$beyond/bin/BeyondHID.exe"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' \
    > "$home/.config/openvr/openvrpaths.vrpath"
printf '{"steamvr_path":"C:\\\\Program Files (x86)\\\\Steam\\\\steamapps\\\\common\\\\SteamVR","eyetracking":{"et_enabled":false}}\n' \
    > "$beyond/bin/beyond_settings.json"

HOME="$home" STEAM_ROOT="$steam" "$smoke/${stage}/scripts/install.sh"
rm -rf "${smoke:?}/${stage}"
test -x "$home/.local/share/beyond-eyetracking/launch-beyond.sh"
test -x "$home/.local/share/beyond-eyetracking/install.sh"
test -x "$home/.local/share/beyond-eyetracking/uninstall.sh"
test -f "$home/.local/share/beyond-eyetracking/bin/bsb_launcher.exe"
python3 -I -B -c 'import json, sys; d = json.load(open(sys.argv[1])); assert d["steamvr_path"] == r"C:\bsb-steamvr" and d["eyetracking"]["et_enabled"] is True' \
    "$beyond/bin/beyond_settings.json"

# Simulate Steam verify / shadow wipe / openvrpaths reset and verify launch-beyond.sh self-heals.
rm -rf "$beyond/bin/bsb_launcher.exe" \
       "$beyond/bin/eyetracking/ETClient/et_bridge.exe" \
       "$beyond/bin/eyetracking/ETDriver/bin/linux64/driver_BeyondEyetracking.so" \
       "$steam/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr"
printf '{"jsonid":"vrpathreg","version":1,"external_drivers":[]}\n' \
    > "$home/.config/openvr/openvrpaths.vrpath"
HOME="$home" STEAM_ROOT="$steam" BSB_SYSFS_USB_DIR="" \
    "$home/.local/share/beyond-eyetracking/launch-beyond.sh" \
    true "$beyond/bin/BeyondHID.exe"
test -x "$beyond/bin/bsb_launcher.exe"
test -x "$beyond/bin/eyetracking/ETClient/et_bridge.exe"
test -x "$beyond/bin/eyetracking/ETDriver/bin/linux64/driver_BeyondEyetracking.so"
test -x "$steam/steamapps/compatdata/2467050/pfx/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe"
python3 -I -B -c 'import json, os, sys; d = json.load(open(sys.argv[1])); assert os.path.realpath(sys.argv[2]) in [os.path.realpath(x) for x in d["external_drivers"]]' \
    "$home/.config/openvr/openvrpaths.vrpath" "$beyond/bin/eyetracking/ETDriver"

HOME="$home" STEAM_ROOT="$steam" "$home/.local/share/beyond-eyetracking/uninstall.sh"
test ! -e "$home/.local/share/beyond-eyetracking"
python3 -I -B -c 'import json, sys; d = json.load(open(sys.argv[1])); assert d["external_drivers"] == []' \
    "$home/.config/openvr/openvrpaths.vrpath"
python3 -I -B -c 'import json, sys; d = json.load(open(sys.argv[1])); assert d["steamvr_path"] == r"C:\Program Files (x86)\Steam\steamapps\common\SteamVR"' \
    "$beyond/bin/beyond_settings.json"
