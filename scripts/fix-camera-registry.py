#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
r"""Ensure Bigeye camera registry entries exist in the Wine prefix's system.reg.

BeyondHID.exe needs two things to detect the eye-tracking camera (35BD:0202):
1. "FriendlyName"="Bigeye" on each USB\VID_35BD&PID_0202\<instance> Enum key.
2. Matching DeviceClasses\{35BD0202-0000-0000-0000-000000000001} interface
   entries with #\Control "Linked"=dword:00000001 so Proton's setupapi
   DIGCF_PRESENT enumeration returns the device.

Only run while no wineserver holds the prefix (Wine flushes system.reg on exit
and would overwrite changes).

When no bare VID_35BD&PID_0202 Enum instance exists yet, reads the attached
camera's bcdDevice from Linux sysfs and synthesizes the instance directly so
eye tracking works on the first launch without enabling wineusb.sys.

Exit codes: 0 = ok, 2 = wineserver active, 3 = camera not detected,
            4 = system.reg missing (prefix not initialized), 1 = error.
"""

import argparse
import os
import re
import stat
import sys
import tempfile
import time

GUID = "35BD0202-0000-0000-0000-000000000001"
SYNTHETIC_INST = "0&0&0&0"


def _read_sysfs_token(path):
    fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
    try:
        raw = os.read(fd, 33)
        if len(raw) > 32:
            return ""
        try:
            return raw.decode("ascii").strip()
        except UnicodeDecodeError:
            return ""
    finally:
        os.close(fd)


def detect_bigeye_bcd(sysfs_usb_dir):
    """Return 4-hex-digit uppercase bcdDevice for attached 35bd:0202, or None."""
    if not sysfs_usb_dir or not os.path.isdir(sysfs_usb_dir):
        return None
    try:
        entries = sorted(os.listdir(sysfs_usb_dir))
    except OSError:
        return None
    for entry in entries:
        dev_dir = os.path.join(sysfs_usb_dir, entry)
        try:
            vid = _read_sysfs_token(os.path.join(dev_dir, "idVendor")).lower()
            pid = _read_sysfs_token(os.path.join(dev_dir, "idProduct")).lower()
            if vid != "35bd" or pid != "0202":
                continue
            bcd = _read_sysfs_token(os.path.join(dev_dir, "bcdDevice")).upper()
            if re.fullmatch(r"[0-9A-F]{4}", bcd):
                return bcd
        except OSError:
            continue
    return None


def wineserver_active(prefix_dirs):
    """Return True if a wineserver process holds any normalized prefix directory."""
    targets = {os.path.realpath(d) for d in prefix_dirs}
    for pid in os.listdir("/proc"):
        if not pid.isdigit():
            continue
        try:
            with open(f"/proc/{pid}/comm", encoding="utf-8", errors="replace") as f:
                if not f.read().strip().startswith("wineserver"):
                    continue
            with open(f"/proc/{pid}/environ", "rb") as f:
                wp = None
                proc_home = None
                for item in f.read().split(b"\0"):
                    if item.startswith(b"WINEPREFIX="):
                        wp = os.fsdecode(item[11:])
                    elif item.startswith(b"HOME="):
                        proc_home = os.fsdecode(item[5:])
                if wp is None and proc_home:
                    wp = os.path.join(proc_home, ".wine")
                if wp and os.path.realpath(wp) in targets:
                    return True
        except OSError:
            continue
    return False


def parse_sections(lines):
    """Return [(start_idx, end_idx, key_path), ...] for each [section] header."""
    headers = []
    for i, line in enumerate(lines):
        if line.startswith("["):
            end_bracket = line.rfind("]")
            if end_bracket > 0:
                headers.append((i, line[1:end_bracket]))
    sections = []
    for idx, (start, path) in enumerate(headers):
        end = headers[idx + 1][0] if idx + 1 < len(headers) else len(lines)
        sections.append((start, end, path))
    return sections


def active_controlset(lines, sections):
    for start, end, path in sections:
        if path.casefold() == r"System\\Select".casefold():
            for line in lines[start + 1:end]:
                match = re.match(r'^\s*"Current"\s*=\s*dword:([0-9a-f]+)', line, re.I)
                if match:
                    return f"ControlSet{int(match.group(1), 16):03d}"
    return "ControlSet001"


def find_dangling_symlink(path):
    cur = path.rstrip(os.sep) or os.sep
    while True:
        if os.path.islink(cur) and not os.path.exists(cur):
            return cur
        parent = os.path.dirname(cur)
        if parent == cur:
            return None
        cur = parent


def main():
    parser = argparse.ArgumentParser(description="Repair Bigeye camera keys in Wine system.reg")
    parser.add_argument("system_reg", help="Path to the Wine prefix system.reg")
    parser.add_argument(
        "--sysfs-usb-dir",
        default=os.environ.get("BSB_SYSFS_USB_DIR", "/sys/bus/usb/devices"),
        help="Linux sysfs USB devices directory for detecting attached Bigeye firmware revision",
    )
    args = parser.parse_args()

    reg_path = args.system_reg
    try:
        abs_reg = reg_path if os.path.isabs(reg_path) else os.path.join(os.getcwd(), reg_path)
    except OSError as exc:
        print(f"fix-camera-registry: {exc}", file=sys.stderr)
        return 1
    prefix_dir = os.path.dirname(abs_reg)

    try:
        st = os.stat(reg_path)
    except FileNotFoundError:
        dangling = find_dangling_symlink(abs_reg)
        if dangling is not None:
            print(f"fix-camera-registry: {dangling} is a broken symlink", file=sys.stderr)
            return 1
        print(f"fix-camera-registry: {reg_path} not found yet (prefix not initialized)", file=sys.stderr)
        return 4
    except OSError as exc:
        print(f"fix-camera-registry: {exc}", file=sys.stderr)
        return 1
    if not stat.S_ISREG(st.st_mode):
        print(f"fix-camera-registry: refusing non-regular file: {reg_path}", file=sys.stderr)
        return 1

    target_path = os.path.realpath(reg_path)
    target_dir = os.path.dirname(target_path)
    if wineserver_active((prefix_dir, target_dir)):
        print("fix-camera-registry: wineserver active on prefix, refusing", file=sys.stderr)
        return 2

    try:
        rfd = os.open(target_path, os.O_RDONLY | os.O_NONBLOCK)
        try:
            rst = os.fstat(rfd)
            if not stat.S_ISREG(rst.st_mode):
                print(f"fix-camera-registry: refusing non-regular file: {target_path}", file=sys.stderr)
                return 1
            with os.fdopen(rfd, "r", encoding="utf-8", errors="surrogateescape", newline="") as f:
                rfd = -1
                lines = f.readlines()
        finally:
            if rfd >= 0:
                os.close(rfd)
    except OSError as exc:
        print(f"fix-camera-registry: {exc}", file=sys.stderr)
        return 1
    eol = "\r\n" if any(line.endswith("\r\n") for line in lines) else "\n"

    now = str(int(time.time()))
    sections = parse_sections(lines)
    controlset = active_controlset(lines, sections)
    enum_prefix = r"System\\" + controlset + r"\\Enum\\USB\\VID_35BD&PID_0202"
    dc_prefix = r"System\\" + controlset + r"\\Control\\DeviceClasses\\{" + GUID + r"}"

    enum_re = re.compile(r"^" + re.escape(enum_prefix) + r"\\\\([^\\\[\]]+)$", re.I)
    mi_re = re.compile(r"^" + re.escape(enum_prefix) + r"&MI_[0-9a-f]+\\\\", re.I)

    instances = []
    seen = set()
    has_real_instance = False
    has_synthetic_slot = False
    for start, end, path in sections:
        match = enum_re.match(path)
        if match:
            inst = match.group(1)
            sec_lines = lines[start + 1:end]
            has_service = any(re.match(r'^\s*"Service"\s*=', line, re.I) for line in sec_lines)
            is_synthetic_slot = inst.casefold() == SYNTHETIC_INST.casefold() and not has_service
            if is_synthetic_slot:
                has_synthetic_slot = True
            is_phantom = any(
                re.match(r'^\s*"Phantom"\s*=\s*dword:0*1\b', line, re.I)
                for line in sec_lines
            )
            if is_phantom:
                continue
            if not is_synthetic_slot:
                has_real_instance = True
            if inst.casefold() not in seen:
                seen.add(inst.casefold())
                instances.append((inst, is_synthetic_slot))

    if has_real_instance:
        instances = [inst for inst, is_syn in instances if not is_syn]
    else:
        instances = [inst for inst, _ in instances]

    bcd = detect_bigeye_bcd(args.sysfs_usb_dir)
    synthesized = False
    if not instances:
        if bcd:
            instances = [SYNTHETIC_INST]
            synthesized = True
        else:
            has_mi = any(mi_re.match(path) for _, _, path in sections)
            if has_mi:
                print(
                    "fix-camera-registry: found only MI_* sub-interface keys for VID_35BD&PID_0202 "
                    "(no bare parent Enum instance and camera not detected in sysfs); attach the "
                    "headset and relaunch",
                    file=sys.stderr,
                )
            else:
                print(
                    "fix-camera-registry: no VID_35BD&PID_0202 Enum instances found yet and camera "
                    "not detected in sysfs; attach the headset and relaunch",
                    file=sys.stderr,
                )
            return 3

    changed = False

    def ensure(path, name=None, value=None, case_sensitive_value=False):
        nonlocal changed, lines
        cur_sections = parse_sections(lines)
        found = next(
            ((start, end) for start, end, key in cur_sections if key.casefold() == path.casefold()),
            None,
        )
        if found is None:
            if lines and not lines[-1].endswith("\n"):
                lines[-1] += eol
            lines.extend([eol, f"[{path}] {now}{eol}"])
            found = (len(lines) - 1, len(lines))
            changed = True
        if name is None:
            return

        start, end = found
        pattern = re.compile(r'^\s*"' + re.escape(name) + r'"\s*=', re.I)
        wanted = f'"{name}"={value}{eol}'
        matched = False
        i = start + 1
        while i < end:
            if pattern.match(lines[i]):
                matched = True
                j = i
                while j + 1 < end and lines[j].rstrip("\r\n").endswith("\\"):
                    j += 1
                if j > i:
                    lines[i:j + 1] = [wanted]
                    end -= j - i
                    changed = True
                elif case_sensitive_value:
                    _, _, cur_val = lines[i].strip().partition("=")
                    if cur_val.strip() != value:
                        lines[i] = wanted
                        changed = True
                elif lines[i].strip().casefold() != wanted.strip().casefold():
                    lines[i] = wanted
                    changed = True
            i += 1
        if matched:
            return

        ins = start + 1
        while ins < end and lines[ins].startswith("#"):
            ins += 1
        if ins > 0 and not lines[ins - 1].endswith("\n"):
            lines[ins - 1] += eol
        lines.insert(ins, wanted)
        changed = True

    def remove_value(path, name):
        nonlocal changed, lines
        cur_sections = parse_sections(lines)
        found = next(
            ((start, end) for start, end, key in cur_sections if key.casefold() == path.casefold()),
            None,
        )
        if found is None:
            return
        start, end = found
        pattern = re.compile(r'^\s*"' + re.escape(name) + r'"\s*=', re.I)
        i = start + 1
        while i < end:
            if pattern.match(lines[i]):
                j = i
                while j + 1 < end and lines[j].rstrip("\r\n").endswith("\\"):
                    j += 1
                del lines[i:j + 1]
                end -= (j - i) + 1
                changed = True
                continue
            i += 1

    if has_real_instance and has_synthetic_slot:
        syn_ctrl = (
            dc_prefix + r"\\##?#USB#VID_35BD&PID_0202#" + SYNTHETIC_INST + r"#{" + GUID + r"}\\#\\Control"
        )
        if any(key.casefold() == syn_ctrl.casefold() for _, _, key in parse_sections(lines)):
            ensure(syn_ctrl, "Linked", "dword:00000000")
    for inst in instances:
        enum_path = enum_prefix + r"\\" + inst
        if bcd and not has_real_instance and inst.casefold() == SYNTHETIC_INST.casefold():
            hw_val = (
                f'str(7):"USB\\\\VID_35BD&PID_0202&REV_{bcd}\\0'
                f'USB\\\\VID_35BD&PID_0202\\0"'
            )
            remove_value(enum_path, "Phantom")
            ensure(enum_path, "Class", '"System"')
            ensure(enum_path, "ClassGUID", '"{4D36E97D-E325-11CE-BFC1-08002BE10318}"')
            ensure(enum_path, "ConfigFlags", "dword:00000000")
            ensure(enum_path, "DeviceDesc", '"Bigscreen Bigeye Eye Tracking Camera"')
            ensure(enum_path, "HardwareId", hw_val, case_sensitive_value=True)
        ensure(enum_path, "FriendlyName", '"Bigeye"', case_sensitive_value=True)
        iface = dc_prefix + r"\\##?#USB#VID_35BD&PID_0202#" + inst + r"#{" + GUID + "}"
        symlink = r"\\\\?\\USB#VID_35BD&PID_0202#" + inst + r"#{" + GUID + "}"
        ensure(iface, "DeviceInstance", '"USB\\\\VID_35BD&PID_0202\\\\' + inst + '"')
        ensure(iface + r"\\#", "SymbolicLink", '"' + symlink + '"')
        ensure(iface + r"\\#\\Control", "Linked", "dword:00000001")

    if not changed:
        print("fix-camera-registry: all entries present, nothing to do", file=sys.stderr)
        return 0

    tmp = None
    try:
        fd, tmp = tempfile.mkstemp(prefix=".bsbfix.", dir=target_dir)
        with os.fdopen(fd, "w", encoding="utf-8", errors="surrogateescape", newline="") as f:
            os.fchmod(f.fileno(), stat.S_IMODE(os.stat(target_path).st_mode))
            f.writelines(lines)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp, target_path)
    except OSError as exc:
        print(f"fix-camera-registry: {exc}", file=sys.stderr)
        return 1
    finally:
        if tmp and os.path.exists(tmp):
            try:
                os.unlink(tmp)
            except OSError:
                pass

    if synthesized:
        print(f"fix-camera-registry: synthesized Bigeye instance (REV_{bcd})", file=sys.stderr)
    else:
        print(f"fix-camera-registry: updated {len(instances)} instance(s)", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
