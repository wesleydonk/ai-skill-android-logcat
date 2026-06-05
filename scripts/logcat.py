#!/usr/bin/env python3
"""
android-logcat skill — retrieves and filters adb logcat output.
Usage: python3 logcat.py '<json-input>'
Prints JSON to stdout. Non-zero exit + stderr message on error.
"""

import json, re, subprocess, sys, time
from datetime import datetime, timedelta

LEVEL_MAP = {"verbose":"V","debug":"D","info":"I","warn":"W","error":"E"}
LEVEL_PRIORITY = {"V":0,"D":1,"I":2,"W":3,"E":4,"F":5,"S":6}
DEFAULT_MAX_BYTES = 512 * 1024
PIDOF_TIMEOUT = 5
LOGCAT_TIMEOUT = 20

THREADTIME_RE = re.compile(
    r"^(\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d+)\s+(\d+)\s+(\d+)\s+([VDIWEFS])\s+(.*?):\s(.*)$"
)

def die(msg, code=1):
    print(msg, file=sys.stderr); sys.exit(code)

def run_cmd(args, timeout):
    try:
        r = subprocess.run(args, capture_output=True, text=True, timeout=timeout)
        return r.stdout, r.stderr, r.returncode
    except FileNotFoundError:
        die("Android Platform Tools not installed or not on PATH.")
    except subprocess.TimeoutExpired:
        die(f"Command timed out after {timeout}s: {' '.join(args)}")

def adb_base(device_id):
    return ["adb"] + (["-s", device_id] if device_id else [])

def validate_device(device_id):
    stdout, _, _ = run_cmd(["adb", "devices"], timeout=5)
    lines = [l for l in stdout.strip().splitlines()[1:] if l.strip()]
    devices, offline = [], []
    for line in lines:
        parts = line.split()
        if len(parts) >= 2:
            (devices if parts[1] == "device" else offline if parts[1] == "offline" else []).append(parts[0])
    if device_id and device_id in offline:
        die(f"Device {device_id} is offline. Check USB connection or TCP/IP.")
    if not devices:
        die("No Android devices connected. Connect a device or start an emulator.")
    if device_id:
        if device_id not in devices:
            die(f"Device {device_id} not found. Connected: {', '.join(devices)}")
        return device_id
    if len(devices) > 1:
        die(f"Multiple devices connected: {', '.join(devices)}. Please specify deviceId.")
    return devices[0]

def resolve_pids(device_id, package):
    warnings = []
    stdout, _, _ = run_cmd(adb_base(device_id) + ["shell", f"pidof {package}"], timeout=PIDOF_TIMEOUT)
    pids = [int(p) for p in stdout.split() if p.strip().isdigit()]
    if not pids:
        stdout, _, _ = run_cmd(adb_base(device_id) + ["shell", "ps", "-A"], timeout=PIDOF_TIMEOUT)
        for line in stdout.splitlines():
            if package in line:
                parts = line.split()
                if len(parts) >= 2 and parts[1].isdigit():
                    pids.append(int(parts[1]))
    if not pids:
        stdout, _, _ = run_cmd(adb_base(device_id) + ["shell", "cmd", "package", "list", "packages"], timeout=PIDOF_TIMEOUT)
        if package not in stdout:
            die(f"Package {package} not found on device.")
        warnings.append(f"Package {package} is installed but not currently running.")
    if len(pids) > 1:
        warnings.append(f"Multiple PIDs for {package}: {pids}")
    return pids, warnings

def build_cmd(device_id, level, tags, tail, pids, fmt, pid_flag_ok):
    cmd = adb_base(device_id) + ["logcat", "-d", "-v", fmt]
    if tail is not None:
        cmd += ["-T", str(tail)]
    if pid_flag_ok and pids:
        for p in pids: cmd += [f"--pid={p}"]
    priority = LEVEL_MAP.get(level) if level else None
    if tags and priority:
        for t in tags: cmd.append(f"{t}:{priority}")
        cmd.append("*:S")
    elif tags:
        for t in tags: cmd.append(f"{t}:V")
        cmd.append("*:S")
    elif priority:
        cmd.append(f"*:{priority}")
    return cmd

def parse_line(raw):
    m = THREADTIME_RE.match(raw)
    if m:
        ts, pid, tid, level, tag, message = m.groups()
        return {"ts": ts, "pid": int(pid), "tid": int(tid), "level": level,
                "tag": tag.strip(), "message": message}
    return {"message": raw, "raw": raw}  # raw only when parsing fails

def parse_since(since):
    m = re.match(r"^(\d+)(m|h|s)$", since)
    if m:
        val, unit = int(m.group(1)), m.group(2)
        delta = timedelta(minutes=val if unit=="m" else 0, hours=val if unit=="h" else 0, seconds=val if unit=="s" else 0)
        return (datetime.now() - delta).strftime("%m-%d %H:%M:%S")
    try:
        return datetime.fromisoformat(since).strftime("%m-%d %H:%M:%S")
    except ValueError:
        return None

def applied_filters(level, tags, query, package_name, tail):
    f = {}
    if level: f["level"] = level
    if tags: f["tag"] = tags
    if query: f["query"] = query
    if package_name: f["packageName"] = package_name
    if tail is not None: f["tail"] = tail
    return f

def main():
    if len(sys.argv) < 2: die("Usage: logcat.py '<json>'")
    try:
        p = json.loads(sys.argv[1])
    except json.JSONDecodeError as e:
        die(f"Invalid JSON: {e}")

    device_id_in = p.get("deviceId")
    tail = p.get("tail")
    tag_in = p.get("tag")
    query = p.get("query")
    package = p.get("packageName")
    level = p.get("level")
    fmt = p.get("format", "threadtime")
    max_bytes = p.get("maxBytes", DEFAULT_MAX_BYTES)
    since = p.get("since")
    include_raw_text = p.get("includeRawText", False)

    tags = ([tag_in] if isinstance(tag_in, str) else list(tag_in)) if tag_in else []

    t0 = time.time()
    device_id = validate_device(device_id_in)
    warnings, pids, resolved_package = [], [], None

    if package:
        pids, pkg_warn = resolve_pids(device_id, package)
        warnings.extend(pkg_warn)
        resolved_package = package
        if not pids and any("not currently running" in w for w in warnings):
            print(json.dumps({
                "summary": {"deviceId": device_id, "format": fmt,
                             "appliedFilters": applied_filters(level, tags, query, package, tail),
                             "counts": {"totalLines": 0, "returnedLines": 0},
                             "truncated": False, "warnings": warnings},
                "entries": [], "metadata": {"resolvedPackage": package, "resolvedPids": []},
                "diagnostics": {"adbCommand": "", "durationMs": 0, "didInProcessFilter": False}
            })); return

    pid_flag_ok = True
    if pids:
        _, err, _ = run_cmd(adb_base(device_id) + ["logcat", "-d", f"--pid={pids[0]}", "-T", "1"], timeout=5)
        if "unrecognized" in err.lower() or "unknown" in err.lower():
            pid_flag_ok = False
            warnings.append("--pid unsupported; filtering in-process.")

    cmd = build_cmd(device_id, level, tags, tail, pids, fmt, pid_flag_ok)
    stdout, stderr, rc = run_cmd(cmd, timeout=LOGCAT_TIMEOUT)
    duration_ms = int((time.time() - t0) * 1000)

    if rc != 0 and not stdout:
        die(f"adb logcat failed: {stderr.strip()}")

    raw_lines = stdout.splitlines()
    total_lines = len(raw_lines)
    entries = [parse_line(l) for l in raw_lines]
    did_in_process = False

    if pids and not pid_flag_ok:
        entries = [e for e in entries if e.get("pid") in pids]; did_in_process = True

    since_ts = None
    if since:
        since_ts = parse_since(since)
        if since_ts:
            entries = [e for e in entries if (e.get("ts") or "") >= since_ts]; did_in_process = True

    matched_query = None
    if query:
        q = query.lower()
        entries = [e for e in entries if q in (e.get("tag") or "").lower()
                   or q in (e.get("message") or "").lower()
                   or q in (e.get("raw") or "").lower()]
        matched_query = len(entries); did_in_process = True

    truncated = False
    if max_bytes:
        total_chars, capped = 0, []
        for e in entries:
            total_chars += len(e.get("raw", e.get("message", ""))) + 1
            if total_chars > max_bytes: truncated = True; break
            capped.append(e)
        entries = capped

    counts = {"totalLines": total_lines, "returnedLines": len(entries)}
    if matched_query is not None: counts["matchedQueryLines"] = matched_query

    result = {
        "summary": {
            "deviceId": device_id, "format": fmt,
            "appliedFilters": applied_filters(level, tags, query, package, tail),
            "counts": counts, "truncated": truncated,
        },
        "entries": entries,
        "diagnostics": {"adbCommand": " ".join(cmd), "durationMs": duration_ms,
                        "didInProcessFilter": did_in_process},
    }
    if warnings: result["summary"]["warnings"] = warnings
    if resolved_package: result["metadata"] = {"resolvedPackage": resolved_package, "resolvedPids": pids}
    if since_ts: result["summary"]["timeRange"] = {"since": since_ts}
    if include_raw_text:
        raw_text = "\n".join(e.get("raw", e.get("message","")) for e in entries)
        result["rawText"] = raw_text if len(raw_text.encode()) <= DEFAULT_MAX_BYTES else raw_text[:DEFAULT_MAX_BYTES].rsplit("\n",1)[0]

    print(json.dumps(result, ensure_ascii=False))

if __name__ == "__main__":
    main()
