#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Check, add, or remove an external driver in SteamVR's openvrpaths.vrpath."""

import fcntl
import json
import math
import os
import stat
import sys
import tempfile


def vrpath_configured_path():
    override = os.environ.get("VR_PATHREG_OVERRIDE")
    if override:
        raw = os.path.expanduser(override)
    else:
        xdg = os.environ.get("XDG_CONFIG_HOME") or os.path.expanduser("~/.config")
        raw = os.path.join(xdg, "openvr", "openvrpaths.vrpath")
    return raw if os.path.isabs(raw) else os.path.join(os.getcwd(), raw)


def vrpath_file():
    return os.path.realpath(vrpath_configured_path())


def find_dangling_symlink(path):
    cur = path.rstrip(os.sep) or os.sep
    while True:
        if os.path.islink(cur) and not os.path.exists(cur):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent


def _reject_constant(token):
    raise ValueError(f"invalid JSON constant: {token}")


def _parse_finite_float(token):
    val = float(token)
    if not math.isfinite(val):
        raise ValueError(f"non-finite JSON float: {token}")
    return val


def _strip_json_comments(text):
    """Strip // and /* */ comments and trailing commas outside JSON strings."""
    out = []
    i, n = 0, len(text)
    in_str = False
    while i < n:
        ch = text[i]
        if in_str:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                i += 1
                out.append(text[i])
            elif ch == '"':
                in_str = False
            i += 1
        elif ch == '"':
            in_str = True
            out.append(ch)
            i += 1
        elif ch == "/" and i + 1 < n and text[i + 1] == "/":
            i += 2
            while i < n and text[i] not in "\r\n":
                i += 1
        elif ch == "/" and i + 1 < n and text[i + 1] == "*":
            end = text.find("*/", i + 2)
            if end < 0:
                raise ValueError("unterminated block comment")
            out.append(" ")
            i = end + 2
        else:
            out.append(ch)
            i += 1
    cleaned = "".join(out)
    res = []
    i, n = 0, len(cleaned)
    in_str = False
    prev_sig = ""
    while i < n:
        ch = cleaned[i]
        if in_str:
            res.append(ch)
            if ch == "\\" and i + 1 < n:
                i += 1
                res.append(cleaned[i])
            elif ch == '"':
                in_str = False
                prev_sig = '"'
            i += 1
        elif ch == '"':
            in_str = True
            res.append(ch)
            i += 1
        elif ch == ",":
            j = i + 1
            while j < n and cleaned[j] in " \t\r\n":
                j += 1
            if prev_sig not in ("", "[", "{", ",") and j < n and cleaned[j] in "]}":
                i += 1
                continue
            res.append(ch)
            prev_sig = ch
            i += 1
        else:
            res.append(ch)
            if ch not in " \t\r\n":
                prev_sig = ch
            i += 1
    return "".join(res)


def load_vrpath(path):
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise ValueError(f"refusing non-regular file: {path}")
        with os.fdopen(fd, "r", encoding="utf-8-sig") as f:
            fd = -1
            raw = _strip_json_comments(f.read())
    finally:
        if fd >= 0:
            os.close(fd)
    data = json.loads(raw, parse_constant=_reject_constant, parse_float=_parse_finite_float)
    if not isinstance(data, dict):
        raise ValueError("root JSON value must be an object")
    entries = data.get("external_drivers")
    if entries is None:
        entries = []
    if not isinstance(entries, list) or not all(isinstance(x, str) for x in entries):
        raise ValueError("external_drivers must be a list of path strings or null")
    return data, entries


def atomic_write(path, data):
    mode = stat.S_IMODE(os.stat(path).st_mode)
    parent = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(prefix=".openvrpaths.", dir=parent)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            os.fchmod(f.fileno(), mode)
            json.dump(data, f, indent=2, allow_nan=False)
            f.write("\n")
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, path)
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def is_stale_beyond_et_entry(entry, target, prev_targets=None):
    """Return True if entry is an older BeyondEyetracking ETDriver registration."""
    rp = os.path.realpath(entry)
    if rp == target:
        return True
    if prev_targets and rp in prev_targets:
        return True
    norm = os.path.normpath(rp).replace("\\", "/")
    if not norm.endswith("/bin/eyetracking/ETDriver"):
        return False
    if not os.path.exists(rp):
        return False
    manifest = os.path.join(rp, "driver.vrdrivermanifest")
    try:
        fd = os.open(manifest, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return False
            f = os.fdopen(fd, "r", encoding="utf-8")
            fd = -1
            with f:
                obj = json.load(f)
        finally:
            if fd >= 0:
                os.close(fd)
        return isinstance(obj, dict) and obj.get("name") == "BeyondEyetracking"
    except (OSError, ValueError):
        return False


def _stat_fsid(path):
    try:
        return int(getattr(os.statvfs(path), "f_fsid", 0))
    except OSError:
        return 0


def _same_config_path(a, b):
    def canon(p):
        p = p.rstrip(os.sep) or os.sep
        parent = os.path.dirname(p) or os.sep
        base = os.path.basename(p)
        return os.path.join(os.path.realpath(parent), base) if base else os.path.realpath(p)
    return canon(a) == canon(b)


def _check_remove_target_name(raw_path, resolved_path, action="remove"):
    exp_cfg = os.environ.get("_BSB_EXPECTED_VRPATH_CONFIG", "")
    exp_file = os.environ.get("_BSB_EXPECTED_VRPATH_FILE", "")
    if (
        exp_cfg
        and exp_file
        and resolved_path
        and _same_config_path(raw_path, exp_cfg)
        and resolved_path.rstrip(os.sep) != exp_file.rstrip(os.sep)
    ):
        retry_hint = (
            "reconnect it and retry, or re-run uninstall with --force"
            if action == "remove"
            else "reconnect it or re-run install.sh"
        )
        print(
            f"openvrpaths: registry target changed ({resolved_path}); {retry_hint}",
            file=sys.stderr,
        )
        return 3
    return 0


def _check_remove_parent(raw_path, resolved_path=None, check_identity=True, action="remove"):
    raw_parent = os.path.dirname(raw_path) or os.sep
    check_dirs = [raw_parent]
    if os.path.islink(raw_path):
        try:
            link_target = os.readlink(raw_path)
            link_full = link_target if os.path.isabs(link_target) else os.path.join(raw_parent, link_target)
            link_parent = os.path.dirname(link_full) or os.sep
            if link_parent not in check_dirs:
                check_dirs.append(link_parent)
        except OSError:
            pass
    res_parent = os.path.dirname(resolved_path) or os.sep if resolved_path else raw_parent
    if res_parent not in check_dirs:
        check_dirs.append(res_parent)

    retry_hint = (
        "reconnect it and retry, or re-run uninstall with --force"
        if action == "remove"
        else "reconnect it or re-run install.sh"
    )
    stats = []
    res_pst = None
    for cand_dir in check_dirs:
        try:
            pst = os.stat(cand_dir)
        except (FileNotFoundError, NotADirectoryError):
            print(
                f"openvrpaths: registry directory unavailable ({cand_dir}); {retry_hint}",
                file=sys.stderr,
            )
            return 3
        except OSError as exc:
            print(f"openvrpaths: {exc}", file=sys.stderr)
            return 1
        if not stat.S_ISDIR(pst.st_mode):
            print(
                f"openvrpaths: registry directory unavailable ({cand_dir}); {retry_hint}",
                file=sys.stderr,
            )
            return 3
        stats.append((cand_dir, pst))
        if cand_dir == res_parent:
            res_pst = pst

    if not check_identity:
        return 0

    exp_dir = os.environ.get("_BSB_EXPECTED_VRPATH_DIR", "")
    exp_id = os.environ.get("_BSB_EXPECTED_VRPATH_DIR_ID", "")
    exp_cfg = os.environ.get("_BSB_EXPECTED_VRPATH_CONFIG", "")
    exp_file = os.environ.get("_BSB_EXPECTED_VRPATH_FILE", "")
    exp_fsid_s = os.environ.get("_BSB_EXPECTED_VRPATH_DIR_FSID", "")
    exp_fsid = int(exp_fsid_s) if exp_fsid_s.isdigit() and int(exp_fsid_s) > 0 else 0

    def dir_matches(cand_dir, pst, exp_pair):
        if exp_fsid:
            cur_fsid = _stat_fsid(cand_dir)
            if cur_fsid > 0:
                return (cur_fsid, pst.st_ino) == (exp_fsid, exp_pair[1])
        return (pst.st_dev, pst.st_ino) == exp_pair

    if exp_id and ":" in exp_id:
        dev_s, ino_s = exp_id.split(":", 1)
        if dev_s.isdigit() and ino_s.isdigit():
            exp_pair = (int(dev_s), int(ino_s))
            if exp_cfg and res_pst is not None and _same_config_path(raw_path, exp_cfg):
                if not dir_matches(res_parent, res_pst, exp_pair):
                    print(
                        f"openvrpaths: registry directory changed or unmounted ({res_parent}); {retry_hint}",
                        file=sys.stderr,
                    )
                    return 3
                if exp_file and resolved_path and resolved_path.rstrip(os.sep) != exp_file.rstrip(os.sep):
                    print(
                        f"openvrpaths: registry target changed ({resolved_path}); {retry_hint}",
                        file=sys.stderr,
                    )
                    return 3
            if exp_dir:
                exp_real = os.path.realpath(exp_dir)
                exp_trimmed = exp_dir.rstrip(os.sep) or os.sep
                for cand_dir, pst in stats:
                    cand_trimmed = cand_dir.rstrip(os.sep) or os.sep
                    cand_real = os.path.realpath(cand_dir)
                    if cand_trimmed == exp_trimmed or cand_real == exp_real:
                        if not dir_matches(cand_dir, pst, exp_pair):
                            print(
                                f"openvrpaths: registry directory changed or unmounted ({cand_dir}); {retry_hint}",
                                file=sys.stderr,
                            )
                            return 3
    return 0


def _dangling_target_parent_unavailable(dangling_path):
    cur = dangling_path
    for _ in range(40):
        try:
            lst = os.lstat(cur)
        except (FileNotFoundError, NotADirectoryError):
            return True
        except OSError:
            return False
        if not stat.S_ISLNK(lst.st_mode):
            return False
        try:
            target = os.readlink(cur)
        except OSError:
            return False
        cur = target if os.path.isabs(target) else os.path.join(os.path.dirname(cur) or os.sep, target)
    return False


def main():
    if len(sys.argv) < 3 or sys.argv[1] not in ("check", "add", "remove"):
        print("usage: openvrpaths.py <check|add|remove> <driver-dir> [extra-driver-dir ...]", file=sys.stderr)
        return 2

    action, driver_dir = sys.argv[1], sys.argv[2]
    if action == "check" and len(sys.argv) != 3:
        print("usage: openvrpaths.py check <driver-dir>", file=sys.stderr)
        return 2
    if action == "add" and len(sys.argv) < 3:
        print("usage: openvrpaths.py add <driver-dir> [prev-driver-dir ...]", file=sys.stderr)
        return 2
    prev_driver_dirs = [d for d in sys.argv[3:] if d] if action == "add" else []
    remove_dirs = [d for d in sys.argv[2:] if d] if action == "remove" else []
    try:
        raw_path = vrpath_configured_path()
        path = os.path.realpath(raw_path)
    except OSError as exc:
        print(f"openvrpaths: {exc}", file=sys.stderr)
        return 1
    if action == "remove":
        dangling = find_dangling_symlink(raw_path)
        if dangling is not None:
            if _dangling_target_parent_unavailable(dangling):
                print(
                    f"openvrpaths: {dangling} is a broken symlink (registry directory unavailable); "
                    "reconnect it and retry, or re-run uninstall with --force",
                    file=sys.stderr,
                )
                return 3
            print(
                f"openvrpaths: {dangling} is a broken symlink (target unavailable)",
                file=sys.stderr,
            )
            return 1
        parent_rc = _check_remove_parent(raw_path, path, check_identity=False)
        if parent_rc != 0:
            return parent_rc
    try:
        st = os.stat(raw_path)
    except FileNotFoundError:
        dangling = find_dangling_symlink(raw_path)
        if dangling is not None:
            if action == "remove" and _dangling_target_parent_unavailable(dangling):
                print(
                    f"openvrpaths: {dangling} is a broken symlink (registry directory unavailable); "
                    "reconnect it and retry, or re-run uninstall with --force",
                    file=sys.stderr,
                )
                return 3
            print(
                f"openvrpaths: {dangling} is a broken symlink (target unavailable)",
                file=sys.stderr,
            )
            return 1
        if action == "remove":
            return _check_remove_parent(raw_path, path, check_identity=True)
        print(
            f"openvrpaths: {path} not found (launch and close native SteamVR once first)",
            file=sys.stderr,
        )
        return 1
    except OSError as exc:
        print(f"openvrpaths: {exc}", file=sys.stderr)
        return 1
    if not stat.S_ISREG(st.st_mode):
        print(f"openvrpaths: refusing non-regular file: {path}", file=sys.stderr)
        return 1

    try:
        lock_dir = os.path.dirname(path)
        reused_lock = False
        held_fd_env = os.environ.get("_BSB_HELD_DIR_LOCK_FD")
        if held_fd_env and held_fd_env.isdigit():
            try:
                dir_st = os.stat(lock_dir)
                hst = os.fstat(int(held_fd_env))
                if stat.S_ISDIR(hst.st_mode) and hst.st_dev == dir_st.st_dev and hst.st_ino == dir_st.st_ino:
                    reused_lock = True
            except OSError:
                pass
        lock_fd = -1 if reused_lock else os.open(lock_dir, os.O_RDONLY | os.O_DIRECTORY)
        try:
            if lock_fd >= 0:
                fcntl.flock(lock_fd, fcntl.LOCK_EX)
            if action == "remove":
                parent_rc = _check_remove_parent(raw_path, path, check_identity=False)
                if parent_rc != 0:
                    return parent_rc
            try:
                data, entries = load_vrpath(path)
            except FileNotFoundError:
                if action == "remove" and find_dangling_symlink(raw_path) is None:
                    return _check_remove_parent(raw_path, path, check_identity=True)
                raise
            if action == "check":
                return 0

            target = os.path.realpath(driver_dir)
            prev_targets = {os.path.realpath(d) for d in prev_driver_dirs}
            if action == "add":
                target_rc = _check_remove_target_name(raw_path, path, action="add")
                if target_rc != 0:
                    return target_rc
                matches = [x for x in entries if is_stale_beyond_et_entry(x, target, prev_targets)]
                if (
                    data.get("external_drivers") is not None
                    and len(matches) == 1
                    and matches[0] == target
                ):
                    return 0
                if not matches and os.environ.get("_BSB_EXPECTED_VRPATH_DIR_ID"):
                    parent_rc = _check_remove_parent(raw_path, path, check_identity=True, action="add")
                    if parent_rc != 0:
                        return parent_rc
                updated = [x for x in entries if not is_stale_beyond_et_entry(x, target, prev_targets)]
                updated.append(target)
            else:
                target_rc = _check_remove_target_name(raw_path, path)
                if target_rc != 0:
                    return target_rc
                targets = {os.path.realpath(d) for d in remove_dirs}
                matches = [x for x in entries if os.path.realpath(x) in targets]
                if not matches:
                    return _check_remove_parent(raw_path, path, check_identity=True)
                if os.environ.get("_BSB_DRY_RUN") == "1":
                    parent = os.path.dirname(path)
                    if not os.access(parent, os.W_OK | os.X_OK):
                        print(f"openvrpaths: registry directory is not writable: {parent}", file=sys.stderr)
                        return 1
                    pst = os.stat(parent)
                    fst = os.lstat(path)
                    if (pst.st_mode & stat.S_ISVTX) and pst.st_uid != os.geteuid() and fst.st_uid != os.geteuid():
                        print(f"openvrpaths: cannot replace file in sticky directory: {path}", file=sys.stderr)
                        return 1
                    return 0
                updated = [x for x in entries if os.path.realpath(x) not in targets]
            data["external_drivers"] = updated
            atomic_write(path, data)
            return 0
        finally:
            if lock_fd >= 0:
                os.close(lock_fd)
    except (OSError, ValueError) as exc:
        print(f"openvrpaths: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
