#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

show_help() {
    cat <<'EOF'
usage: install.sh [--repair] [-h|--help]

Install the Bigscreen Beyond 2e Linux eye-tracking bridge into your Steam
library and ~/.local/share/beyond-eyetracking (or $XDG_DATA_HOME).

Options:
  --repair    Refresh deployed binaries, shadow, and OpenVR registration in place
  -h, --help  Show this help and exit

Common environment overrides:
  STEAM_ROOT, BEYOND_DIR, STEAMVR_DIR, STEAM_COMPAT_DATA_PATH,
  VR_PATHREG_OVERRIDE, XDG_CONFIG_HOME, XDG_DATA_HOME,
  BSB_CONFIGURE_SETTINGS=0
EOF
}

repair=0
if [[ $# -eq 1 && ( $1 == "-h" || $1 == "--help" ) ]]; then
    show_help
    exit 0
elif [[ $# -eq 1 && $1 == "--repair" ]]; then
    repair=1
elif [[ $# -gt 0 ]]; then
    echo "usage: install.sh [--repair] [-h|--help]" >&2
    exit 2
fi

if [[ $(id -u) -eq 0 ]]; then
    echo "install: do not run as root" >&2
    exit 1
fi
umask 022

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
if [[ -f $script_dir/bin/bsb_launcher.exe ]]; then
    bin_src=$script_dir/bin
    scripts_src=$script_dir
else
    bin_src=$(cd -- "$script_dir/.." && pwd)
    scripts_src=$script_dir
fi
app=${BSB_APP_ID:-2467050}
if [[ -n ${XDG_DATA_HOME:-} && $XDG_DATA_HOME == /* ]]; then
    data_home=$(realpath -m "$XDG_DATA_HOME")
else
    data_home=$(realpath -m "$HOME/.local/share")
fi
install_dir=$data_home/beyond-eyetracking
scripts_marker=.bsb-eyetracking-scripts
lookup_marker=$install_dir/$scripts_marker
if (( repair )) && [[ -f $scripts_src/$scripts_marker && ! -L $scripts_src/$scripts_marker ]]; then
    lookup_marker=$scripts_src/$scripts_marker
fi
lock_dir=${lookup_marker%/*}
stage=
backup=
tmp=
shadow=
install_lock_file=
release_install_lock() {
    if [[ -n $install_lock_file ]]; then
        if [[ -f $install_lock_file && ! -L $install_lock_file && $install_lock_file -ef /proc/self/fd/7 ]]; then
            rm -f -- "$install_lock_file" 2>/dev/null || true
        fi
        install_lock_file=
    fi
    exec 7<&- 2>/dev/null || true
}
cleanup() {
    set +e
    if [[ -n $tmp ]]; then
        rm -f -- "$tmp"
    fi
    if [[ -n $stage ]]; then
        rm -rf -- "$stage"
    fi
    if [[ -n $backup ]]; then
        if [[ ! -e $shadow && ! -L $shadow && -e $backup/prev ]]; then
            if mv -T -- "$backup/prev" "$shadow"; then
                rmdir -- "$backup" 2>/dev/null || true
            else
                echo "install: rollback failed; previous shadow preserved at $backup/prev" >&2
            fi
        elif [[ -e $backup/prev ]]; then
            echo "install: previous shadow preserved at $backup/prev" >&2
        else
            rmdir -- "$backup" 2>/dev/null || true
        fi
    fi
    release_install_lock
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 129' HUP
trap 'exit 143' TERM

acquire_install_lock() {
    local target=$1
    local canon parent base lock_file old_umask me st_uid
    local attempt=0
    me=$(id -u)
    canon=$(realpath -m -- "$target")
    parent=${canon%/*}
    base=${canon##*/}
    [[ -n $parent ]] || parent=/
    if (( ! repair )) && [[ ! -e $parent && ! -L $parent ]]; then
        mkdir -p -- "$parent"
    fi
    if [[ -d $parent && ! -L $parent && -w $parent && -x $parent ]]; then
        lock_file=$parent/.${base}.lock
    elif [[ -d $canon && ! -L $canon && -w $canon && -x $canon &&
            -f $canon/$scripts_marker && ! -L $canon/$scripts_marker &&
            $(stat -c '%u' "$canon") -eq $me ]]; then
        lock_file=$canon/.bsb-eyetracking.lock
    elif (( ! repair )) && [[ ! -d $canon ]]; then
        echo "install: install parent directory is not writable: $parent" >&2
        exit 1
    else
        return 0
    fi
    while (( attempt < 64 )); do
        attempt=$((attempt + 1))
        if [[ -L $lock_file || ( -e $lock_file && ! -f $lock_file ) ]]; then
            echo "install: refusing unsafe lock file: $lock_file" >&2
            exit 1
        fi
        if [[ -f $lock_file ]]; then
            st_uid=$(stat -c '%u' "$lock_file" 2>/dev/null) || continue
            if [[ $st_uid -ne $me ]]; then
                echo "install: refusing untrusted lock file: $lock_file" >&2
                exit 1
            fi
        fi
        old_umask=$(umask)
        umask 077
        if ! exec 7>>"$lock_file"; then
            umask "$old_umask"
            echo "install: could not open lock file: $lock_file" >&2
            exit 1
        fi
        umask "$old_umask"
        flock -x 7
        st_uid=$(stat -L -c '%u' /proc/self/fd/7 2>/dev/null) || st_uid=
        if [[ -f $lock_file && ! -L $lock_file && $lock_file -ef /proc/self/fd/7 && $st_uid == "$me" ]]; then
            install_lock_file=$lock_file
            return 0
        fi
        exec 7<&-
    done
    echo "install: could not acquire lock on $lock_file" >&2
    exit 1
}
acquire_install_lock "$lock_dir"
if (( repair )) && [[ ! -f $scripts_src/openvrpaths.py || -L $scripts_src/openvrpaths.py ]]; then
    echo "install: repair skipped (installation scripts unavailable in $scripts_src)" >&2
    exit 1
fi

discover_steam_paths() {
    python3 -I -B - "$app" "$scripts_src" "$lookup_marker" <<'PY'
import json
import os
import re
import stat
import sys

app, scripts_src, marker_path = sys.argv[1:4]

def find_dangling_symlink(path):
    cur = path.rstrip(os.sep) or os.sep
    while True:
        if os.path.islink(cur) and not os.path.exists(cur):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent

def read_trusted_marker(path):
    try:
        parent = os.path.dirname(path)
        pfd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            pst = os.fstat(pfd)
            if pst.st_uid != os.geteuid() or (stat.S_IMODE(pst.st_mode) & 0o022) != 0:
                return {}
            fd = os.open(os.path.basename(path), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=pfd)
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

def read_trusted_marker_path(obj, key, canon=True):
    val = obj.get(key)
    if isinstance(val, str) and "\0" not in val and os.path.isabs(val):
        return os.path.realpath(val) if canon else val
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
        print(f"install: Steam library list is a broken symlink ({vdf})", file=sys.stderr)
        sys.exit(1)
except OSError as exc:
    print(f"install: cannot read Steam library list ({vdf}: {exc})", file=sys.stderr)
    sys.exit(1)
if vdf_fd >= 0:
    try:
        st = os.fstat(vdf_fd)
        if not stat.S_ISREG(st.st_mode):
            print(f"install: refusing non-regular Steam library list ({vdf})", file=sys.stderr)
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
        print(f"install: cannot read Steam library list ({vdf}: {exc})", file=sys.stderr)
        sys.exit(1)
    finally:
        if vdf_fd >= 0:
            os.close(vdf_fd)

def probe_game_exe(game_dir):
    exe = os.path.join(game_dir, "bin", "BeyondHID.exe")
    try:
        st = os.stat(exe)
    except (FileNotFoundError, NotADirectoryError):
        return False
    return stat.S_ISREG(st.st_mode)

def probe_acf_id(lib, app_id):
    acf = os.path.join(lib, "steamapps", f"appmanifest_{app_id}.acf")
    try:
        return stat.S_ISREG(os.stat(acf).st_mode)
    except (FileNotFoundError, NotADirectoryError):
        return False
    except OSError as exc:
        print(f"install: Steam library inaccessible ({acf}: {exc})", file=sys.stderr)
        sys.exit(1)

def probe_acf(lib):
    return probe_acf_id(lib, app)

def parent_replaced(path, pid, pfsid):
    if not (
        isinstance(pid, list) and len(pid) == 2
        and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in pid)
    ):
        return False
    parent = os.path.dirname(path)
    try:
        pst = os.stat(parent)
        cur_fsid = int(getattr(os.statvfs(parent), "f_fsid", 0))
    except OSError:
        return True
    if isinstance(pfsid, int) and not isinstance(pfsid, bool) and pfsid > 0 and cur_fsid > 0:
        return (cur_fsid, pst.st_ino) != (pfsid, pid[1])
    return [pst.st_dev, pst.st_ino] != pid

beyond_lib = None
compat_override = ""
marker = os.sep + os.path.join("steamapps", "common") + os.sep
beyond_env = os.environ.get("BEYOND_DIR", "")
if beyond_env:
    exp_beyond = os.path.expanduser(beyond_env)
    try:
        raw_beyond = exp_beyond if os.path.isabs(exp_beyond) else os.path.join(os.getcwd(), exp_beyond)
    except OSError as exc:
        print(f"install: {exc}", file=sys.stderr)
        sys.exit(1)
    beyond = os.path.realpath(raw_beyond)
    try:
        probe_game_exe(beyond)
    except OSError as exc:
        print(f"install: game directory inaccessible ({beyond}: {exc})", file=sys.stderr)
        sys.exit(1)
    raw_lib = None
    if marker in raw_beyond:
        prefix_part, suffix_part = raw_beyond.split(marker, 1)
        if ".." not in suffix_part.split(os.sep):
            raw_lib = os.path.realpath(prefix_part)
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
        elif len(matches) > 1 and not os.environ.get("STEAM_COMPAT_DATA_PATH", ""):
            saved_compat = read_trusted_marker_path(read_trusted_marker(marker_path), "compat_data", canon=False)
            lib_compat = {lib: os.path.join(lib, "steamapps", "compatdata", app) for lib in matches}
            matched_libs = [lib for lib in matches if lib_compat[lib] == saved_compat] or [
                lib for lib in matches
                if saved_compat and os.path.realpath(lib_compat[lib]) == os.path.realpath(saved_compat)
            ]
            if len(matched_libs) == 1:
                beyond_lib = matched_libs[0]
            else:
                print(
                    f"install: ambiguous Steam library for BEYOND_DIR {beyond} "
                    f"(matches: {', '.join(matches)}); set STEAM_COMPAT_DATA_PATH "
                    "or pass the library's game path",
                    file=sys.stderr,
                )
                sys.exit(1)
    if beyond_lib is None and raw_lib in seen:
        beyond_lib = raw_lib
    if beyond_lib is None:
        saved_obj = read_trusted_marker(marker_path)
        saved_compat = read_trusted_marker_path(saved_obj, "compat_data", canon=False)
        if saved_compat and read_trusted_marker_path(saved_obj, "beyond") == beyond:
            compat_override = saved_compat
    if beyond_lib is None and raw_lib and not compat_override:
        beyond_lib = raw_lib
else:
    beyond = None
    acf_libs = []
    for lib in libs:
        cand = os.path.join(lib, "steamapps", "common", "Bigscreen Beyond Driver")
        if not probe_acf(lib):
            continue
        acf_libs.append((lib, cand))
        try:
            has_exe = probe_game_exe(cand)
        except OSError as exc:
            print(f"install: game directory inaccessible ({cand}: {exc})", file=sys.stderr)
            sys.exit(1)
        if has_exe:
            beyond = os.path.realpath(cand)
            beyond_lib = lib
            break
    if beyond is None and acf_libs:
        first_cand = acf_libs[0][1]
        print(
            f"install: BeyondHID.exe not found in manifest-selected Steam library ({first_cand}/bin); "
            "finish updating/verifying Bigscreen Beyond Driver in Steam or pass BEYOND_DIR explicitly",
            file=sys.stderr,
        )
        sys.exit(1)
    if beyond is None:
        saved_obj = read_trusted_marker(marker_path)
        saved_beyond = read_trusted_marker_path(saved_obj, "beyond", canon=False)
        if not saved_beyond and os.path.lexists(marker_path):
            print(
                f"install: install marker {marker_path} is untrusted or does not record the game directory (it must be "
                "a regular file owned by you in a directory that is not group/world-writable); fix it or pass BEYOND_DIR explicitly",
                file=sys.stderr,
            )
            sys.exit(1)
        if saved_beyond:
            try:
                saved_ok = probe_game_exe(saved_beyond)
            except OSError:
                saved_ok = False
            if parent_replaced(saved_beyond, saved_obj.get("beyond_parent_id"), saved_obj.get("beyond_parent_fsid")):
                saved_ok = False
            saved_canon = os.path.realpath(saved_beyond)
            saved_libs = [
                lib for lib in libs
                if saved_ok
                and os.path.realpath(os.path.join(lib, "steamapps", "common", "Bigscreen Beyond Driver")) == saved_canon
            ]
            compat_env_set = bool(os.environ.get("STEAM_COMPAT_DATA_PATH", ""))
            if len(saved_libs) > 1 and not compat_env_set:
                saved_compat = read_trusted_marker_path(saved_obj, "compat_data", canon=False)
                lib_compat = {lib: os.path.join(lib, "steamapps", "compatdata", app) for lib in saved_libs}
                saved_libs = [lib for lib in saved_libs if lib_compat[lib] == saved_compat] or [
                    lib for lib in saved_libs
                    if saved_compat and os.path.realpath(lib_compat[lib]) == os.path.realpath(saved_compat)
                ]
            if not saved_libs or (len(saved_libs) > 1 and not compat_env_set):
                reason = "is unavailable" if not saved_ok else "is not reachable through exactly one configured Steam library"
                print(
                    f"install: previously recorded Bigscreen Beyond Driver installation {reason} ({saved_beyond}); "
                    "reconnect its Steam library, verify/reinstall the app in Steam, or pass BEYOND_DIR explicitly",
                    file=sys.stderr,
                )
                sys.exit(1)
            beyond = saved_canon
            beyond_lib = saved_libs[0]
        else:
            beyond = os.path.join(root, "steamapps", "common", "Bigscreen Beyond Driver")
            for lib in libs:
                cand = os.path.join(lib, "steamapps", "common", "Bigscreen Beyond Driver")
                try:
                    has_exe = probe_game_exe(cand)
                except OSError as exc:
                    print(f"install: game directory inaccessible ({cand}: {exc})", file=sys.stderr)
                    sys.exit(1)
                if has_exe:
                    beyond = os.path.realpath(cand)
                    beyond_lib = lib
                    break

if beyond_lib is None and not compat_override and marker in beyond:
    beyond_lib = beyond.split(marker, 1)[0]

compat_env = os.environ.get("STEAM_COMPAT_DATA_PATH", "")
if compat_env:
    exp_compat = os.path.expanduser(compat_env)
    try:
        raw_compat = exp_compat if os.path.isabs(exp_compat) else os.path.join(os.getcwd(), exp_compat)
    except OSError as exc:
        print(f"install: {exc}", file=sys.stderr)
        sys.exit(1)
    cparts = raw_compat.split(os.sep)
    if ".." in cparts:
        last_dd = len(cparts) - 1 - cparts[::-1].index("..")
        head = os.path.realpath(os.sep.join(cparts[:last_dd + 1]) or os.sep)
        tail = [p for p in cparts[last_dd + 1:] if p and p != "."]
        compat = os.path.join(head, *tail) if tail else head
    else:
        compat = os.path.normpath(raw_compat)
elif beyond_lib:
    compat = os.path.join(beyond_lib, "steamapps", "compatdata", app)
elif compat_override:
    compat = compat_override
else:
    compat = os.path.join(libs[0], "steamapps", "compatdata", app)
    for lib in libs:
        cand = os.path.join(lib, "steamapps", "compatdata", app)
        if os.path.isdir(os.path.join(cand, "pfx", "drive_c")):
            compat = cand
            break

steamvr_env = os.environ.get("STEAMVR_DIR", "")
if steamvr_env:
    exp_steamvr = os.path.expanduser(steamvr_env)
    try:
        raw_steamvr = exp_steamvr if os.path.isabs(exp_steamvr) else os.path.join(os.getcwd(), exp_steamvr)
    except OSError as exc:
        print(f"install: {exc}", file=sys.stderr)
        sys.exit(1)
    dangling = find_dangling_symlink(raw_steamvr)
    if dangling is not None:
        print(f"install: SteamVR path is a broken symlink: {dangling}", file=sys.stderr)
        sys.exit(1)
    steamvr = os.path.realpath(raw_steamvr)
else:
    steamvr = None
    dangling_rt = None
    fallback_cand = None

    def probe_steamvr_cand(cand):
        bin_dir = os.path.join(cand, "bin")
        d = find_dangling_symlink(cand) or find_dangling_symlink(bin_dir)
        try:
            bst = os.stat(bin_dir)
        except (FileNotFoundError, NotADirectoryError):
            return None, d, None
        except OSError:
            return None, None, os.path.realpath(cand)
        if not (stat.S_ISDIR(bst.st_mode) and os.access(cand, os.R_OK | os.X_OK) and os.access(bin_dir, os.R_OK | os.X_OK)):
            return None, None, os.path.realpath(cand)
        try:
            os.listdir(cand)
            if not os.listdir(bin_dir):
                return None, None, os.path.realpath(cand)
        except OSError:
            return None, None, os.path.realpath(cand)
        win64_dir = os.path.join(bin_dir, "win64")
        dw = find_dangling_symlink(win64_dir)
        if dw is not None:
            return None, dw, None
        try:
            os.lstat(win64_dir)
        except FileNotFoundError:
            return os.path.realpath(cand), None, None
        except OSError:
            return None, None, os.path.realpath(cand)
        try:
            wst = os.stat(win64_dir)
            if not stat.S_ISDIR(wst.st_mode) or not os.access(win64_dir, os.R_OK | os.X_OK):
                return None, None, os.path.realpath(cand)
            os.listdir(win64_dir)
        except OSError:
            return None, None, os.path.realpath(cand)
        return os.path.realpath(cand), None, None

    ov = os.environ.get("VR_PATHREG_OVERRIDE")
    if ov:
        vrp = os.path.realpath(os.path.expanduser(ov))
    else:
        xdg = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
        vrp = os.path.realpath(os.path.join(xdg, "openvr", "openvrpaths.vrpath"))
    if os.path.isfile(vrp):
        try:
            sys.path.insert(0, scripts_src)
            import openvrpaths
            data, _ = openvrpaths.load_vrpath(vrp)
            runtimes = data.get("runtime") if isinstance(data, dict) else None
            if isinstance(runtimes, list):
                for rt in runtimes:
                    if not isinstance(rt, str) or not rt:
                        continue
                    sv, d, fb = probe_steamvr_cand(rt)
                    if sv is not None:
                        steamvr = sv
                        break
                    if d is not None and dangling_rt is None:
                        dangling_rt = d
                    if fb is not None and fallback_cand is None:
                        fallback_cand = fb
        except (OSError, ValueError, ImportError):
            pass
    if steamvr is None:
        svr_other_libs = []
        svr_inaccessible = None
        for lib in libs:
            acf = os.path.join(lib, "steamapps", "appmanifest_250820.acf")
            try:
                has_svr_acf = stat.S_ISREG(os.stat(acf).st_mode)
            except (FileNotFoundError, NotADirectoryError):
                has_svr_acf = False
            except OSError as exc:
                if svr_inaccessible is None:
                    svr_inaccessible = (acf, exc)
                continue
            if not has_svr_acf:
                svr_other_libs.append(lib)
                continue
            cand = os.path.join(lib, "steamapps", "common", "SteamVR")
            sv, d, fb = probe_steamvr_cand(cand)
            if sv is not None:
                steamvr = sv
                break
            if d is not None and dangling_rt is None:
                dangling_rt = d
            if fb is not None and fallback_cand is None:
                fallback_cand = fb
        if steamvr is None and svr_inaccessible is not None:
            acf, exc = svr_inaccessible
            print(f"install: Steam library inaccessible ({acf}: {exc})", file=sys.stderr)
            sys.exit(1)
        if steamvr is None:
            fb_svr = os.environ.get("_BSB_FALLBACK_STEAMVR_DIR", "")
            if fb_svr and os.path.isabs(fb_svr):
                sv, _, _ = probe_steamvr_cand(fb_svr)
                if sv is not None:
                    steamvr = sv
        if steamvr is None:
            for lib in svr_other_libs:
                cand = os.path.join(lib, "steamapps", "common", "SteamVR")
                sv, d, fb = probe_steamvr_cand(cand)
                if sv is not None:
                    steamvr = sv
                    break
                if d is not None and dangling_rt is None:
                    dangling_rt = d
                if fb is not None and fallback_cand is None:
                    fallback_cand = fb
    if steamvr is None and dangling_rt is not None:
        print(f"install: SteamVR runtime path is a broken symlink: {dangling_rt}", file=sys.stderr)
        sys.exit(1)
    if steamvr is None:
        steamvr = fallback_cand or os.path.join(root, "steamapps", "common", "SteamVR")

sys.stdout.write("\0".join((root, beyond, steamvr, compat)) + "\0")
PY
}

if ! {
    IFS= read -r -d '' _root &&
    IFS= read -r -d '' beyond &&
    IFS= read -r -d '' steamvr &&
    IFS= read -r -d '' compat_data
} < <(discover_steam_paths); then
    exit 1
fi

prefix=$(realpath -m -- "$compat_data/pfx")
base=$beyond/bin/eyetracking
driver=$base/ETDriver
shadow=$prefix/drive_c/bsb-steamvr
marker=.bsb-eyetracking-shadow
settings=$beyond/bin/beyond_settings.json
cache_dir=$HOME/.cache/beyond-et

for bin in bsb_launcher.exe et_bridge.exe vrpathreg.exe driver_BeyondEyetracking.so; do
    if [[ ! -f $bin_src/$bin || -L $bin_src/$bin ]]; then
        echo "install: missing $bin (run 'make' first)" >&2
        exit 1
    fi
done
for script in install.sh launch-beyond.sh fix-camera-registry.py openvrpaths.py uninstall.sh; do
    if [[ ! -f $scripts_src/$script || -L $scripts_src/$script ]]; then
        echo "install: missing $script" >&2
        exit 1
    fi
done

if [[ ! -f $beyond/bin/BeyondHID.exe ]]; then
    echo "install: BeyondHID.exe not found in $beyond/bin" >&2
    exit 1
fi
if (( ! repair )) && [[ ! -d $steamvr ]]; then
    echo "install: SteamVR directory not found: $steamvr" >&2
    exit 1
fi
verify_steamvr_readable() {
    python3 -I -B - "$steamvr" <<'PY'
import os, stat, sys
root = sys.argv[1]
def find_dangling(path):
    cur = path.rstrip(os.sep) or os.sep
    while True:
        if os.path.islink(cur) and not os.path.exists(cur):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent

for sub in (root, os.path.join(root, "bin"), os.path.join(root, "bin", "win64")):
    d = find_dangling(sub)
    if d is not None:
        print(f"install: SteamVR path is a broken symlink: {d}", file=sys.stderr)
        sys.exit(1)
    try:
        os.lstat(sub)
    except FileNotFoundError:
        if sub == root:
            print(f"install: SteamVR directory not found: {sub}", file=sys.stderr)
            sys.exit(1)
        if sub == os.path.join(root, "bin"):
            print(f"install: SteamVR bin directory not found: {sub}", file=sys.stderr)
            sys.exit(1)
        break
    except OSError as exc:
        print(f"install: SteamVR directory is not accessible ({sub}: {exc})", file=sys.stderr)
        sys.exit(1)
    try:
        st = os.stat(sub)
    except FileNotFoundError:
        print(f"install: SteamVR path is a broken symlink: {sub}", file=sys.stderr)
        sys.exit(1)
    except OSError as exc:
        print(f"install: SteamVR directory is not accessible ({sub}: {exc})", file=sys.stderr)
        sys.exit(1)
    if not stat.S_ISDIR(st.st_mode):
        print(f"install: SteamVR path is not a directory: {sub}", file=sys.stderr)
        sys.exit(1)
    if not os.access(sub, os.R_OK | os.X_OK):
        print(f"install: SteamVR directory is not readable: {sub}", file=sys.stderr)
        sys.exit(1)
    try:
        entries = os.listdir(sub)
    except OSError as exc:
        print(f"install: SteamVR directory is not readable ({sub}: {exc})", file=sys.stderr)
        sys.exit(1)
    if sub == os.path.join(root, "bin") and not entries:
        print(f"install: SteamVR bin directory is empty: {sub}", file=sys.stderr)
        sys.exit(1)
PY
}
if (( ! repair )) && [[ ! -d $prefix/drive_c ]]; then
    echo "install: Proton prefix not initialized ($prefix/drive_c missing); launch Bigscreen Beyond Utility once under Proton 10 first" >&2
    exit 1
fi

proc_matches_prefix() {
    local proc_dir=$1
    local target_prefix=${2:-$prefix}
    local item
    {
        while IFS= read -r -d '' item; do
            if [[ $item == WINEPREFIX=* ]] &&
               [[ $(realpath -m "${item#WINEPREFIX=}") == "$target_prefix" ]]; then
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
        echo "install: BeyondHID.exe is running in $prefix; close Bigscreen Beyond Utility first" >&2
        exit 1
    fi
done
shopt -u nullglob

has_drive_c=0
if [[ -d $prefix/drive_c ]]; then
    if [[ ! -r $prefix/drive_c || ! -x $prefix/drive_c ]]; then
        echo "install: Proton prefix drive_c is not accessible: $prefix/drive_c" >&2
        if (( repair )); then
            exit 4
        fi
        exit 1
    fi
    has_drive_c=1
    exec 9<"$prefix/drive_c"
    flock -x 9
    if [[ -L $shadow || ( -e $shadow && ( ! -d $shadow || -L $shadow/$marker || ! -f $shadow/$marker ) ) ]]; then
        echo "install: refusing to overwrite unowned directory: $shadow" >&2
        exit 1
    fi
elif (( repair )); then
    python3 -I -B - "$prefix/drive_c" <<'PY'
import os, sys
dc = sys.argv[1]
try:
    os.stat(dc)
except (FileNotFoundError, NotADirectoryError):
    sys.exit(0)
except OSError as exc:
    print(f"install: Proton prefix drive_c is not accessible ({dc}: {exc})", file=sys.stderr)
    sys.exit(4)
PY
fi
if (( ! repair )); then
    verify_steamvr_readable
fi
clean_install_dir_residue() {
    local dir=$1
    local marked=${2:-0}
    python3 -I -B - "$dir" "$scripts_marker" "$(id -u)" "$marked" <<'PY'
import os, re, stat, sys
root, marker, uid_s, marked_s = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
uid = int(uid_s)
marked = marked_s == "1"
deploy_re = re.compile(r"^\.bsb-et-deploy\.[A-Za-z0-9_-]{6}$")
marker_tmp_re = re.compile(r"^\." + re.escape(marker) + r"\.[0-9]+\.tmp$")

def is_owned_reg(path):
    st = os.lstat(path)
    return (not stat.S_ISLNK(st.st_mode)) and stat.S_ISREG(st.st_mode) and st.st_uid == uid

try:
    entries = list(os.scandir(root))
except OSError:
    sys.exit(1)

to_unlink = []
bin_dir = None
for e in entries:
    if marker_tmp_re.match(e.name) or (marked and deploy_re.match(e.name)):
        if is_owned_reg(e.path):
            to_unlink.append(e.path)
        elif not marked:
            sys.exit(1)
    elif e.name == "bin":
        st = os.lstat(e.path)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode) or st.st_uid != uid:
            if not marked:
                sys.exit(1)
            continue
        try:
            sub_entries = list(os.scandir(e.path))
        except OSError:
            if not marked:
                sys.exit(1)
            continue
        for se in sub_entries:
            if marked and deploy_re.match(se.name) and is_owned_reg(se.path):
                to_unlink.append(se.path)
            elif not marked:
                sys.exit(1)
        if not marked:
            bin_dir = e.path
    elif not marked:
        sys.exit(1)

for p in to_unlink:
    os.unlink(p)
if bin_dir is not None:
    try:
        os.rmdir(bin_dir)
    except OSError:
        sys.exit(1)
PY
}
if (( ! repair )); then
    if [[ -L $install_dir || ( -e $install_dir && ! -d $install_dir ) || -L $install_dir/$scripts_marker || -L $install_dir/bin || ( -e $install_dir/bin && ! -d $install_dir/bin ) ]]; then
        echo "install: refusing unsafe install directory: $install_dir" >&2
        exit 1
    fi
    if [[ -d $install_dir ]]; then
        inst_uid=$(stat -c '%u' "$install_dir")
        inst_mode=$((8#$(stat -c '%a' "$install_dir")))
        if [[ -f $install_dir/$scripts_marker && $inst_uid -eq $(id -u) ]] && (( (inst_mode & 0002) == 0 )); then
            if (( (inst_mode & 0020) != 0 )); then
                chmod go-w "$install_dir"
                inst_mode=$((8#$(stat -c '%a' "$install_dir")))
            fi
            if [[ -d $install_dir/bin && ! -L $install_dir/bin && $(stat -c '%u' "$install_dir/bin") -eq $(id -u) ]]; then
                bin_mode=$((8#$(stat -c '%a' "$install_dir/bin")))
                if (( (bin_mode & 0002) == 0 && (bin_mode & 0020) != 0 )); then
                    chmod go-w "$install_dir/bin"
                fi
            fi
        fi
        if [[ $inst_uid -ne $(id -u) ]] || (( (inst_mode & 0022) != 0 )); then
            echo "install: refusing untrusted install directory (must be owned by you and not group/world writable): $install_dir" >&2
            exit 1
        fi
        if [[ ! -r $install_dir || ! -w $install_dir || ! -x $install_dir ]]; then
            echo "install: install directory is not accessible: $install_dir" >&2
            exit 1
        fi
        if [[ ! -f $install_dir/$scripts_marker ]]; then
            shopt -s dotglob nullglob
            inst_entries=("$install_dir"/*)
            shopt -u dotglob nullglob
            if (( ${#inst_entries[@]} > 0 )) && ! clean_install_dir_residue "$install_dir"; then
                echo "install: refusing to overwrite unowned non-empty directory: $install_dir" >&2
                exit 1
            fi
        fi
    fi
fi
for managed_dir in "$beyond/bin" "$base" "$base/ETClient" "$driver" "$driver/bin" "$driver/bin/linux64"; do
    if [[ -L $managed_dir ]]; then
        echo "install: refusing symlinked game subfolder: $managed_dir" >&2
        exit 1
    fi
done
if [[ -L $driver/driver.vrdrivermanifest || ( -e $driver/driver.vrdrivermanifest && ! -f $driver/driver.vrdrivermanifest ) ]]; then
    echo "install: refusing unsafe driver manifest: $driver/driver.vrdrivermanifest" >&2
    exit 1
fi
if [[ -L $cache_dir || ( -e $cache_dir && ! -d $cache_dir ) ]]; then
    echo "install: refusing unsafe cache directory: $cache_dir" >&2
    exit 1
fi

run_openvrpaths() {
    local -a ov_unset=() ov_set=()
    if (( has_drive_c )); then
        ov_set+=("_BSB_HELD_DIR_LOCK_FD=9")
    else
        ov_unset+=("-u" "_BSB_HELD_DIR_LOCK_FD")
    fi
    if (( repair )) && [[ ${1:-} == add && -n ${prev_vrpath_dir_id:-} ]]; then
        ov_set+=("_BSB_EXPECTED_VRPATH_DIR_ID=$prev_vrpath_dir_id")
        if [[ -n ${prev_vrpath_dir_fsid:-} ]]; then
            ov_set+=("_BSB_EXPECTED_VRPATH_DIR_FSID=$prev_vrpath_dir_fsid")
        else
            ov_unset+=("-u" "_BSB_EXPECTED_VRPATH_DIR_FSID")
        fi
        if [[ -n ${prev_vrpath_dir:-} ]]; then
            ov_set+=("_BSB_EXPECTED_VRPATH_DIR=$prev_vrpath_dir")
        else
            ov_unset+=("-u" "_BSB_EXPECTED_VRPATH_DIR")
        fi
        if [[ -n ${prev_vrpath_config:-} ]]; then
            ov_set+=("_BSB_EXPECTED_VRPATH_CONFIG=$prev_vrpath_config")
        else
            ov_unset+=("-u" "_BSB_EXPECTED_VRPATH_CONFIG")
        fi
        if [[ -n ${prev_vrpath_file:-} ]]; then
            ov_set+=("_BSB_EXPECTED_VRPATH_FILE=$prev_vrpath_file")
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
    env "${ov_unset[@]}" "${ov_set[@]}" python3 -I -B "$scripts_src/openvrpaths.py" "$@"
}

if (( ! repair )); then
    run_openvrpaths check "$driver"
fi

configure_settings() {
    local mode=$1
    python3 -I -B - "$mode" "$settings" <<'PY'
import json
import math
import ntpath
import os
import stat
import sys

mode, path = sys.argv[1], sys.argv[2]
parent = os.path.dirname(path) or "."
base = os.path.basename(path)
bak_base = base + ".bsb-et-bak"
want_steamvr = r"C:\bsb-steamvr"

def is_shadow_path(val):
    return (
        isinstance(val, str)
        and ntpath.normpath(val.replace("/", "\\")).casefold() == want_steamvr.casefold()
    )

want_et = {
    "et_enabled": True,
    "et_publish_vrcft": True,
    "et_use_cpu": True,
    "et_require_steamvr_presence": False,
    "et_left_eye_enabled": True,
    "et_right_eye_enabled": True,
}

def fail(msg):
    print(f"install: {msg}", file=sys.stderr)
    sys.exit(1)

def reject_constant(token):
    raise ValueError(f"non-standard JSON constant {token!r}")

def parse_finite_float(token):
    val = float(token)
    if not math.isfinite(val):
        raise ValueError(f"non-finite JSON float {token!r}")
    return val

def write_atomic(pfd, target_name, payload_bytes):
    for _ in range(16):
        tmp_name = f".{target_name}.{os.getpid()}.{os.urandom(6).hex()}"
        try:
            tfd = os.open(
                tmp_name,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                0o600,
                dir_fd=pfd,
            )
            break
        except FileExistsError:
            continue
    else:
        fail(f"failed to create temp file in {parent}")
    try:
        os.fchmod(tfd, 0o600)
        tf = os.fdopen(tfd, "wb")
        tfd = -1
        with tf:
            tf.write(payload_bytes)
            tf.flush()
            os.fsync(tf.fileno())
        return tmp_name
    except Exception:
        try:
            os.unlink(tmp_name, dir_fd=pfd)
        except OSError:
            pass
        raise
    finally:
        if tfd >= 0:
            os.close(tfd)

try:
    pfd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
except OSError as exc:
    fail(f"failed to open settings directory {parent}: {exc}")

try:
    try:
        bak_st = os.lstat(bak_base, dir_fd=pfd)
    except FileNotFoundError:
        bak_st = None
    if bak_st is not None:
        if not stat.S_ISREG(bak_st.st_mode) or bak_st.st_uid != os.geteuid():
            fail(f"refusing unsafe settings backup path: {os.path.join(parent, bak_base)}")
        if mode == "apply" and (stat.S_IMODE(bak_st.st_mode) & 0o077) != 0:
            bfd = os.open(bak_base, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=pfd)
            try:
                bst = os.fstat(bfd)
                if not stat.S_ISREG(bst.st_mode) or bst.st_uid != os.geteuid():
                    fail(f"refusing unsafe settings backup path: {os.path.join(parent, bak_base)}")
                os.fchmod(bfd, 0o600)
            finally:
                os.close(bfd)

    try:
        lst = os.lstat(base, dir_fd=pfd)
    except FileNotFoundError:
        if mode == "apply":
            print("install: note: beyond_settings.json not found yet; launch Bigscreen Beyond Utility once, close it, and re-run install.sh")
        sys.exit(0)
    if stat.S_ISLNK(lst.st_mode):
        fail(f"refusing symlinked settings file: {path}")
    if not stat.S_ISREG(lst.st_mode):
        fail(f"settings path is not a regular file: {path}")

    try:
        fd = os.open(base, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=pfd)
    except OSError as exc:
        fail(f"failed to open {path}: {exc}")
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            fail(f"settings path is not a regular file: {path}")
        orig_id = (st.st_dev, st.st_ino, st.st_mtime_ns, st.st_size)
        f = os.fdopen(fd, "rb")
        fd = -1
        with f:
            raw = f.read()
    finally:
        if fd >= 0:
            os.close(fd)

    try:
        data = json.loads(
            raw.decode("utf-8-sig"),
            parse_constant=reject_constant,
            parse_float=parse_finite_float,
        )
    except (UnicodeDecodeError, ValueError) as exc:
        fail(f"invalid JSON in {path}: {exc}")
    if not isinstance(data, dict):
        fail(f"expected JSON object in {path}")
    et = data.get("eyetracking")
    if et is not None and not isinstance(et, dict):
        fail(f"expected 'eyetracking' JSON object in {path}")

    et_obj = et if isinstance(et, dict) else {}
    needs_update = (
        data.get("steamvr_path") != want_steamvr
        or not isinstance(et, dict)
        or any(et_obj.get(k) is not v for k, v in want_et.items())
    )
    if mode == "check":
        if needs_update and not os.access(parent, os.W_OK):
            fail(f"settings directory is not writable: {parent}")
        sys.exit(0)

    if not needs_update:
        sys.exit(0)

    if not is_shadow_path(data.get("steamvr_path")):
        tmp_bak = write_atomic(pfd, bak_base, raw)
        try:
            os.replace(tmp_bak, bak_base, src_dir_fd=pfd, dst_dir_fd=pfd)
        except Exception:
            try:
                os.unlink(tmp_bak, dir_fd=pfd)
            except OSError:
                pass
            raise
        print(f"install: backed up beyond_settings.json to {bak_base} (mode 0600)")

    data["steamvr_path"] = want_steamvr
    data["eyetracking"] = et_obj
    for k, v in want_et.items():
        et_obj[k] = v

    out = (json.dumps(data, indent=4, ensure_ascii=True, allow_nan=False) + "\n").encode("utf-8")
    tmp_set = write_atomic(pfd, base, out)
    try:
        cur = os.lstat(base, dir_fd=pfd)
        if (cur.st_dev, cur.st_ino, cur.st_mtime_ns, cur.st_size) != orig_id:
            fail(f"beyond_settings.json changed during install; close Bigscreen Beyond Utility and retry")
        os.replace(tmp_set, base, src_dir_fd=pfd, dst_dir_fd=pfd)
    except BaseException:
        try:
            os.unlink(tmp_set, dir_fd=pfd)
        except OSError:
            pass
        raise
    print("install: updated beyond_settings.json (steamvr_path + eye-tracking keys)")
finally:
    os.close(pfd)
PY
}

if (( ! repair )) && [[ ${BSB_CONFIGURE_SETTINGS:-1} != 0 ]]; then
    configure_settings check
fi

deploy_file() {
    local src=$1
    local dst=$2
    local dst_dir=${dst%/*}
    if [[ -f $dst && ! -L $dst && -x $dst &&
          $(stat -c '%u' "$dst") -eq $(id -u) &&
          $(stat -c '%a' "$dst") == 755 ]]; then
        if [[ $src -ef $dst ]] || cmp -s -- "$src" "$dst"; then
            return 0
        fi
    fi
    tmp=$(mktemp "$dst_dir/.bsb-et-deploy.XXXXXX")
    install -m 755 "$src" "$tmp"
    mv -fT -- "$tmp" "$dst"
    tmp=
}

build_shadow_stage() {
    local stage_dir=$1
    python3 -I -B - "$stage_dir" "$steamvr" "$marker" <<'PY'
import json, os, stat, sys
stage_dir, steamvr, marker = sys.argv[1:4]
os.makedirs(os.path.join(stage_dir, "bin", "win64"), exist_ok=True)

def populate(src_dir, dst_dir, skips):
    links = {}
    try:
        os.lstat(src_dir)
    except FileNotFoundError:
        return links
    st = os.stat(src_dir)
    if not stat.S_ISDIR(st.st_mode) or not os.access(src_dir, os.R_OK | os.X_OK):
        raise OSError(f"unreadable directory: {src_dir}")
    for name in sorted(os.listdir(src_dir)):
        if name in skips:
            continue
        target = os.path.join(src_dir, name)
        os.symlink(target, os.path.join(dst_dir, name))
        links[name] = target
    return links

manifest = {
    "version": 1,
    "links": populate(steamvr, stage_dir, {"bin", marker}),
    "bin_links": populate(os.path.join(steamvr, "bin"), os.path.join(stage_dir, "bin"), {"win64"}),
    "win64_links": populate(
        os.path.join(steamvr, "bin", "win64"),
        os.path.join(stage_dir, "bin", "win64"),
        {"vrpathreg.exe"},
    ),
}
payload = json.dumps(manifest, indent=2, sort_keys=True) + "\n"
mpath = os.path.join(stage_dir, marker)
fd = os.open(mpath, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
try:
    os.fchmod(fd, 0o644)
    with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as tf:
        tf.write(payload)
        tf.flush()
        os.fsync(tf.fileno())
except Exception:
    try:
        os.unlink(mpath)
    except OSError:
        pass
    raise
PY
}

shadow_matches() (
    [[ -f $shadow/$marker && ! -L $shadow/$marker ]] || return 1
    python3 -I -B - "$shadow" "$steamvr" "$marker" <<'PY' || return 1
import json, os, stat, sys
shadow, steamvr, marker = sys.argv[1:4]
mpath = os.path.join(shadow, marker)
try:
    for d in (shadow, os.path.join(shadow, "bin"), os.path.join(shadow, "bin", "win64")):
        st = os.lstat(d)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode) or not os.access(d, os.R_OK | os.X_OK):
            sys.exit(1)
    fd = os.open(mpath, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        mst = os.fstat(fd)
        if not stat.S_ISREG(mst.st_mode):
            sys.exit(1)
        with os.fdopen(fd, "r", encoding="utf-8") as mf:
            fd = -1
            obj = json.load(mf)
    finally:
        if fd >= 0:
            os.close(fd)
except (OSError, UnicodeDecodeError, ValueError):
    sys.exit(1)

if not isinstance(obj, dict) or obj.get("version") != 1 or obj.get("preserved") is True:
    sys.exit(1)

levels = (
    (shadow, steamvr, {"bin", marker}, obj.get("links")),
    (os.path.join(shadow, "bin"), os.path.join(steamvr, "bin"), {"win64"}, obj.get("bin_links")),
    (os.path.join(shadow, "bin", "win64"), os.path.join(steamvr, "bin", "win64"), {"vrpathreg.exe"}, obj.get("win64_links")),
)
for dst_dir, src_dir, skips, rec in levels:
    if not isinstance(rec, dict):
        sys.exit(1)
    src_exists = True
    try:
        os.lstat(src_dir)
    except FileNotFoundError:
        src_exists = False
    except OSError:
        sys.exit(1)
    if src_exists:
        try:
            sst = os.stat(src_dir)
            if not stat.S_ISDIR(sst.st_mode) or not os.access(src_dir, os.R_OK | os.X_OK):
                sys.exit(1)
            src_names = set(os.listdir(src_dir)) - skips
        except OSError:
            sys.exit(1)
    else:
        src_names = set()
    expected = {name: os.path.join(src_dir, name) for name in src_names}
    if rec != expected:
        sys.exit(1)
    for name, target in expected.items():
        dst_entry = os.path.join(dst_dir, name)
        try:
            if not os.path.islink(dst_entry) or os.readlink(dst_entry) != target:
                sys.exit(1)
        except OSError:
            sys.exit(1)
PY
    [[ -f $shadow/bin/win64/vrpathreg.exe && ! -L $shadow/bin/win64/vrpathreg.exe &&
       -x $shadow/bin/win64/vrpathreg.exe &&
       $(stat -c '%u' "$shadow/bin/win64/vrpathreg.exe") -eq $(id -u) &&
       $(stat -c '%a' "$shadow/bin/win64/vrpathreg.exe") == 755 ]] || return 1
    cmp -s -- "$bin_src/vrpathreg.exe" "$shadow/bin/win64/vrpathreg.exe"
)

write_scripts_marker() {
    local marker_path=$1
    shift
    python3 -I -B - "$marker_path" "$beyond" "$steamvr" "$marker_compat" "$prefix/drive_c" "$repair" "$vrp_synced" "$@" <<'PY'
import json, os, sys
path, beyond, steamvr, compat, active_dc, repair_flag, vrp_synced = sys.argv[1:8]

def is_dangling(p):
    cur = p.rstrip(os.sep) or os.sep
    while True:
        if os.path.islink(cur) and not os.path.exists(cur):
            return True
        parent = os.path.dirname(cur)
        if parent == cur:
            return False
        cur = parent

prev_targets = {}
prev_shadow_dc = ""
prev_shadow_dc_id = None
prev_shadow_dc_fsid = 0
prev_vrpath_config = ""
prev_vrpath_dir = ""
prev_vrpath_dir_id = None
prev_vrpath_dir_fsid = 0
prev_vrpath_file = ""
prev_games = []
prev_dc_ids = {}
prev_compat_parent_ids = {}

def stat_fsid(p):
    try:
        return int(getattr(os.statvfs(p), "f_fsid", 0))
    except OSError:
        return 0

def game_entry(item, pid=None, pfsid=None):
    if isinstance(item, dict):
        item, pid, pfsid = item.get("path"), item.get("parent_id"), item.get("parent_fsid")
    if not (isinstance(item, str) and "\0" not in item and os.path.isabs(item)):
        return None
    entry = {"path": item}
    if (
        isinstance(pid, list) and len(pid) == 2
        and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in pid)
    ):
        entry["parent_id"] = pid
        if isinstance(pfsid, int) and not isinstance(pfsid, bool) and pfsid > 0:
            entry["parent_fsid"] = pfsid
    return entry

def entry_parent_matches(entry):
    pid = entry.get("parent_id")
    if not pid:
        return True
    p = entry["path"].rstrip(os.sep)
    if not p:
        return False
    parent = os.path.dirname(p)
    try:
        pst = os.stat(parent)
    except OSError:
        return False
    pfsid = entry.get("parent_fsid") or 0
    cur_fsid = stat_fsid(parent) if pfsid else 0
    if pfsid and cur_fsid > 0:
        return (cur_fsid, pst.st_ino) == (pfsid, pid[1])
    return [pst.st_dev, pst.st_ino] == pid

def game_entry_gone(entry):
    if not entry.get("parent_id"):
        return False
    p = entry["path"].rstrip(os.sep)
    if not p:
        return False
    try:
        os.lstat(p)
        return False
    except FileNotFoundError:
        pass
    except OSError:
        return False
    return entry_parent_matches(entry)

if os.path.isfile(path) and not os.path.islink(path):
    try:
        with open(path, encoding="utf-8") as old_f:
            old_obj = json.load(old_f)
        if isinstance(old_obj, dict):
            prev_games.append(game_entry(
                old_obj.get("beyond"), old_obj.get("beyond_parent_id"), old_obj.get("beyond_parent_fsid")
            ))
            osb = old_obj.get("stale_beyond")
            prev_games.extend(game_entry(item) for item in (osb if isinstance(osb, list) else []))
            oc = old_obj.get("compat_data")
            ot = old_obj.get("compat_data_target")
            if isinstance(oc, str) and "\0" not in oc and isinstance(ot, str) and "\0" not in ot and os.path.isabs(ot):
                prev_targets[oc] = ot
            osdc = old_obj.get("shadow_drive_c")
            if isinstance(osdc, str) and "\0" not in osdc and os.path.isabs(osdc):
                prev_shadow_dc = osdc
                osdid = old_obj.get("shadow_drive_c_id")
                if (
                    isinstance(osdid, list) and len(osdid) == 2
                    and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in osdid)
                ):
                    prev_shadow_dc_id = osdid
                osdfsid = old_obj.get("shadow_drive_c_fsid")
                if isinstance(osdfsid, int) and not isinstance(osdfsid, bool) and osdfsid > 0:
                    prev_shadow_dc_fsid = osdfsid
            ovc = old_obj.get("vrpath_config")
            if isinstance(ovc, str) and "\0" not in ovc and os.path.isabs(ovc):
                prev_vrpath_config = ovc
            ovf = old_obj.get("vrpath_file")
            if isinstance(ovf, str) and "\0" not in ovf and os.path.isabs(ovf):
                prev_vrpath_file = ovf
            ovd = old_obj.get("vrpath_dir")
            ovid = old_obj.get("vrpath_dir_id")
            if (
                isinstance(ovd, str) and "\0" not in ovd and os.path.isabs(ovd)
                and isinstance(ovid, list) and len(ovid) == 2
                and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in ovid)
            ):
                prev_vrpath_dir = ovd
                prev_vrpath_dir_id = ovid
                ovfsid = old_obj.get("vrpath_dir_fsid")
                if isinstance(ovfsid, int) and not isinstance(ovfsid, bool) and ovfsid > 0:
                    prev_vrpath_dir_fsid = ovfsid
            st_map = old_obj.get("stale_compat_targets")
            if isinstance(st_map, dict):
                for k, v in st_map.items():
                    if isinstance(k, str) and "\0" not in k and isinstance(v, str) and "\0" not in v and os.path.isabs(v):
                        prev_targets[k] = v
            sd_map = old_obj.get("stale_drive_c_ids")
            if isinstance(sd_map, dict):
                for k, v in sd_map.items():
                    if (
                        isinstance(k, str) and "\0" not in k and os.path.isabs(k)
                        and isinstance(v, dict)
                        and isinstance(v.get("id"), list) and len(v["id"]) == 2
                        and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in v["id"])
                    ):
                        ent = {"id": v["id"]}
                        vfsid = v.get("fsid")
                        if isinstance(vfsid, int) and not isinstance(vfsid, bool) and vfsid > 0:
                            ent["fsid"] = vfsid
                        prev_dc_ids[k] = ent
            if prev_shadow_dc and prev_shadow_dc_id is not None:
                ent = {"id": prev_shadow_dc_id}
                if prev_shadow_dc_fsid > 0:
                    ent["fsid"] = prev_shadow_dc_fsid
                prev_dc_ids[prev_shadow_dc] = ent
            cp_map = old_obj.get("stale_compat_parent_ids")
            if isinstance(cp_map, dict):
                for k, v in cp_map.items():
                    if (
                        isinstance(k, str) and "\0" not in k and os.path.isabs(k)
                        and isinstance(v, dict)
                        and isinstance(v.get("id"), list) and len(v["id"]) == 2
                        and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in v["id"])
                    ):
                        ent = {"id": v["id"]}
                        vfsid = v.get("fsid")
                        if isinstance(vfsid, int) and not isinstance(vfsid, bool) and vfsid > 0:
                            ent["fsid"] = vfsid
                        prev_compat_parent_ids[k] = ent
            old_cpid = old_obj.get("compat_parent_id")
            if (
                isinstance(oc, str) and "\0" not in oc and os.path.isabs(oc)
                and isinstance(old_cpid, list) and len(old_cpid) == 2
                and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in old_cpid)
            ):
                ent = {"id": old_cpid}
                old_cpfsid = old_obj.get("compat_parent_fsid")
                if isinstance(old_cpfsid, int) and not isinstance(old_cpfsid, bool) and old_cpfsid > 0:
                    ent["fsid"] = old_cpfsid
                prev_compat_parent_ids[oc] = ent
    except (OSError, ValueError):
        pass

compat_canon = os.path.realpath(compat)
dc_canon = os.path.realpath(active_dc)
stale = []
stale_targets = {}
seen_raw = set()
seen_canon = set()
stale_dcs = []
seen_dc_raw = set()
seen_dc_canon = set()
for arg in sys.argv[8:]:
    if arg.startswith("D/"):
        dc_item = arg[1:]
        if not (dc_item and "\0" not in dc_item and os.path.isabs(dc_item)):
            continue
        if is_dangling(dc_item):
            if dc_item not in seen_dc_raw:
                seen_dc_raw.add(dc_item)
                stale_dcs.append(dc_item)
        else:
            rp = os.path.realpath(dc_item)
            if rp != dc_canon and dc_item not in seen_dc_raw and rp not in seen_dc_canon:
                seen_dc_raw.add(dc_item)
                seen_dc_canon.add(rp)
                stale_dcs.append(rp)
        continue
    item = arg[1:] if arg.startswith("C/") else arg
    if not (item and "\0" not in item and os.path.isabs(item)):
        continue
    if is_dangling(item):
        if item not in seen_raw:
            seen_raw.add(item)
            stale.append(item)
            if item in prev_targets:
                stale_targets[item] = prev_targets[item]
    else:
        rp = os.path.realpath(item)
        if rp != compat_canon and item not in seen_raw and rp not in seen_canon:
            seen_raw.add(item)
            seen_canon.add(rp)
            stale.append(item)
            if rp != item:
                stale_targets[item] = rp
obj = {
    "beyond": beyond,
    "steamvr": steamvr,
    "compat_data": compat,
    "compat_data_target": compat_canon,
}
try:
    beyond_parent = os.path.dirname(beyond)
    bp_st = os.stat(beyond_parent)
    obj["beyond_parent_id"] = [bp_st.st_dev, bp_st.st_ino]
    bp_fsid = stat_fsid(beyond_parent)
    if bp_fsid > 0:
        obj["beyond_parent_fsid"] = bp_fsid
except OSError:
    pass
try:
    compat_parent = os.path.dirname(compat.rstrip(os.sep))
    if compat_parent:
        cp_st = os.stat(compat_parent)
        obj["compat_parent_id"] = [cp_st.st_dev, cp_st.st_ino]
        cp_fsid = stat_fsid(compat_parent)
        if cp_fsid > 0:
            obj["compat_parent_fsid"] = cp_fsid
except OSError:
    pass
if os.path.isdir(active_dc):
    obj["shadow_drive_c"] = dc_canon
    try:
        dc_st = os.stat(active_dc)
        obj["shadow_drive_c_id"] = [dc_st.st_dev, dc_st.st_ino]
        dc_fsid = stat_fsid(active_dc)
        if dc_fsid > 0:
            obj["shadow_drive_c_fsid"] = dc_fsid
    except OSError:
        if prev_shadow_dc and os.path.realpath(prev_shadow_dc) == dc_canon and prev_shadow_dc_id is not None:
            obj["shadow_drive_c_id"] = prev_shadow_dc_id
            if prev_shadow_dc_fsid > 0:
                obj["shadow_drive_c_fsid"] = prev_shadow_dc_fsid
elif prev_shadow_dc and (prev_shadow_dc == active_dc or os.path.realpath(prev_shadow_dc) == dc_canon):
    obj["shadow_drive_c"] = prev_shadow_dc
    if prev_shadow_dc_id is not None:
        obj["shadow_drive_c_id"] = prev_shadow_dc_id
    if prev_shadow_dc_fsid > 0:
        obj["shadow_drive_c_fsid"] = prev_shadow_dc_fsid
vrp_override = os.environ.get("VR_PATHREG_OVERRIDE")
if vrp_override:
    vrp_raw = os.path.expanduser(vrp_override)
else:
    xdg_cfg = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
    vrp_raw = os.path.join(xdg_cfg, "openvr", "openvrpaths.vrpath")
vrp_cfg = vrp_raw if os.path.isabs(vrp_raw) else os.path.join(os.getcwd(), vrp_raw)
vrp_path = os.path.realpath(vrp_cfg)
if repair_flag == "1" and prev_vrpath_dir and prev_vrpath_dir_id is not None:
    if prev_vrpath_config:
        obj["vrpath_config"] = prev_vrpath_config
    if prev_vrpath_file:
        obj["vrpath_file"] = prev_vrpath_file
    obj["vrpath_dir"] = prev_vrpath_dir
    obj["vrpath_dir_id"] = prev_vrpath_dir_id
    if prev_vrpath_dir_fsid > 0:
        obj["vrpath_dir_fsid"] = prev_vrpath_dir_fsid
elif os.path.isfile(vrp_path):
    try:
        vdir = os.path.dirname(vrp_path)
        vst = os.stat(vdir)
        obj["vrpath_config"] = vrp_cfg
        obj["vrpath_file"] = vrp_path
        obj["vrpath_dir"] = vdir
        obj["vrpath_dir_id"] = [vst.st_dev, vst.st_ino]
        vfsid = stat_fsid(vdir)
        if vfsid > 0:
            obj["vrpath_dir_fsid"] = vfsid
    except OSError:
        if prev_vrpath_dir and prev_vrpath_dir_id is not None:
            if prev_vrpath_config:
                obj["vrpath_config"] = prev_vrpath_config
            if prev_vrpath_file:
                obj["vrpath_file"] = prev_vrpath_file
            obj["vrpath_dir"] = prev_vrpath_dir
            obj["vrpath_dir_id"] = prev_vrpath_dir_id
            if prev_vrpath_dir_fsid > 0:
                obj["vrpath_dir_fsid"] = prev_vrpath_dir_fsid
elif prev_vrpath_dir and prev_vrpath_dir_id is not None:
    if prev_vrpath_config:
        obj["vrpath_config"] = prev_vrpath_config
    if prev_vrpath_file:
        obj["vrpath_file"] = prev_vrpath_file
    obj["vrpath_dir"] = prev_vrpath_dir
    obj["vrpath_dir_id"] = prev_vrpath_dir_id
    if prev_vrpath_dir_fsid > 0:
        obj["vrpath_dir_fsid"] = prev_vrpath_dir_fsid
if stale:
    obj["stale_compat_data"] = stale
if stale_targets:
    obj["stale_compat_targets"] = stale_targets
if stale_dcs:
    obj["stale_drive_c"] = stale_dcs
if prev_dc_ids:
    kept_dc_keys = set()
    for c in stale:
        kept_dc_keys.add(os.path.normpath(os.path.join(c, "pfx", "drive_c")))
        if not is_dangling(c):
            kept_dc_keys.add(os.path.realpath(os.path.join(c, "pfx", "drive_c")))
    for v in stale_targets.values():
        kept_dc_keys.add(os.path.normpath(os.path.join(v, "pfx", "drive_c")))
        if not is_dangling(v):
            kept_dc_keys.add(os.path.realpath(os.path.join(v, "pfx", "drive_c")))
    for d in stale_dcs:
        kept_dc_keys.add(os.path.normpath(d))
        if not is_dangling(d):
            kept_dc_keys.add(os.path.realpath(d))
    stale_dc_ids = {}
    for k, v in prev_dc_ids.items():
        kn = os.path.normpath(k)
        kr = os.path.realpath(k) if not is_dangling(k) else kn
        if (kn in kept_dc_keys or kr in kept_dc_keys) and kr != dc_canon:
            stale_dc_ids[k] = v
    if stale_dc_ids:
        obj["stale_drive_c_ids"] = stale_dc_ids
if prev_compat_parent_ids and stale:
    kept_c_keys = {os.path.normpath(c) for c in stale}
    stale_cp_ids = {}
    for k, v in prev_compat_parent_ids.items():
        kn = os.path.normpath(k)
        if kn in kept_c_keys and (is_dangling(k) or os.path.realpath(k) != compat_canon):
            stale_cp_ids[k] = v
    if stale_cp_ids:
        obj["stale_compat_parent_ids"] = stale_cp_ids
stale_beyond = []
beyond_canon = os.path.realpath(beyond)
seen_beyond_raw = {beyond}
seen_beyond_canon = {beyond_canon}
for entry in prev_games:
    if not entry:
        continue
    ep = entry["path"]
    if ep in seen_beyond_raw:
        continue
    same_parent = entry_parent_matches(entry)
    rp = os.path.realpath(ep)
    if same_parent and rp in seen_beyond_canon:
        continue
    if vrp_synced == "1" and game_entry_gone(entry):
        continue
    seen_beyond_raw.add(ep)
    if same_parent and rp:
        seen_beyond_canon.add(rp)
    stale_beyond.append(entry)
if stale_beyond:
    obj["stale_beyond"] = stale_beyond
payload = json.dumps(obj, indent=2, sort_keys=True) + "\n"
if os.path.isfile(path) and not os.path.islink(path):
    try:
        st = os.lstat(path)
        if (st.st_uid == os.geteuid() and (st.st_mode & 0o022) == 0):
            with open(path, encoding="utf-8") as f:
                if f.read() == payload:
                    sys.exit(0)
    except OSError:
        pass
parent = os.path.dirname(path)
base = os.path.basename(path)
tmp = os.path.join(parent, f".{base}.{os.getpid()}.tmp")
fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
try:
    os.fchmod(fd, 0o644)
    with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as tf:
        tf.write(payload)
        tf.flush()
        os.fsync(tf.fileno())
    os.replace(tmp, path)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
}

record_pending_in_marker() {
    local marker_path=$1
    local dir=${marker_path%/*}
    local dir_uid dir_mode
    [[ -d $dir && ! -L $dir && -f $marker_path && ! -L $marker_path ]] || return 0
    dir_uid=$(stat -c '%u' "$dir")
    dir_mode=$((8#$(stat -c '%a' "$dir")))
    if [[ $dir_uid -ne $(id -u) ]] || (( (dir_mode & 0022) != 0 )); then
        return 0
    fi
    python3 -I -B - "$marker_path" "$2" "$3" "$4" <<'PY'
import json, os, stat, sys
path, new_compat, new_dc, new_beyond = sys.argv[1:5]

def valid_abs(val):
    return isinstance(val, str) and "\0" not in val and os.path.isabs(val)

fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid():
        sys.exit(0)
    with os.fdopen(fd, "r", encoding="utf-8") as f:
        fd = -1
        raw = f.read()
finally:
    if fd >= 0:
        os.close(fd)

obj = json.loads(raw)
if not isinstance(obj, dict):
    raise ValueError("marker root must be a JSON object")

new_compat_canon = os.path.realpath(new_compat) if new_compat else ""
new_dc_canon = os.path.realpath(new_dc) if new_dc else ""

known_compats = set()
for k in ("compat_data", "compat_data_target"):
    v = obj.get(k)
    if valid_abs(v):
        known_compats.add(os.path.realpath(v))
stale = list(obj.get("stale_compat_data") or [])
for item in stale:
    if valid_abs(item):
        known_compats.add(os.path.realpath(item))
stale_targets = dict(obj.get("stale_compat_targets") or {})
for v in stale_targets.values():
    if valid_abs(v):
        known_compats.add(os.path.realpath(v))

changed = False
new_compat_added = False
if valid_abs(new_compat) and new_compat_canon not in known_compats:
    stale.append(new_compat)
    if new_compat_canon != new_compat:
        stale_targets[new_compat] = new_compat_canon
    obj["stale_compat_data"] = stale
    if stale_targets:
        obj["stale_compat_targets"] = stale_targets
    cp_ids = dict(obj.get("stale_compat_parent_ids") or {})
    cp_parent = os.path.dirname(new_compat.rstrip(os.sep))
    if cp_parent and new_compat not in cp_ids:
        try:
            cp_st = os.stat(cp_parent)
            if stat.S_ISDIR(cp_st.st_mode):
                ent = {"id": [cp_st.st_dev, cp_st.st_ino]}
                try:
                    cp_fsid = int(getattr(os.statvfs(cp_parent), "f_fsid", 0))
                except OSError:
                    cp_fsid = 0
                if cp_fsid > 0:
                    ent["fsid"] = cp_fsid
                cp_ids[new_compat] = ent
                obj["stale_compat_parent_ids"] = cp_ids
        except OSError:
            pass
    new_compat_added = True
    changed = True

known_dcs = set()
sdc = obj.get("shadow_drive_c")
if valid_abs(sdc):
    known_dcs.add(os.path.realpath(sdc))
elif valid_abs(obj.get("compat_data")):
    known_dcs.add(os.path.realpath(os.path.join(obj["compat_data"], "pfx", "drive_c")))
stale_dcs = list(obj.get("stale_drive_c") or [])
for item in stale_dcs:
    if valid_abs(item):
        known_dcs.add(os.path.realpath(item))
default_new_dc = os.path.normpath(os.path.join(new_compat_canon, "pfx", "drive_c"))
if valid_abs(new_dc_canon) and new_dc_canon not in known_dcs and (
    not new_compat_added or new_dc_canon != default_new_dc
):
    stale_dcs.append(new_dc_canon)
    obj["stale_drive_c"] = stale_dcs
    changed = True
if valid_abs(new_dc_canon) and (not valid_abs(sdc) or os.path.realpath(sdc) != new_dc_canon):
    sd_ids = dict(obj.get("stale_drive_c_ids") or {})
    if new_dc_canon not in sd_ids:
        try:
            dc_st = os.stat(new_dc_canon)
            if stat.S_ISDIR(dc_st.st_mode):
                ent = {"id": [dc_st.st_dev, dc_st.st_ino]}
                try:
                    dc_fsid = int(getattr(os.statvfs(new_dc_canon), "f_fsid", 0))
                except OSError:
                    dc_fsid = 0
                if dc_fsid > 0:
                    ent["fsid"] = dc_fsid
                sd_ids[new_dc_canon] = ent
                obj["stale_drive_c_ids"] = sd_ids
                changed = True
        except OSError:
            pass

if valid_abs(new_beyond):
    new_beyond_canon = os.path.realpath(new_beyond)
    games = list(obj.get("stale_beyond") or [])
    def parent_matches(gpath, pid, pfsid):
        if not (isinstance(pid, list) and len(pid) == 2):
            return True
        parent = os.path.dirname(gpath.rstrip(os.sep))
        try:
            pst = os.stat(parent)
        except OSError:
            return False
        cur_fsid = 0
        if isinstance(pfsid, int) and not isinstance(pfsid, bool) and pfsid > 0:
            try:
                cur_fsid = int(getattr(os.statvfs(parent), "f_fsid", 0))
            except OSError:
                cur_fsid = 0
            if cur_fsid > 0:
                return (cur_fsid, pst.st_ino) == (pfsid, pid[1])
        return [pst.st_dev, pst.st_ino] == pid
    known_games = set()
    if valid_abs(obj.get("beyond")):
        known_games.add(obj["beyond"])
        if parent_matches(obj["beyond"], obj.get("beyond_parent_id"), obj.get("beyond_parent_fsid")):
            known_games.add(os.path.realpath(obj["beyond"]))
    for item in games:
        if isinstance(item, dict):
            gpath, gpid, gpfsid = item.get("path"), item.get("parent_id"), item.get("parent_fsid")
        else:
            gpath, gpid, gpfsid = item, None, None
        if valid_abs(gpath):
            known_games.add(gpath)
            if parent_matches(gpath, gpid, gpfsid):
                known_games.add(os.path.realpath(gpath))
    if new_beyond_canon not in known_games:
        entry = {"path": new_beyond_canon}
        try:
            gparent = os.path.dirname(new_beyond_canon)
            gst = os.stat(gparent)
            entry["parent_id"] = [gst.st_dev, gst.st_ino]
            gfsid = int(getattr(os.statvfs(gparent), "f_fsid", 0))
            if gfsid > 0:
                entry["parent_fsid"] = gfsid
        except OSError:
            pass
        obj["stale_beyond"] = games + [entry]
        changed = True

if not changed:
    sys.exit(0)

payload = json.dumps(obj, indent=2, sort_keys=True) + "\n"
if payload == raw:
    sys.exit(0)
parent = os.path.dirname(path)
base = os.path.basename(path)
tmp = os.path.join(parent, f".{base}.{os.getpid()}.tmp")
wfd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
try:
    os.fchmod(wfd, 0o644)
    with os.fdopen(wfd, "w", encoding="utf-8", newline="\n") as tf:
        tf.write(payload)
        tf.flush()
        os.fsync(tf.fileno())
    os.replace(tmp, path)
except Exception:
    try:
        os.unlink(tmp)
    except OSError:
        pass
    raise
PY
}

record_pending_shadow_in_marker() {
    record_pending_in_marker "$1" "$marker_compat" "$prefix/drive_c" ""
}

prev_marker=$lookup_marker
prev_driver=
prev_drivers=()
vrp_synced=0
prev_steamvr=
prev_dc_recorded=0
prev_dc_id=
prev_dc_fsid=
prev_vrpath_config=
prev_vrpath_dir=
prev_vrpath_dir_id=
prev_vrpath_dir_fsid=
prev_vrpath_file=
marker_compat=$compat_data
prev_compats=()
prev_drive_cs=()
if [[ -f $prev_marker && ! -L $prev_marker ]]; then
    prev_beyond=
    prev_logical_compat=
    prev_stale_item=
    if ! {
        IFS= read -r -d '' prev_beyond &&
        IFS= read -r -d '' prev_logical_compat &&
        IFS= read -r -d '' prev_steamvr &&
        IFS= read -r -d '' prev_dc_recorded &&
        IFS= read -r -d '' prev_dc_id &&
        IFS= read -r -d '' prev_dc_fsid &&
        IFS= read -r -d '' prev_vrpath_config &&
        IFS= read -r -d '' prev_vrpath_dir &&
        IFS= read -r -d '' prev_vrpath_dir_id &&
        IFS= read -r -d '' prev_vrpath_dir_fsid &&
        IFS= read -r -d '' prev_vrpath_file &&
        while IFS= read -r -d '' prev_stale_item; do
            case $prev_stale_item in
                C/*) prev_compats+=("${prev_stale_item#C}") ;;
                D/*) prev_drive_cs+=("${prev_stale_item#D}") ;;
                G/*) prev_drivers+=("${prev_stale_item#G}/bin/eyetracking/ETDriver") ;;
            esac
        done
    } < <(python3 -I -B - "$prev_marker" "$compat_data" "$prefix/drive_c" "$beyond" <<'PY'
import json, os, stat, sys
marker_path, active_compat, active_dc, active_beyond = sys.argv[1:5]

def is_dangling(p):
    cur = p.rstrip(os.sep) or os.sep
    while True:
        if os.path.islink(cur) and not os.path.exists(cur):
            return True
        parent = os.path.dirname(cur)
        if parent == cur:
            return False
        cur = parent

def valid_abs(val):
    return isinstance(val, str) and "\0" not in val and os.path.isabs(val)

def validate_marker(obj):
    if not isinstance(obj, dict):
        raise ValueError("marker root must be a JSON object")
    for k in ("beyond", "steamvr", "compat_data", "compat_data_target", "shadow_drive_c", "vrpath_config", "vrpath_dir", "vrpath_file"):
        if k in obj and not valid_abs(obj[k]):
            raise ValueError(f"invalid {k} field in install marker")
    for id_k in ("vrpath_dir_id", "shadow_drive_c_id", "beyond_parent_id", "compat_parent_id"):
        if id_k in obj:
            vid = obj[id_k]
            if (
                not isinstance(vid, list)
                or len(vid) != 2
                or any(not isinstance(x, int) or isinstance(x, bool) or x < 0 for x in vid)
            ):
                raise ValueError(f"invalid {id_k} field in install marker")
    for fsid_k in ("vrpath_dir_fsid", "shadow_drive_c_fsid", "beyond_parent_fsid", "compat_parent_fsid"):
        if fsid_k in obj:
            fval = obj[fsid_k]
            if not isinstance(fval, int) or isinstance(fval, bool) or fval < 0:
                raise ValueError(f"invalid {fsid_k} field in install marker")
    for k in ("stale_compat_data", "stale_drive_c"):
        if k in obj:
            val = obj[k]
            if not isinstance(val, list) or any(not valid_abs(x) for x in val):
                raise ValueError(f"invalid {k} field in install marker")
    if "stale_beyond" in obj:
        games = obj["stale_beyond"]
        if not isinstance(games, list) or any(
            not (valid_abs(g) or (
                isinstance(g, dict) and valid_abs(g.get("path"))
                and ("parent_id" not in g or (
                    isinstance(g["parent_id"], list) and len(g["parent_id"]) == 2
                    and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in g["parent_id"])
                ))
                and ("parent_fsid" not in g or (
                    isinstance(g["parent_fsid"], int) and not isinstance(g["parent_fsid"], bool) and g["parent_fsid"] >= 0
                ))
            ))
            for g in games
        ):
            raise ValueError("invalid stale_beyond field in install marker")
    if "stale_compat_targets" in obj:
        st_map = obj["stale_compat_targets"]
        if not isinstance(st_map, dict) or any(
            not valid_abs(k) or not valid_abs(v) for k, v in st_map.items()
        ):
            raise ValueError("invalid stale_compat_targets field in install marker")
    for map_k in ("stale_drive_c_ids", "stale_compat_parent_ids"):
        if map_k in obj:
            sd_map = obj[map_k]
            if not isinstance(sd_map, dict) or any(
                not valid_abs(k)
                or not isinstance(v, dict)
                or not (
                    isinstance(v.get("id"), list)
                    and len(v["id"]) == 2
                    and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in v["id"])
                )
                or (
                    "fsid" in v
                    and (not isinstance(v["fsid"], int) or isinstance(v["fsid"], bool) or v["fsid"] < 0)
                )
                for k, v in sd_map.items()
            ):
                raise ValueError(f"invalid {map_k} field in install marker")

active_canon = os.path.realpath(active_compat)
active_dc_canon = os.path.realpath(active_dc)
prev_beyond = ""
logical_compat = ""
prev_steamvr = ""
recorded_dc = False
expected_dc_id = ""
expected_dc_fsid = ""
prev_vrpath_config = ""
prev_vrpath_dir = ""
prev_vrpath_dir_id = ""
prev_vrpath_dir_fsid = ""
prev_vrpath_file = ""
stale = []
seen_raw = set()
seen_canon = set()
stale_dcs = []
seen_dc_raw = set()
seen_dc_canon = set()

def add_compat(val):
    if not valid_abs(val):
        return
    if is_dangling(val):
        if val not in seen_raw:
            seen_raw.add(val)
            stale.append(val)
    else:
        rp = os.path.realpath(val)
        if rp != active_canon and val not in seen_raw and rp not in seen_canon:
            seen_raw.add(val)
            seen_canon.add(rp)
            stale.append(val)

def add_dc(val):
    if not valid_abs(val):
        return
    if is_dangling(val):
        if val not in seen_dc_raw:
            seen_dc_raw.add(val)
            stale_dcs.append(val)
    else:
        rp = os.path.realpath(val)
        if rp != active_dc_canon and val not in seen_dc_raw and rp not in seen_dc_canon:
            seen_dc_raw.add(val)
            seen_dc_canon.add(rp)
            stale_dcs.append(rp)

try:
    lst = os.lstat(marker_path)
except (FileNotFoundError, NotADirectoryError):
    sys.stdout.write("\0".join(("", "", "", "0", "", "", "", "", "", "", "")) + "\0")
    sys.exit(0)
except OSError as exc:
    print(f"install: cannot inspect install marker {marker_path}: {exc}", file=sys.stderr)
    sys.exit(1)

if stat.S_ISLNK(lst.st_mode) or not stat.S_ISREG(lst.st_mode) or lst.st_uid != os.geteuid():
    sys.stdout.write("\0".join(("", "", "", "0", "", "", "", "", "", "", "")) + "\0")
    sys.exit(0)

try:
    fd = os.open(marker_path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid():
            sys.stdout.write("\0".join(("", "", "", "0", "", "", "", "", "", "", "")) + "\0")
            sys.exit(0)
        with os.fdopen(fd, "r", encoding="utf-8") as f:
            fd = -1
            obj = json.load(f)
        validate_marker(obj)
    finally:
        if fd >= 0:
            os.close(fd)
except (OSError, UnicodeDecodeError, ValueError) as exc:
    print(f"install: failed to read install marker {marker_path}: {exc}", file=sys.stderr)
    sys.exit(1)

val = obj.get("beyond")
if valid_abs(val):
    prev_beyond = os.path.realpath(val)
sv_val = obj.get("steamvr")
if valid_abs(sv_val):
    prev_steamvr = sv_val
if valid_abs(obj.get("vrpath_config")):
    prev_vrpath_config = obj["vrpath_config"]
if valid_abs(obj.get("vrpath_file")):
    prev_vrpath_file = obj["vrpath_file"]
if valid_abs(obj.get("vrpath_dir")):
    prev_vrpath_dir = obj["vrpath_dir"]
vid = obj.get("vrpath_dir_id")
if (
    isinstance(vid, list)
    and len(vid) == 2
    and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in vid)
):
    prev_vrpath_dir_id = f"{vid[0]}:{vid[1]}"
vfsid = obj.get("vrpath_dir_fsid")
if isinstance(vfsid, int) and not isinstance(vfsid, bool) and vfsid > 0:
    prev_vrpath_dir_fsid = str(vfsid)
pc = obj.get("compat_data")
pt = obj.get("compat_data_target")
if valid_abs(pc):
    if not is_dangling(pc) and os.path.realpath(pc) == active_canon:
        if active_compat == active_canon and pc != active_canon:
            logical_compat = pc
    else:
        add_compat(pc)
if valid_abs(pt):
    if not (valid_abs(pc) and os.path.realpath(pc) == os.path.realpath(pt)):
        add_compat(pt)
for item in obj.get("stale_compat_data") or []:
    add_compat(item)
for k, v in (obj.get("stale_compat_targets") or {}).items():
    if not (valid_abs(k) and os.path.realpath(k) == os.path.realpath(v)):
        add_compat(v)
sdc = obj.get("shadow_drive_c")
if valid_abs(sdc):
    if not is_dangling(sdc) and os.path.realpath(sdc) == active_dc_canon:
        recorded_dc = True
        did = obj.get("shadow_drive_c_id")
        if (
            isinstance(did, list)
            and len(did) == 2
            and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in did)
        ):
            expected_dc_id = f"{did[0]}:{did[1]}"
        dfsid = obj.get("shadow_drive_c_fsid")
        if isinstance(dfsid, int) and not isinstance(dfsid, bool) and dfsid > 0:
            expected_dc_fsid = str(dfsid)
    covered_dcs = set()
    for c in stale:
        covered_dcs.add(os.path.normpath(os.path.join(c, "pfx", "drive_c")))
        if not is_dangling(c):
            covered_dcs.add(os.path.realpath(os.path.join(c, "pfx", "drive_c")))
    if os.path.normpath(sdc) not in covered_dcs and os.path.realpath(sdc) not in covered_dcs:
        add_dc(sdc)
for item in obj.get("stale_drive_c") or []:
    add_dc(item)
if not recorded_dc:
    if not valid_abs(sdc):
        for c in (pc, pt):
            if valid_abs(c) and not is_dangling(c):
                if os.path.realpath(os.path.join(c, "pfx", "drive_c")) == active_dc_canon:
                    recorded_dc = True
                    break
    if not recorded_dc:
        for item in obj.get("stale_drive_c") or []:
            if valid_abs(item) and not is_dangling(item) and os.path.realpath(item) == active_dc_canon:
                recorded_dc = True
                break
    if not recorded_dc:
        for item in obj.get("stale_compat_data") or []:
            if valid_abs(item) and not is_dangling(item):
                if os.path.realpath(os.path.join(item, "pfx", "drive_c")) == active_dc_canon:
                    recorded_dc = True
                    break
    if not recorded_dc:
        for v in (obj.get("stale_compat_targets") or {}).values():
            if valid_abs(v) and not is_dangling(v):
                if os.path.realpath(os.path.join(v, "pfx", "drive_c")) == active_dc_canon:
                    recorded_dc = True
                    break
if recorded_dc and not expected_dc_id:
    for k, v in (obj.get("stale_drive_c_ids") or {}).items():
        if valid_abs(k) and (os.path.normpath(k) == active_dc_canon or (not is_dangling(k) and os.path.realpath(k) == active_dc_canon)):
            vid = v.get("id")
            if isinstance(vid, list) and len(vid) == 2:
                expected_dc_id = f"{vid[0]}:{vid[1]}"
            vfsid = v.get("fsid")
            if isinstance(vfsid, int) and not isinstance(vfsid, bool) and vfsid > 0:
                expected_dc_fsid = str(vfsid)
            break
stale_games = []
seen_g = {active_beyond}
for g in obj.get("stale_beyond") or []:
    gp = g.get("path") if isinstance(g, dict) else g
    if valid_abs(gp) and gp not in seen_g:
        seen_g.add(gp)
        stale_games.append(gp)
tagged = ["C" + c for c in stale] + ["D" + d for d in stale_dcs] + ["G" + g for g in stale_games]
sys.stdout.write("\0".join([
    prev_beyond,
    logical_compat,
    prev_steamvr,
    "1" if recorded_dc else "0",
    expected_dc_id,
    expected_dc_fsid,
    prev_vrpath_config,
    prev_vrpath_dir,
    prev_vrpath_dir_id,
    prev_vrpath_dir_fsid,
    prev_vrpath_file,
] + tagged) + "\0")
PY
    ); then
        exit 1
    fi
    if [[ -n $prev_beyond && $prev_beyond != "$beyond" ]]; then
        prev_driver=$prev_beyond/bin/eyetracking/ETDriver
        prev_drivers=("$prev_driver" "${prev_drivers[@]}")
    fi
    if [[ -n $prev_logical_compat ]]; then
        marker_compat=$prev_logical_compat
    fi
fi
if (( has_drive_c && prev_dc_recorded )); then
    python3 -I -B - "$prefix/drive_c" "$prev_dc_id" "$prev_dc_fsid" <<'PY'
import os, sys
dc_dir, exp_id, exp_fsid_s = sys.argv[1:4]
try:
    with os.scandir(dc_dir) as it:
        is_empty = next(it, None) is None
except OSError as exc:
    print(f"install: Proton prefix drive_c is not accessible ({dc_dir}: {exc})", file=sys.stderr)
    sys.exit(1)
if not is_empty:
    sys.exit(0)
if exp_id and ":" in exp_id:
    dev_s, ino_s = exp_id.split(":", 1)
    if dev_s.isdigit() and ino_s.isdigit():
        try:
            st = os.stat(dc_dir)
            if exp_fsid_s.isdigit() and int(exp_fsid_s) > 0:
                try:
                    cur_fsid = int(getattr(os.statvfs(dc_dir), "f_fsid", 0))
                except OSError:
                    cur_fsid = 0
                if cur_fsid > 0:
                    if (cur_fsid, st.st_ino) == (int(exp_fsid_s), int(ino_s)):
                        sys.exit(0)
                    print(
                        f"install: Proton prefix unavailable ({dc_dir} is empty); reconnect it and retry",
                        file=sys.stderr,
                    )
                    sys.exit(4)
            if (st.st_dev, st.st_ino) == (int(dev_s), int(ino_s)):
                sys.exit(0)
        except OSError as exc:
            print(f"install: Proton prefix drive_c is not accessible ({dc_dir}: {exc})", file=sys.stderr)
            sys.exit(1)
print(
    f"install: Proton prefix unavailable ({dc_dir} is empty); reconnect it and retry",
    file=sys.stderr,
)
sys.exit(4)
PY
fi
if (( repair && has_drive_c )); then
    verify_steamvr_readable
fi

remove_marked_shadow() (
    local dir=${1%/}
    local carry_to=${2:-}
    local legacy_steamvr=${3:-${prev_steamvr:-$steamvr}}
    python3 -I -B - "$dir" "$marker" "$carry_to" "$legacy_steamvr" <<'PY'
import json, os, stat, sys
root, marker, carry_to, legacy_steamvr = sys.argv[1:5]
marker_path = os.path.join(root, marker)
try:
    st = os.lstat(root)
    mst = os.lstat(marker_path)
except OSError:
    sys.exit(0)
if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
    sys.exit(0)
if stat.S_ISLNK(mst.st_mode) or not stat.S_ISREG(mst.st_mode):
    sys.exit(0)
if not os.access(root, os.R_OK | os.W_OK | os.X_OK):
    sys.exit(1)

try:
    mfd = os.open(marker_path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        if not stat.S_ISREG(os.fstat(mfd).st_mode):
            sys.exit(1)
        with os.fdopen(mfd, "rb") as mf:
            mfd = -1
            raw_marker = mf.read()
    finally:
        if mfd >= 0:
            os.close(mfd)
except OSError:
    sys.exit(1)

legacy = False
legacy_roots = set()
if legacy_steamvr and os.path.isabs(legacy_steamvr):
    legacy_roots.add(legacy_steamvr.rstrip(os.sep) or os.sep)
    legacy_roots.add(os.path.realpath(legacy_steamvr).rstrip(os.sep) or os.sep)
preserved_only = False
managed = {"root": {}, "bin": {}, "win64": {}}
if raw_marker == b"":
    legacy = True
else:
    try:
        mobj = json.loads(raw_marker.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        print(f"install: unsupported or corrupt shadow marker: {marker_path}", file=sys.stderr)
        sys.exit(1)
    if not isinstance(mobj, dict) or mobj.get("version") != 1:
        print(f"install: unsupported or corrupt shadow marker: {marker_path}", file=sys.stderr)
        sys.exit(1)
    preserved_only = mobj.get("preserved") is True
    for key, dst_k in (("links", "root"), ("bin_links", "bin"), ("win64_links", "win64")):
        val = mobj.get(key)
        if val is None:
            managed[dst_k] = {}
        elif isinstance(val, dict) and all(isinstance(k, str) and isinstance(v, str) for k, v in val.items()):
            managed[dst_k] = val
        else:
            print(f"install: unsupported or corrupt shadow marker: {marker_path}", file=sys.stderr)
            sys.exit(1)

def is_managed_link(level_key, name, full_path):
    if legacy:
        if (
            (level_key == "root" and name in ("bin", marker))
            or (level_key == "bin" and name == "win64")
            or (level_key == "win64" and name == "vrpathreg.exe")
        ):
            return False
        if not legacy_roots:
            return False
        try:
            target = os.readlink(full_path)
        except OSError:
            return False
        sub = () if level_key == "root" else (("bin",) if level_key == "bin" else ("bin", "win64"))
        for lr in legacy_roots:
            if target == os.path.join(lr, *sub, name):
                return True
        return False
    rec = managed[level_key]
    if name not in rec:
        return False
    try:
        return os.readlink(full_path) == rec[name]
    except OSError:
        return False

def clean_level(path, level_key, allow_vrpathreg=False, skip_names=(), carry_sub=None):
    if not os.access(path, os.R_OK | os.W_OK | os.X_OK):
        return False, False
    ok = True
    has_unknown = False
    try:
        entries = list(os.scandir(path))
    except OSError:
        return False, False
    for entry in entries:
        if entry.name in skip_names:
            continue
        if entry.is_symlink() and is_managed_link(level_key, entry.name, entry.path):
            try:
                os.unlink(entry.path)
            except OSError:
                ok = False
        elif (
            allow_vrpathreg
            and not preserved_only
            and entry.name == "vrpathreg.exe"
            and entry.is_file(follow_symlinks=False)
        ):
            try:
                os.unlink(entry.path)
            except OSError:
                ok = False
        else:
            if carry_sub:
                dst_p = os.path.join(carry_sub, entry.name)
                try:
                    os.lstat(dst_p)
                    dst_exists = True
                except FileNotFoundError:
                    dst_exists = False
                except OSError:
                    ok = False
                    continue
                if not dst_exists:
                    try:
                        os.rename(entry.path, dst_p)
                        continue
                    except OSError:
                        if not os.path.lexists(dst_p):
                            ok = False
                            continue
            has_unknown = True
    return ok, has_unknown

ok = True
has_unknown = False
bin_dir = os.path.join(root, "bin")
win64_dir = os.path.join(bin_dir, "win64")

try:
    bst = os.lstat(bin_dir)
except FileNotFoundError:
    bst = None
except OSError:
    bst = None
    ok = False

if bst is not None:
    if stat.S_ISLNK(bst.st_mode):
        # Never follow a symlinked bin into an external tree (e.g. SteamVR/bin).
        if is_managed_link("root", "bin", bin_dir):
            try:
                os.unlink(bin_dir)
            except OSError:
                ok = False
        else:
            has_unknown = True
    elif stat.S_ISDIR(bst.st_mode):
        if not os.access(bin_dir, os.R_OK | os.W_OK | os.X_OK):
            ok = False
        else:
            try:
                wst = os.lstat(win64_dir)
            except FileNotFoundError:
                wst = None
            except OSError:
                wst = None
                ok = False
            if wst is not None:
                if stat.S_ISLNK(wst.st_mode):
                    if is_managed_link("bin", "win64", win64_dir):
                        try:
                            os.unlink(win64_dir)
                        except OSError:
                            ok = False
                    else:
                        has_unknown = True
                elif stat.S_ISDIR(wst.st_mode):
                    carry_w = os.path.join(carry_to, "bin", "win64") if carry_to else None
                    w_ok, w_unk = clean_level(win64_dir, "win64", allow_vrpathreg=True, carry_sub=carry_w)
                    if not w_ok:
                        ok = False
                    elif w_unk:
                        has_unknown = True
                    else:
                        try:
                            os.rmdir(win64_dir)
                        except OSError:
                            ok = False
                else:
                    has_unknown = True
            carry_b = os.path.join(carry_to, "bin") if carry_to else None
            b_ok, b_unk = clean_level(bin_dir, "bin", skip_names=("win64",), carry_sub=carry_b)
            if not b_ok:
                ok = False
            if b_unk:
                has_unknown = True
            if ok and b_ok and not b_unk and not os.path.lexists(win64_dir):
                try:
                    os.rmdir(bin_dir)
                except OSError:
                    ok = False
    else:
        has_unknown = True

t_ok, t_unk = clean_level(root, "root", skip_names=("bin", marker), carry_sub=(carry_to or None))
if not t_ok:
    ok = False
if t_unk:
    has_unknown = True

if not ok:
    sys.exit(1)

if has_unknown or os.path.lexists(bin_dir):
    if carry_to:
        try:
            os.unlink(marker_path)
        except OSError:
            sys.exit(1)
        print(f"install: preserved conflicting non-shadow files in {root}", file=sys.stderr)
    else:
        preserved_payload = (json.dumps({"preserved": True, "version": 1}, sort_keys=True) + "\n").encode("utf-8")
        if raw_marker != preserved_payload:
            tmp_m = os.path.join(root, f".{marker}.{os.getpid()}.tmp")
            wfd = os.open(tmp_m, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644)
            try:
                os.fchmod(wfd, 0o644)
                with os.fdopen(wfd, "wb") as tf:
                    tf.write(preserved_payload)
                    tf.flush()
                    os.fsync(tf.fileno())
                os.replace(tmp_m, marker_path)
            except Exception:
                try:
                    os.unlink(tmp_m)
                except OSError:
                    pass
                sys.exit(1)
        if not preserved_only:
            print(f"install: preserved non-shadow files in {root}", file=sys.stderr)
    sys.exit(0)

parent = os.path.dirname(root) or os.sep
if not os.access(parent, os.W_OK):
    sys.exit(1)
try:
    os.unlink(marker_path)
except OSError:
    sys.exit(1)
try:
    os.rmdir(root)
except OSError:
    try:
        with open(marker_path, "wb") as rf:
            rf.write(raw_marker)
    except OSError:
        pass
    sys.exit(1)
PY
)

shadow_stage_residue() {
    local dc=$1
    local mode=$2
    python3 -I -B - "$dc" "$marker" "$(id -u)" "$mode" <<'PY'
import os, re, stat, sys
dc, marker, uid_s, mode = sys.argv[1:5]
uid = int(uid_s)
new_re = re.compile(r"^\.bsb-steamvr\.new\.[A-Za-z0-9_-]{6}$")
old_re = re.compile(r"^\.bsb-steamvr\.old\.[A-Za-z0-9_-]{6}$")
deploy_re = re.compile(r"^\.bsb-et-deploy\.[A-Za-z0-9_-]{6}$")

def is_owned_dir(fd, name):
    st = os.lstat(name, dir_fd=fd)
    return (not stat.S_ISLNK(st.st_mode)) and stat.S_ISDIR(st.st_mode) and st.st_uid == uid

def inspect_stage(dc_fd, stage_name):
    sfd = os.open(stage_name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=dc_fd)
    try:
        top_files = []
        bin_files = []
        win64_files = []
        has_bin = False
        has_win64 = False
        for name in os.listdir(sfd):
            st = os.lstat(name, dir_fd=sfd)
            if stat.S_ISLNK(st.st_mode):
                top_files.append(name)
            elif name == marker and stat.S_ISREG(st.st_mode) and st.st_uid == uid:
                top_files.append(name)
            elif name == "bin" and stat.S_ISDIR(st.st_mode) and st.st_uid == uid:
                has_bin = True
                bfd = os.open("bin", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=sfd)
                try:
                    for bname in os.listdir(bfd):
                        bst = os.lstat(bname, dir_fd=bfd)
                        if stat.S_ISLNK(bst.st_mode):
                            bin_files.append(bname)
                        elif bname == "win64" and stat.S_ISDIR(bst.st_mode) and bst.st_uid == uid:
                            has_win64 = True
                            wfd = os.open("win64", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=bfd)
                            try:
                                for wname in os.listdir(wfd):
                                    wst = os.lstat(wname, dir_fd=wfd)
                                    if stat.S_ISLNK(wst.st_mode):
                                        win64_files.append(wname)
                                    elif (wname == "vrpathreg.exe" or deploy_re.match(wname)) and stat.S_ISREG(wst.st_mode) and wst.st_uid == uid:
                                        win64_files.append(wname)
                                    else:
                                        return None
                            finally:
                                os.close(wfd)
                        else:
                            return None
                finally:
                    os.close(bfd)
            else:
                return None
        return (top_files, has_bin, bin_files, has_win64, win64_files)
    finally:
        os.close(sfd)

def remove_stage(dc_fd, stage_name, plan):
    top_files, has_bin, bin_files, has_win64, win64_files = plan
    sfd = os.open(stage_name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=dc_fd)
    try:
        if has_bin:
            bfd = os.open("bin", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=sfd)
            try:
                if has_win64:
                    wfd = os.open("win64", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=bfd)
                    try:
                        for wname in win64_files:
                            os.unlink(wname, dir_fd=wfd)
                    finally:
                        os.close(wfd)
                    os.rmdir("win64", dir_fd=bfd)
                for bname in bin_files:
                    os.unlink(bname, dir_fd=bfd)
            finally:
                os.close(bfd)
            os.rmdir("bin", dir_fd=sfd)
        for name in top_files:
            os.unlink(name, dir_fd=sfd)
    finally:
        os.close(sfd)
    os.rmdir(stage_name, dir_fd=dc_fd)

rc = 0
try:
    dc_fd = os.open(dc, os.O_RDONLY | os.O_DIRECTORY)
except OSError:
    sys.exit(1)
try:
    for name in os.listdir(dc_fd):
        if new_re.match(name):
            try:
                if not is_owned_dir(dc_fd, name):
                    continue
                plan = inspect_stage(dc_fd, name)
                if plan is None:
                    continue
                if mode == "check":
                    sys.exit(0)
                remove_stage(dc_fd, name, plan)
            except FileNotFoundError:
                pass
            except OSError:
                rc = 1
        elif old_re.match(name):
            try:
                if not is_owned_dir(dc_fd, name):
                    continue
                ofd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=dc_fd)
                try:
                    is_empty = not os.listdir(ofd)
                finally:
                    os.close(ofd)
                if not is_empty:
                    continue
                if mode == "check":
                    sys.exit(0)
                os.rmdir(name, dir_fd=dc_fd)
            except FileNotFoundError:
                pass
            except OSError:
                rc = 1
finally:
    os.close(dc_fd)
sys.exit(1 if mode == "check" else rc)
PY
}

cleanup_shadow_backups_in() {
    local dc=$1
    local carry_to=${2:-}
    local bk rc=0
    [[ -d $dc ]] || return 0
    local had_dotglob=0 had_nullglob=0
    shopt -q dotglob && had_dotglob=1
    shopt -q nullglob && had_nullglob=1
    shopt -s dotglob nullglob
    for bk in "$dc"/.bsb-steamvr.old.*; do
        [[ -d $bk && ! -L $bk ]] || continue
        if [[ -d $bk/prev && ! -L $bk/prev && -f $bk/prev/$marker && ! -L $bk/prev/$marker ]]; then
            if [[ ! -w $dc ]]; then
                rc=1
                continue
            fi
            if remove_marked_shadow "$bk/prev" "$carry_to"; then
                if [[ ! -e $bk/prev ]]; then
                    rmdir -- "$bk" || rc=$?
                fi
            else
                rc=1
            fi
        fi
    done
    shadow_stage_residue "$dc" clean || rc=1
    (( had_dotglob )) || shopt -u dotglob
    (( had_nullglob )) || shopt -u nullglob
    return "$rc"
}

has_shadow_backups_in() (
    local dc=$1
    local bk
    shopt -s dotglob nullglob
    for bk in "$dc"/.bsb-steamvr.old.*; do
        [[ -d $bk && ! -L $bk ]] || continue
        if [[ -d $bk/prev && ! -L $bk/prev && -f $bk/prev/$marker && ! -L $bk/prev/$marker ]]; then
            exit 0
        fi
    done
    shadow_stage_residue "$dc" check && exit 0
    exit 1
)

cleanup_prev_shadow() (
    set -euo pipefail
    old_compat=$1
    probe_rc=0
    python3 -I -B - "$old_compat" "$prefix/drive_c" "$marker" "$prev_marker" <<'PY' || probe_rc=$?
import json, os, re, stat, sys

old_compat, active_drive_c, marker, prev_marker = sys.argv[1:5]

def find_dangling(path):
    cur = path.rstrip(os.sep) or os.sep
    while True:
        if os.path.islink(cur) and not os.path.exists(cur):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent

pfx = os.path.join(old_compat, "pfx")
drive_c = os.path.join(pfx, "drive_c")
shadow = os.path.join(drive_c, "bsb-steamvr")

for sub in (old_compat, pfx, drive_c):
    if find_dangling(sub) is not None:
        sys.exit(1)

try:
    os.stat(old_compat)
except FileNotFoundError:
    parent_dir = os.path.dirname(old_compat.rstrip(os.sep))
    try:
        pst = os.stat(parent_dir)
    except OSError:
        sys.exit(1)
    if prev_marker and os.path.isfile(prev_marker) and not os.path.islink(prev_marker):
        try:
            with open(prev_marker, encoding="utf-8") as mf:
                mobj = json.load(mf)
        except (OSError, ValueError):
            mobj = None
        if isinstance(mobj, dict):
            exp_id = None
            exp_fsid = 0
            c_norm = os.path.normpath(old_compat)
            mc = mobj.get("compat_data")
            if isinstance(mc, str) and os.path.isabs(mc) and os.path.normpath(mc) == c_norm:
                cid = mobj.get("compat_parent_id")
                if isinstance(cid, list) and len(cid) == 2:
                    exp_id = cid
                    cfsid = mobj.get("compat_parent_fsid")
                    if isinstance(cfsid, int) and not isinstance(cfsid, bool) and cfsid > 0:
                        exp_fsid = cfsid
            if exp_id is None:
                cp_map = mobj.get("stale_compat_parent_ids")
                if isinstance(cp_map, dict):
                    for k, v in cp_map.items():
                        if isinstance(k, str) and os.path.isabs(k) and isinstance(v, dict) and os.path.normpath(k) == c_norm:
                            cid = v.get("id")
                            if isinstance(cid, list) and len(cid) == 2:
                                exp_id = cid
                                cfsid = v.get("fsid")
                                if isinstance(cfsid, int) and not isinstance(cfsid, bool) and cfsid > 0:
                                    exp_fsid = cfsid
                                break
            if exp_id is not None:
                cur_fsid = 0
                if exp_fsid:
                    try:
                        cur_fsid = int(getattr(os.statvfs(parent_dir), "f_fsid", 0))
                    except OSError:
                        cur_fsid = 0
                if exp_fsid and cur_fsid > 0:
                    if (cur_fsid, pst.st_ino) != (exp_fsid, exp_id[1]):
                        sys.exit(1)
                elif [pst.st_dev, pst.st_ino] != exp_id:
                    sys.exit(1)
    sys.exit(0)
except NotADirectoryError:
    sys.exit(1)
except OSError:
    sys.exit(1)

for sub in (pfx, drive_c):
    try:
        st = os.stat(sub)
    except FileNotFoundError:
        sys.exit(1)
    except NotADirectoryError:
        sys.exit(1)
    except OSError:
        sys.exit(1)
    if not stat.S_ISDIR(st.st_mode):
        sys.exit(1)

def dc_replaced(dc_path, dc_st):
    if not prev_marker or not os.path.isfile(prev_marker) or os.path.islink(prev_marker):
        return False
    try:
        with open(prev_marker, encoding="utf-8") as mf:
            mobj = json.load(mf)
    except (OSError, ValueError):
        return False
    if not isinstance(mobj, dict):
        return False
    exp_id = None
    exp_fsid = 0
    dc_norm = os.path.normpath(dc_path)
    dc_real = os.path.realpath(dc_path)
    sdc = mobj.get("shadow_drive_c")
    if isinstance(sdc, str) and os.path.isabs(sdc):
        if os.path.normpath(sdc) == dc_norm or (find_dangling(sdc) is None and os.path.realpath(sdc) == dc_real):
            did = mobj.get("shadow_drive_c_id")
            if isinstance(did, list) and len(did) == 2:
                exp_id = did
                dfsid = mobj.get("shadow_drive_c_fsid")
                if isinstance(dfsid, int) and not isinstance(dfsid, bool) and dfsid > 0:
                    exp_fsid = dfsid
    if exp_id is None:
        sd_map = mobj.get("stale_drive_c_ids")
        if isinstance(sd_map, dict):
            for k, v in sd_map.items():
                if isinstance(k, str) and os.path.isabs(k) and isinstance(v, dict):
                    if os.path.normpath(k) == dc_norm or (find_dangling(k) is None and os.path.realpath(k) == dc_real):
                        did = v.get("id")
                        if isinstance(did, list) and len(did) == 2:
                            exp_id = did
                            dfsid = v.get("fsid")
                            if isinstance(dfsid, int) and not isinstance(dfsid, bool) and dfsid > 0:
                                exp_fsid = dfsid
                            break
    if exp_id is None:
        return False
    cur_fsid = 0
    if exp_fsid:
        try:
            cur_fsid = int(getattr(os.statvfs(dc_path), "f_fsid", 0))
        except OSError:
            cur_fsid = 0
    if exp_fsid and cur_fsid > 0:
        return (cur_fsid, dc_st.st_ino) != (exp_fsid, exp_id[1])
    return [dc_st.st_dev, dc_st.st_ino] != exp_id

try:
    old_dc_st = os.stat(drive_c)
    act_dc_st = os.stat(active_drive_c)
    if old_dc_st.st_dev == act_dc_st.st_dev and old_dc_st.st_ino == act_dc_st.st_ino:
        if dc_replaced(drive_c, old_dc_st):
            sys.exit(1)
        sys.exit(0)
except OSError:
    pass

has_target = False
try:
    sh_lst = os.lstat(shadow)
except (FileNotFoundError, NotADirectoryError):
    sh_lst = None
except OSError:
    sys.exit(1)

def is_active_marker(mpath):
    try:
        fd = os.open(mpath, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return False
            with os.fdopen(fd, "rb") as f:
                fd = -1
                raw = f.read()
        finally:
            if fd >= 0:
                os.close(fd)
    except (FileNotFoundError, NotADirectoryError):
        return False
    except OSError:
        sys.exit(1)
    if not raw:
        return True
    try:
        import json
        obj = json.loads(raw.decode("utf-8"))
        if isinstance(obj, dict) and obj.get("preserved") is True:
            return False
    except (UnicodeDecodeError, ValueError):
        pass
    return True

if sh_lst is not None and not stat.S_ISLNK(sh_lst.st_mode) and stat.S_ISDIR(sh_lst.st_mode):
    if is_active_marker(os.path.join(shadow, marker)):
        has_target = True

stage_new_re = re.compile(r"^\.bsb-steamvr\.new\.[A-Za-z0-9_-]{6}$")
stage_old_re = re.compile(r"^\.bsb-steamvr\.old\.[A-Za-z0-9_-]{6}$")
me_uid = os.geteuid()
entry_count = 0
try:
    for entry in os.scandir(drive_c):
        entry_count += 1
        if stage_new_re.match(entry.name) and not entry.is_symlink() and entry.is_dir(follow_symlinks=False):
            try:
                if os.lstat(entry.path).st_uid == me_uid:
                    has_target = True
                    break
            except OSError:
                pass
            continue
        if not entry.name.startswith(".bsb-steamvr.old."):
            continue
        if entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
            continue
        if stage_old_re.match(entry.name):
            try:
                if os.lstat(entry.path).st_uid == me_uid:
                    with os.scandir(entry.path) as sub_it:
                        if next(sub_it, None) is None:
                            has_target = True
                            break
            except OSError:
                pass
        prev_dir = os.path.join(entry.path, "prev")
        try:
            plst = os.lstat(prev_dir)
        except (FileNotFoundError, NotADirectoryError):
            continue
        if stat.S_ISLNK(plst.st_mode) or not stat.S_ISDIR(plst.st_mode):
            continue
        if is_active_marker(os.path.join(prev_dir, marker)):
            has_target = True
            break
except OSError:
    sys.exit(1)

if not has_target:
    if entry_count == 0:
        sys.exit(1)
    if dc_replaced(drive_c, os.stat(drive_c)):
        sys.exit(1)
    sys.exit(0)
if not os.access(drive_c, os.R_OK | os.W_OK | os.X_OK):
    sys.exit(1)
sys.exit(2)
PY
    if (( probe_rc == 0 )); then
        exit 0
    elif (( probe_rc != 2 )); then
        exit 1
    fi
    old_pfx=$(realpath -m -- "$old_compat/pfx")
    if [[ -d $prefix/drive_c && $old_pfx/drive_c -ef $prefix/drive_c ]]; then
        exit 0
    fi
    shopt -s nullglob
    for proc in /proc/[0-9]*; do
        { IFS= read -r comm < "$proc/comm"; } 2>/dev/null || continue
        if [[ $comm == [Bb][Ee][Yy][Oo][Nn][Dd][Hh][Ii][Dd].[Ee][Xx][Ee] ]] &&
           proc_matches_prefix "$proc" "$old_pfx"; then
            exit 1
        fi
    done
    old_shadow=$old_pfx/drive_c/bsb-steamvr
    exec 8<"$old_pfx/drive_c" && flock -xn 8 || exit 1
    if [[ -d $old_shadow && ! -L $old_shadow && -f $old_shadow/$marker && ! -L $old_shadow/$marker ]]; then
        [[ -w $old_pfx/drive_c ]] || exit 1
        remove_marked_shadow "$old_shadow" || exit $?
    fi
    cleanup_shadow_backups_in "$old_pfx/drive_c" || exit $?
)

cleanup_prev_drive_c() (
    set -euo pipefail
    old_dc=$1
    probe_rc=0
    python3 -I -B - "$old_dc" "$prefix/drive_c" "$marker" "$prev_marker" <<'PY' || probe_rc=$?
import json, os, re, stat, sys

old_dc, active_drive_c, marker, prev_marker = sys.argv[1:5]

def find_dangling(path):
    cur = path.rstrip(os.sep) or os.sep
    while True:
        if os.path.islink(cur) and not os.path.exists(cur):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent

if find_dangling(old_dc) is not None:
    sys.exit(1)

try:
    st = os.stat(old_dc)
except FileNotFoundError:
    parent = os.path.dirname(old_dc)
    try:
        pst = os.stat(parent)
    except FileNotFoundError:
        if os.path.basename(parent) == "pfx":
            gp = os.path.dirname(parent)
            try:
                gpst = os.stat(gp)
                if not stat.S_ISDIR(gpst.st_mode) or not os.listdir(gp):
                    sys.exit(1)
            except OSError:
                sys.exit(1)
            sys.exit(0)
        sys.exit(1)
    except OSError:
        sys.exit(1)
    try:
        if not stat.S_ISDIR(pst.st_mode) or not os.listdir(parent):
            sys.exit(1)
    except OSError:
        sys.exit(1)
    sys.exit(0)
except NotADirectoryError:
    sys.exit(1)
except OSError:
    sys.exit(1)
if not stat.S_ISDIR(st.st_mode):
    sys.exit(1)

def dc_replaced(dc_path, dc_st):
    if not prev_marker or not os.path.isfile(prev_marker) or os.path.islink(prev_marker):
        return False
    try:
        with open(prev_marker, encoding="utf-8") as mf:
            mobj = json.load(mf)
    except (OSError, ValueError):
        return False
    if not isinstance(mobj, dict):
        return False
    exp_id = None
    exp_fsid = 0
    dc_norm = os.path.normpath(dc_path)
    dc_real = os.path.realpath(dc_path)
    sdc = mobj.get("shadow_drive_c")
    if isinstance(sdc, str) and os.path.isabs(sdc):
        if os.path.normpath(sdc) == dc_norm or (find_dangling(sdc) is None and os.path.realpath(sdc) == dc_real):
            did = mobj.get("shadow_drive_c_id")
            if isinstance(did, list) and len(did) == 2:
                exp_id = did
                dfsid = mobj.get("shadow_drive_c_fsid")
                if isinstance(dfsid, int) and not isinstance(dfsid, bool) and dfsid > 0:
                    exp_fsid = dfsid
    if exp_id is None:
        sd_map = mobj.get("stale_drive_c_ids")
        if isinstance(sd_map, dict):
            for k, v in sd_map.items():
                if isinstance(k, str) and os.path.isabs(k) and isinstance(v, dict):
                    if os.path.normpath(k) == dc_norm or (find_dangling(k) is None and os.path.realpath(k) == dc_real):
                        did = v.get("id")
                        if isinstance(did, list) and len(did) == 2:
                            exp_id = did
                            dfsid = v.get("fsid")
                            if isinstance(dfsid, int) and not isinstance(dfsid, bool) and dfsid > 0:
                                exp_fsid = dfsid
                            break
    if exp_id is None:
        return False
    cur_fsid = 0
    if exp_fsid:
        try:
            cur_fsid = int(getattr(os.statvfs(dc_path), "f_fsid", 0))
        except OSError:
            cur_fsid = 0
    if exp_fsid and cur_fsid > 0:
        return (cur_fsid, dc_st.st_ino) != (exp_fsid, exp_id[1])
    return [dc_st.st_dev, dc_st.st_ino] != exp_id

try:
    act_dc_st = os.stat(active_drive_c)
    if st.st_dev == act_dc_st.st_dev and st.st_ino == act_dc_st.st_ino:
        if dc_replaced(old_dc, st):
            sys.exit(1)
        sys.exit(0)
except OSError:
    pass

shadow = os.path.join(old_dc, "bsb-steamvr")
has_target = False
try:
    sh_lst = os.lstat(shadow)
except (FileNotFoundError, NotADirectoryError):
    sh_lst = None
except OSError:
    sys.exit(1)

def is_active_marker(mpath):
    try:
        fd = os.open(mpath, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return False
            with os.fdopen(fd, "rb") as f:
                fd = -1
                raw = f.read()
        finally:
            if fd >= 0:
                os.close(fd)
    except (FileNotFoundError, NotADirectoryError):
        return False
    except OSError:
        sys.exit(1)
    if not raw:
        return True
    try:
        import json
        obj = json.loads(raw.decode("utf-8"))
        if isinstance(obj, dict) and obj.get("preserved") is True:
            return False
    except (UnicodeDecodeError, ValueError):
        pass
    return True

if sh_lst is not None and not stat.S_ISLNK(sh_lst.st_mode) and stat.S_ISDIR(sh_lst.st_mode):
    if is_active_marker(os.path.join(shadow, marker)):
        has_target = True

stage_new_re = re.compile(r"^\.bsb-steamvr\.new\.[A-Za-z0-9_-]{6}$")
stage_old_re = re.compile(r"^\.bsb-steamvr\.old\.[A-Za-z0-9_-]{6}$")
me_uid = os.geteuid()
entry_count = 0
try:
    for entry in os.scandir(old_dc):
        entry_count += 1
        if stage_new_re.match(entry.name) and not entry.is_symlink() and entry.is_dir(follow_symlinks=False):
            try:
                if os.lstat(entry.path).st_uid == me_uid:
                    has_target = True
                    break
            except OSError:
                pass
            continue
        if not entry.name.startswith(".bsb-steamvr.old."):
            continue
        if entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
            continue
        if stage_old_re.match(entry.name):
            try:
                if os.lstat(entry.path).st_uid == me_uid:
                    with os.scandir(entry.path) as sub_it:
                        if next(sub_it, None) is None:
                            has_target = True
                            break
            except OSError:
                pass
        prev_dir = os.path.join(entry.path, "prev")
        try:
            plst = os.lstat(prev_dir)
        except (FileNotFoundError, NotADirectoryError):
            continue
        if stat.S_ISLNK(plst.st_mode) or not stat.S_ISDIR(plst.st_mode):
            continue
        if is_active_marker(os.path.join(prev_dir, marker)):
            has_target = True
            break
except OSError:
    sys.exit(1)

if not has_target:
    if entry_count == 0:
        sys.exit(1)
    if dc_replaced(old_dc, st):
        sys.exit(1)
    sys.exit(0)
if not os.access(old_dc, os.R_OK | os.W_OK | os.X_OK):
    sys.exit(1)
sys.exit(2)
PY
    if (( probe_rc == 0 )); then
        exit 0
    elif (( probe_rc != 2 )); then
        exit 1
    fi
    old_dc_canon=$(realpath -m -- "$old_dc")
    if [[ -d $prefix/drive_c && $old_dc_canon -ef $prefix/drive_c ]]; then
        exit 0
    fi
    shopt -s nullglob
    for proc in /proc/[0-9]*; do
        { IFS= read -r comm < "$proc/comm"; } 2>/dev/null || continue
        if [[ $comm == [Bb][Ee][Yy][Oo][Nn][Dd][Hh][Ii][Dd].[Ee][Xx][Ee] ]]; then
            {
                while IFS= read -r -d '' item; do
                    if [[ $item == WINEPREFIX=* ]] &&
                       [[ $(realpath -m -- "${item#WINEPREFIX=}/drive_c") == "$old_dc_canon" ]]; then
                        exit 1
                    fi
                done < "$proc/environ"
            } 2>/dev/null || true
        fi
    done
    old_shadow=$old_dc_canon/bsb-steamvr
    exec 8<"$old_dc_canon" && flock -xn 8 || exit 1
    if [[ -d $old_shadow && ! -L $old_shadow && -f $old_shadow/$marker && ! -L $old_shadow/$marker ]]; then
        [[ -w $old_dc_canon ]] || exit 1
        remove_marked_shadow "$old_shadow" || exit $?
    fi
    cleanup_shadow_backups_in "$old_dc_canon" || exit $?
)

remaining_stale_args=()
cleanup_prev_shadows() {
    local old_c old_dc cleaned_dc old_dc_canon seen_cleaned
    local -a cleaned_dcs=()
    remaining_stale_args=()
    for old_c in "${prev_compats[@]}"; do
        [[ -n $old_c ]] || continue
        if cleanup_prev_shadow "$old_c" 2>/dev/null; then
            cleaned_dcs+=("$(realpath -m -- "$old_c/pfx/drive_c")")
        else
            remaining_stale_args+=("C$old_c")
        fi
    done
    for old_dc in "${prev_drive_cs[@]}"; do
        [[ -n $old_dc ]] || continue
        old_dc_canon=$(realpath -m -- "$old_dc")
        seen_cleaned=0
        for cleaned_dc in "${cleaned_dcs[@]}"; do
            if [[ $cleaned_dc == "$old_dc_canon" ]]; then
                seen_cleaned=1
                break
            fi
        done
        if (( seen_cleaned )); then
            continue
        fi
        if ! cleanup_prev_drive_c "$old_dc" 2>/dev/null; then
            remaining_stale_args+=("D$old_dc")
        fi
    done
}

if (( has_drive_c )) && ( ( [[ -d $steamvr ]] && ! shadow_matches ) || has_shadow_backups_in "$prefix/drive_c" ); then
    if [[ ! -w $prefix/drive_c ]]; then
        echo "install: Proton prefix drive_c is not writable: $prefix/drive_c" >&2
        exit 1
    fi
fi

clean_game_deploy_residue() {
    python3 -I -B - "$1" "$(id -u)" <<'PY'
import os, re, stat, sys
game_dir, uid_s = sys.argv[1], sys.argv[2]
uid = int(uid_s)
deploy_re = re.compile(r"^\.bsb-et-deploy\.[A-Za-z0-9_-]{6}$")
manifest_re = re.compile(r"^\.driver\.vrdrivermanifest\.tmp\.[A-Za-z0-9_-]{6}$")
settings_tmp_re = re.compile(r"^\.beyond_settings\.json(?:\.bsb-et-bak)?\.[0-9]+\.[0-9a-f]{12}$")
targets = (
    (("bin",), deploy_re),
    (("bin",), settings_tmp_re),
    (("bin", "eyetracking", "ETClient"), deploy_re),
    (("bin", "eyetracking", "ETDriver", "bin", "linux64"), deploy_re),
    (("bin", "eyetracking", "ETDriver"), manifest_re),
)
rc = 0
for rel_parts, pat in targets:
    cur = game_dir
    ok = True
    for part in rel_parts:
        cur = os.path.join(cur, part)
        try:
            st = os.lstat(cur)
        except (FileNotFoundError, NotADirectoryError):
            ok = False
            break
        except OSError:
            rc = 1
            ok = False
            break
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
            ok = False
            break
    if not ok:
        continue
    try:
        entries = list(os.scandir(cur))
    except OSError:
        rc = 1
        continue
    for e in entries:
        if not pat.match(e.name):
            continue
        try:
            est = os.lstat(e.path)
            if not stat.S_ISLNK(est.st_mode) and stat.S_ISREG(est.st_mode) and est.st_uid == uid:
                os.unlink(e.path)
        except FileNotFoundError:
            pass
        except OSError:
            rc = 1
sys.exit(rc)
PY
}

if (( ! repair )); then
    mkdir -p "$install_dir"
    chmod 755 "$install_dir"
    if (( (8#$(stat -c '%a' "$install_dir") & 0022) != 0 )); then
        echo "install: failed to enforce non-group/world-writable mode on $install_dir" >&2
        exit 1
    fi
    if [[ ! -f $install_dir/$scripts_marker ]]; then
        write_scripts_marker "$install_dir/$scripts_marker"
    fi
fi
record_pending_in_marker "$lookup_marker" "" "" "$beyond"
mkdir -p "$base/ETClient" "$driver/bin/linux64"
deploy_file "$bin_src/bsb_launcher.exe" "$beyond/bin/bsb_launcher.exe"
deploy_file "$bin_src/et_bridge.exe" "$base/ETClient/et_bridge.exe"
deploy_file "$bin_src/driver_BeyondEyetracking.so" "$driver/bin/linux64/driver_BeyondEyetracking.so"
if (( ! repair )); then
    mkdir -p "$install_dir/bin"
    chmod 755 "$install_dir/bin"
    if (( (8#$(stat -c '%a' "$install_dir/bin") & 0022) != 0 )); then
        echo "install: failed to enforce non-group/world-writable mode on $install_dir/bin" >&2
        exit 1
    fi
    for bin in bsb_launcher.exe et_bridge.exe vrpathreg.exe driver_BeyondEyetracking.so; do
        deploy_file "$bin_src/$bin" "$install_dir/bin/$bin"
    done
    for script in install.sh launch-beyond.sh fix-camera-registry.py openvrpaths.py uninstall.sh; do
        deploy_file "$scripts_src/$script" "$install_dir/$script"
    done
    clean_install_dir_residue "$install_dir" 1 || true
fi

shopt -s dotglob nullglob
target_marker=$lookup_marker
if (( has_drive_c )) && [[ -d $steamvr ]] && ! shadow_matches; then
    record_pending_shadow_in_marker "$target_marker"
    stage=$(mktemp -d "$prefix/drive_c/.bsb-steamvr.new.XXXXXX")
    chmod 755 "$stage"
    build_shadow_stage "$stage"
    deploy_file "$bin_src/vrpathreg.exe" "$stage/bin/win64/vrpathreg.exe"
    if [[ -e $shadow ]]; then
        backup=$(mktemp -d "$prefix/drive_c/.bsb-steamvr.old.XXXXXX")
        mv -T -- "$shadow" "$backup/prev"
    fi
    mv -T -- "$stage" "$shadow"
    stage=
    if [[ -n $backup ]]; then
        if remove_marked_shadow "$backup/prev" "$shadow"; then
            if [[ ! -e $backup/prev ]]; then
                rmdir -- "$backup" || exit 1
            fi
            backup=
        else
            exit 1
        fi
    fi
elif (( has_drive_c )) && [[ -f $shadow/$marker && ! -L $shadow/$marker ]]; then
    record_pending_shadow_in_marker "$target_marker"
fi
shopt -u dotglob nullglob
if (( has_drive_c )); then
    if [[ -d $steamvr ]] && shadow_matches; then
        cleanup_shadow_backups_in "$prefix/drive_c" "$shadow"
    else
        cleanup_shadow_backups_in "$prefix/drive_c"
    fi
fi

manifest_json='{"alwaysActivate":true,"name":"BeyondEyetracking","directory":"","resourceOnly":false,"hmd_presence":[]}'
if [[ ! -f $driver/driver.vrdrivermanifest ]] ||
   ! cmp -s -- <(printf '%s\n' "$manifest_json") "$driver/driver.vrdrivermanifest"; then
    tmp=$(mktemp "$driver/.driver.vrdrivermanifest.tmp.XXXXXX")
    chmod 644 "$tmp"
    printf '%s\n' "$manifest_json" > "$tmp"
    mv -f -- "$tmp" "$driver/driver.vrdrivermanifest"
    tmp=
fi
clean_game_deploy_residue "$beyond" || (( repair ))

if [[ ! -d $cache_dir ]]; then
    mkdir -p "$HOME/.cache"
    mkdir -m 0700 "$cache_dir"
fi
if [[ $(stat -c '%a' "$cache_dir") != 700 ]]; then
    chmod 700 "$cache_dir"
fi

if (( repair )); then
    vrp_synced=0
    if run_openvrpaths check "$driver" 2>/dev/null; then
        vrp_add_rc=0
        run_openvrpaths add "$driver" "${prev_drivers[@]}" || vrp_add_rc=$?
        if (( vrp_add_rc == 0 )); then
            vrp_synced=1
        elif (( vrp_add_rc != 3 )); then
            exit "$vrp_add_rc"
        fi
    fi
    if (( has_drive_c )) && ! shadow_matches; then
        printf 'install: repair could not verify C:\\bsb-steamvr shadow (SteamVR dir: %s)\n' "$steamvr" >&2
        exit 1
    fi
    if (( vrp_synced )) || [[ -z $prev_driver ]]; then
        cleanup_prev_shadows
        target_marker_dir=${target_marker%/*}
        if [[ -d $target_marker_dir && ! -L $target_marker_dir && -f $target_marker && ! -L $target_marker ]]; then
            tm_uid=$(stat -c '%u' "$target_marker_dir")
            tm_mode=$((8#$(stat -c '%a' "$target_marker_dir")))
            if [[ $tm_uid -eq $(id -u) ]] && (( (tm_mode & 0022) == 0 )); then
                write_scripts_marker "$target_marker" "${remaining_stale_args[@]}"
            fi
        fi
    fi
    exit 0
fi

run_openvrpaths add "$driver" "${prev_drivers[@]}"
vrp_synced=1
cleanup_prev_shadows
write_scripts_marker "$install_dir/$scripts_marker" "${remaining_stale_args[@]}"
if [[ ${BSB_CONFIGURE_SETTINGS:-1} != 0 ]]; then
    configure_settings apply
fi

shopt -s nullglob
for proc in /proc/[0-9]*; do
    { IFS= read -r comm < "$proc/comm"; } 2>/dev/null || continue
    [[ $comm == wineserver* ]] || continue
    proc_matches_prefix "$proc" || continue
    grace_deadline=$((SECONDS + 3))
    while [[ -d $proc ]] && (( SECONDS < grace_deadline )); do
        sleep 0.1
    done
done
vrserver_running=0
for proc in /proc/[0-9]*; do
    { IFS= read -r comm < "$proc/comm"; } 2>/dev/null || continue
    if [[ $comm == vrserver ]]; then
        vrserver_running=1
        break
    fi
done
shopt -u nullglob

reg_rc=0
reg_err=$(python3 -I -B "$scripts_src/fix-camera-registry.py" "$prefix/system.reg" 2>&1) || reg_rc=$?
if (( reg_rc == 3 )); then
    echo "install: note: Bigeye camera not attached yet; connect the headset before launching Bigscreen Beyond Utility so camera keys populate automatically."
elif (( reg_rc == 4 )); then
    echo "install: note: Wine system.reg not created yet; camera keys will populate automatically on launch."
elif (( reg_rc == 2 )); then
    echo "install: warning: skipped camera registry repair (prefix active)" >&2
elif (( reg_rc != 0 )); then
    echo "install: warning: camera registry repair failed (exit $reg_rc): $reg_err" >&2
fi
if [[ -f $compat_data/version ]]; then
    { IFS= read -r pfx_ver < "$compat_data/version"; } 2>/dev/null || pfx_ver=
    if [[ -n $pfx_ver && ! $pfx_ver =~ (^|[^0-9])10([.-]|$) ]]; then
        echo "install: note: prefix version is '$pfx_ver'; Proton 10 is recommended if Bigscreen Beyond Utility shows a black window."
    fi
fi
if [[ ! -f /etc/udev/rules.d/70-bigscreen-beyond.rules ]]; then
    echo "install: note: udev rule not found at /etc/udev/rules.d/70-bigscreen-beyond.rules (install udev/70-bigscreen-beyond.rules and trigger udev or replug HMD)."
fi
if (( vrserver_running )); then
    echo "install: note: SteamVR is currently running; restart SteamVR so it loads BeyondEyetracking."
fi

echo "install: done; set Bigscreen Beyond Utility's Steam launch option to:"
escaped_launch=${install_dir//\\/\\\\}
escaped_launch=${escaped_launch//\"/\\\"}
escaped_launch=${escaped_launch//\$/\\\$}
escaped_launch=${escaped_launch//\`/\\\`}
echo "  \"$escaped_launch/launch-beyond.sh\" %command%"
