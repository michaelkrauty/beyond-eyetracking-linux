#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

args=("$@")
found=0
beyond_idx=-1
beyond_orig=
beyond_dir=
launcher=
for i in "${!args[@]}"; do
    orig=${args[i]}
    name=${orig##*[\\/]}
    if [[ $name == [Bb][Ee][Yy][Oo][Nn][Dd][Hh][Ii][Dd].[Ee][Xx][Ee] ]]; then
        if [[ $orig == *\\* ]]; then
            echo "launch-beyond: Windows-style path unsupported: $orig" >&2
            exit 1
        fi
        launcher="${orig:0:${#orig}-${#name}}bsb_launcher.exe"
        if [[ ! -f $orig ]]; then
            echo "launch-beyond: BeyondHID.exe not found: $orig" >&2
            exit 1
        fi
        beyond_idx=$i
        beyond_orig=$orig
        beyond_dir=$(dirname -- "$orig")
        found=1
        break
    fi
done

if (( ! found )); then
    echo "launch-beyond: BeyondHID.exe not found in command" >&2
    exit 1
fi

bridge_path=${BSB_ET_BRIDGE_LINUX_PATH:-$HOME/.cache/beyond-et/gaze.bin}
if [[ $bridge_path != /* || /$bridge_path/ == */../* ]]; then
    echo "launch-beyond: BSB_ET_BRIDGE_LINUX_PATH must be an absolute path without '..' segments" >&2
    exit 1
fi

app=${BSB_APP_ID:-2467050}
script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
beyond_bin=$(realpath -m -- "$beyond_dir")
beyond_root=${beyond_bin%/*}
repair_beyond=$beyond_root
if [[ -n ${STEAM_COMPAT_DATA_PATH:-} ]]; then
    if ! python3 -I -B - <<'PY'
import os, stat, sys
env_root = os.environ.get("STEAM_ROOT", "")
if env_root:
    root = os.path.realpath(os.path.expanduser(env_root))
else:
    candidates = [
        os.path.expanduser("~/.local/share/Steam"),
        os.path.expanduser("~/.steam/steam"),
        os.path.expanduser("~/.steam/debian-installation"),
    ]
    root = os.path.realpath(candidates[0])
    for cand in candidates:
        if os.path.isdir(os.path.join(cand, "steamapps")):
            root = os.path.realpath(cand)
            break
vdf = os.path.join(root, "steamapps", "libraryfolders.vdf")
vdf_fd = -1
try:
    vdf_fd = os.open(vdf, os.O_RDONLY | os.O_NONBLOCK)
except (FileNotFoundError, NotADirectoryError):
    if os.path.islink(vdf):
        print(f"launch-beyond: Steam library list is a broken symlink ({vdf})", file=sys.stderr)
        sys.exit(1)
except OSError as exc:
    print(f"launch-beyond: cannot read Steam library list ({vdf}: {exc})", file=sys.stderr)
    sys.exit(1)
if vdf_fd >= 0:
    try:
        st = os.fstat(vdf_fd)
        if not stat.S_ISREG(st.st_mode):
            print(f"launch-beyond: refusing non-regular Steam library list ({vdf})", file=sys.stderr)
            sys.exit(1)
    finally:
        os.close(vdf_fd)
PY
    then
        exit 1
    fi
    compat_data=$STEAM_COMPAT_DATA_PATH
    if [[ $compat_data == \~ ]]; then
        compat_data=$HOME
    elif [[ $compat_data == \~/* ]]; then
        compat_data=$HOME/${compat_data#\~/}
    fi
    repair_compat=$compat_data
    compat_data=$(realpath -m -- "$compat_data")
else
    if ! {
        IFS= read -r -d '' compat_data &&
        IFS= read -r -d '' repair_beyond &&
        IFS= read -r -d '' repair_compat
    } < <(python3 -I -B - "$app" "$beyond_orig" "$beyond_root" "$script_dir" <<'PY'
import json
import os
import re
import stat
import sys

app, beyond_orig, beyond, script_dir = sys.argv[1:5]
try:
    anc_orig = beyond_orig if os.path.isabs(beyond_orig) else os.path.join(os.getcwd(), beyond_orig)
except OSError as exc:
    print(f"launch-beyond: {exc}", file=sys.stderr)
    sys.exit(1)
raw_beyond = os.path.dirname(os.path.dirname(anc_orig.rstrip(os.sep)))
repair_beyond = raw_beyond if os.path.realpath(raw_beyond) == beyond else beyond

def read_trusted_marker(sdir):
    try:
        pfd = os.open(sdir, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            pst = os.fstat(pfd)
            if pst.st_uid != os.geteuid() or (stat.S_IMODE(pst.st_mode) & 0o022) != 0:
                return {}
            fd = os.open(".bsb-eyetracking-scripts", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=pfd)
            try:
                st = os.fstat(fd)
                if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid() or (stat.S_IMODE(st.st_mode) & 0o022) != 0:
                    return {}
                with os.fdopen(fd, "r", encoding="utf-8") as f:
                    fd = -1
                    obj = json.load(f)
            finally:
                if fd >= 0:
                    os.close(fd)
        finally:
            os.close(pfd)
        if isinstance(obj, dict):
            return obj
    except (OSError, ValueError):
        pass
    return {}

def marker_path_value(obj, key):
    val = obj.get(key)
    if isinstance(val, str) and "\0" not in val and os.path.isabs(val):
        return val
    return ""

env_root = os.environ.get("STEAM_ROOT", "")
if env_root:
    root = os.path.realpath(os.path.expanduser(env_root))
else:
    candidates = [
        os.path.expanduser("~/.local/share/Steam"),
        os.path.expanduser("~/.steam/steam"),
        os.path.expanduser("~/.steam/debian-installation"),
    ]
    root = os.path.realpath(candidates[0])
    for cand in candidates:
        if os.path.isdir(os.path.join(cand, "steamapps")):
            root = os.path.realpath(cand)
            break

libs = [root]
seen = {root}
vdf = os.path.join(root, "steamapps", "libraryfolders.vdf")
vdf_fd = -1
try:
    vdf_fd = os.open(vdf, os.O_RDONLY | os.O_NONBLOCK)
except (FileNotFoundError, NotADirectoryError):
    if os.path.islink(vdf):
        print(f"launch-beyond: Steam library list is a broken symlink ({vdf})", file=sys.stderr)
        sys.exit(1)
except OSError as exc:
    print(f"launch-beyond: cannot read Steam library list ({vdf}: {exc})", file=sys.stderr)
    sys.exit(1)
if vdf_fd >= 0:
    try:
        st = os.fstat(vdf_fd)
        if not stat.S_ISREG(st.st_mode):
            print(f"launch-beyond: refusing non-regular Steam library list ({vdf})", file=sys.stderr)
            sys.exit(1)
        with os.fdopen(vdf_fd, encoding="utf-8", errors="replace") as f:
            vdf_fd = -1
            for line in f:
                m = re.match(r'^\s*"path"\s+"((?:[^"\\]|\\.)*)"\s*(?://.*)?$', line)
                if not m:
                    continue
                p = m.group(1).replace("\\\\", "\\").replace('\\"', '"')
                if p and os.path.isdir(p):
                    rp = os.path.realpath(p)
                    if rp not in seen:
                        seen.add(rp)
                        libs.append(rp)
    except OSError as exc:
        print(f"launch-beyond: cannot read Steam library list ({vdf}: {exc})", file=sys.stderr)
        sys.exit(1)
    finally:
        if vdf_fd >= 0:
            os.close(vdf_fd)

beyond_lib = None
marker = os.sep + os.path.join("steamapps", "common") + os.sep
raw_lib = None
if marker in raw_beyond:
    prefix_part, suffix_part = raw_beyond.split(marker, 1)
    if ".." not in suffix_part.split(os.sep):
        raw_lib = os.path.realpath(prefix_part)

def probe_acf(lib):
    acf = os.path.join(lib, "steamapps", f"appmanifest_{app}.acf")
    try:
        return stat.S_ISREG(os.stat(acf).st_mode)
    except (FileNotFoundError, NotADirectoryError):
        return False
    except OSError as exc:
        print(f"launch-beyond: Steam library inaccessible ({acf}: {exc})", file=sys.stderr)
        sys.exit(1)

saved = read_trusted_marker(script_dir)
saved_compat = marker_path_value(saved, "compat_data")
saved_beyond = marker_path_value(saved, "beyond")

def pick_saved_lib(cands):
    if not saved_compat:
        return []
    lib_compat = {lib: os.path.join(lib, "steamapps", "compatdata", app) for lib in cands}
    return [lib for lib in cands if lib_compat[lib] == saved_compat] or [
        lib for lib in cands if os.path.realpath(lib_compat[lib]) == os.path.realpath(saved_compat)
    ]

if raw_lib in seen and probe_acf(raw_lib):
    beyond_lib = raw_lib
else:
    matches = []
    for lib in libs:
        cand = os.path.join(lib, "steamapps", "common", "Bigscreen Beyond Driver")
        if probe_acf(lib) and os.path.realpath(cand) == beyond:
            matches.append(lib)
    if not matches and raw_lib not in seen:
        matches = [
            lib for lib in libs
            if os.path.realpath(os.path.join(lib, "steamapps", "common", "Bigscreen Beyond Driver")) == beyond
        ]
    if len(matches) == 1:
        beyond_lib = matches[0]
    elif len(matches) > 1:
        matched_libs = pick_saved_lib(matches)
        if len(matched_libs) == 1:
            beyond_lib = matched_libs[0]
        else:
            print(
                f"launch-beyond: ambiguous Steam library for {beyond} "
                f"(matches: {', '.join(matches)}); set STEAM_COMPAT_DATA_PATH "
                "or launch via the library's game path",
                file=sys.stderr,
            )
            sys.exit(1)
    if beyond_lib is not None:
        lib_game = os.path.join(beyond_lib, "steamapps", "common", "Bigscreen Beyond Driver")
        if os.path.realpath(lib_game) == beyond:
            repair_beyond = lib_game
if beyond_lib is None and raw_lib in seen:
    beyond_lib = raw_lib

if beyond_lib:
    repair_compat = os.path.join(beyond_lib, "steamapps", "compatdata", app)
    compat = os.path.realpath(repair_compat)
elif saved_compat and saved_beyond and os.path.realpath(saved_beyond) == beyond:
    repair_compat = saved_compat
    compat = os.path.realpath(repair_compat)
elif raw_lib or marker in beyond:
    repair_compat = os.path.join(raw_lib or beyond.split(marker, 1)[0], "steamapps", "compatdata", app)
    compat = os.path.realpath(repair_compat)
else:
    repair_compat = os.path.join(libs[0], "steamapps", "compatdata", app)
    for lib in libs:
        cand = os.path.join(lib, "steamapps", "compatdata", app)
        if os.path.isdir(os.path.join(cand, "pfx", "drive_c")):
            repair_compat = cand
            break
    compat = os.path.realpath(repair_compat)

sys.stdout.write(compat + "\0" + repair_beyond + "\0" + repair_compat + "\0")
PY
    ); then
        exit 1
    fi
fi
prefix=$(realpath -m "$compat_data/pfx")

proc_matches_prefix() {
    local proc_dir=$1
    local item
    {
        while IFS= read -r -d '' item; do
            if [[ $item == WINEPREFIX=* ]] &&
               [[ $(realpath -m "${item#WINEPREFIX=}") == "$prefix" ]]; then
                return 0
            fi
        done < "$proc_dir/environ"
    } 2>/dev/null || true
    return 1
}

shopt -s nullglob
for proc in /proc/[0-9]*; do
    { IFS= read -r comm < "$proc/comm"; } 2>/dev/null || continue
    if [[ $comm == [Bb][Ee][Yy][Oo][Nn][Dd][Hh][Ii][Dd].[Ee][Xx][Ee] ]] && proc_matches_prefix "$proc"; then
        echo "launch-beyond: BeyondHID.exe is already running in $prefix" >&2
        exit 1
    fi
done

for proc in /proc/[0-9]*; do
    { IFS= read -r comm < "$proc/comm"; } 2>/dev/null || continue
    [[ $comm == wineserver* ]] || continue
    proc_matches_prefix "$proc" || continue

    grace_deadline=$((SECONDS + 3))
    while [[ -d $proc ]] && (( SECONDS < grace_deadline )); do
        sleep 0.1
    done
done

trusted_file() {
    local p=$1 me=$2 st_uid st_mode
    [[ -f $p && ! -L $p ]] || return 1
    st_uid=$(stat -c '%u' "$p")
    st_mode=$((8#$(stat -c '%a' "$p")))
    [[ $st_uid -eq $me ]] && (( (st_mode & 0022) == 0 ))
}

trusted_dir() {
    local p=$1 me=$2 st_uid st_mode
    [[ -d $p && ! -L $p ]] || return 1
    st_uid=$(stat -c '%u' "$p")
    st_mode=$((8#$(stat -c '%a' "$p")))
    [[ $st_uid -eq $me ]] && (( (st_mode & 0022) == 0 ))
}

file_healthy() {
    local src=$1 dst=$2
    [[ -f $dst && ! -L $dst && -x $dst ]] && cmp -s -- "$src" "$dst" 2>/dev/null
}

if [[ -f $script_dir/.bsb-eyetracking-scripts && ! -L $script_dir/.bsb-eyetracking-scripts ]]; then
    me=$(id -u)
    if trusted_dir "$script_dir" "$me" && trusted_file "$script_dir/.bsb-eyetracking-scripts" "$me"; then
        repair_trusted=1
        if ! trusted_dir "$script_dir/bin" "$me" ||
           ! trusted_file "$script_dir/install.sh" "$me" || [[ ! -x $script_dir/install.sh ]] ||
           ! trusted_file "$script_dir/openvrpaths.py" "$me"; then
            repair_trusted=0
        else
            for bin in bsb_launcher.exe et_bridge.exe vrpathreg.exe driver_BeyondEyetracking.so; do
                if ! trusted_file "$script_dir/bin/$bin" "$me"; then
                    repair_trusted=0
                    break
                fi
            done
        fi
        needs_repair=0
        saved_beyond=
        saved_compat=
        saved_compat_target=
        saved_steamvr=
        active_steamvr=
        saved_vrpath_config=
        saved_vrpath_file=
        saved_vrpath_dir=
        saved_vrpath_dir_id=
        saved_vrpath_dir_fsid=
        manifest_ok=0
        shadow_links_ok=0
        settings_warn=0
        stale_shadows=0
        offline_drive_c=0
        {
            IFS= read -r -d '' saved_beyond || true
            IFS= read -r -d '' saved_compat || true
            IFS= read -r -d '' saved_compat_target || true
            IFS= read -r -d '' saved_steamvr || true
            IFS= read -r -d '' active_steamvr || true
            IFS= read -r -d '' saved_vrpath_config || true
            IFS= read -r -d '' saved_vrpath_file || true
            IFS= read -r -d '' saved_vrpath_dir || true
            IFS= read -r -d '' saved_vrpath_dir_id || true
            IFS= read -r -d '' saved_vrpath_dir_fsid || true
            IFS= read -r -d '' manifest_ok || true
            IFS= read -r -d '' shadow_links_ok || true
            IFS= read -r -d '' settings_warn || true
            IFS= read -r -d '' stale_shadows || true
            IFS= read -r -d '' offline_drive_c || true
        } < <(python3 -I -B - \
            "$script_dir/.bsb-eyetracking-scripts" \
            "$beyond_bin/eyetracking/ETDriver/driver.vrdrivermanifest" \
            "$prefix/drive_c/bsb-steamvr" \
            "$beyond_bin/beyond_settings.json" \
            "$script_dir" \
            "$repair_trusted" <<'PY' 2>/dev/null || true
import json, ntpath, os, re, stat, sys

marker_path, manifest_path, shadow_dir, settings_path, scripts_dir, repair_trusted_s = sys.argv[1:7]
repair_trusted = repair_trusted_s == "1"
saved_beyond = saved_compat = saved_compat_target = saved_steamvr = active_steamvr = ""
saved_vrpath_config = saved_vrpath_file = saved_vrpath_dir = saved_vrpath_dir_id = saved_vrpath_dir_fsid = ""
stale_shadows = "0"
offline_drive_c = "0"

def find_dangling(path):
    cur = path.rstrip(os.sep) or os.sep
    while True:
        if os.path.islink(cur) and not os.path.exists(cur):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent

def is_usable_steamvr(sv_dir):
    if not sv_dir:
        return False
    bin_dir = os.path.join(sv_dir, "bin")
    win64_dir = os.path.join(bin_dir, "win64")
    for sub in (sv_dir, bin_dir, win64_dir):
        if find_dangling(sub) is not None:
            return False
        try:
            os.lstat(sub)
        except FileNotFoundError:
            if sub == win64_dir:
                return True
            return False
        except OSError:
            return False
        try:
            st = os.stat(sub)
            if not stat.S_ISDIR(st.st_mode) or not os.access(sub, os.R_OK | os.X_OK):
                return False
            entries = os.listdir(sub)
            if sub == bin_dir and not entries:
                return False
        except OSError:
            return False
    return True
try:
    mfd = os.open(marker_path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        if stat.S_ISREG(os.fstat(mfd).st_mode):
            with os.fdopen(mfd, "r", encoding="utf-8") as mf:
                mfd = -1
                obj = json.load(mf)
        else:
            obj = None
    finally:
        if mfd >= 0:
            os.close(mfd)
    if isinstance(obj, dict):
        def clean(key, require_dir=False):
            val = obj.get(key)
            if isinstance(val, str) and "\0" not in val and os.path.isabs(val):
                rp = os.path.realpath(val)
                if not require_dir or os.path.isdir(rp):
                    return rp
            return ""
        def has_owned_shadow_or_backup(dc_dir, check_active_shadow=True, include_preserved_backups=False):
            def is_active_shadow_marker(mk, allow_preserved=False):
                try:
                    mfd = os.open(mk, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                    try:
                        if not stat.S_ISREG(os.fstat(mfd).st_mode):
                            return False
                        with os.fdopen(mfd, "rb") as mf:
                            mfd = -1
                            raw = mf.read()
                    finally:
                        if mfd >= 0:
                            os.close(mfd)
                except OSError:
                    return False
                if not raw:
                    return True
                try:
                    mobj = json.loads(raw.decode("utf-8"))
                    if isinstance(mobj, dict) and mobj.get("preserved") is True and not allow_preserved:
                        return False
                except (UnicodeDecodeError, ValueError):
                    pass
                return True
            if check_active_shadow:
                mk = os.path.join(dc_dir, "bsb-steamvr", ".bsb-eyetracking-shadow")
                if is_active_shadow_marker(mk):
                    return True
            try:
                for entry in os.scandir(dc_dir):
                    if not entry.name.startswith(".bsb-steamvr.old."):
                        continue
                    if entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
                        continue
                    mk = os.path.join(entry.path, "prev", ".bsb-eyetracking-shadow")
                    if is_active_shadow_marker(mk, allow_preserved=include_preserved_backups):
                        return True
            except OSError:
                pass
            return False
        saved_beyond = clean("beyond")
        saved_compat = clean("compat_data")
        saved_compat_target = clean("compat_data_target")
        saved_shadow_drive_c = clean("shadow_drive_c")
        raw_saved_sv = clean("steamvr", True)
        saved_steamvr = raw_saved_sv if is_usable_steamvr(raw_saved_sv) else ""
        ovc = obj.get("vrpath_config")
        if isinstance(ovc, str) and "\0" not in ovc and os.path.isabs(ovc):
            saved_vrpath_config = ovc
        ovf = obj.get("vrpath_file")
        if isinstance(ovf, str) and "\0" not in ovf and os.path.isabs(ovf):
            saved_vrpath_file = ovf
        ovd = obj.get("vrpath_dir")
        if isinstance(ovd, str) and "\0" not in ovd and os.path.isabs(ovd):
            saved_vrpath_dir = ovd
        vid = obj.get("vrpath_dir_id")
        if (
            isinstance(vid, list)
            and len(vid) == 2
            and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in vid)
        ):
            saved_vrpath_dir_id = f"{vid[0]}:{vid[1]}"
            vfsid = obj.get("vrpath_dir_fsid")
            if isinstance(vfsid, int) and not isinstance(vfsid, bool) and vfsid > 0:
                saved_vrpath_dir_fsid = str(vfsid)
        stale_cands = []
        slist = obj.get("stale_compat_data")
        if isinstance(slist, list):
            for item in slist:
                if isinstance(item, str) and "\0" not in item and os.path.isabs(item):
                    stale_cands.append(item)
        st_map = obj.get("stale_compat_targets")
        if isinstance(st_map, dict):
            for v in st_map.values():
                if isinstance(v, str) and "\0" not in v and os.path.isabs(v):
                    stale_cands.append(v)
        active_dc = os.path.realpath(os.path.dirname(shadow_dir))
        dc_stat_err = False
        dc_is_dir = False
        try:
            active_dc_st = os.stat(active_dc)
            dc_is_dir = stat.S_ISDIR(active_dc_st.st_mode)
        except (FileNotFoundError, NotADirectoryError):
            pass
        except OSError:
            dc_stat_err = True
        if dc_is_dir or dc_stat_err:
            recorded_dc = False
            exp_dc_pair = None
            exp_dc_fsid = 0
            if saved_shadow_drive_c and saved_shadow_drive_c == active_dc:
                recorded_dc = True
                did = obj.get("shadow_drive_c_id")
                if (
                    isinstance(did, list)
                    and len(did) == 2
                    and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in did)
                ):
                    exp_dc_pair = (did[0], did[1])
                dfsid = obj.get("shadow_drive_c_fsid")
                if isinstance(dfsid, int) and not isinstance(dfsid, bool) and dfsid > 0:
                    exp_dc_fsid = dfsid
            if not recorded_dc:
                if dc_stat_err or not saved_shadow_drive_c:
                    for c in (saved_compat, saved_compat_target):
                        if c and os.path.realpath(os.path.join(c, "pfx", "drive_c")) == active_dc:
                            recorded_dc = True
                            break
                if not recorded_dc:
                    for item in (obj.get("stale_drive_c") or []):
                        if isinstance(item, str) and "\0" not in item and os.path.isabs(item):
                            if find_dangling(item) is None and os.path.realpath(item) == active_dc:
                                recorded_dc = True
                                break
                if not recorded_dc:
                    for item in stale_cands:
                        if find_dangling(item) is None and os.path.realpath(os.path.join(os.path.realpath(item), "pfx", "drive_c")) == active_dc:
                            recorded_dc = True
                            break
            if recorded_dc:
                dc_unreadable = dc_stat_err
                is_dc_empty = False
                if not dc_unreadable:
                    try:
                        with os.scandir(active_dc) as it:
                            is_dc_empty = next(it, None) is None
                    except OSError:
                        dc_unreadable = True
                    if not dc_unreadable and not os.access(active_dc, os.R_OK | os.X_OK):
                        dc_unreadable = True
                if dc_unreadable:
                    offline_drive_c = "1"
                elif is_dc_empty:
                    same_dc = False
                    if exp_dc_pair is not None:
                        try:
                            dc_st = os.stat(active_dc)
                            if exp_dc_fsid > 0:
                                try:
                                    cur_fsid = int(getattr(os.statvfs(active_dc), "f_fsid", 0))
                                except OSError:
                                    cur_fsid = 0
                                if cur_fsid > 0:
                                    same_dc = (cur_fsid, dc_st.st_ino) == (exp_dc_fsid, exp_dc_pair[1])
                                else:
                                    same_dc = (dc_st.st_dev, dc_st.st_ino) == exp_dc_pair
                            else:
                                same_dc = (dc_st.st_dev, dc_st.st_ino) == exp_dc_pair
                        except OSError:
                            same_dc = False
                    if not same_dc:
                        offline_drive_c = "1"
        if saved_shadow_drive_c and saved_shadow_drive_c != active_dc:
            stale_shadows = "1"
        if stale_shadows == "0":
            stale_dc_list = obj.get("stale_drive_c")
            if isinstance(stale_dc_list, list):
                for item in stale_dc_list:
                    if isinstance(item, str) and "\0" not in item and os.path.isabs(item):
                        cand_dc = os.path.realpath(item)
                        if cand_dc != active_dc and has_owned_shadow_or_backup(cand_dc):
                            stale_shadows = "1"
                            break
        for item in stale_cands:
            cand_dc = os.path.realpath(os.path.join(os.path.realpath(item), "pfx", "drive_c"))
            if cand_dc == active_dc:
                continue
            if has_owned_shadow_or_backup(cand_dc):
                stale_shadows = "1"
                break
        if stale_shadows == "0" and has_owned_shadow_or_backup(
            os.path.dirname(shadow_dir), check_active_shadow=False, include_preserved_backups=True
        ):
            stale_shadows = "1"
except (OSError, ValueError):
    pass

ov = os.environ.get("VR_PATHREG_OVERRIDE")
if ov:
    vrp = os.path.realpath(os.path.expanduser(ov))
else:
    xdg = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
    vrp = os.path.realpath(os.path.join(xdg, "openvr", "openvrpaths.vrpath"))
if repair_trusted and os.path.isfile(vrp):
    try:
        sys.path.insert(0, scripts_dir)
        import openvrpaths
        vdata, _ = openvrpaths.load_vrpath(vrp)
        runtimes = vdata.get("runtime") if isinstance(vdata, dict) else None
        if isinstance(runtimes, list):
            for rt in runtimes:
                if isinstance(rt, str) and is_usable_steamvr(rt):
                    active_steamvr = os.path.realpath(rt)
                    break
    except (OSError, ValueError, ImportError):
        pass
if repair_trusted and not active_steamvr:
    env_root = os.environ.get("STEAM_ROOT", "")
    if env_root:
        sroot = os.path.realpath(os.path.expanduser(env_root))
    else:
        s_cands = [
            os.path.expanduser("~/.local/share/Steam"),
            os.path.expanduser("~/.steam/steam"),
            os.path.expanduser("~/.steam/debian-installation"),
        ]
        sroot = os.path.realpath(s_cands[0])
        for sc in s_cands:
            if os.path.isdir(os.path.join(sc, "steamapps")):
                sroot = os.path.realpath(sc)
                break
    slibs = [sroot]
    sseen = {sroot}
    svdf = os.path.join(sroot, "steamapps", "libraryfolders.vdf")
    try:
        vfd = os.open(svdf, os.O_RDONLY | os.O_NONBLOCK)
        try:
            if stat.S_ISREG(os.fstat(vfd).st_mode):
                with os.fdopen(vfd, encoding="utf-8", errors="replace") as vf:
                    vfd = -1
                    for line in vf:
                        m = re.match(r'^\s*"path"\s+"((?:[^"\\]|\\.)*)"\s*(?://.*)?$', line)
                        if not m:
                            continue
                        p = m.group(1).replace("\\\\", "\\").replace('\\"', '"')
                        if p and os.path.isdir(p):
                            rp = os.path.realpath(p)
                            if rp not in sseen:
                                sseen.add(rp)
                                slibs.append(rp)
        finally:
            if vfd >= 0:
                os.close(vfd)
    except OSError:
        pass
    for slib in slibs:
        sacf = os.path.join(slib, "steamapps", "appmanifest_250820.acf")
        try:
            if not stat.S_ISREG(os.stat(sacf).st_mode):
                continue
        except OSError:
            continue
        scand = os.path.join(slib, "steamapps", "common", "SteamVR")
        if is_usable_steamvr(scand):
            active_steamvr = os.path.realpath(scand)
            break

manifest_ok = "0"
try:
    fd = os.open(manifest_path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        if stat.S_ISREG(os.fstat(fd).st_mode):
            with os.fdopen(fd, "r", encoding="utf-8") as mf:
                fd = -1
                mdata = json.load(mf)
            if (
                isinstance(mdata, dict)
                and mdata.get("alwaysActivate") is True
                and mdata.get("name") == "BeyondEyetracking"
                and mdata.get("directory") == ""
                and mdata.get("resourceOnly") is False
            ):
                manifest_ok = "1"
    finally:
        if fd >= 0:
            os.close(fd)
except (OSError, ValueError):
    pass

steamvr_env = os.environ.get("STEAMVR_DIR", "")
expected_steamvr = (
    os.path.realpath(os.path.expanduser(steamvr_env))
    if steamvr_env
    else (active_steamvr or saved_steamvr)
)
shadow_links_ok = "1"
drive_c = os.path.dirname(shadow_dir)
if os.path.isdir(drive_c):
    if not os.path.isdir(shadow_dir) or os.path.islink(shadow_dir):
        shadow_links_ok = "0"
    else:
        sh_manifest = None
        try:
            smfd = os.open(
                os.path.join(shadow_dir, ".bsb-eyetracking-shadow"),
                os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK,
            )
            try:
                if stat.S_ISREG(os.fstat(smfd).st_mode):
                    with os.fdopen(smfd, "r", encoding="utf-8") as smf:
                        smfd = -1
                        smobj = json.load(smf)
                    if (
                        isinstance(smobj, dict)
                        and smobj.get("version") == 1
                        and smobj.get("preserved") is not True
                        and isinstance(smobj.get("links"), dict)
                        and isinstance(smobj.get("bin_links"), dict)
                        and isinstance(smobj.get("win64_links"), dict)
                    ):
                        sh_manifest = smobj
            finally:
                if smfd >= 0:
                    os.close(smfd)
        except (OSError, UnicodeDecodeError, ValueError):
            sh_manifest = None
        if sh_manifest is None:
            shadow_links_ok = "0"
        elif expected_steamvr and os.path.isdir(expected_steamvr):
            levels = (
                (shadow_dir, expected_steamvr, {"bin", ".bsb-eyetracking-shadow"}, sh_manifest["links"]),
                (os.path.join(shadow_dir, "bin"), os.path.join(expected_steamvr, "bin"), {"win64"}, sh_manifest["bin_links"]),
                (
                    os.path.join(shadow_dir, "bin", "win64"),
                    os.path.join(expected_steamvr, "bin", "win64"),
                    {"vrpathreg.exe"},
                    sh_manifest["win64_links"],
                ),
            )
            for dst_dir, src_dir, skips, rec in levels:
                if not os.path.isdir(dst_dir) or os.path.islink(dst_dir):
                    shadow_links_ok = "0"
                    break
                try:
                    src_names = (set(os.listdir(src_dir)) - skips) if os.path.isdir(src_dir) else set()
                    expected = {name: os.path.join(src_dir, name) for name in src_names}
                    if rec != expected:
                        shadow_links_ok = "0"
                        break
                    for name, target in expected.items():
                        dst_entry = os.path.join(dst_dir, name)
                        if not os.path.islink(dst_entry) or os.readlink(dst_entry) != target:
                            shadow_links_ok = "0"
                            break
                except OSError:
                    shadow_links_ok = "0"
                    break
                if shadow_links_ok == "0":
                    break
        else:
            levels_fallback = (
                (shadow_dir, sh_manifest["links"]),
                (os.path.join(shadow_dir, "bin"), sh_manifest["bin_links"]),
                (os.path.join(shadow_dir, "bin", "win64"), sh_manifest["win64_links"]),
            )
            for dst_dir, rec in levels_fallback:
                if not os.path.isdir(dst_dir) or os.path.islink(dst_dir):
                    shadow_links_ok = "0"
                    break
                for name, target in rec.items():
                    dst_entry = os.path.join(dst_dir, name)
                    if (
                        not isinstance(name, str)
                        or not isinstance(target, str)
                        or not os.path.islink(dst_entry)
                        or os.readlink(dst_entry) != target
                        or not os.path.exists(dst_entry)
                    ):
                        shadow_links_ok = "0"
                        break
                if shadow_links_ok == "0":
                    break

settings_warn = "0"
try:
    fd = os.open(settings_path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        if stat.S_ISREG(os.fstat(fd).st_mode):
            with os.fdopen(fd, "rb") as sf:
                fd = -1
                sdata = json.loads(sf.read().decode("utf-8-sig"))
            if isinstance(sdata, dict):
                svp = sdata.get("steamvr_path")
                if not (isinstance(svp, str) and ntpath.normpath(svp.replace("/", "\\")).casefold() == r"c:\bsb-steamvr"):
                    settings_warn = "1"
    finally:
        if fd >= 0:
            os.close(fd)
except (OSError, UnicodeDecodeError, ValueError):
    pass

sys.stdout.write("\0".join((
    saved_beyond, saved_compat, saved_compat_target, saved_steamvr, active_steamvr,
    saved_vrpath_config, saved_vrpath_file, saved_vrpath_dir, saved_vrpath_dir_id, saved_vrpath_dir_fsid,
    manifest_ok, shadow_links_ok, settings_warn, stale_shadows, offline_drive_c,
)) + "\0")
PY
)
        if [[ $offline_drive_c == 1 ]]; then
            echo "launch-beyond: Proton prefix appears offline ($prefix/drive_c is empty or inaccessible); aborting launch" >&2
            exit 1
        fi
        if (( repair_trusted )); then
        if ! file_healthy "$script_dir/bin/bsb_launcher.exe" "$launcher" ||
           ! file_healthy "$script_dir/bin/et_bridge.exe" "$beyond_bin/eyetracking/ETClient/et_bridge.exe" ||
           ! file_healthy "$script_dir/bin/driver_BeyondEyetracking.so" "$beyond_bin/eyetracking/ETDriver/bin/linux64/driver_BeyondEyetracking.so" ||
           [[ $manifest_ok != 1 ]] ||
           [[ -n $saved_beyond && $saved_beyond != "$beyond_root" ]] ||
           [[ -n $saved_compat && $saved_compat != "$compat_data" ]] ||
           [[ -n $saved_compat_target && $saved_compat_target != "$compat_data" ]] ||
           [[ $stale_shadows == 1 ]]; then
            needs_repair=1
        elif [[ -d $prefix/drive_c ]] &&
             ( [[ ! -f $prefix/drive_c/bsb-steamvr/.bsb-eyetracking-shadow || -L $prefix/drive_c/bsb-steamvr/.bsb-eyetracking-shadow ]] ||
               [[ $shadow_links_ok != 1 ]] ||
               [[ -z ${STEAMVR_DIR:-} && -n $active_steamvr && -n $saved_steamvr && $saved_steamvr != "$active_steamvr" ]] ||
               ! file_healthy "$script_dir/bin/vrpathreg.exe" "$prefix/drive_c/bsb-steamvr/bin/win64/vrpathreg.exe" ); then
            needs_repair=1
        fi
        if [[ $settings_warn == 1 ]]; then
            printf 'launch-beyond: note: steamvr_path in beyond_settings.json is not C:\\bsb-steamvr; re-run install.sh if eye tracking is inactive\n' >&2
        fi
        if (( needs_repair )); then
            repair_unset=()
            repair_env=(
                "STEAM_COMPAT_DATA_PATH=$repair_compat"
                "BEYOND_DIR=$repair_beyond"
                "BSB_CONFIGURE_SETTINGS=0"
            )
            if [[ -z ${STEAMVR_DIR:-} && -z $active_steamvr && -n $saved_steamvr ]]; then
                repair_env+=("_BSB_FALLBACK_STEAMVR_DIR=$saved_steamvr")
            else
                repair_unset+=("-u" "_BSB_FALLBACK_STEAMVR_DIR")
            fi
            repair_rc=0
            env "${repair_unset[@]}" "${repair_env[@]}" "$script_dir/install.sh" --repair || repair_rc=$?
            if (( repair_rc == 4 )); then
                echo "launch-beyond: Proton prefix appears offline; aborting launch" >&2
                exit 1
            elif (( repair_rc != 0 )); then
                echo "launch-beyond: warning: automatic repair failed" >&2
            fi
        else
            vrp=${VR_PATHREG_OVERRIDE:-${XDG_CONFIG_HOME:-$HOME/.config}/openvr/openvrpaths.vrpath}
            if [[ $vrp == \~ ]]; then
                vrp=$HOME
            elif [[ $vrp == \~/* ]]; then
                vrp=$HOME/${vrp#\~/}
            fi
            if [[ -f $vrp ]]; then
                ov_unset=("-u" "_BSB_HELD_DIR_LOCK_FD")
                ov_set=()
                if [[ -n $saved_vrpath_dir_id ]]; then
                    ov_set+=("_BSB_EXPECTED_VRPATH_DIR_ID=$saved_vrpath_dir_id")
                    if [[ -n $saved_vrpath_dir_fsid ]]; then
                        ov_set+=("_BSB_EXPECTED_VRPATH_DIR_FSID=$saved_vrpath_dir_fsid")
                    else
                        ov_unset+=("-u" "_BSB_EXPECTED_VRPATH_DIR_FSID")
                    fi
                    if [[ -n $saved_vrpath_dir ]]; then
                        ov_set+=("_BSB_EXPECTED_VRPATH_DIR=$saved_vrpath_dir")
                    else
                        ov_unset+=("-u" "_BSB_EXPECTED_VRPATH_DIR")
                    fi
                    if [[ -n $saved_vrpath_config ]]; then
                        ov_set+=("_BSB_EXPECTED_VRPATH_CONFIG=$saved_vrpath_config")
                    else
                        ov_unset+=("-u" "_BSB_EXPECTED_VRPATH_CONFIG")
                    fi
                    if [[ -n $saved_vrpath_file ]]; then
                        ov_set+=("_BSB_EXPECTED_VRPATH_FILE=$saved_vrpath_file")
                    else
                        ov_unset+=("-u" "_BSB_EXPECTED_VRPATH_FILE")
                    fi
                else
                    ov_unset+=(
                        "-u" "_BSB_EXPECTED_VRPATH_DIR"
                        "-u" "_BSB_EXPECTED_VRPATH_DIR_ID"
                        "-u" "_BSB_EXPECTED_VRPATH_DIR_FSID"
                        "-u" "_BSB_EXPECTED_VRPATH_CONFIG"
                        "-u" "_BSB_EXPECTED_VRPATH_FILE"
                    )
                fi
                if ! env "${ov_unset[@]}" "${ov_set[@]}" python3 -I -B "$script_dir/openvrpaths.py" add "$beyond_bin/eyetracking/ETDriver"; then
                    echo "launch-beyond: warning: failed to verify ETDriver registration" >&2
                fi
            fi
        fi
        fi
    fi
fi

if [[ ! -f $launcher ]]; then
    echo "launch-beyond: bsb_launcher.exe not found: $launcher (re-run install.sh)" >&2
    exit 1
fi
args[beyond_idx]=$launcher

if [[ ! -f $script_dir/fix-camera-registry.py ]]; then
    echo "launch-beyond: warning: fix-camera-registry.py not found in $script_dir" >&2
else
    reg_rc=0
    python3 -I -B "$script_dir/fix-camera-registry.py" "$prefix/system.reg" || reg_rc=$?
    if (( reg_rc == 2 )); then
        echo "launch-beyond: warning: skipped camera registry repair (prefix active)" >&2
    elif (( reg_rc == 3 )); then
        echo "launch-beyond: warning: Bigeye camera not detected yet; connect the headset and relaunch" >&2
    elif (( reg_rc == 4 )); then
        echo "launch-beyond: note: Proton prefix not initialized yet; close and relaunch once after startup to activate eye tracking" >&2
    elif (( reg_rc != 0 )); then
        echo "launch-beyond: warning: camera registry repair failed (exit $reg_rc)" >&2
    fi
fi

umask 077

if [[ $bridge_path == *\\* ]]; then
    echo "launch-beyond: backslashes unsupported in BSB_ET_BRIDGE_LINUX_PATH: $bridge_path" >&2
    exit 1
fi
if [[ -L $bridge_path ]]; then
    echo "launch-beyond: refusing symlinked bridge path: $bridge_path" >&2
    exit 1
fi
bridge_dir=${bridge_path%/*}
if [[ -z $bridge_dir ]]; then
    bridge_dir=/
fi
if [[ -L $bridge_dir ]]; then
    echo "launch-beyond: refusing symlinked bridge directory: $bridge_dir" >&2
    exit 1
fi
if [[ ! -d $bridge_dir ]]; then
    mkdir -p "$bridge_dir"
    chmod 700 "$bridge_dir"
elif [[ $bridge_dir == "$HOME/.cache/beyond-et" && $(stat -c '%a' "$bridge_dir") != 700 ]]; then
    chmod 700 "$bridge_dir"
fi
dir_uid=$(stat -c '%u' "$bridge_dir")
dir_mode=$((8#$(stat -c '%a' "$bridge_dir")))
if [[ $dir_uid -ne $(id -u) ]] || (( (dir_mode & 0077) != 0 )); then
    echo "launch-beyond: refusing untrusted bridge directory (must be mode 0700 and owned by you): $bridge_dir" >&2
    exit 1
fi
export BSB_ET_BRIDGE_PATH="Z:${bridge_path//\//\\}"

merge_vidpid_list() {
    local current=$1 dev key
    shift
    local -A seen=()
    local -a existing=() items=()
    if [[ -n $current ]]; then
        IFS=',' read -r -d '' -a existing < <(printf '%s\0' "${current//$'\n'/,}") || true
    fi
    for dev in "${existing[@]}" "$@"; do
        dev=${dev#"${dev%%[![:space:]]*}"}
        dev=${dev%"${dev##*[![:space:]]}"}
        [[ -n $dev ]] || continue
        key=$dev
        if [[ $dev =~ ^0[xX][0-9a-fA-F]+/0[xX][0-9a-fA-F]+$ ]]; then
            key=${dev,,}
        fi
        if [[ -z ${seen[$key]+x} ]]; then
            seen[$key]=1
            items+=("$dev")
        fi
    done
    IFS=','
    printf '%s' "${items[*]}"
}

bsb_hid_ids=(0x35BD/0x0101 0x35BD/0x0105 0x35BD/0x4004 0x35BD/0x0202)
if [[ ${PROTON_ENABLE_HIDRAW:-} =~ ^[[:space:]]*1[[:space:]]*$ ]]; then
    PROTON_ENABLE_HIDRAW=1
else
    PROTON_ENABLE_HIDRAW=$(merge_vidpid_list "${PROTON_ENABLE_HIDRAW:-}" "${bsb_hid_ids[@]}")
fi
export PROTON_ENABLE_HIDRAW
SDL_GAMECONTROLLER_IGNORE_DEVICES_EXCEPT=$(merge_vidpid_list "${SDL_GAMECONTROLLER_IGNORE_DEVICES_EXCEPT:-}" "${bsb_hid_ids[@]}")
export SDL_GAMECONTROLLER_IGNORE_DEVICES_EXCEPT

if [[ ${BSB_DISABLE_WINEUSB:-1} != 0 ]]; then
    export WINEDLLOVERRIDES="${WINEDLLOVERRIDES:+$WINEDLLOVERRIDES;}wineusb.sys=d"
fi

exec "${args[@]}"
