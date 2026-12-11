#!/usr/bin/env bash
# storage-watchdog.sh — Daily ZFS pool & SMART (SATA/SAS/NVMe) early-warning watchdog
# Checks ZFS pool health, I/O errors, capacity thresholds, and SMART media/sector errors.
# Requires: bash, smartmontools (smartctl); optional: zfsutils (zpool)

set -u

# === Configuration ===
POOL_CAP_WARN="${POOL_CAP_WARN:-80}"        # Warn when ZFS pool reaches >= 80% full
NVME_WEAR_WARN="${NVME_WEAR_WARN:-85}"      # Warn when NVMe Percentage Used >= 85%
LOG_FILE="${LOG_FILE:-/var/log/storage-watchdog.log}"
LOCK_FILE="/tmp/storage-watchdog.lock"
MODE="${1:-}"                               # --dry-run or --verbose prints full summary

# Alerts. Healthy OK / DRY-RUN lines stay silent. Webhook is optional.
ALERT_STDERR="${ALERT_STDERR:-true}"
WEBHOOK_URL="${WEBHOOK_URL:-}"

if command -v flock >/dev/null 2>&1; then
  exec 9>"$LOCK_FILE"
  flock -n 9 || exit 0
fi

json_escape() {
  local s="$1"
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  printf '%s' "$s"
}

notify_alert() {
  local line="$1"
  local host script msg payload
  if [ "$ALERT_STDERR" = "true" ]; then
    echo "$line" >&2
  fi
  [ -n "$WEBHOOK_URL" ] || return 0
  command -v curl >/dev/null 2>&1 || return 0
  host=$(hostname 2>/dev/null || printf '%s' "unknown")
  script=$(basename "$0")
  msg="[${host}] ${script}: ${line}"
  case "$WEBHOOK_URL" in
    *discord.com/api/webhooks/*|*discordapp.com/api/webhooks/*)
      payload=$(printf '{"content":"%s"}' "$(json_escape "$msg")")
      curl -fsS --max-time 10 -H 'Content-Type: application/json' -d "$payload" "$WEBHOOK_URL" >/dev/null 2>&1 || true
      ;;
    *hooks.slack.com/*)
      payload=$(printf '{"text":"%s"}' "$(json_escape "$msg")")
      curl -fsS --max-time 10 -H 'Content-Type: application/json' -d "$payload" "$WEBHOOK_URL" >/dev/null 2>&1 || true
      ;;
    *)
      curl -fsS --max-time 10 -d "$msg" "$WEBHOOK_URL" >/dev/null 2>&1 || true
      ;;
  esac
}

log() {
  local text="$*"
  local line
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
  line="$(date '+%Y-%m-%d %H:%M:%S %Z') ${text}"
  echo "$line" >> "$LOG_FILE"
  if [ "$MODE" = "--dry-run" ] || [ "$MODE" = "--verbose" ]; then
    echo "$text"
  fi
  if [ "$MODE" = "--dry-run" ]; then
    return
  fi
  case "$text" in
    OK:*|DRY-RUN*) return ;;
  esac
  notify_alert "$line"
}

if [ -f "$LOG_FILE" ] && [ "$(stat -c%s "$LOG_FILE" 2>/dev/null || echo 0)" -gt 524288 ]; then
  mv -f "$LOG_FILE" "${LOG_FILE}.old"
fi

WARNINGS=()
SUMMARY=()

if command -v zpool >/dev/null 2>&1; then
  while IFS=$'\t' read -r name cap health; do
    [ -n "$name" ] || continue
    cap_num="${cap%%%}"
    SUMMARY+=("zpool:${name}=${health}(${cap})")
    if [ "$health" != "ONLINE" ]; then
      WARNINGS+=("ZFS pool '$name' health is $health")
    fi
    if [[ "$cap_num" =~ ^[0-9]+$ ]] && [ "$cap_num" -ge "$POOL_CAP_WARN" ]; then
      WARNINGS+=("ZFS pool '$name' is ${cap} full (>=${POOL_CAP_WARN}%)")
    fi
    err_lines=$(zpool status "$name" 2>/dev/null | awk '
      /^\t(NAME|config:)/ {next}
      /ONLINE|DEGRADED|FAULTED|UNAVAIL/ {
        if (($3+0) > 0 || ($4+0) > 0 || ($5+0) > 0) {
          print $1 "(R:"$3" W:"$4" C:"$5")"
        }
      }
    ')
    if [ -n "$err_lines" ]; then
      WARNINGS+=("ZFS pool '$name' I/O errors: $(echo "$err_lines" | tr '\n' ' ')")
    fi
  done < <(zpool list -Ho name,cap,health 2>/dev/null)
fi

if ! command -v smartctl >/dev/null 2>&1; then
  WARNINGS+=("smartctl not found; drive SMART checks skipped")
else
  for d in /dev/sd[a-z] /dev/sd[a-z][a-z]; do
    [ -b "$d" ] || continue
    dev=$(basename "$d")
    out=$(smartctl -n standby -H -A "$d" 2>/dev/null)
    rc=$?
    if [ "$rc" -eq 2 ]; then
      SUMMARY+=("${dev}=standby")
      continue
    fi
    health=$(echo "$out" | awk -F: '/SMART overall-health|SMART Health Status/ {gsub(/^[ \t]+/,"",$2); print $2; exit}')
    if [ -n "$health" ] && [[ "$health" != *PASSED* ]] && [[ "$health" != *OK* ]]; then
      WARNINGS+=("$dev SMART health: $health")
    fi
    realloc=$(echo "$out" | awk '/Reallocated_Sector_Ct/ {print $10; exit}')
    pending=$(echo "$out" | awk '/Current_Pending_Sector/ {print $10; exit}')
    uncorr=$(echo "$out" | awk '/Offline_Uncorrectable/ {print $10; exit}')
    reported=$(echo "$out" | awk '/Reported_Uncorrect/ {print $10; exit}')

    bad=()
    [[ "${realloc:-0}" =~ ^[0-9]+$ ]] && [ "${realloc:-0}" -gt 0 ] && bad+=("realloc=$realloc")
    [[ "${pending:-0}" =~ ^[0-9]+$ ]] && [ "${pending:-0}" -gt 0 ] && bad+=("pending=$pending")
    [[ "${uncorr:-0}" =~ ^[0-9]+$ ]] && [ "${uncorr:-0}" -gt 0 ] && bad+=("uncorr=$uncorr")
    [[ "${reported:-0}" =~ ^[0-9]+$ ]] && [ "${reported:-0}" -gt 0 ] && bad+=("reported_uncorr=$reported")

    if [ "${#bad[@]}" -gt 0 ]; then
      WARNINGS+=("$dev SMART errors: ${bad[*]}")
    else
      SUMMARY+=("${dev}=OK")
    fi
  done

  for d in /dev/nvme[0-9]*n[0-9]*; do
    [[ "$d" == *p[0-9]* ]] && continue
    [ -b "$d" ] || continue
    dev=$(basename "$d")
    out=$(smartctl -H -A "$d" 2>/dev/null)
    health=$(echo "$out" | awk -F: '/SMART overall-health/ {gsub(/^[ \t]+/,"",$2); print $2; exit}')
    crit=$(echo "$out" | awk -F: '/Critical Warning:/ {gsub(/^[ \t]+/,"",$2); print $2; exit}')
    media_err=$(echo "$out" | awk -F: '/Media and Data Integrity Errors:/ {gsub(/[^0-9]/,"",$2); print $2; exit}')
    wear=$(echo "$out" | awk -F: '/Percentage Used:/ {gsub(/[^0-9]/,"",$2); print $2; exit}')

    if [ -n "$health" ] && [[ "$health" != *PASSED* ]]; then
      WARNINGS+=("$dev SMART health: $health")
    fi
    # smartctl prints 0x00. Some drives and versions print 0 or 0x0 for the same healthy state.
    crit_norm=$(printf '%s' "$crit" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')
    case "$crit_norm" in
      ""|0|0x0|0x00|0x0000) ;;
      *) WARNINGS+=("$dev Critical Warning: $crit") ;;
    esac
    if [[ "${media_err:-0}" =~ ^[0-9]+$ ]] && [ "${media_err:-0}" -gt 0 ]; then
      WARNINGS+=("$dev Media/Data Integrity Errors: $media_err")
    fi
    if [[ "${wear:-0}" =~ ^[0-9]+$ ]] && [ "${wear:-0}" -ge "$NVME_WEAR_WARN" ]; then
      WARNINGS+=("$dev wear at ${wear}% (>=${NVME_WEAR_WARN}%)")
    fi
    SUMMARY+=("${dev}=OK(wear:${wear:-n/a}%)")
  done
fi

if [ "${#WARNINGS[@]}" -gt 0 ]; then
  warn_msg=$(printf '%s; ' "${WARNINGS[@]}")
  log "WARNING: ${warn_msg%; }"
  exit 1
elif [ "$MODE" = "--dry-run" ] || [ "$MODE" = "--verbose" ]; then
  log "OK: ${SUMMARY[*]}"
fi
exit 0
