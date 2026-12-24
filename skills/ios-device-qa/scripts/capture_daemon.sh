#!/usr/bin/env bash
set -euo pipefail

# Manage the persistent CoreMediaIO hot-stream daemon (`record_iphone --daemon`).
# Keeps USB iPhone capture warm in memory for <80ms /snapshot and 0ms cold-start /record/start.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CACHE_ROOT="${IOS_QA_CACHE_DIR:-$HOME/.cache/ios-device-qa}"

usage() {
  cat <<'EOF'
Usage: capture_daemon.sh <start|status|stop> [options]

Options:
  --port <N>             Loopback HTTP port (default: 4191)
  --name <substr>        CoreMediaIO device name filter
  --device-id <id>       CoreMediaIO capture device uniqueID
  --idle-timeout <sec>   Auto-shutdown after N idle seconds (default: 1800; 0 disables)
  --max-height <N>       Default MP4 encoded max height (default: 1280; 0 = native)
  --bitrate <bps>        Default MP4 video bitrate (default: 1500000)
  --hd                   Use native resolution + 3.5 Mbps preset
  --state-file <path>    Daemon state JSON path (default: ~/.cache/ios-device-qa/capture_daemon.json)
  --url <url>            Explicit daemon URL for status/stop
  --recorder-bin <path>  Path to compiled record_iphone binary
  -h, --help             Show this help message
EOF
}

ACTION="${1:-}"
if [[ -z "$ACTION" || "$ACTION" == "-h" || "$ACTION" == "--help" ]]; then
  usage
  [[ -n "$ACTION" ]] && exit 0 || exit 2
fi
shift

PORT="${CAPTURE_DAEMON_PORT:-4191}"
DEVICE_NAME=""
CAPTURE_ID="${CAPTURE_DEVICE_ID:-}"
IDLE_TIMEOUT="1800"
MAX_HEIGHT=""
BITRATE=""
HD_FLAG=0
STATE_FILE="$CACHE_ROOT/capture_daemon.json"
DAEMON_URL="${CAPTURE_DAEMON_URL:-}"
RECORDER_BIN="${RECORD_IPHONE_BIN:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --port) PORT="${2:?missing value for --port}"; shift 2 ;;
    --name) DEVICE_NAME="${2:?missing value for --name}"; shift 2 ;;
    --device-id) CAPTURE_ID="${2:?missing value for --device-id}"; shift 2 ;;
    --idle-timeout) IDLE_TIMEOUT="${2:?missing value for --idle-timeout}"; shift 2 ;;
    --max-height) MAX_HEIGHT="${2:?missing value for --max-height}"; shift 2 ;;
    --bitrate) BITRATE="${2:?missing value for --bitrate}"; shift 2 ;;
    --hd) HD_FLAG=1; shift ;;
    --state-file) STATE_FILE="${2:?missing value for --state-file}"; shift 2 ;;
    --url) DAEMON_URL="${2:?missing value for --url}"; shift 2 ;;
    --recorder-bin) RECORDER_BIN="${2:?missing value for --recorder-bin}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

resolve_url_and_pid() {
  python3 - "$STATE_FILE" "$DAEMON_URL" <<'PY'
import json, sys
from pathlib import Path
state_p, explicit_url = Path(sys.argv[1]), sys.argv[2].strip()
url, pid = explicit_url.rstrip("/"), ""
if state_p.is_file():
    try:
        data = json.loads(state_p.read_text(encoding="utf-8"))
        if not url and data.get("url"):
            url = str(data["url"]).rstrip("/")
        if data.get("pid"):
            pid = str(data["pid"])
    except Exception:
        pass
print(f"{url}\t{pid}")
PY
}

fetch_health() {
  local url="$1"
  [[ -z "$url" ]] && return 1
  python3 - "$url" <<'PY'
import json, sys, urllib.request
url = sys.argv[1].rstrip("/") + "/health"
with urllib.request.urlopen(url, timeout=1.5) as resp:
    data = json.loads(resp.read().decode("utf-8"))
print(json.dumps(data, ensure_ascii=False))
raise SystemExit(0 if data.get("ok") else 1)
PY
}

case "$ACTION" in
  status)
    pair="$(resolve_url_and_pid)"
    url="${pair%%$'\t'*}"
    if [[ -z "$url" ]]; then
      echo '{"ok":false,"running":false,"error":"not_configured"}'
      exit 1
    fi
    if out="$(fetch_health "$url" 2>/dev/null)"; then
      echo "$out"
      exit 0
    fi
    echo '{"ok":false,"running":false,"error":"unreachable"}'
    exit 1
    ;;

  stop)
    pair="$(resolve_url_and_pid)"
    url="${pair%%$'\t'*}"
    pid="${pair#*$'\t'}"
    if [[ -n "$url" ]]; then
      python3 - "$url" <<'PY' >/dev/null 2>&1 || true
import sys, urllib.request
req = urllib.request.Request(sys.argv[1].rstrip("/") + "/shutdown", data=b"{}", method="POST")
with urllib.request.urlopen(req, timeout=3.0) as resp:
    resp.read()
PY
    fi
    if [[ -n "$pid" && "$pid" =~ ^[0-9]+$ ]]; then
      for _ in $(seq 1 15); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.1
      done
      if kill -0 "$pid" 2>/dev/null; then
        kill -TERM "$pid" 2>/dev/null || true
      fi
    fi
    rm -f "$STATE_FILE"
    echo '{"ok":true,"stopped":true}'
    ;;

  start)
    pair="$(resolve_url_and_pid)"
    existing_url="${pair%%$'\t'*}"
    if [[ -n "$existing_url" ]]; then
      if out="$(fetch_health "$existing_url" 2>/dev/null)"; then
        if python3 -c 'import json, sys; d=json.loads(sys.argv[1]); raise SystemExit(0 if d.get("ready") else 1)' "$out"; then
          echo "$out"
          exit 0
        fi
      fi
    fi

    if [[ -z "$RECORDER_BIN" ]]; then
      if [[ -x "$CACHE_ROOT/bin/record_iphone" ]]; then
        RECORDER_BIN="$CACHE_ROOT/bin/record_iphone"
      elif [[ -x "./record_iphone" ]]; then
        RECORDER_BIN="./record_iphone"
      else
        RECORDER_BIN="record_iphone"
      fi
    fi
    if ! command -v "$RECORDER_BIN" >/dev/null 2>&1 && [[ ! -x "$RECORDER_BIN" ]]; then
      echo "Error: record_iphone binary not found ($RECORDER_BIN). Run doctor.sh first." >&2
      exit 1
    fi

    LOG_DIR="$CACHE_ROOT/logs"
    mkdir -p "$LOG_DIR" "$(dirname "$STATE_FILE")"
    LOG_FILE="$LOG_DIR/capture_daemon.log"
    rm -f "$STATE_FILE"

    cmd=("$RECORDER_BIN" --daemon --port "$PORT" --idle-timeout "$IDLE_TIMEOUT" --state-file "$STATE_FILE")
    [[ -n "$DEVICE_NAME" ]] && cmd+=(--name "$DEVICE_NAME")
    [[ -n "$CAPTURE_ID" ]] && cmd+=(--device-id "$CAPTURE_ID")
    [[ "$HD_FLAG" -eq 1 ]] && cmd+=(--hd)
    [[ -n "$MAX_HEIGHT" ]] && cmd+=(--max-height "$MAX_HEIGHT")
    [[ -n "$BITRATE" ]] && cmd+=(--bitrate "$BITRATE")

    nohup "${cmd[@]}" >"$LOG_FILE" 2>&1 < /dev/null &
    DAEMON_PID=$!

    for _ in $(seq 1 40); do
      if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
        echo "Error: capture daemon exited early:" >&2
        tail -n 20 "$LOG_FILE" >&2 || true
        exit 1
      fi
      if [[ -f "$STATE_FILE" ]]; then
        pair="$(resolve_url_and_pid)"
        url="${pair%%$'\t'*}"
        if out="$(fetch_health "$url" 2>/dev/null)"; then
          if python3 -c 'import json, sys; d=json.loads(sys.argv[1]); raise SystemExit(0 if d.get("ready") else 1)' "$out"; then
            echo "$out"
            exit 0
          fi
        fi
      fi
      sleep 0.2
    done

    echo "Error: timed out waiting for capture daemon readiness:" >&2
    tail -n 20 "$LOG_FILE" >&2 || true
    kill -TERM "$DAEMON_PID" 2>/dev/null || true
    rm -f "$STATE_FILE"
    exit 1
    ;;

  *)
    echo "Unknown subcommand: $ACTION (expected start, status, or stop)" >&2
    usage >&2
    exit 2
    ;;
esac
