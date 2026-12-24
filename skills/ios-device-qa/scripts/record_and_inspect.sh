#!/usr/bin/env bash
set -euo pipefail

# Single-turn pipeline: record MP4 -> run act.sh batch -> finalize -> build montage -> analyze video.
# Eliminates 2 extra LLM round-trips per acceptance clip.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CACHE_ROOT="${IOS_QA_CACHE_DIR:-$HOME/.cache/ios-device-qa}"

usage() {
  cat <<'EOF'
Usage: record_and_inspect.sh [options] -- <cmd1> [cmd2 ...]

Options:
  --id <case_id>          Case identifier for filenames (default: case)
  --title <text>          Banner title for contact sheet
  --out-dir <dir>         Output root directory (default: ./qa-out)
  --platform <p>          ios | android (env: PLATFORM, default: ios)
  --seconds <N>           Max recording seconds (default: 45)
  --post-wait <sec>       Seconds to keep recording after last action (default: 1.5)
  --device-name <substr>  iOS CoreMediaIO device name filter
  --device-id <id>        CoreMediaIO ID (iOS) or adb serial (Android)
  --recorder-bin <path>   Path to record_iphone (auto-checks ~/.cache/ios-device-qa/bin/record_iphone)
  --montage-mode <m>      smart | fixed (default: smart)
  --step <sec>            Sampling step for montage (default: 0.25)
  --max-frames <N>        Max tiles on montage (default: 12)
  --cols <N>              Grid columns for montage (default: 4)
  --wait                  Wait for ack receipt on act.sh (iOS)
  --dry-run               Print full pipeline plan without executing
  -h, --help              Show this help message
EOF
}

CASE_ID="case"
TITLE=""
OUT_DIR="./qa-out"
PLATFORM="${PLATFORM:-ios}"
SECONDS_MAX=45
POST_WAIT="1.5"
DEVICE_NAME=""
DEVICE_ID_VAL="${DEVICE_ID:-}"
RECORDER_BIN="${RECORD_IPHONE_BIN:-}"
MONTAGE_MODE="smart"
STEP_SEC="0.25"
MAX_FRAMES=12
COLS=4
WAIT_ACK=0
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --id) CASE_ID="${2:?missing value for --id}"; shift 2 ;;
    --title) TITLE="${2:?missing value for --title}"; shift 2 ;;
    --out-dir) OUT_DIR="${2:?missing value for --out-dir}"; shift 2 ;;
    --platform) PLATFORM="${2:?missing value for --platform}"; shift 2 ;;
    --seconds) SECONDS_MAX="${2:?missing value for --seconds}"; shift 2 ;;
    --post-wait) POST_WAIT="${2:?missing value for --post-wait}"; shift 2 ;;
    --device-name) DEVICE_NAME="${2:?missing value for --device-name}"; shift 2 ;;
    --device-id) DEVICE_ID_VAL="${2:?missing value for --device-id}"; shift 2 ;;
    --recorder-bin) RECORDER_BIN="${2:?missing value for --recorder-bin}"; shift 2 ;;
    --montage-mode) MONTAGE_MODE="${2:?missing value for --montage-mode}"; shift 2 ;;
    --step) STEP_SEC="${2:?missing value for --step}"; shift 2 ;;
    --max-frames) MAX_FRAMES="${2:?missing value for --max-frames}"; shift 2 ;;
    --cols) COLS="${2:?missing value for --cols}"; shift 2 ;;
    --wait) WAIT_ACK=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    *) break ;;
  esac
done

SAFE_ID="$(echo "$CASE_ID" | tr -c 'A-Za-z0-9_-' '_')"
[[ -z "$TITLE" ]] && TITLE="$CASE_ID"
VIDEO="$OUT_DIR/videos/${SAFE_ID}.mp4"
TIMELINE="$OUT_DIR/timelines/${SAFE_ID}.jsonl"
MONTAGE="$OUT_DIR/montages/${SAFE_ID}.jpg"
METRICS="$OUT_DIR/metrics/${SAFE_ID}.json"

if [[ -z "$RECORDER_BIN" ]]; then
  if [[ -x "$CACHE_ROOT/bin/record_iphone" ]]; then
    RECORDER_BIN="$CACHE_ROOT/bin/record_iphone"
  elif [[ -x "./record_iphone" ]]; then
    RECORDER_BIN="./record_iphone"
  else
    RECORDER_BIN="record_iphone"
  fi
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  python3 - "$CASE_ID" "$PLATFORM" "$RECORDER_BIN" "$VIDEO" "$TIMELINE" "$MONTAGE" "$METRICS" "$MONTAGE_MODE" "$STEP_SEC" "$@" <<'PY'
import json, sys
print(json.dumps({
    "dry_run": True,
    "id": sys.argv[1],
    "platform": sys.argv[2],
    "recorder": sys.argv[3],
    "video": sys.argv[4],
    "timeline": sys.argv[5],
    "montage": sys.argv[6],
    "metrics_json": sys.argv[7],
    "montage_mode": sys.argv[8],
    "step": sys.argv[9],
    "commands": sys.argv[10:],
}, indent=2, ensure_ascii=False))
PY
  exit 0
fi

mkdir -p "$OUT_DIR/videos" "$OUT_DIR/timelines" "$OUT_DIR/montages" "$OUT_DIR/metrics"
rm -f "$TIMELINE"

if [[ "$PLATFORM" == "android" ]]; then
  rec_cmd=(bash "$SCRIPT_DIR/record_android.sh" --output "$VIDEO" --seconds "$SECONDS_MAX")
  [[ -n "$DEVICE_ID_VAL" ]] && rec_cmd+=(--device "$DEVICE_ID_VAL")
else
  rec_cmd=("$RECORDER_BIN" --output "$VIDEO" --seconds "$SECONDS_MAX")
  [[ -n "$DEVICE_NAME" ]] && rec_cmd+=(--name "$DEVICE_NAME")
  [[ -n "$DEVICE_ID_VAL" ]] && rec_cmd+=(--device-id "$DEVICE_ID_VAL")
fi

VIDEO_START_MS="$(python3 -c 'import time; print(int(time.time() * 1000))')"
"${rec_cmd[@]}" >/dev/null 2>&1 &
REC_PID=$!
sleep 1.0

if [[ $# -gt 0 ]]; then
  act_args=(--platform "$PLATFORM" --timeline "$TIMELINE")
  [[ "$WAIT_ACK" -eq 1 ]] && act_args+=(--wait)
  bash "$SCRIPT_DIR/act.sh" "${act_args[@]}" "$@" >/dev/null
fi

sleep "$POST_WAIT"
if kill -0 "$REC_PID" 2>/dev/null; then
  kill -INT "$REC_PID" 2>/dev/null || true
fi
wait "$REC_PID" || true

if [[ ! -s "$VIDEO" ]]; then
  echo "Error: recording failed or empty video at $VIDEO" >&2
  exit 1
fi

mont_args=(
  "$VIDEO" "$MONTAGE"
  --title "$TITLE"
  --mode "$MONTAGE_MODE"
  --step "$STEP_SEC"
  --max-frames "$MAX_FRAMES"
  --cols "$COLS"
)
ana_args=("$VIDEO" --out-json "$METRICS")
if [[ -s "$TIMELINE" ]]; then
  mont_args+=(--timeline "$TIMELINE" --video-start-epoch-ms "$VIDEO_START_MS")
  ana_args+=(--timeline "$TIMELINE" --video-start-epoch-ms "$VIDEO_START_MS")
fi

python3 "$SCRIPT_DIR/build_montage.py" "${mont_args[@]}" >/dev/null
python3 "$SCRIPT_DIR/analyze_video.py" "${ana_args[@]}" >/dev/null

python3 - "$CASE_ID" "$VIDEO" "$MONTAGE" "$METRICS" "$TIMELINE" <<'PY'
import json, sys
from pathlib import Path
cid, video, montage, metrics_p, timeline = sys.argv[1:6]
metrics = json.loads(Path(metrics_p).read_text(encoding="utf-8")) if Path(metrics_p).is_file() else None
print(json.dumps({
    "id": cid,
    "video": video,
    "montage": montage,
    "metrics_json": metrics_p,
    "timeline": timeline if Path(timeline).is_file() else None,
    "metrics": metrics,
}, indent=2, ensure_ascii=False))
PY
