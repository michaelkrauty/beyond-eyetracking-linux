#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
set -euo pipefail

show_help() {
    cat <<'EOF'
usage: uninstall.sh [--force] [-h|--help]

Revert steamvr_path in beyond_settings.json, unregister ETDriver from
SteamVR, and remove deployed binaries, the C:\bsb-steamvr shadow, and
~/.local/share/beyond-eyetracking (or $XDG_DATA_HOME).

Options:
  --force     Continue past offline, moved, or replaced libraries/prefixes
  -h, --help  Show this help and exit

Common environment overrides:
  STEAM_ROOT, BEYOND_DIR, STEAM_COMPAT_DATA_PATH, VR_PATHREG_OVERRIDE,
  XDG_CONFIG_HOME, XDG_DATA_HOME, BSB_ET_BRIDGE_LINUX_PATH,
  BSB_CONFIGURE_SETTINGS=0
EOF
}

force=0
while (( $# > 0 )); do
    case $1 in
        -h|--help)
            show_help
            exit 0
            ;;
        --force)
            force=1
            ;;
        *)
            echo "usage: uninstall.sh [--force] [-h|--help]" >&2
            exit 2
            ;;
    esac
    shift
done

if [[ $(id -u) -eq 0 ]]; then
    echo "uninstall: do not run as root" >&2
    exit 1
fi
unset _BSB_DRY_RUN

script_dir_raw=$(dirname -- "${BASH_SOURCE[0]}")
if [[ ! -d $script_dir_raw ]]; then
    echo "uninstall: already removed by a concurrent uninstall."
    exit 0
fi
script_dir=$(cd -- "$script_dir_raw" && pwd)
app=${BSB_APP_ID:-2467050}
scripts_marker=.bsb-eyetracking-scripts
invoked_from_install=0
if [[ -f $script_dir/$scripts_marker && ! -L $script_dir/$scripts_marker ]]; then
    install_dir=$script_dir
    invoked_from_install=1
else
    if [[ -n ${XDG_DATA_HOME:-} && $XDG_DATA_HOME == /* ]]; then
        data_home=$(realpath -m "$XDG_DATA_HOME")
    else
        data_home=$(realpath -m "$HOME/.local/share")
    fi
    install_dir=$data_home/beyond-eyetracking
fi
install_lock_file=
# shellcheck disable=SC2317,SC2329
release_install_lock() {
    if [[ -n $install_lock_file ]]; then
        if [[ -f $install_lock_file && ! -L $install_lock_file && $install_lock_file -ef /proc/self/fd/7 ]]; then
            rm -f -- "$install_lock_file" 2>/dev/null || true
        fi
        install_lock_file=
    fi
    exec 7<&- 2>/dev/null || true
}
trap release_install_lock EXIT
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
    if [[ -d $parent && ! -L $parent && -w $parent && -x $parent ]]; then
        lock_file=$parent/.${base}.lock
    elif [[ -d $canon && ! -L $canon && -w $canon && -x $canon &&
            -f $canon/$scripts_marker && ! -L $canon/$scripts_marker &&
            $(stat -c '%u' "$canon") -eq $me ]]; then
        lock_file=$canon/.bsb-eyetracking.lock
    else
        return 0
    fi
    while (( attempt < 64 )); do
        attempt=$((attempt + 1))
        if [[ -L $lock_file || ( -e $lock_file && ! -f $lock_file ) ]]; then
            if (( force )); then
                echo "uninstall: warning: skipping unsafe lock file: $lock_file" >&2
                return 0
            fi
            echo "uninstall: refusing unsafe lock file: $lock_file" >&2
            exit 1
        fi
        if [[ -f $lock_file ]]; then
            st_uid=$(stat -c '%u' "$lock_file" 2>/dev/null) || continue
            if [[ $st_uid -ne $me ]]; then
                if (( force )); then
                    echo "uninstall: warning: skipping untrusted lock file: $lock_file" >&2
                    return 0
                fi
                echo "uninstall: refusing untrusted lock file: $lock_file" >&2
                exit 1
            fi
        fi
        old_umask=$(umask)
        umask 077
        if ! exec 7>>"$lock_file"; then
            umask "$old_umask"
            if (( force )); then
                echo "uninstall: warning: could not open lock file: $lock_file" >&2
                return 0
            fi
            echo "uninstall: could not open lock file: $lock_file" >&2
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
    if (( force )); then
        echo "uninstall: warning: could not acquire lock on $lock_file" >&2
        return 0
    fi
    echo "uninstall: could not acquire lock on $lock_file" >&2
    exit 1
}
acquire_install_lock "$install_dir"
if ( (( invoked_from_install )) && [[ ! -e $script_dir/$scripts_marker ]] ) ||
   [[ ! -d $script_dir ]] ||
   [[ $script_dir == "$install_dir" && ! -e $script_dir/$scripts_marker && ! -e $script_dir/openvrpaths.py ]]; then
    echo "uninstall: already removed by a concurrent uninstall."
    exit 0
fi

discover_steam_paths() {
    python3 -I -B - "$app" "$install_dir/$scripts_marker" "$force" <<'PY'
import json
import os
import re
import stat
import sys

app, marker_path, force = sys.argv[1:4]

def find_dangling_symlink(path):
    cur = path.rstrip(os.sep) or os.sep
    while True:
        if os.path.islink(cur) and not os.path.exists(cur):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent
def valid_abs(val):
    return isinstance(val, str) and "\0" not in val and os.path.isabs(val)

saved = {}
try:
    lst = os.lstat(marker_path)
except (FileNotFoundError, NotADirectoryError):
    lst = None
except OSError as exc:
    if force != "1":
        print(
            f"uninstall: cannot inspect install marker {marker_path}: {exc}; "
            "fix permissions and retry, or re-run with --force.",
            file=sys.stderr,
        )
        sys.exit(1)
    lst = None

if lst is not None and not stat.S_ISLNK(lst.st_mode) and stat.S_ISREG(lst.st_mode) and lst.st_uid == os.geteuid():
    try:
        fd = os.open(marker_path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            st = os.fstat(fd)
            if stat.S_ISREG(st.st_mode) and st.st_uid == os.geteuid():
                f = os.fdopen(fd, "r", encoding="utf-8")
                fd = -1
                with f:
                    obj = json.load(f)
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
                                isinstance(g["parent_fsid"], int) and not isinstance(g["parent_fsid"], bool)
                                and g["parent_fsid"] >= 0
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
                saved = obj
        finally:
            if fd >= 0:
                os.close(fd)
    except (OSError, UnicodeDecodeError, ValueError) as exc:
        if force != "1":
            print(
                f"uninstall: failed to read install marker {marker_path}: {exc}; "
                "fix permissions/contents and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)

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
configured_libs = [root]
configured_seen = {root}
vdf = os.path.join(root, "steamapps", "libraryfolders.vdf")
vdf_fd = -1
try:
    vdf_fd = os.open(vdf, os.O_RDONLY | os.O_NONBLOCK)
except (FileNotFoundError, NotADirectoryError):
    if os.path.islink(vdf) and force != "1":
        print(
            f"uninstall: warning: Steam library list is a broken symlink ({vdf}); "
            "fix it and retry, or re-run with --force.",
            file=sys.stderr,
        )
        sys.exit(1)
except OSError as exc:
    if force != "1":
        print(
            f"uninstall: warning: cannot read Steam library list ({vdf}: {exc}); "
            "fix permissions and retry, or re-run with --force.",
            file=sys.stderr,
        )
        sys.exit(1)
if vdf_fd >= 0:
    try:
        st = os.fstat(vdf_fd)
        if not stat.S_ISREG(st.st_mode):
            if force != "1":
                print(
                    f"uninstall: warning: refusing non-regular Steam library list ({vdf}); "
                    "fix it and retry, or re-run with --force.",
                    file=sys.stderr,
                )
                sys.exit(1)
        else:
            with os.fdopen(vdf_fd, encoding="utf-8", errors="replace") as f:
                vdf_fd = -1
                for line in f:
                    m = re.match(r'^\s*"path"\s+"((?:[^"\\]|\\.)*)"\s*(?://.*)?$', line)
                    if not m:
                        continue
                    p = m.group(1).replace("\\\\", "\\").replace('\\"', '"')
                    if not p:
                        continue
                    rp = os.path.realpath(p)
                    if rp not in configured_seen:
                        configured_seen.add(rp)
                        configured_libs.append(rp)
                    if os.path.isdir(p):
                        if rp not in seen:
                            seen.add(rp)
                            libs.append(rp)
    except OSError as exc:
        if force != "1":
            print(
                f"uninstall: warning: cannot read Steam library list ({vdf}: {exc}); "
                "fix permissions and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
    finally:
        if vdf_fd >= 0:
            os.close(vdf_fd)

def under_libs(path):
    for lib in configured_libs:
        if path == lib or path.startswith(lib + os.sep):
            return True
    return False

def anchor_path(val):
    exp = os.path.expanduser(val)
    if os.path.isabs(exp):
        return exp
    try:
        return os.path.join(os.getcwd(), exp)
    except OSError as exc:
        print(f"uninstall: {exc}", file=sys.stderr)
        sys.exit(1)

def path_matches_libs(raw_p, canon_p, sub_parts=None):
    if under_libs(raw_p) or under_libs(canon_p):
        return True
    if sub_parts:
        for lib in configured_libs:
            if os.path.realpath(os.path.join(lib, *sub_parts)) == canon_p:
                return True
    return False

compat_env = os.environ.get("STEAM_COMPAT_DATA_PATH", "")
raw_compat_env = anchor_path(compat_env) if compat_env else ""
compat_env_canon = os.path.realpath(raw_compat_env) if raw_compat_env else ""

beyond_env = os.environ.get("BEYOND_DIR", "")
raw_beyond_env = anchor_path(beyond_env) if beyond_env else ""
beyond_env_canon = os.path.realpath(raw_beyond_env) if raw_beyond_env else ""

raw_marker_compat = (
    saved["compat_data"]
    if valid_abs(saved.get("compat_data"))
    else ""
)
raw_marker_compat_target = (
    saved["compat_data_target"]
    if valid_abs(saved.get("compat_data_target"))
    else ""
)
raw_marker_beyond = (
    saved["beyond"]
    if valid_abs(saved.get("beyond"))
    else ""
)
marker_compat_canon = os.path.realpath(raw_marker_compat) if raw_marker_compat else ""
marker_beyond_canon = os.path.realpath(raw_marker_beyond) if raw_marker_beyond else ""

compat_matches = bool(raw_marker_compat) and (
    not env_root
    or (compat_env_canon and marker_compat_canon == compat_env_canon)
    or path_matches_libs(raw_marker_compat, marker_compat_canon, ("steamapps", "compatdata", app))
)
beyond_matches = bool(raw_marker_beyond) and (
    not env_root
    or (beyond_env_canon and marker_beyond_canon == beyond_env_canon)
    or path_matches_libs(raw_marker_beyond, marker_beyond_canon, ("steamapps", "common", "Bigscreen Beyond Driver"))
)
marker_trusted = (not env_root) or compat_matches or beyond_matches

saved_compat_raw = raw_marker_compat if (raw_marker_compat and marker_trusted) else ""
saved_compat = marker_compat_canon if saved_compat_raw else ""
saved_beyond_raw = raw_marker_beyond if (raw_marker_beyond and marker_trusted) else ""
saved_beyond = marker_beyond_canon if saved_beyond_raw else ""

saved_stale_compats = []
seen_stale_raw = set()
seen_stale_canon = set()

def add_saved_stale(item):
    if not valid_abs(item):
        return
    dangling = find_dangling_symlink(item) is not None
    cand_stale = os.path.realpath(item)
    if (
        marker_trusted
        or path_matches_libs(item, cand_stale, ("steamapps", "compatdata", app))
    ):
        if dangling:
            if item not in seen_stale_raw:
                seen_stale_raw.add(item)
                saved_stale_compats.append(item)
        elif item not in seen_stale_raw and cand_stale not in seen_stale_canon:
            seen_stale_raw.add(item)
            seen_stale_canon.add(cand_stale)
            saved_stale_compats.append(item)

if raw_marker_compat_target:
    if not (raw_marker_compat and os.path.realpath(raw_marker_compat) == os.path.realpath(raw_marker_compat_target)):
        add_saved_stale(raw_marker_compat_target)
if isinstance(saved.get("stale_compat_data"), list):
    for item in saved["stale_compat_data"]:
        add_saved_stale(item)
if isinstance(saved.get("stale_compat_targets"), dict):
    for k, v in saved["stale_compat_targets"].items():
        if valid_abs(v):
            if not (valid_abs(k) and os.path.realpath(k) == os.path.realpath(v)):
                add_saved_stale(v)

saved_stale_drive_cs = []
seen_dc_raw = set()
seen_dc_canon = set()

def add_saved_dc(item):
    if not valid_abs(item):
        return
    dangling = find_dangling_symlink(item) is not None
    cand_dc = os.path.realpath(item)
    if marker_trusted or path_matches_libs(item, cand_dc):
        if dangling:
            if item not in seen_dc_raw:
                seen_dc_raw.add(item)
                saved_stale_drive_cs.append(item)
        elif item not in seen_dc_raw and cand_dc not in seen_dc_canon:
            seen_dc_raw.add(item)
            seen_dc_canon.add(cand_dc)
            saved_stale_drive_cs.append(item)

covered_compats = [c for c in (saved_compat_raw, saved_compat) if c] + list(saved_stale_compats)
covered_dcs = set()
for c in covered_compats:
    covered_dcs.add(os.path.normpath(os.path.join(c, "pfx", "drive_c")))
    if find_dangling_symlink(c) is None:
        covered_dcs.add(os.path.realpath(os.path.join(c, "pfx", "drive_c")))
if (
    valid_abs(saved.get("shadow_drive_c"))
    and os.path.normpath(saved["shadow_drive_c"]) not in covered_dcs
    and os.path.realpath(saved["shadow_drive_c"]) not in covered_dcs
):
    add_saved_dc(saved["shadow_drive_c"])
if isinstance(saved.get("stale_drive_c"), list):
    for item in saved["stale_drive_c"]:
        add_saved_dc(item)

if (
    env_root
    and force != "1"
    and not beyond_env
    and raw_marker_beyond
    and not saved_beyond
):
    print(
        f"uninstall: install marker targets {saved['beyond']}, outside the Steam libraries "
        f"configured under STEAM_ROOT={root}; fix STEAM_ROOT, pass BEYOND_DIR, or re-run with --force",
        file=sys.stderr,
    )
    sys.exit(1)

def is_active_shadow_marker(mpath):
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
        return True
    if not raw:
        return True
    try:
        obj = json.loads(raw.decode("utf-8"))
        if isinstance(obj, dict) and obj.get("preserved") is True:
            return False
    except (UnicodeDecodeError, ValueError):
        pass
    return True

def has_shadow(compat_dir):
    return is_active_shadow_marker(
        os.path.join(compat_dir, "pfx", "drive_c", "bsb-steamvr", ".bsb-eyetracking-shadow")
    )

def probe_game_exe(game_dir):
    exe = os.path.join(game_dir, "bin", "BeyondHID.exe")
    try:
        st = os.stat(exe)
    except (FileNotFoundError, NotADirectoryError):
        return False
    return stat.S_ISREG(st.st_mode)

def dir_replaced(dir_path, pid, pfsid):
    if not pid:
        return False
    try:
        pst = os.stat(dir_path)
    except (FileNotFoundError, NotADirectoryError):
        return False
    except OSError:
        return True
    cur_fsid = 0
    if pfsid:
        try:
            cur_fsid = int(getattr(os.statvfs(dir_path), "f_fsid", 0))
        except OSError:
            cur_fsid = 0
    if pfsid and cur_fsid > 0:
        return (cur_fsid, pst.st_ino) != (pfsid, pid[1])
    return [pst.st_dev, pst.st_ino] != pid

def parent_replaced(path, pid, pfsid):
    return dir_replaced(os.path.dirname(path), pid, pfsid)

def location_state(path, pid, pfsid):
    if find_dangling_symlink(path) is not None:
        return "offline"
    try:
        os.stat(os.path.dirname(path))
    except OSError:
        return "offline"
    if parent_replaced(path, pid, pfsid):
        return "offline"
    try:
        st = os.stat(path)
    except (FileNotFoundError, NotADirectoryError):
        return "gone"
    except OSError:
        return "offline"
    if not stat.S_ISDIR(st.st_mode):
        return "offline"
    bin_dir = os.path.join(path, "bin")
    if os.path.islink(bin_dir):
        return "offline"
    for rel in (
        ("eyetracking",),
        ("eyetracking", "ETClient"),
        ("eyetracking", "ETDriver"),
        ("eyetracking", "ETDriver", "bin"),
        ("eyetracking", "ETDriver", "bin", "linux64"),
    ):
        if os.path.islink(os.path.join(bin_dir, *rel)):
            return "offline"
    try:
        with os.scandir(path) as it:
            if next(it, None) is None:
                return "offline"
        bst = os.stat(bin_dir)
    except (FileNotFoundError, NotADirectoryError):
        return "gone"
    except OSError:
        return "offline"
    if not stat.S_ISDIR(bst.st_mode) or not os.access(bin_dir, os.R_OK | os.W_OK | os.X_OK):
        return "offline"
    try:
        with os.scandir(bin_dir) as it:
            if next(it, None) is None:
                return "offline"
    except OSError:
        return "offline"
    for rel in (
        ("bsb_launcher.exe",),
        ("eyetracking", "ETClient", "et_bridge.exe"),
        ("eyetracking", "ETDriver", "bin", "linux64", "driver_BeyondEyetracking.so"),
    ):
        fdir = os.path.dirname(os.path.join(bin_dir, *rel))
        try:
            os.stat(fdir)
        except (FileNotFoundError, NotADirectoryError):
            continue
        except OSError:
            return "offline"
        if not os.access(fdir, os.W_OK | os.X_OK):
            return "offline"
    return "clean"

def saved_target_offline():
    if not saved_beyond:
        return False
    if saved_beyond_raw and find_dangling_symlink(saved_beyond_raw) is not None:
        return True
    try:
        os.stat(saved_beyond)
    except (FileNotFoundError, NotADirectoryError):
        pass
    except OSError:
        return True
    if os.path.isdir(saved_beyond):
        try:
            with os.scandir(saved_beyond) as it:
                if next(it, None) is None:
                    return True
        except OSError:
            return True
        saved_bin = os.path.join(saved_beyond, "bin")
        if not os.path.isdir(saved_bin):
            return True
        try:
            with os.scandir(saved_bin) as bit:
                if next(bit, None) is None:
                    return True
        except OSError:
            return True
        return False
    if os.path.exists(saved_beyond):
        return True
    if any(
        (saved_beyond == lib or saved_beyond.startswith(lib + os.sep))
        and not os.path.isdir(os.path.join(lib, "steamapps"))
        for lib in configured_libs
    ):
        return True
    if any(
        os.path.islink(os.path.join(lib, "steamapps", "common", "Bigscreen Beyond Driver"))
        and os.path.realpath(os.path.join(lib, "steamapps", "common", "Bigscreen Beyond Driver")) == saved_beyond
        for lib in libs
    ):
        return True
    if any(
        (saved_beyond == lib or saved_beyond.startswith(lib + os.sep))
        and os.path.isfile(os.path.join(lib, "steamapps", f"appmanifest_{app}.acf"))
        for lib in libs
    ):
        return True
    if not os.path.isdir(os.path.dirname(saved_beyond)):
        return True
    return parent_replaced(saved_beyond, saved.get("beyond_parent_id"), saved.get("beyond_parent_fsid") or 0)

if (
    force != "1"
    and saved_beyond
    and parent_replaced(saved_beyond, saved.get("beyond_parent_id"), saved.get("beyond_parent_fsid") or 0)
):
    print(
        f"uninstall: warning: the Steam library folder holding {saved_beyond} was replaced or is offline; "
        "reconnect it and retry, or re-run with --force.",
        file=sys.stderr,
    )
    sys.exit(1)

beyond_lib = None
marker = os.sep + os.path.join("steamapps", "common") + os.sep
if beyond_env:
    raw_beyond = raw_beyond_env
    beyond = beyond_env_canon
    if force != "1":
        try:
            probe_game_exe(beyond)
        except OSError as exc:
            print(
                f"uninstall: warning: game directory inaccessible ({beyond}: {exc}); "
                "fix permissions and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
    raw_lib = None
    if marker in raw_beyond:
        prefix_part, suffix_part = raw_beyond.split(marker, 1)
        if ".." not in suffix_part.split(os.sep):
            raw_lib = os.path.realpath(prefix_part)
    if raw_lib in seen and os.path.isfile(os.path.join(raw_lib, "steamapps", f"appmanifest_{app}.acf")):
        beyond_lib = raw_lib
    else:
        matches = []
        for lib in libs:
            cand = os.path.join(lib, "steamapps", "common", "Bigscreen Beyond Driver")
            acf = os.path.join(lib, "steamapps", f"appmanifest_{app}.acf")
            if os.path.isfile(acf) and os.path.realpath(cand) == beyond:
                matches.append(lib)
        if len(matches) == 1:
            beyond_lib = matches[0]
        elif len(matches) > 1 and not os.environ.get("STEAM_COMPAT_DATA_PATH", ""):
            matched_libs = [
                lib for lib in matches
                if saved_compat and os.path.realpath(os.path.join(lib, "steamapps", "compatdata", app)) == saved_compat
            ]
            if len(matched_libs) == 1:
                beyond_lib = matched_libs[0]
            else:
                shadow_libs = [
                    lib for lib in matches
                    if has_shadow(os.path.join(lib, "steamapps", "compatdata", app))
                ]
                if len(shadow_libs) == 1:
                    beyond_lib = shadow_libs[0]
                else:
                    print(
                        f"uninstall: ambiguous Steam library for BEYOND_DIR {beyond} "
                        f"(matches: {', '.join(matches)}); set STEAM_COMPAT_DATA_PATH "
                        "or pass the library's game path",
                        file=sys.stderr,
                    )
                    sys.exit(1)
    if beyond_lib is None and raw_lib:
        beyond_lib = raw_lib
else:
    beyond = None
    acf_libs = []
    for lib in libs:
        cand = os.path.join(lib, "steamapps", "common", "Bigscreen Beyond Driver")
        acf = os.path.join(lib, "steamapps", f"appmanifest_{app}.acf")
        try:
            has_acf = stat.S_ISREG(os.stat(acf).st_mode)
        except (FileNotFoundError, NotADirectoryError):
            has_acf = False
        except OSError as exc:
            if force != "1":
                print(
                    f"uninstall: warning: Steam library inaccessible ({acf}: {exc}); "
                    "fix permissions and retry, or re-run with --force.",
                    file=sys.stderr,
                )
                sys.exit(1)
            has_acf = False
        if not has_acf:
            continue
        acf_libs.append((lib, cand))
        try:
            has_exe = probe_game_exe(cand)
        except OSError as exc:
            if force != "1":
                print(
                    f"uninstall: warning: game directory inaccessible ({cand}: {exc}); "
                    "fix permissions and retry, or re-run with --force.",
                    file=sys.stderr,
                )
                sys.exit(1)
            has_exe = False
        if has_exe:
            beyond = os.path.realpath(cand)
            beyond_lib = lib
            break
    if beyond is None and saved_beyond:
        if force != "1" and saved_beyond_raw and find_dangling_symlink(saved_beyond_raw) is not None:
            beyond = saved_beyond
        else:
            try:
                if probe_game_exe(saved_beyond):
                    beyond = saved_beyond
            except OSError as exc:
                if force != "1":
                    print(
                        f"uninstall: warning: game directory inaccessible ({saved_beyond}: {exc}); "
                        "fix permissions and retry, or re-run with --force.",
                        file=sys.stderr,
                    )
                    sys.exit(1)
    if beyond is None and saved_target_offline():
        beyond = saved_beyond
    if beyond is None and acf_libs:
        for lib, cand in acf_libs:
            if saved_beyond and os.path.realpath(cand) == saved_beyond:
                beyond = saved_beyond
                beyond_lib = lib
                break
        if beyond is None:
            beyond_lib, cand = acf_libs[0]
            beyond = os.path.realpath(cand)
    if beyond is None and saved_beyond and os.path.isdir(saved_beyond):
        beyond = saved_beyond
    if beyond is None:
        exe_libs = []
        for lib in libs:
            cand = os.path.join(lib, "steamapps", "common", "Bigscreen Beyond Driver")
            try:
                if probe_game_exe(cand):
                    exe_libs.append(lib)
            except OSError as exc:
                if force != "1":
                    print(
                        f"uninstall: warning: game directory inaccessible ({cand}: {exc}); "
                        "fix permissions and retry, or re-run with --force.",
                        file=sys.stderr,
                    )
                    sys.exit(1)
        def library_online(lib):
            if lib not in seen:
                return False
            sa = os.path.join(lib, "steamapps")
            try:
                st = os.stat(sa)
            except OSError:
                return False
            return stat.S_ISDIR(st.st_mode) and os.access(sa, os.X_OK)
        exe_games = {os.path.realpath(os.path.join(lib, "steamapps", "common", "Bigscreen Beyond Driver")) for lib in exe_libs}
        if saved_beyond and force != "1" and (
            len(exe_games) > 1 or (exe_games and any(not library_online(lib) for lib in configured_libs))
        ):
            print(
                f"uninstall: warning: recorded game directory {saved_beyond} is gone and several Steam libraries hold "
                "another copy or are offline; pass BEYOND_DIR for the moved copy, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
        if exe_libs:
            beyond_lib = exe_libs[0]
            beyond = os.path.realpath(os.path.join(beyond_lib, "steamapps", "common", "Bigscreen Beyond Driver"))
    if beyond is None and not saved_beyond:
        for lib in libs:
            cand = os.path.join(lib, "steamapps", "common", "Bigscreen Beyond Driver")
            if os.path.isdir(cand):
                beyond = os.path.realpath(cand)
                beyond_lib = lib
                break
    if beyond is None:
        beyond = saved_beyond or os.path.join(root, "steamapps", "common", "Bigscreen Beyond Driver")

if beyond_lib is None and marker in beyond:
    beyond_lib = beyond.split(marker, 1)[0]

extra_games = []
extra_regs = []
if marker_trusted:
    game_entries = []
    if saved_beyond:
        game_entries.append((saved_beyond, saved.get("beyond_parent_id"), saved.get("beyond_parent_fsid") or 0))
    for item in saved.get("stale_beyond") or []:
        if isinstance(item, dict):
            game_entries.append((item["path"], item.get("parent_id"), item.get("parent_fsid") or 0))
        else:
            game_entries.append((item, None, 0))
    seen_games = {beyond}
    for gpath, pid, pfsid in game_entries:
        rp = os.path.realpath(gpath)
        if rp == beyond:
            state = "offline" if parent_replaced(gpath, pid, pfsid) else "current"
        elif rp in seen_games:
            continue
        else:
            seen_games.add(rp)
            state = location_state(gpath, pid, pfsid)
        if state == "offline" and force != "1":
            print(
                f"uninstall: warning: previously used game directory unavailable or not writable ({gpath}); "
                "reconnect it or fix permissions and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
        if rp != beyond:
            (extra_games if state == "clean" else extra_regs).append(rp)
if (
    force != "1"
    and (saved_beyond or beyond_env)
    and os.path.isdir(beyond)
    and location_state(beyond, None, 0) == "offline"
):
    print(
        f"uninstall: warning: game directory unavailable or not writable ({beyond}); "
        "reconnect it or fix permissions and retry, or re-run with --force.",
        file=sys.stderr,
    )
    sys.exit(1)

if compat_env:
    compat = compat_env_canon
else:
    ordered_libs = []
    if beyond_lib:
        ordered_libs.append(beyond_lib)
    for lib in libs:
        if lib not in ordered_libs:
            ordered_libs.append(lib)
    compat = None
    if beyond_lib:
        cand_active = os.path.join(beyond_lib, "steamapps", "compatdata", app)
        if has_shadow(cand_active):
            compat = os.path.realpath(cand_active)
    if compat is None and saved_compat and has_shadow(saved_compat):
        compat = saved_compat
    if compat is None:
        for lib in ordered_libs:
            cand = os.path.join(lib, "steamapps", "compatdata", app)
            if has_shadow(cand):
                compat = os.path.realpath(cand)
                break
    if compat is None and saved_compat and os.path.isdir(os.path.join(saved_compat, "pfx", "drive_c")):
        if not beyond_lib or saved_beyond == beyond:
            compat = saved_compat
    if compat is None:
        for lib in ordered_libs:
            cand = os.path.join(lib, "steamapps", "compatdata", app)
            if os.path.isdir(os.path.join(cand, "pfx", "drive_c")):
                compat = os.path.realpath(cand)
                break
    if compat is None and saved_compat and os.path.isdir(saved_compat):
        compat = saved_compat
    if compat is None:
        for lib in ordered_libs:
            cand = os.path.join(lib, "steamapps", "compatdata", app)
            if os.path.isdir(cand):
                compat = os.path.realpath(cand)
                break
    if compat is None:
        compat = saved_compat or os.path.join(ordered_libs[0], "steamapps", "compatdata", app)

if force != "1":
    def preflight_prefix(prefix_base, check_missing_parent=False):
        pfx_dir = os.path.join(prefix_base, "pfx")
        drive_c_dir = os.path.join(pfx_dir, "drive_c")
        shadow_dir = os.path.join(drive_c_dir, "bsb-steamvr")
        for sub in (prefix_base, pfx_dir, drive_c_dir):
            d = find_dangling_symlink(sub)
            if d is not None:
                print(
                    f"uninstall: warning: Proton prefix unavailable ({d}); "
                    "reconnect it and retry, or re-run with --force.",
                    file=sys.stderr,
                )
                sys.exit(1)
        for probe in (prefix_base, pfx_dir, drive_c_dir):
            try:
                if not stat.S_ISDIR(os.stat(probe).st_mode):
                    print(
                        f"uninstall: warning: Proton prefix path is not a directory ({probe}); "
                        "move it aside and retry, or re-run with --force.",
                        file=sys.stderr,
                    )
                    sys.exit(1)
            except FileNotFoundError:
                if probe == prefix_base and check_missing_parent:
                    parent_dir = os.path.dirname(prefix_base.rstrip(os.sep))
                    try:
                        os.stat(parent_dir)
                    except FileNotFoundError:
                        print(
                            f"uninstall: warning: Proton prefix unavailable ({prefix_base}); "
                            "reconnect it and retry, or re-run with --force.",
                            file=sys.stderr,
                        )
                        sys.exit(1)
                    except OSError as exc:
                        print(
                            f"uninstall: warning: Proton prefix inaccessible ({prefix_base}: {exc}); "
                            "fix permissions and retry, or re-run with --force.",
                            file=sys.stderr,
                        )
                        sys.exit(1)
                    cp_exp = saved_compat_parent_ids.get(os.path.normpath(prefix_base))
                    if cp_exp is not None and dir_replaced(parent_dir, cp_exp[0], cp_exp[1]):
                        print(
                            f"uninstall: warning: Proton prefix parent directory was replaced ({prefix_base}); "
                            "reconnect it and retry, or re-run with --force.",
                            file=sys.stderr,
                        )
                        sys.exit(1)
                elif probe in (pfx_dir, drive_c_dir) and check_missing_parent:
                    parent_dir = os.path.dirname(probe)
                    try:
                        if not os.listdir(parent_dir):
                            print(
                                f"uninstall: warning: Proton prefix unavailable ({prefix_base}); "
                                "reconnect it and retry, or re-run with --force.",
                                file=sys.stderr,
                            )
                            sys.exit(1)
                    except OSError as exc:
                        print(
                            f"uninstall: warning: Proton prefix inaccessible ({parent_dir}: {exc}); "
                            "fix permissions and retry, or re-run with --force.",
                            file=sys.stderr,
                        )
                        sys.exit(1)
                return
            except NotADirectoryError:
                if not check_missing_parent:
                    return
                print(
                    f"uninstall: warning: Proton prefix path is obstructed ({probe}); "
                    "move the obstruction aside and retry, or re-run with --force.",
                    file=sys.stderr,
                )
                sys.exit(1)
            except OSError as exc:
                print(
                    f"uninstall: warning: Proton prefix inaccessible ({probe}: {exc}); "
                    "fix permissions and retry, or re-run with --force.",
                    file=sys.stderr,
                )
                sys.exit(1)
        has_owned = False
        try:
            sh_lst = os.lstat(shadow_dir)
        except (FileNotFoundError, NotADirectoryError):
            sh_lst = None
        except OSError as exc:
            print(
                f"uninstall: warning: Proton prefix inaccessible ({shadow_dir}: {exc}); "
                "fix permissions and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
        if sh_lst is not None and not stat.S_ISLNK(sh_lst.st_mode) and stat.S_ISDIR(sh_lst.st_mode):
            try:
                mk_lst = os.lstat(os.path.join(shadow_dir, ".bsb-eyetracking-shadow"))
            except (FileNotFoundError, NotADirectoryError):
                mk_lst = None
            except OSError as exc:
                print(
                    f"uninstall: warning: Proton prefix inaccessible ({shadow_dir}: {exc}); "
                    "fix permissions and retry, or re-run with --force.",
                    file=sys.stderr,
                )
                sys.exit(1)
            if (
                mk_lst is not None
                and not stat.S_ISLNK(mk_lst.st_mode)
                and stat.S_ISREG(mk_lst.st_mode)
                and is_active_shadow_marker(os.path.join(shadow_dir, ".bsb-eyetracking-shadow"))
            ):
                has_owned = True
        entry_count = 0
        try:
            for entry in os.scandir(drive_c_dir):
                entry_count += 1
                if is_owned_stage_entry(entry):
                    has_owned = True
                    continue
                if not entry.name.startswith(".bsb-steamvr.old."):
                    continue
                if entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
                    continue
                prev_dir = os.path.join(entry.path, "prev")
                try:
                    plst = os.lstat(prev_dir)
                except (FileNotFoundError, NotADirectoryError):
                    continue
                if stat.S_ISLNK(plst.st_mode) or not stat.S_ISDIR(plst.st_mode):
                    continue
                try:
                    pmlst = os.lstat(os.path.join(prev_dir, ".bsb-eyetracking-shadow"))
                except (FileNotFoundError, NotADirectoryError):
                    continue
                if (
                    not stat.S_ISLNK(pmlst.st_mode)
                    and stat.S_ISREG(pmlst.st_mode)
                    and is_active_shadow_marker(os.path.join(prev_dir, ".bsb-eyetracking-shadow"))
                ):
                    has_owned = True
                    break
        except (FileNotFoundError, NotADirectoryError):
            return
        except OSError as exc:
            print(
                f"uninstall: warning: Proton prefix inaccessible ({drive_c_dir}: {exc}); "
                "fix permissions and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
        recorded_sdc = saved.get("shadow_drive_c")
        expect_shadow_here = check_missing_parent and not (
            prefix_base == saved_compat_raw
            and valid_abs(recorded_sdc)
            and os.path.realpath(drive_c_dir) != os.path.realpath(recorded_sdc)
        )
        if not has_owned and expect_shadow_here and entry_count == 0:
            print(
                f"uninstall: warning: Proton prefix unavailable ({drive_c_dir} is empty); "
                "reconnect it and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
        dc_exp = saved_dc_ids.get(os.path.realpath(drive_c_dir)) or saved_dc_ids.get(os.path.normpath(drive_c_dir))
        if not has_owned and dc_exp is not None and dir_replaced(drive_c_dir, dc_exp[0], dc_exp[1]):
            print(
                f"uninstall: warning: Proton prefix drive_c was replaced ({drive_c_dir}); "
                "reconnect the original and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
        if has_owned:
            if not os.access(drive_c_dir, os.R_OK | os.W_OK | os.X_OK):
                print(
                    f"uninstall: warning: Proton prefix not accessible ({drive_c_dir}); "
                    "fix permissions and retry, or re-run with --force.",
                    file=sys.stderr,
                )
                sys.exit(1)

    saved_dc_ids = {}
    sd_map = saved.get("stale_drive_c_ids")
    if isinstance(sd_map, dict):
        for k, v in sd_map.items():
            if valid_abs(k) and isinstance(v, dict) and isinstance(v.get("id"), list):
                pair = (v["id"], v.get("fsid") or 0)
                saved_dc_ids[os.path.normpath(k)] = pair
                if find_dangling_symlink(k) is None:
                    saved_dc_ids[os.path.realpath(k)] = pair
    if valid_abs(saved.get("shadow_drive_c")) and saved.get("shadow_drive_c_id"):
        sdc_k = saved["shadow_drive_c"]
        pair = (saved["shadow_drive_c_id"], saved.get("shadow_drive_c_fsid") or 0)
        saved_dc_ids[os.path.normpath(sdc_k)] = pair
        if find_dangling_symlink(sdc_k) is None:
            saved_dc_ids[os.path.realpath(sdc_k)] = pair
    saved_compat_parent_ids = {}
    cp_map = saved.get("stale_compat_parent_ids")
    if isinstance(cp_map, dict):
        for k, v in cp_map.items():
            if valid_abs(k) and isinstance(v, dict) and isinstance(v.get("id"), list):
                pair = (v["id"], v.get("fsid") or 0)
                saved_compat_parent_ids[os.path.normpath(k)] = pair
    if saved.get("compat_parent_id"):
        pair = (saved["compat_parent_id"], saved.get("compat_parent_fsid") or 0)
        ck = saved.get("compat_data")
        if valid_abs(ck):
            saved_compat_parent_ids[os.path.normpath(ck)] = pair

    stage_new_re = re.compile(r"^\.bsb-steamvr\.new\.[A-Za-z0-9_-]{6}$")
    stage_old_re = re.compile(r"^\.bsb-steamvr\.old\.[A-Za-z0-9_-]{6}$")
    stage_deploy_re = re.compile(r"^\.bsb-et-deploy\.[A-Za-z0-9_-]{6}$")
    me_uid = os.geteuid()

    def is_owned_stage_entry(entry):
        if entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
            return False
        try:
            if os.lstat(entry.path).st_uid != me_uid:
                return False
            if stage_old_re.match(entry.name):
                with os.scandir(entry.path) as sub_it:
                    return next(sub_it, None) is None
            if not stage_new_re.match(entry.name):
                return False
            sfd = os.open(entry.path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                for sname in os.listdir(sfd):
                    sst = os.lstat(sname, dir_fd=sfd)
                    if stat.S_ISLNK(sst.st_mode):
                        continue
                    if sname == ".bsb-eyetracking-shadow" and stat.S_ISREG(sst.st_mode) and sst.st_uid == me_uid:
                        continue
                    if sname == "bin" and stat.S_ISDIR(sst.st_mode) and sst.st_uid == me_uid:
                        bfd = os.open("bin", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=sfd)
                        try:
                            for bname in os.listdir(bfd):
                                bst = os.lstat(bname, dir_fd=bfd)
                                if stat.S_ISLNK(bst.st_mode):
                                    continue
                                if bname == "win64" and stat.S_ISDIR(bst.st_mode) and bst.st_uid == me_uid:
                                    wfd = os.open("win64", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=bfd)
                                    try:
                                        for wname in os.listdir(wfd):
                                            wst = os.lstat(wname, dir_fd=wfd)
                                            if stat.S_ISLNK(wst.st_mode):
                                                continue
                                            if (wname == "vrpathreg.exe" or stage_deploy_re.match(wname)) and stat.S_ISREG(wst.st_mode) and wst.st_uid == me_uid:
                                                continue
                                            return False
                                    finally:
                                        os.close(wfd)
                                else:
                                    return False
                        finally:
                            os.close(bfd)
                    else:
                        return False
                return True
            finally:
                os.close(sfd)
        except OSError:
            return False

    checked_prefixes = []
    if compat_env:
        checked_prefixes.append((raw_compat_env, False))
    elif beyond_lib:
        checked_prefixes.append((os.path.join(beyond_lib, "steamapps", "compatdata", app), False))
    checked_prefixes.append((compat, False))
    if saved_compat_raw:
        checked_prefixes.append((saved_compat_raw, True))
    for sc in saved_stale_compats:
        checked_prefixes.append((sc, True))
    seen_preflight = set()
    for p_path, check_parent in checked_prefixes:
        key = (p_path, check_parent)
        if key in seen_preflight:
            continue
        seen_preflight.add(key)
        preflight_prefix(p_path, check_parent)

    active_dc_canon_pf = os.path.realpath(os.path.join(compat, "pfx", "drive_c"))
    def preflight_drive_c(drive_c_dir):
        shadow_dir = os.path.join(drive_c_dir, "bsb-steamvr")
        d = find_dangling_symlink(drive_c_dir)
        if d is not None:
            print(
                f"uninstall: warning: Proton prefix unavailable ({d}); "
                "reconnect it and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
        if os.path.realpath(drive_c_dir) == active_dc_canon_pf:
            return
        try:
            if not stat.S_ISDIR(os.stat(drive_c_dir).st_mode):
                print(
                    f"uninstall: warning: Proton prefix path is not a directory ({drive_c_dir}); "
                    "move it aside and retry, or re-run with --force.",
                    file=sys.stderr,
                )
                sys.exit(1)
        except FileNotFoundError:
            parent = os.path.dirname(drive_c_dir)
            try:
                os.lstat(parent)
            except FileNotFoundError:
                if os.path.basename(parent) == "pfx":
                    gp = os.path.dirname(parent)
                    try:
                        if os.path.isdir(gp) and os.listdir(gp):
                            return
                    except FileNotFoundError:
                        pass
                    except OSError as exc:
                        print(
                            f"uninstall: warning: Proton prefix inaccessible ({drive_c_dir}: {exc}); "
                            "fix permissions and retry, or re-run with --force.",
                            file=sys.stderr,
                        )
                        sys.exit(1)
                print(
                    f"uninstall: warning: Proton prefix unavailable ({drive_c_dir}); "
                    "reconnect it and retry, or re-run with --force.",
                    file=sys.stderr,
                )
                sys.exit(1)
            except OSError as exc:
                print(
                    f"uninstall: warning: Proton prefix inaccessible ({drive_c_dir}: {exc}); "
                    "fix permissions and retry, or re-run with --force.",
                    file=sys.stderr,
                )
                sys.exit(1)
            try:
                if os.path.isdir(parent) and not os.listdir(parent):
                    print(
                        f"uninstall: warning: Proton prefix unavailable ({drive_c_dir}); "
                        "reconnect it and retry, or re-run with --force.",
                        file=sys.stderr,
                    )
                    sys.exit(1)
            except OSError as exc:
                print(
                    f"uninstall: warning: Proton prefix inaccessible ({drive_c_dir}: {exc}); "
                    "fix permissions and retry, or re-run with --force.",
                    file=sys.stderr,
                )
                sys.exit(1)
            return
        except NotADirectoryError:
            print(
                f"uninstall: warning: Proton prefix path is obstructed ({drive_c_dir}); "
                "move the obstruction aside and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
        except OSError as exc:
            print(
                f"uninstall: warning: Proton prefix inaccessible ({drive_c_dir}: {exc}); "
                "fix permissions and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
        has_owned = False
        try:
            sh_lst = os.lstat(shadow_dir)
        except (FileNotFoundError, NotADirectoryError):
            sh_lst = None
        except OSError as exc:
            print(
                f"uninstall: warning: Proton prefix inaccessible ({shadow_dir}: {exc}); "
                "fix permissions and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
        if sh_lst is not None and not stat.S_ISLNK(sh_lst.st_mode) and stat.S_ISDIR(sh_lst.st_mode):
            try:
                mk_lst = os.lstat(os.path.join(shadow_dir, ".bsb-eyetracking-shadow"))
            except (FileNotFoundError, NotADirectoryError):
                mk_lst = None
            except OSError as exc:
                print(
                    f"uninstall: warning: Proton prefix inaccessible ({shadow_dir}: {exc}); "
                    "fix permissions and retry, or re-run with --force.",
                    file=sys.stderr,
                )
                sys.exit(1)
            if (
                mk_lst is not None
                and not stat.S_ISLNK(mk_lst.st_mode)
                and stat.S_ISREG(mk_lst.st_mode)
                and is_active_shadow_marker(os.path.join(shadow_dir, ".bsb-eyetracking-shadow"))
            ):
                has_owned = True
        entry_count = 0
        try:
            for entry in os.scandir(drive_c_dir):
                entry_count += 1
                if is_owned_stage_entry(entry):
                    has_owned = True
                    continue
                if not entry.name.startswith(".bsb-steamvr.old."):
                    continue
                if entry.is_symlink() or not entry.is_dir(follow_symlinks=False):
                    continue
                prev_dir = os.path.join(entry.path, "prev")
                try:
                    plst = os.lstat(prev_dir)
                except (FileNotFoundError, NotADirectoryError):
                    continue
                if stat.S_ISLNK(plst.st_mode) or not stat.S_ISDIR(plst.st_mode):
                    continue
                try:
                    pmlst = os.lstat(os.path.join(prev_dir, ".bsb-eyetracking-shadow"))
                except (FileNotFoundError, NotADirectoryError):
                    continue
                if (
                    not stat.S_ISLNK(pmlst.st_mode)
                    and stat.S_ISREG(pmlst.st_mode)
                    and is_active_shadow_marker(os.path.join(prev_dir, ".bsb-eyetracking-shadow"))
                ):
                    has_owned = True
                    break
        except (FileNotFoundError, NotADirectoryError):
            return
        except OSError as exc:
            print(
                f"uninstall: warning: Proton prefix inaccessible ({drive_c_dir}: {exc}); "
                "fix permissions and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
        if not has_owned and entry_count == 0:
            print(
                f"uninstall: warning: Proton prefix unavailable ({drive_c_dir} is empty); "
                "reconnect it and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
        dc_exp = saved_dc_ids.get(os.path.realpath(drive_c_dir)) or saved_dc_ids.get(os.path.normpath(drive_c_dir))
        if not has_owned and dc_exp is not None and dir_replaced(drive_c_dir, dc_exp[0], dc_exp[1]):
            print(
                f"uninstall: warning: Proton prefix drive_c was replaced ({drive_c_dir}); "
                "reconnect the original and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)
        if has_owned and not os.access(drive_c_dir, os.R_OK | os.W_OK | os.X_OK):
            print(
                f"uninstall: warning: Proton prefix not accessible ({drive_c_dir}); "
                "fix permissions and retry, or re-run with --force.",
                file=sys.stderr,
            )
            sys.exit(1)

    for dc_item in saved_stale_drive_cs:
        preflight_drive_c(dc_item)

out_stale = []
for sc in saved_stale_compats:
    rp = os.path.realpath(sc)
    if rp != compat and rp != saved_compat and rp not in out_stale:
        out_stale.append(rp)
active_dc_canon = os.path.realpath(os.path.join(compat, "pfx", "drive_c"))
out_stale_dcs = []
for dc_item in saved_stale_drive_cs:
    rp = os.path.realpath(dc_item)
    if rp != active_dc_canon and rp not in out_stale_dcs:
        out_stale_dcs.append(rp)
saved_vrpath_config = saved.get("vrpath_config") if valid_abs(saved.get("vrpath_config")) else ""
saved_vrpath_file = saved.get("vrpath_file") if valid_abs(saved.get("vrpath_file")) else ""
saved_vrpath_dir = saved.get("vrpath_dir") if valid_abs(saved.get("vrpath_dir")) else ""
saved_steamvr = saved.get("steamvr") if valid_abs(saved.get("steamvr")) else ""
vid = saved.get("vrpath_dir_id")
saved_vrpath_dir_id = (
    f"{vid[0]}:{vid[1]}"
    if (
        saved_vrpath_dir
        and isinstance(vid, list)
        and len(vid) == 2
        and all(isinstance(x, int) and not isinstance(x, bool) and x >= 0 for x in vid)
    )
    else ""
)
vfsid = saved.get("vrpath_dir_fsid")
saved_vrpath_dir_fsid = (
    str(vfsid)
    if saved_vrpath_dir_id and isinstance(vfsid, int) and not isinstance(vfsid, bool) and vfsid > 0
    else ""
)
tagged_stale = (
    ["C" + c for c in out_stale] + ["D" + d for d in out_stale_dcs]
    + ["G" + g for g in extra_games] + ["R" + g for g in extra_regs]
)
sys.stdout.write(
    "\0".join([
        root,
        beyond,
        compat,
        saved_beyond,
        saved_compat,
        saved_steamvr,
        saved_vrpath_config,
        saved_vrpath_file,
        saved_vrpath_dir,
        saved_vrpath_dir_id,
        saved_vrpath_dir_fsid,
    ] + tagged_stale) + "\0"
)
PY
}

saved_stale_compats=()
saved_stale_drive_cs=()
extra_games=()
extra_regs=()
if ! {
    IFS= read -r -d '' _root &&
    IFS= read -r -d '' beyond &&
    IFS= read -r -d '' compat_data &&
    IFS= read -r -d '' saved_beyond &&
    IFS= read -r -d '' saved_compat &&
    IFS= read -r -d '' saved_steamvr &&
    IFS= read -r -d '' saved_vrpath_config &&
    IFS= read -r -d '' saved_vrpath_file &&
    IFS= read -r -d '' saved_vrpath_dir &&
    IFS= read -r -d '' saved_vrpath_dir_id &&
    IFS= read -r -d '' saved_vrpath_dir_fsid &&
    while IFS= read -r -d '' _stale_c; do
        case $_stale_c in
            C/*)
                _sc_val=${_stale_c#C}
                if [[ $_sc_val != "$compat_data" && $_sc_val != "$saved_compat" ]]; then
                    saved_stale_compats+=("$_sc_val")
                fi
                ;;
            D/*)
                saved_stale_drive_cs+=("${_stale_c#D}")
                ;;
            G/*)
                extra_games+=("${_stale_c#G}")
                ;;
            R/*)
                extra_regs+=("${_stale_c#R}")
                ;;
        esac
    done
} < <(discover_steam_paths); then
    exit 1
fi

prefix=$(realpath -m -- "$compat_data/pfx")
base=$beyond/bin/eyetracking
driver=$base/ETDriver
shadow=$prefix/drive_c/bsb-steamvr
marker=.bsb-eyetracking-shadow
settings=$beyond/bin/beyond_settings.json

clean_extra_compats=0
if [[ -z ${STEAM_COMPAT_DATA_PATH:-} ]] || [[ -n $saved_compat && $compat_data == "$saved_compat" ]]; then
    clean_extra_compats=1
fi

extra_compats=()
if [[ -n $saved_compat && $saved_compat != "$compat_data" ]]; then
    extra_compats+=("$saved_compat")
fi
for _stale_c in "${saved_stale_compats[@]}"; do
    if [[ -n $_stale_c && $_stale_c != "$compat_data" && $_stale_c != "$saved_compat" ]]; then
        extra_compats+=("$_stale_c")
    fi
done

busy_prefixes=("$prefix")
busy_drive_cs=("$(realpath -m -- "$prefix/drive_c")")
if (( clean_extra_compats )); then
    for _extra_c in "${extra_compats[@]}"; do
        _extra_pfx=$(realpath -m -- "$_extra_c/pfx")
        _seen=0
        for _bp in "${busy_prefixes[@]}"; do
            if [[ $_bp == "$_extra_pfx" ]]; then
                _seen=1
                break
            fi
        done
        if (( ! _seen )); then
            busy_prefixes+=("$_extra_pfx")
        fi
    done
    for _extra_dc in "${saved_stale_drive_cs[@]}"; do
        _extra_dc_canon=$(realpath -m -- "$_extra_dc")
        _seen=0
        for _bdc in "${busy_drive_cs[@]}"; do
            if [[ $_bdc == "$_extra_dc_canon" ]]; then
                _seen=1
                break
            fi
        done
        if (( ! _seen )); then
            busy_drive_cs+=("$_extra_dc_canon")
        fi
    done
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

proc_matches_drive_c() {
    local proc_dir=$1
    local target_dc=$2
    local item
    {
        while IFS= read -r -d '' item; do
            if [[ $item == WINEPREFIX=* ]] &&
               [[ $(realpath -m -- "${item#WINEPREFIX=}/drive_c") == "$target_dc" ]]; then
                return 0
            fi
        done < "$proc_dir/environ"
    } 2>/dev/null || true
    return 1
}

shopt -s nullglob
for proc in /proc/[0-9]*; do
    { IFS= read -r comm < "$proc/comm"; } 2>/dev/null || continue
    if [[ $comm == [Bb][Ee][Yy][Oo][Nn][Dd][Hh][Ii][Dd].[Ee][Xx][Ee] ]]; then
        for _bp in "${busy_prefixes[@]}"; do
            if proc_matches_prefix "$proc" "$_bp"; then
                echo "uninstall: BeyondHID.exe is running in $_bp; close Bigscreen Beyond Utility first" >&2
                exit 1
            fi
        done
        for _bdc in "${busy_drive_cs[@]}"; do
            if proc_matches_drive_c "$proc" "$_bdc"; then
                echo "uninstall: BeyondHID.exe is running in ${_bdc%/drive_c}; close Bigscreen Beyond Utility first" >&2
                exit 1
            fi
        done
    fi
done
shopt -u nullglob

has_drive_c_lock=0
if [[ -d $prefix/drive_c ]]; then
    if [[ -r $prefix/drive_c ]]; then
        exec 9<"$prefix/drive_c"
        flock -x 9
        has_drive_c_lock=1
    elif (( ! force )); then
        echo "uninstall: warning: Proton prefix drive_c is not readable ($prefix/drive_c); fix permissions and retry, or re-run with --force." >&2
        exit 1
    fi
fi

game_status=0
if (( ! force )) && [[ -n $saved_beyond || -n ${BEYOND_DIR:-} ]]; then
    if [[ ! -d $beyond/bin ]]; then
        echo "uninstall: warning: game directory unavailable ($beyond/bin not found); reconnect it and retry, or re-run with --force if Bigscreen Beyond Driver was already uninstalled." >&2
        game_status=1
    elif ! python3 -I -B - "$beyond/bin" <<'PY'
import os, sys
try:
    with os.scandir(sys.argv[1]) as it:
        if next(it, None) is None:
            sys.exit(1)
except OSError:
    sys.exit(1)
PY
    then
        echo "uninstall: warning: game directory unavailable ($beyond/bin is empty or inaccessible); reconnect it and retry, or re-run with --force if Bigscreen Beyond Driver was already uninstalled." >&2
        game_status=1
    fi
fi

revert_settings() {
    python3 -I -B - "$1" "${2:-apply}" <<'PY'
import json
import math
import ntpath
import os
import stat
import sys

path, mode = sys.argv[1:3]
parent = os.path.dirname(path) or "."
base = os.path.basename(path)
bak_base = base + ".bsb-et-bak"
shadow_path = r"C:\bsb-steamvr"
default_steamvr = r"C:\Program Files (x86)\Steam\steamapps\common\SteamVR"

def is_shadow_path(val):
    return (
        isinstance(val, str)
        and ntpath.normpath(val.replace("/", "\\")).casefold() == shadow_path.casefold()
    )

def fail(msg):
    print(f"uninstall: warning: {msg}", file=sys.stderr)
    sys.exit(1)

def reject_constant(token):
    raise ValueError(token)

def parse_finite_float(token):
    val = float(token)
    if not math.isfinite(val):
        raise ValueError(token)
    return val

def load_json_obj(pfd, name):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=pfd)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return None, None, None
        meta = (st.st_dev, st.st_ino, st.st_mtime_ns, st.st_size)
        mode = stat.S_IMODE(st.st_mode)
        f = os.fdopen(fd, "rb")
        fd = -1
        with f:
            raw = f.read()
    finally:
        if fd >= 0:
            os.close(fd)
    obj = json.loads(
        raw.decode("utf-8-sig"),
        parse_constant=reject_constant,
        parse_float=parse_finite_float,
    )
    return (obj if isinstance(obj, dict) else None), mode, meta

try:
    pfd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
except OSError as exc:
    fail(f"failed to open settings directory {parent}: {exc}")

try:
    try:
        lst = os.lstat(base, dir_fd=pfd)
    except FileNotFoundError:
        sys.exit(0)
    except OSError as exc:
        fail(f"failed to stat {path}: {exc}")
    if stat.S_ISLNK(lst.st_mode) or not stat.S_ISREG(lst.st_mode):
        fail(f"refusing non-regular or symlinked settings file: {path}")

    try:
        data, orig_mode, orig_id = load_json_obj(pfd, base)
    except (OSError, UnicodeDecodeError, ValueError) as exc:
        fail(f"failed to read {path}: {exc}")
    if not data or not is_shadow_path(data.get("steamvr_path")):
        sys.exit(0)

    restore_path = default_steamvr
    try:
        bak_data, _, _ = load_json_obj(pfd, bak_base)
        if bak_data is None:
            fail(f"invalid settings backup {os.path.join(parent, bak_base)}")
    except FileNotFoundError:
        bak_data = None
    except (OSError, UnicodeDecodeError, ValueError) as exc:
        fail(f"failed to read settings backup {os.path.join(parent, bak_base)}: {exc}")
    if bak_data and isinstance(bak_data.get("steamvr_path"), str):
        cand = bak_data["steamvr_path"]
        if cand and not is_shadow_path(cand):
            restore_path = cand

    if mode == "check":
        if not os.access(parent, os.W_OK | os.X_OK):
            fail(f"settings directory is not writable: {parent}")
        sys.exit(0)
    data["steamvr_path"] = restore_path
    out = (json.dumps(data, indent=4, ensure_ascii=True, allow_nan=False) + "\n").encode("utf-8")
    for _ in range(16):
        tmp_name = f".{base}.{os.getpid()}.{os.urandom(6).hex()}"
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
        except OSError as exc:
            fail(f"failed to create temp file in {parent}: {exc}")
    else:
        fail(f"failed to create temp file in {parent}")

    try:
        os.fchmod(tfd, orig_mode or 0o600)
        tf = os.fdopen(tfd, "wb")
        tfd = -1
        with tf:
            tf.write(out)
            tf.flush()
            os.fsync(tf.fileno())
        cur = os.lstat(base, dir_fd=pfd)
        if (cur.st_dev, cur.st_ino, cur.st_mtime_ns, cur.st_size) != orig_id:
            fail("beyond_settings.json changed during uninstall; close Bigscreen Beyond Utility and retry")
        os.replace(tmp_name, base, src_dir_fd=pfd, dst_dir_fd=pfd)
    except BaseException as exc:
        try:
            os.unlink(tmp_name, dir_fd=pfd)
        except OSError:
            pass
        if isinstance(exc, SystemExit):
            raise
        fail(f"failed to update {path}: {exc}")
    finally:
        if tfd >= 0:
            os.close(tfd)
    print(f"uninstall: reverted steamvr_path in beyond_settings.json to {restore_path}")
finally:
    os.close(pfd)
PY
}
reg_status=0
run_openvrpaths() {
    local -a ov_unset=() ov_set=()
    if (( has_drive_c_lock )); then
        ov_set+=("_BSB_HELD_DIR_LOCK_FD=9")
    else
        ov_unset+=("-u" "_BSB_HELD_DIR_LOCK_FD")
    fi
    if (( ! force )) && [[ -n $saved_vrpath_dir && -n $saved_vrpath_dir_id ]]; then
        ov_set+=("_BSB_EXPECTED_VRPATH_DIR=$saved_vrpath_dir" "_BSB_EXPECTED_VRPATH_DIR_ID=$saved_vrpath_dir_id")
        if [[ -n $saved_vrpath_dir_fsid ]]; then
            ov_set+=("_BSB_EXPECTED_VRPATH_DIR_FSID=$saved_vrpath_dir_fsid")
        else
            ov_unset+=("-u" "_BSB_EXPECTED_VRPATH_DIR_FSID")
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
    env "${ov_unset[@]}" "${ov_set[@]}" python3 -I -B "$script_dir/openvrpaths.py" "$@"
}
remove_vrpath_driver() {
    local rc=0
    run_openvrpaths remove "$@" || rc=$?
    if (( rc == 3 )); then
        if (( force )); then
            echo "uninstall: warning: OpenVR registry directory unavailable (continuing because --force was set)" >&2
            return 0
        elif [[ -f $install_dir/$scripts_marker || -e $driver/bin/linux64/driver_BeyondEyetracking.so || -e $beyond/bin/bsb_launcher.exe || -n ${VR_PATHREG_OVERRIDE:-} ]]; then
            return 3
        fi
        return 0
    fi
    return "$rc"
}
extra_drivers=()
for _game in "${extra_games[@]}" "${extra_regs[@]}"; do
    extra_drivers+=("$_game/bin/eyetracking/ETDriver")
done
settings_status=0
if (( game_status == 0 && ! force )); then
    _BSB_DRY_RUN=1 remove_vrpath_driver "$driver" "${extra_drivers[@]}" || reg_status=$?
    if (( reg_status == 0 )) && [[ ${BSB_CONFIGURE_SETTINGS:-1} != 0 ]]; then
        for _game in "$beyond" "${extra_games[@]}"; do
            if [[ -d $_game/bin ]] && ! revert_settings "$_game/bin/beyond_settings.json" check; then
                settings_status=1
            fi
        done
    fi
fi
if (( game_status == 0 && reg_status == 0 && settings_status == 0 )) && [[ ${BSB_CONFIGURE_SETTINGS:-1} != 0 ]]; then
    for _game in "$beyond" "${extra_games[@]}"; do
        if [[ -d $_game/bin ]]; then
            if ! revert_settings "$_game/bin/beyond_settings.json"; then
                if (( force )); then
                    echo "uninstall: warning: could not revert beyond_settings.json in $_game (continuing because --force was set)" >&2
                else
                    settings_status=1
                fi
            fi
        fi
    done
fi
if (( game_status == 0 && reg_status == 0 && settings_status == 0 )); then
    remove_vrpath_driver "$driver" "${extra_drivers[@]}" || reg_status=$?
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

if (( game_status == 0 && reg_status == 0 && settings_status == 0 )); then
    for _game in "$beyond" "${extra_games[@]}"; do
        if [[ $_game == "$beyond" || -d $_game/bin ]]; then
            if ! rm -f -- \
                "$_game/bin/bsb_launcher.exe" \
                "$_game/bin/eyetracking/ETClient/et_bridge.exe" \
                "$_game/bin/eyetracking/ETDriver/bin/linux64/driver_BeyondEyetracking.so" ||
               ! clean_game_deploy_residue "$_game"; then
                if (( force )); then
                    echo "uninstall: warning: could not remove bridge binaries from $_game (continuing because --force was set)" >&2
                else
                    game_status=1
                fi
            fi
        fi
    done
fi

remove_marked_shadow() (
    local dir=${1%/}
    local legacy_steamvr=${2:-$saved_steamvr}
    python3 -I -B - "$dir" "$marker" "$legacy_steamvr" <<'PY'
import json, os, stat, sys
root, marker, legacy_steamvr = sys.argv[1:4]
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
        print(f"uninstall: unsupported or corrupt shadow marker: {marker_path}", file=sys.stderr)
        sys.exit(1)
    if not isinstance(mobj, dict) or mobj.get("version") != 1:
        print(f"uninstall: unsupported or corrupt shadow marker: {marker_path}", file=sys.stderr)
        sys.exit(1)
    preserved_only = mobj.get("preserved") is True
    for key, dst_k in (("links", "root"), ("bin_links", "bin"), ("win64_links", "win64")):
        val = mobj.get(key)
        if val is None:
            managed[dst_k] = {}
        elif isinstance(val, dict) and all(isinstance(k, str) and isinstance(v, str) for k, v in val.items()):
            managed[dst_k] = val
        else:
            print(f"uninstall: unsupported or corrupt shadow marker: {marker_path}", file=sys.stderr)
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

def clean_level(path, level_key, allow_vrpathreg=False, skip_names=()):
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
                    w_ok, w_unk = clean_level(win64_dir, "win64", allow_vrpathreg=True)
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
            b_ok, b_unk = clean_level(bin_dir, "bin", skip_names=("win64",))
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

t_ok, t_unk = clean_level(root, "root", skip_names=("bin", marker))
if not t_ok:
    ok = False
if t_unk:
    has_unknown = True

if not ok:
    sys.exit(1)

if has_unknown or os.path.lexists(bin_dir):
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
        print(f"uninstall: preserved non-shadow files in {root}", file=sys.stderr)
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

is_active_shadow() {
    local dir=$1
    [[ -d $dir && ! -L $dir && -f $dir/$marker && ! -L $dir/$marker ]] || return 1
    python3 -I -B - "$dir/$marker" <<'PY'
import json, os, stat, sys
p = sys.argv[1]
try:
    fd = os.open(p, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            sys.exit(1)
        with os.fdopen(fd, "rb") as f:
            fd = -1
            raw = f.read()
    finally:
        if fd >= 0:
            os.close(fd)
except OSError:
    sys.exit(0)
if not raw:
    sys.exit(0)
try:
    obj = json.loads(raw.decode("utf-8"))
except (UnicodeDecodeError, ValueError):
    sys.exit(0)
sys.exit(1 if isinstance(obj, dict) and obj.get("preserved") is True else 0)
PY
}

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
            if remove_marked_shadow "$bk/prev"; then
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

shadow_status=0
if (( settings_status == 0 && game_status == 0 && reg_status == 0 )); then
    if [[ -d $shadow && ! -L $shadow && -f $shadow/$marker && ! -L $shadow/$marker ]]; then
        if ! remove_marked_shadow "$shadow"; then
            if (( force )); then
                echo "uninstall: warning: could not remove $shadow (continuing because --force was set)" >&2
            else
                shadow_status=1
            fi
        fi
    fi
    if [[ -d $prefix/drive_c ]]; then
        if [[ -r $prefix/drive_c ]]; then
            if ! cleanup_shadow_backups_in "$prefix/drive_c"; then
                if (( force )); then
                    echo "uninstall: warning: could not clean shadow backups in $prefix/drive_c (continuing because --force was set)" >&2
                else
                    shadow_status=1
                fi
            fi
        elif (( ! force )); then
            shadow_status=1
        else
            echo "uninstall: warning: skipped unreadable prefix directory $prefix/drive_c (--force)" >&2
        fi
    fi
elif (( game_status != 0 )) && [[ -d $shadow ]]; then
    echo "uninstall: kept $shadow because game directory cleanup did not complete; retry uninstall after fixing." >&2
elif (( settings_status != 0 )) && [[ -d $shadow ]]; then
    echo "uninstall: kept $shadow because beyond_settings.json could not be reverted; retry uninstall after fixing." >&2
elif (( reg_status != 0 )) && [[ -d $shadow ]]; then
    echo "uninstall: kept $shadow because OpenVR driver deregistration did not complete; retry uninstall after fixing." >&2
fi
if (( settings_status == 0 && game_status == 0 && reg_status == 0 )); then
    clean_extra_drive_c() {
        local _extra_dc=$1
        local _extra_label=$2
        local _extra_shadow=$_extra_dc/bsb-steamvr
        if [[ -d $prefix/drive_c && -d $_extra_dc && $_extra_dc -ef $prefix/drive_c ]]; then
            return 0
        fi
        if (( clean_extra_compats )); then
            if [[ ! -d $_extra_dc ]]; then
                return 0
            fi
            if [[ ! -r $_extra_dc ]]; then
                if (( force )); then
                    if [[ -d $_extra_shadow && ! -L $_extra_shadow && -f $_extra_shadow/$marker && ! -L $_extra_shadow/$marker ]]; then
                        remove_marked_shadow "$_extra_shadow" 2>/dev/null ||
                            echo "uninstall: warning: could not remove $_extra_shadow (--force)" >&2
                    fi
                    echo "uninstall: warning: skipped unreadable prefix directory $_extra_dc (--force)" >&2
                    return 0
                fi
                shadow_status=1
                return 0
            fi
            if [[ -d $_extra_shadow && ! -L $_extra_shadow && -f $_extra_shadow/$marker && ! -L $_extra_shadow/$marker ]] ||
               has_shadow_backups_in "$_extra_dc"; then
                (
                    exec 8<"$_extra_dc" && flock -xn 8 || exit 1
                    remove_marked_shadow "$_extra_shadow" || exit $?
                    cleanup_shadow_backups_in "$_extra_dc" || exit $?
                ) || if (( force )); then
                    echo "uninstall: warning: could not clean shadow in $_extra_dc (--force)" >&2
                else
                    shadow_status=1
                fi
            fi
        elif (( ! force )) &&
             ( [[ -d $_extra_dc && ! -r $_extra_dc ]] ||
               is_active_shadow "$_extra_shadow" ||
               ( [[ -d $_extra_dc ]] && has_shadow_backups_in "$_extra_dc" ) ); then
            echo "uninstall: kept $install_dir because recorded prefix $_extra_label still has a shadow; re-run without STEAM_COMPAT_DATA_PATH or pass --force." >&2
            shadow_status=1
        fi
    }
    for _extra_c in "${extra_compats[@]}"; do
        _extra_pfx=$(realpath -m -- "$_extra_c/pfx")
        clean_extra_drive_c "$_extra_pfx/drive_c" "$_extra_c"
    done
    for _extra_dc in "${saved_stale_drive_cs[@]}"; do
        clean_extra_drive_c "$_extra_dc" "${_extra_dc%/drive_c}"
    done
fi

gaze_path=${BSB_ET_BRIDGE_LINUX_PATH:-$HOME/.cache/beyond-et/gaze.bin}
if [[ -f $gaze_path && ! -L $gaze_path ]]; then
    python3 -I -B - "$gaze_path" <<'PY' || true
import os, stat, struct, sys
p = sys.argv[1]
if not os.path.isabs(p) or ".." in p.split("/"):
    sys.exit(1)
parent = os.path.dirname(p)
base = os.path.basename(p)
if not base or base in (".", ".."):
    sys.exit(1)
try:
    pfd = os.open(parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
except OSError:
    sys.exit(1)
try:
    pst = os.fstat(pfd)
    if pst.st_uid != os.geteuid() or (stat.S_IMODE(pst.st_mode) & 0o077) != 0:
        sys.exit(1)
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    try:
        fd = os.open(base, flags, dir_fd=pfd)
    except OSError:
        sys.exit(1)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_uid != os.geteuid() or st.st_size != 40:
            sys.exit(1)
        hdr = os.pread(fd, 8, 0)
        if len(hdr) != 8:
            sys.exit(1)
        magic, ver = struct.unpack("<II", hdr)
        if magic != 0x42534245 or ver != 1:
            sys.exit(1)
        cur = os.lstat(base, dir_fd=pfd)
        if cur.st_dev != st.st_dev or cur.st_ino != st.st_ino:
            sys.exit(1)
        os.unlink(base, dir_fd=pfd)
    finally:
        os.close(fd)
finally:
    os.close(pfd)
PY
fi

rmdir -- "$HOME/.cache/beyond-et" 2>/dev/null || true

clean_install_dir_residue() {
    local dir=$1
    local strict=${2:-1}
    python3 -I -B - "$dir" "$scripts_marker" "$(id -u)" "$strict" <<'PY'
import os, re, stat, sys
root, marker, uid_s, strict_s = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
uid = int(uid_s)
strict = strict_s == "1"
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
    if marker_tmp_re.match(e.name) or ((not strict) and deploy_re.match(e.name)):
        if is_owned_reg(e.path):
            to_unlink.append(e.path)
        elif strict:
            sys.exit(1)
    elif e.name == "bin":
        st = os.lstat(e.path)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode) or st.st_uid != uid:
            if strict:
                sys.exit(1)
            continue
        try:
            sub_entries = list(os.scandir(e.path))
        except OSError:
            if strict:
                sys.exit(1)
            continue
        for se in sub_entries:
            if (not strict) and deploy_re.match(se.name) and is_owned_reg(se.path):
                to_unlink.append(se.path)
            elif strict:
                sys.exit(1)
        bin_dir = e.path
    elif strict:
        sys.exit(1)

for p in to_unlink:
    try:
        os.unlink(p)
    except OSError:
        if strict:
            sys.exit(1)
if bin_dir is not None:
    try:
        os.rmdir(bin_dir)
    except OSError:
        if strict:
            sys.exit(1)
PY
}

if (( reg_status == 0 && settings_status == 0 && game_status == 0 && shadow_status == 0 )) &&
   [[ -d $install_dir && ! -L $install_dir && -f $install_dir/$scripts_marker && ! -L $install_dir/$scripts_marker ]] &&
   [[ $(stat -c '%u' "$install_dir") -eq $(id -u) ]]; then
    if [[ -d $install_dir/bin && ! -L $install_dir/bin ]]; then
        rm -f -- \
            "$install_dir/bin/bsb_launcher.exe" \
            "$install_dir/bin/et_bridge.exe" \
            "$install_dir/bin/vrpathreg.exe" \
            "$install_dir/bin/driver_BeyondEyetracking.so"
    fi
    rm -f -- \
        "$install_dir/install.sh" \
        "$install_dir/launch-beyond.sh" \
        "$install_dir/fix-camera-registry.py" \
        "$install_dir/openvrpaths.py" \
        "$install_dir/uninstall.sh" \
        "$install_dir/$scripts_marker"
    clean_install_dir_residue "$install_dir" 0 || true
    rmdir -- "$install_dir/bin" 2>/dev/null || true
    rmdir -- "$install_dir" 2>/dev/null || true
elif (( reg_status == 0 && settings_status == 0 && game_status == 0 && shadow_status == 0 )) &&
     [[ -d $install_dir && ! -L $install_dir && ! -e $install_dir/$scripts_marker && ! -L $install_dir/$scripts_marker ]] &&
     [[ $(stat -c '%u' "$install_dir") -eq $(id -u) ]] &&
     clean_install_dir_residue "$install_dir" 1; then
    rmdir -- "$install_dir" 2>/dev/null || true
fi

if (( reg_status != 0 || settings_status != 0 || game_status != 0 || shadow_status != 0 )); then
    echo "uninstall: incomplete (kept $install_dir for retry)." >&2
    exit 1
fi

if [[ -d $shadow && -f $shadow/$marker && ! -L $shadow/$marker ]]; then
    echo "uninstall: removed installed binaries and scripts (preserved non-shadow files in $shadow)."
else
    echo "uninstall: removed installed binaries, scripts, and shadow directory."
fi
if [[ -f "$settings.bsb-et-bak" ]]; then
    echo "uninstall: remove the Steam launch option; install-time settings snapshot remains at $settings.bsb-et-bak."
else
    echo "uninstall: remember to remove the Steam launch option."
fi
exit 0
