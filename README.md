# android-logcat

A Claude skill that retrieves and filters `adb logcat` output from a connected Android device — built for AI agent use.

## What it does

- Dumps logcat in dump mode (`-d`) — never streams
- Filters by **level**, **tag(s)**, **package name** (resolved to PID), **substring query**, **tail N**, **since** timestamp
- Returns structured JSON with parsed log entries, summary counts, and diagnostics
- Handles no-device, multi-device, offline, package-not-installed, and app-not-running gracefully

## Installation

Drop the skill folder into your Claude skills directory:

```bash
cp -r android-logcat ~/.claude/skills/
```

Or install the packaged `.skill` file via Claude's skill manager.

## Usage

Claude will invoke this skill automatically when you ask things like:

- *"Show me the last 200 lines of logcat at error level"*
- *"Filter logs for tag ActivityManager and search for ANR"*
- *"Get logs for package com.example.myapp at warn level"*
- *"Why did my app crash? Check the device logs."*

You can also call the script directly:

```bash
bash ~/.claude/skills/android-logcat/scripts/logcat.sh '<json>'
```

### Input parameters (all optional)

| Param | Type | Description |
|-------|------|-------------|
| `deviceId` | string | ADB serial — required if multiple devices |
| `tail` | number | Last N lines |
| `tag` | string\|string[] | One or more logcat tags |
| `query` | string | Case-insensitive substring match on tag OR message |
| `packageName` | string | Filter to logs from this package (resolved to PID) |
| `level` | string | `verbose\|debug\|info\|warn\|error` |
| `format` | string | `brief\|threadtime\|time` (default: `threadtime`) |
| `maxBytes` | number | Output size cap (default: 512 KB) |
| `since` | string | `"10m"`, `"2h"`, or ISO timestamp |
| `includeRawText` | bool | Include joined rawText string (default: false) |

## Requirements

- bash 4.2+
- [`jq`](https://stedolan.github.io/jq/) on PATH
- Android Platform Tools (`adb`) on PATH

## Structure

```
android-logcat/
├── SKILL.md          # Skill instructions for Claude
├── scripts/
│   └── logcat.sh     # Self-contained adb logcat runner
└── evals/
    └── evals.json    # Test cases
```
