---
name: android-logcat
description: >
  Retrieve and filter Android device logcat output via adb. Use this skill whenever
  the user wants to inspect, search, or tail Android logs — whether they say "show me
  logcat", "check the Android logs", "filter logs for package X", "last N lines of
  logcat", "find errors for tag Y", or anything involving Android device logging.
  Also trigger when the user is debugging an Android crash, ANR, or runtime error and
  needs to correlate log output. Invoke even if the user doesn't say "logcat" explicitly
  — any request to read device logs, diagnose Android runtime behavior, or search for
  log messages from a package belongs here.
---

# android.logcat — Smart Logcat for Android Devices

Retrieve filtered `adb logcat` output from a connected Android device. Always dump mode (`-d`).

## Invoke

```bash
python3 ~/.claude/skills/android-logcat/scripts/logcat.py '<json>'
```

Parse the printed JSON and present entries as `[level] tag: message` with timestamps.
Show `summary.counts`, `summary.appliedFilters`, any `summary.warnings`, and whether output was truncated.
On non-zero exit, show stderr to the user.

## Input params (all optional)

| Param | Type | Description |
|-------|------|-------------|
| `deviceId` | string | ADB serial — required if multiple devices |
| `tail` | number | Last N lines |
| `tag` | string\|string[] | One or more logcat tags |
| `query` | string | Case-insensitive match on tag OR message (in-process) |
| `packageName` | string | Filter to logs from this package (resolved to PID) |
| `level` | string | `verbose\|debug\|info\|warn\|error` |
| `format` | string | `brief\|threadtime\|time` (default: `threadtime`) |
| `maxBytes` | number | Output size cap (default: 512 KB) |
| `since` | string | `"10m"`, `"2h"`, or ISO timestamp |
| `includeRawText` | bool | Include joined rawText string (default: false) |

## Filter strategy

| Filter | adb flag | Fallback |
|--------|----------|----------|
| `level` | `*:I` etc | — |
| `tag` | `Tag:D *:S` | — |
| `tail` | `-T N` | in-process trim |
| `packageName` | `--pid=<pid>` | parse pid column |
| `query` | — | always in-process |
| `since` | — | in-process timestamp compare |

Package → PID: `adb shell pidof <pkg>` → fallback `ps -A | grep <pkg>`. If app not running: return empty entries + warning (not an error).

## Error cases

| Situation | Message |
|-----------|---------|
| `adb` not on PATH | "Android Platform Tools not installed or not on PATH." |
| Multiple devices, no `deviceId` | "Multiple devices connected. Please specify deviceId." |
| Device offline | "Device <id> is offline. Check USB connection or TCP/IP." |
| Package not installed | "Package <pkg> not found on device." |

## Output shape (key fields)

```
summary.deviceId, summary.appliedFilters, summary.counts, summary.truncated, summary.warnings
entries[]: { ts?, pid?, tid?, level?, tag?, message, raw? }  // raw only when parsing fails
metadata: { resolvedPackage?, resolvedPids? }
diagnostics: { adbCommand, durationMs, didInProcessFilter }
```
