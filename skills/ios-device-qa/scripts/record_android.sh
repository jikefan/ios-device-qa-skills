#!/usr/bin/env bash
set -euo pipefail

# Record an Android device screen via adb screenrecord and pull the finalized MP4 locally.

usage() {
  cat <<'EOF'
Usage: record_android.sh --output <file.mp4> [--seconds N] [--device <serial>] [--bitrate bps]

Options:
  --output, -o <path>   Local MP4 destination path
  --seconds, -s <sec>   Max recording duration (default: 60, max 180 per Android screenrecord limit)
  --device, -d <serial> Optional adb serial (env: DEVICE_ID)
  --bitrate, -b <bps>   Video bitrate in bps (default: 4000000)
  -h, --help            Show this help message
EOF
}

OUT_PATH=""
SECONDS_LIMIT=60
DEVICE="${DEVICE_ID:-}"
BITRATE=4000000

while [[ $# -gt 0 ]]; do
  case "$1" in
    --output|-o) OUT_PATH="${2:?missing value for --output}"; shift 2 ;;
    --seconds|-s) SECONDS_LIMIT="${2:?missing value for --seconds}"; shift 2 ;;
    --device|-d) DEVICE="${2:?missing value for --device}"; shift 2 ;;
    --bitrate|-b) BITRATE="${2:?missing value for --bitrate}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$OUT_PATH" ]]; then
  echo "Error: --output is required." >&2
  usage >&2
  exit 2
fi

if (( SECONDS_LIMIT > 180 )); then
  SECONDS_LIMIT=180
fi

adb_cmd=(adb)
[[ -n "$DEVICE" ]] && adb_cmd+=(-s "$DEVICE")

REMOTE_FILE="/sdcard/qa_rec_$(date +%s)_$$.mp4"
mkdir -p "$(dirname "$OUT_PATH")"

rec_pid=""
cleanup() {
  if [[ -n "$rec_pid" ]] && kill -0 "$rec_pid" 2>/dev/null; then
    "${adb_cmd[@]}" shell pkill -INT screenrecord >/dev/null 2>&1 || true
    wait "$rec_pid" 2>/dev/null || true
  fi
  sleep 1.0
  "${adb_cmd[@]}" pull "$REMOTE_FILE" "$OUT_PATH" >/dev/null
  "${adb_cmd[@]}" shell rm -f "$REMOTE_FILE" >/dev/null 2>&1 || true
  if [[ -f "$OUT_PATH" ]]; then
    echo "Saved $(wc -c < "$OUT_PATH" | tr -d ' ') bytes -> $OUT_PATH"
  fi
}
trap cleanup INT TERM

"${adb_cmd[@]}" shell screenrecord --bit-rate "$BITRATE" --time-limit "$SECONDS_LIMIT" "$REMOTE_FILE" &
rec_pid=$!
wait "$rec_pid" 2>/dev/null || true
rec_pid=""
trap - INT TERM
cleanup
