#!/usr/bin/env bash
# android-logcat skill — retrieves and filters adb logcat output.
# Usage: bash logcat.sh '<json-input>'
# Prints JSON to stdout. Non-zero exit + stderr message on error.
set -uo pipefail

readonly DEFAULT_MAX_BYTES=524288  # 512 KB
readonly PIDOF_TIMEOUT=5
readonly LOGCAT_TIMEOUT=20

die() { printf '%s\n' "$1" >&2; exit "${2:-1}"; }

command -v jq  >/dev/null 2>&1 || die "jq is required but not found on PATH. Install jq to use this skill."
command -v adb >/dev/null 2>&1 || die "Android Platform Tools not installed or not on PATH."
command -v timeout >/dev/null 2>&1 || die "'timeout' is required but not found on PATH. Install coreutils or ensure timeout is available."
# ── Input parsing ─────────────────────────────────────────────────────────────
INPUT="${1:-}"
[[ -z "$INPUT" ]] && die "Usage: $0 '<json>'"
printf '%s' "$INPUT" | jq . >/dev/null 2>&1 || die "Invalid JSON input."

jq_str() { printf '%s' "$INPUT" | jq -r "$1"; }

device_id=$(jq_str '.deviceId // ""')
tail_count=$(jq_str '.tail // ""')
query=$(jq_str '.query // ""')
package_name=$(jq_str '.packageName // ""')
level=$(jq_str '.level // ""' | tr '[:upper:]' '[:lower:]')
fmt=$(jq_str '.format // "threadtime"')
max_bytes=$(jq_str '.maxBytes // 524288')
since=$(jq_str '.since // ""')
include_raw=$(jq_str '.includeRawText // false')

# Tags: string or array → bash array + JSON array for output
tags_json=$(printf '%s' "$INPUT" | jq -c \
    'if .tag | type == "array" then .tag elif .tag then [.tag] else [] end')
mapfile -t tags < <(printf '%s' "$tags_json" | jq -r '.[]')

# ── Level mapping ─────────────────────────────────────────────────────────────
level_code=""
if [[ -n "$level" ]]; then
    case "$level" in
        verbose)      level_code="V" ;;
        debug)        level_code="D" ;;
        info)         level_code="I" ;;
        warn|warning) level_code="W" ;;
        error)        level_code="E" ;;
        fatal)        level_code="F" ;;
        *) die "Unknown level '$level'. Use: verbose, debug, info, warn, error, fatal." ;;
    esac
fi

# ── Device validation ─────────────────────────────────────────────────────────
validate_device() {
    local target="$1" line serial state
    local -a online=() offline=()
    local adb_out
    adb_out=$(adb devices 2>&1) || die "Failed to run 'adb devices'. Is adb on your PATH?"

    while IFS= read -r line; do
        [[ "$line" == "List of devices attached" || -z "${line//[[:space:]]/}" ]] && continue
        serial=$(awk '{print $1}' <<< "$line")
        state=$(awk '{print $2}' <<< "$line")
        [[ "$state" == "device" ]]  && online+=("$serial")
        [[ "$state" == "offline" ]] && offline+=("$serial")
    done <<< "$adb_out"

    if [[ -n "$target" ]]; then
        local d
        for d in "${online[@]+"${online[@]}"}";  do [[ "$d" == "$target" ]] && { printf '%s' "$target"; return; }; done
        for d in "${offline[@]+"${offline[@]}"}"; do [[ "$d" == "$target" ]] && die "Device $target is offline. Check USB connection or TCP/IP."; done
        die "Device $target not found. Connected: ${online[*]+"${online[*]}"}."
    else
        if [[ ${#online[@]} -eq 0 ]]; then
            [[ ${#offline[@]} -gt 0 ]] && die "All connected devices are offline."
            die "No Android devices connected. Connect a device or start an emulator."
        fi
        [[ ${#online[@]} -gt 1 ]] && die "Multiple devices connected: ${online[*]}. Please specify deviceId."
        printf '%s' "${online[0]}"
    fi
}

resolved_device=$(validate_device "$device_id")
ADB=("adb")
[[ -n "$resolved_device" ]] && ADB=("adb" "-s" "$resolved_device")

# ── PID resolution ────────────────────────────────────────────────────────────
warnings=()
resolved_pids=()
app_not_running=false

if [[ -n "$package_name" ]]; then
    pids_str=$(timeout "$PIDOF_TIMEOUT" "${ADB[@]}" shell "pidof '$package_name'" 2>/dev/null) || true
    pids_str="${pids_str//$'\r'/}"  # strip CR

    if [[ -z "${pids_str// /}" ]]; then
        ps_out=$(timeout "$PIDOF_TIMEOUT" "${ADB[@]}" shell "ps -A 2>/dev/null || ps" 2>/dev/null) || true
        pids_str=$(printf '%s\n' "$ps_out" | awk -v pkg="$package_name" '$NF==pkg{print $2}' | tr '\n' ' ') || true
        pids_str="${pids_str% }"
    fi

    if [[ -n "${pids_str// /}" ]]; then
        read -ra resolved_pids <<< "$pids_str"
        [[ ${#resolved_pids[@]} -gt 1 ]] && warnings+=("Multiple PIDs for $package_name: ${resolved_pids[*]}")
    else
        pkg_list=$(timeout "$PIDOF_TIMEOUT" "${ADB[@]}" shell "cmd package list packages" 2>/dev/null) || true
        if printf '%s\n' "$pkg_list" | grep -qF "package:$package_name"; then
            warnings+=("Package $package_name is installed but not currently running.")
            app_not_running=true
        else
            die "Package $package_name not found on device."
        fi
    fi
fi

# Early-exit when app is installed but not running (no logs to fetch)
if [[ "$app_not_running" == "true" ]]; then
    af_json=$(printf '%s' "$INPUT" | jq -c '{
        level:       (if .level then .level else null end),
        tag:         (if (.tag|type)=="array" then .tag elif .tag then [.tag] else null end),
        query:       (if .query then .query else null end),
        packageName: (if .packageName then .packageName else null end),
        tail:        (if .tail then .tail else null end)
    } | with_entries(select(.value != null))')
    warn_json=$(printf '%s\n' "${warnings[@]}" | jq -R . | jq -s .)
    jq -n \
        --arg dev "$resolved_device" --arg fmt "$fmt" \
        --argjson af "$af_json" --argjson w "$warn_json" --arg pkg "$package_name" \
        '{summary:{deviceId:$dev,format:$fmt,appliedFilters:$af,
           counts:{totalLines:0,returnedLines:0},truncated:false,warnings:$w},
          entries:[],
          metadata:{resolvedPackage:$pkg,resolvedPids:[]},
          diagnostics:{adbCommand:"",durationMs:0,didInProcessFilter:false}}'
    exit 0
fi

# ── --pid flag support check ──────────────────────────────────────────────────
pid_flag_ok=true
if [[ ${#resolved_pids[@]} -gt 0 ]]; then
    test_out=$(timeout 5 "${ADB[@]}" logcat -d "--pid=${resolved_pids[0]}" -T 1 2>&1) || true
    if printf '%s' "$test_out" | grep -qi 'unrecognized\|unknown'; then
        pid_flag_ok=false
        warnings+=("--pid unsupported; filtering in-process.")
    fi
fi

# ── Build logcat args ─────────────────────────────────────────────────────────
logcat_args=("-d" "-v" "$fmt")
[[ -n "$tail_count" ]] && logcat_args+=("-T" "$tail_count")

if [[ "$pid_flag_ok" == "true" && ${#resolved_pids[@]} -gt 0 ]]; then
    for pid in "${resolved_pids[@]}"; do logcat_args+=("--pid=$pid"); done
fi

if [[ -n "$level_code" && ${#tags[@]} -gt 0 ]]; then
    for t in "${tags[@]}"; do logcat_args+=("$t:$level_code"); done
    logcat_args+=("*:S")
elif [[ -n "$level_code" ]]; then
    logcat_args+=("*:$level_code")
elif [[ ${#tags[@]} -gt 0 ]]; then
    for t in "${tags[@]}"; do logcat_args+=("$t:V"); done
    logcat_args+=("*:S")
fi

adb_command="${ADB[*]} logcat ${logcat_args[*]}"

# ── Execute logcat ────────────────────────────────────────────────────────────
get_epoch_ms() {
    local ts
    ts=$(date +%s%3N 2>/dev/null)
    [[ "$ts" =~ ^[0-9]+$ ]] && printf '%s' "$ts" || printf '%s000' "$(date +%s)"
}

tmp_logcat_err=$(mktemp)
start_ms=$(get_epoch_ms)
logcat_out=$(timeout "$LOGCAT_TIMEOUT" "${ADB[@]}" logcat "${logcat_args[@]}" 2>"$tmp_logcat_err") || {
    rc=$?
    err_msg=$(<"$tmp_logcat_err"); rm -f "$tmp_logcat_err"
    [[ $rc -eq 124 ]] && die "logcat timed out after ${LOGCAT_TIMEOUT}s."
    die "adb logcat failed: ${err_msg:0:300}"
}
rm -f "$tmp_logcat_err"
end_ms=$(get_epoch_ms)
duration_ms=$(( end_ms - start_ms ))

# ── Parse 'since' timestamp ───────────────────────────────────────────────────
since_ts=""
if [[ -n "$since" ]]; then
    if [[ "$since" =~ ^([0-9]+)([smh])$ ]]; then
        amount="${BASH_REMATCH[1]}"; unit="${BASH_REMATCH[2]}"; secs=0
        case "$unit" in
            s) secs=$amount ;;
            m) secs=$(( amount * 60 )) ;;
            h) secs=$(( amount * 3600 )) ;;
        esac
        epoch=$(( $(date +%s) - secs ))
        since_ts=$(date -d "@$epoch" "+%m-%d %H:%M:%S" 2>/dev/null \
                || date -r "$epoch"   "+%m-%d %H:%M:%S" 2>/dev/null || true)
    else
        since_ts=$(date -d "$since" "+%m-%d %H:%M:%S" 2>/dev/null \
                || date -j -f "%Y-%m-%dT%H:%M:%S" "${since%Z}" "+%m-%d %H:%M:%S" 2>/dev/null \
                || true)
    fi
    [[ -z "$since_ts" ]] && warnings+=("Could not parse 'since' value: '$since'. Ignoring.")
fi

# ── In-process filtering ──────────────────────────────────────────────────────
pid_filter_str=""
[[ "$pid_flag_ok" == "false" && ${#resolved_pids[@]} -gt 0 ]] && pid_filter_str="${resolved_pids[*]}"

did_in_process=false
if [[ -n "$pid_filter_str" || -n "$query" || -n "$since_ts" ]]; then
    did_in_process=true
fi

tmp_entries=$(mktemp)
tmp_stats=$(mktemp)
trap 'rm -f "$tmp_entries" "$tmp_stats"' EXIT

# awk: parse threadtime lines, apply in-process filters, emit NDJSON entries
awk \
    -v pid_filter="$pid_filter_str" \
    -v since_ts="$since_ts" \
    -v query="$query" \
    -v max_bytes="$max_bytes" \
    -v stats_file="$tmp_stats" \
'
function json_escape(s,    r) {
    r = s
    gsub(/\\/, "\\\\", r); gsub(/"/, "\\\"", r)
    gsub(/\t/, "\\t", r);  gsub(/\n/, "\\n", r); gsub(/\r/, "\\r", r)
    gsub(/[[:cntrl:]]/, "", r)
    return r
}

BEGIN { total=0; returned=0; matched_query=0; current_bytes=0; truncated="false"; done=0 }

/^[[:space:]]*$/ { next }   # skip blank lines
done { total++; next }

{
    total++
    raw = $0; sub(/\r$/, "", raw)

    ts=""; pid_n=0; tid_n=0; lvl=""; tag=""; msg=raw

    # Parse threadtime: "MM-DD HH:MM:SS.mmm PID TID LEVEL TAG: message"
    if (NF >= 6 && $1 ~ /^[0-9][0-9]-[0-9][0-9]$/ && $2 ~ /^[0-9][0-9]:/ \
            && $5 ~ /^[VDIWEFS]$/ && $6 ~ /:/) {
        ts    = $1 " " $2
        pid_n = $3 + 0
        tid_n = $4 + 0
        lvl   = $5
        tag   = $6; sub(/:$/, "", tag)
        # Locate message: find " LEVEL TAG: " in the raw line
        search = " " $5 " " $6 " "
        pos = index(raw, search)
        if (pos > 0) {
            msg = substr(raw, pos + length(search))
        } else {
            msg = ""; for (i = 7; i <= NF; i++) msg = msg (i>7?" ":"") $i
        }
    }

    # PID filter (in-process fallback when --pid not supported)
    if (pid_filter != "" && pid_n != 0) {
        n = split(pid_filter, pids, " "); found=0
        for (i=1; i<=n; i++) if (pid_n == pids[i]+0) { found=1; break }
        if (!found) next
    }

    # Since filter (lexicographic compare works for MM-DD HH:MM:SS)
    if (since_ts != "" && ts != "" && ts < since_ts) next

    # Query filter: case-insensitive substring on tag or message
    if (query != "") {
        ql = tolower(query)
        if (index(tolower(tag), ql) == 0 && index(tolower(msg), ql) == 0) next
        matched_query++
    }

    # Size cap (match prior behavior: count message for parsed lines, raw for unparsed; include newline)
    line_bytes = (ts != "" ? length(msg) : length(raw)) + 1
    if (current_bytes + line_bytes > max_bytes) { truncated="true"; next }
    current_bytes += line_bytes
    returned++

    if (ts != "") {
        printf "{\"ts\":\"%s\",\"pid\":%d,\"tid\":%d,\"level\":\"%s\",\"tag\":\"%s\",\"message\":\"%s\"}\n",
            json_escape(ts), pid_n, tid_n, json_escape(lvl), json_escape(tag), json_escape(msg)
    } else {
        printf "{\"message\":\"%s\",\"raw\":\"%s\"}\n", json_escape(raw), json_escape(raw)
    }
}

END { printf "%d %d %d %s\n", total, returned, matched_query, truncated > stats_file }
' <<< "$logcat_out" > "$tmp_entries"

total_lines=0; returned_lines=0; matched_query_lines=0; truncated=false
read -r total_lines returned_lines matched_query_lines truncated < "$tmp_stats" 2>/dev/null || true

# ── Assemble JSON output ──────────────────────────────────────────────────────
applied_filters_json=$(jq -n \
    --arg level "$level" --argjson tags "$tags_json" \
    --arg query "$query" --arg pkg "$package_name" --arg tail "$tail_count" \
    '{level:(if $level!="" then $level else null end),
      tag:(if ($tags|length)>0 then $tags else null end),
      query:(if $query!="" then $query else null end),
      packageName:(if $pkg!="" then $pkg else null end),
      tail:(if $tail!="" then ($tail|tonumber) else null end)
    } | with_entries(select(.value!=null))')

if [[ ${#warnings[@]} -gt 0 ]]; then
    warnings_json=$(printf '%s\n' "${warnings[@]}" | jq -R . | jq -s .)
else
    warnings_json='[]'
fi

counts_json=$(jq -n \
    --argjson total "$total_lines" --argjson ret "$returned_lines" \
    --argjson mq "$matched_query_lines" --arg query "$query" \
    '{totalLines:$total,returnedLines:$ret} +
     (if $query!="" then {matchedQueryLines:$mq} else {} end)')

summary_json=$(jq -n \
    --arg dev "$resolved_device" --arg fmt "$fmt" \
    --argjson af "$applied_filters_json" --argjson counts "$counts_json" \
    --argjson trunc "$truncated" --argjson w "$warnings_json" --arg sts "$since_ts" \
    '{deviceId:$dev,format:$fmt,appliedFilters:$af,counts:$counts,truncated:$trunc} +
     (if ($w|length)>0 then {warnings:$w} else {} end) +
     (if $sts!="" then {timeRange:{since:$sts}} else {} end)')

diagnostics_json=$(jq -n \
    --arg cmd "$adb_command" --argjson dur "$duration_ms" --argjson dip "$did_in_process" \
    '{adbCommand:$cmd,durationMs:$dur,didInProcessFilter:$dip}')

metadata_json=null
if [[ -n "$package_name" ]]; then
    if [[ ${#resolved_pids[@]} -gt 0 ]]; then
        pids_arr=$(printf '%s\n' "${resolved_pids[@]}" | jq -R 'tonumber' | jq -s .)
    else
        pids_arr='[]'
    fi
    metadata_json=$(jq -n --arg pkg "$package_name" --argjson pids "$pids_arr" \
        '{resolvedPackage:$pkg,resolvedPids:$pids}')
fi

raw_text_json=null
if [[ "$include_raw" == "true" ]]; then
    raw_text=$(jq -r '(.raw // .message // "")' < "$tmp_entries")
    if (( $(printf '%s' "$raw_text" | wc -c | tr -d ' ') > DEFAULT_MAX_BYTES )); then
        raw_text=$(printf '%s' "$raw_text" | head -c "$DEFAULT_MAX_BYTES")
        raw_text="${raw_text%$'\n'*}"
    fi
    raw_text_json=$(printf '%s' "$raw_text" | jq -Rs .)
fi

entries_json=$(jq -s . < "$tmp_entries")

jq -n \
    --argjson summary "$summary_json" \
    --argjson entries "$entries_json" \
    --argjson diag "$diagnostics_json" \
    --argjson meta "$metadata_json" \
    --argjson raw "$raw_text_json" \
    '{summary:$summary,entries:$entries} +
     (if $meta!=null then {metadata:$meta} else {} end) +
     {diagnostics:$diag} +
     (if $raw!=null then {rawText:$raw} else {} end)'
