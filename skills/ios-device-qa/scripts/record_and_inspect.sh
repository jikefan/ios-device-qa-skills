#!/usr/bin/env bash
set -euo pipefail

# Single-turn pipeline: record MP4 -> wait first frame -> act.sh batch -> finalize -> montage -> analyze.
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
  --capture-id <id>       iOS CoreMediaIO capture device uniqueID (env: CAPTURE_DEVICE_ID)
  --capture-daemon <url>  Hot-stream capture daemon URL (env: CAPTURE_DAEMON_URL; auto-detected if running)
  --device-id <serial>    Android adb serial (env: DEVICE_ID; NOT used for iOS CoreMediaIO)
  --recorder-bin <path>   Path to record_iphone (auto-checks ~/.cache/ios-device-qa/bin/record_iphone)
  --bridge <url>          driver_bridge.mjs URL (env: DRIVER_BRIDGE_URL; auto-discovered from bridge.json)
  --max-height <N>        MP4 max encoded height (default: 1280; 0 = native)
  --bitrate <bps>         MP4 video bitrate (default: 1500000)
  --hd                    Use native resolution + 3.5 Mbps preset
  --montage-mode <m>      smart | fixed (default: smart)
  --step <sec>            Sampling step for montage (default: 0.25)
  --max-frames <N>        Max tiles on montage (default: 12)
  --cols <N>              Grid columns for montage (default: 4)
  --wait                  Wait for ack receipt on act.sh (default: enabled)
  --no-wait               Do not wait for ack receipt on act.sh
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
CAPTURE_ID="${CAPTURE_DEVICE_ID:-}"
CAPTURE_DAEMON="${CAPTURE_DAEMON_URL:-}"
ANDROID_SERIAL="${DEVICE_ID:-}"
RECORDER_BIN="${RECORD_IPHONE_BIN:-}"
BRIDGE_URL="${DRIVER_BRIDGE_URL:-}"
MAX_HEIGHT=""
BITRATE=""
HD_FLAG=0
MONTAGE_MODE="smart"
STEP_SEC="0.25"
MAX_FRAMES=12
COLS=4
WAIT_ACK=1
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
    --capture-id) CAPTURE_ID="${2:?missing value for --capture-id}"; shift 2 ;;
    --capture-daemon) CAPTURE_DAEMON="${2:?missing value for --capture-daemon}"; shift 2 ;;
    --device-id) ANDROID_SERIAL="${2:?missing value for --device-id}"; shift 2 ;;
    --recorder-bin) RECORDER_BIN="${2:?missing value for --recorder-bin}"; shift 2 ;;
    --bridge) BRIDGE_URL="${2:?missing value for --bridge}"; shift 2 ;;
    --max-height) MAX_HEIGHT="${2:?missing value for --max-height}"; shift 2 ;;
    --bitrate) BITRATE="${2:?missing value for --bitrate}"; shift 2 ;;
    --hd) HD_FLAG=1; shift ;;
    --montage-mode) MONTAGE_MODE="${2:?missing value for --montage-mode}"; shift 2 ;;
    --step) STEP_SEC="${2:?missing value for --step}"; shift 2 ;;
    --max-frames) MAX_FRAMES="${2:?missing value for --max-frames}"; shift 2 ;;
    --cols) COLS="${2:?missing value for --cols}"; shift 2 ;;
    --wait) WAIT_ACK=1; shift ;;
    --no-wait) WAIT_ACK=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) echo "Error: unknown option '$1' (pass '--' before action commands)." >&2; usage >&2; exit 2 ;;
    *) break ;;
  esac
done

SAFE_ID="$(printf '%s' "$CASE_ID" | tr -c 'A-Za-z0-9_-' '_')"
[[ -z "$TITLE" ]] && TITLE="$CASE_ID"
VIDEO="$OUT_DIR/videos/${SAFE_ID}.mp4"
TIMELINE="$OUT_DIR/timelines/${SAFE_ID}.jsonl"
MONTAGE="$OUT_DIR/montages/${SAFE_ID}.jpg"
METRICS="$OUT_DIR/metrics/${SAFE_ID}.json"
REC_LOG="$OUT_DIR/logs/${SAFE_ID}_rec.log"

if [[ -z "$RECORDER_BIN" ]]; then
  if [[ -x "$CACHE_ROOT/bin/record_iphone" ]]; then
    RECORDER_BIN="$CACHE_ROOT/bin/record_iphone"
  elif [[ -x "./record_iphone" ]]; then
    RECORDER_BIN="./record_iphone"
  else
    RECORDER_BIN="record_iphone"
  fi
fi

if [[ "$PLATFORM" == "ios" && -z "$BRIDGE_URL" && -f "$CACHE_ROOT/bridge.json" ]]; then
  BRIDGE_URL="$(python3 - "$CACHE_ROOT/bridge.json" <<'PY'
import json, os, sys
from pathlib import Path
try:
    d = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    url = str(d.get("url") or "").strip().rstrip("/")
    pid = d.get("pid")
    if isinstance(pid, int) and pid > 0:
        os.kill(pid, 0)
    print(url)
except Exception:
    pass
PY
)"
fi

if [[ "$PLATFORM" == "ios" && -z "$CAPTURE_DAEMON" && -z "$DEVICE_NAME" && -z "$CAPTURE_ID" ]]; then
  if [[ -f "$CACHE_ROOT/capture_daemon.json" ]]; then
    CAPTURE_DAEMON="$(python3 - "$CACHE_ROOT/capture_daemon.json" <<'PY'
import json, os, sys
from pathlib import Path
try:
    d = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    url = str(d.get("url") or "").strip().rstrip("/")
    pid = d.get("pid")
    if isinstance(pid, int) and pid > 0:
        os.kill(pid, 0)
    print(url)
except Exception:
    pass
PY
)"
  fi
fi

RECORD_TRANSPORT="oneshot"
if [[ "$PLATFORM" == "android" ]]; then
  rec_cmd=(bash "$SCRIPT_DIR/record_android.sh" --output "$VIDEO" --seconds "$SECONDS_MAX")
  [[ -n "$ANDROID_SERIAL" ]] && rec_cmd+=(--device "$ANDROID_SERIAL")
  RECORD_TRANSPORT="adb"
else
  if [[ -n "$CAPTURE_DAEMON" ]]; then
    RECORD_TRANSPORT="capture_daemon"
  fi
  rec_cmd=("$RECORDER_BIN" --output "$VIDEO" --seconds "$SECONDS_MAX")
  [[ -n "$DEVICE_NAME" ]] && rec_cmd+=(--name "$DEVICE_NAME")
  [[ -n "$CAPTURE_ID" ]] && rec_cmd+=(--device-id "$CAPTURE_ID")
  [[ "$HD_FLAG" -eq 1 ]] && rec_cmd+=(--hd)
  [[ -n "$MAX_HEIGHT" ]] && rec_cmd+=(--max-height "$MAX_HEIGHT")
  [[ -n "$BITRATE" ]] && rec_cmd+=(--bitrate "$BITRATE")
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  python3 - "$CASE_ID" "$PLATFORM" "$VIDEO" "$TIMELINE" "$MONTAGE" "$METRICS" "$REC_LOG" "$MONTAGE_MODE" "$STEP_SEC" "$RECORD_TRANSPORT" "$CAPTURE_DAEMON" "$HD_FLAG" "$BRIDGE_URL" "$WAIT_ACK" "${rec_cmd[@]}" -- "$@" <<'PY'
import json, sys
sep = sys.argv.index("--")
rec_cmd = sys.argv[15:sep]
cmds = sys.argv[sep+1:]
print(json.dumps({
    "dry_run": True,
    "id": sys.argv[1],
    "platform": sys.argv[2],
    "record_transport": sys.argv[10],
    "capture_daemon": sys.argv[11] or None,
    "bridge": sys.argv[13] or None,
    "wait_ack": sys.argv[14] == "1",
    "hd": sys.argv[12] == "1",
    "record_cmd": rec_cmd,
    "video": sys.argv[3],
    "timeline": sys.argv[4],
    "montage": sys.argv[5],
    "metrics_json": sys.argv[6],
    "rec_log": sys.argv[7],
    "montage_mode": sys.argv[8],
    "step": sys.argv[9],
    "commands": cmds,
}, indent=2, ensure_ascii=False))
PY
  exit 0
fi

mkdir -p "$OUT_DIR/videos" "$OUT_DIR/timelines" "$OUT_DIR/montages" "$OUT_DIR/metrics" "$OUT_DIR/logs"
rm -f "$TIMELINE" "$REC_LOG"

ABS_VIDEO="$(python3 -c 'import os, sys; print(os.path.abspath(sys.argv[1]))' "$VIDEO")"
VIDEO_START_MS="$(python3 -c 'import time; print(int(time.time() * 1000))')"
USING_DAEMON=0
DAEMON_STOPPED=0
REC_PID=""

stop_daemon_if_active() {
  if [[ "$USING_DAEMON" -eq 1 && "$DAEMON_STOPPED" -eq 0 ]]; then
    DAEMON_STOPPED=1
    python3 - "$CAPTURE_DAEMON" >"$REC_LOG" 2>&1 <<'PY' || true
import sys, urllib.request
req = urllib.request.Request(sys.argv[1].rstrip("/") + "/record/stop", data=b"{}", method="POST")
with urllib.request.urlopen(req, timeout=15.0) as resp:
    print(resp.read().decode("utf-8"))
PY
  fi
}

# Try hot-stream capture daemon first for 0ms cold-start recording on iOS.
if [[ "$PLATFORM" == "ios" && -n "$CAPTURE_DAEMON" ]]; then
  daemon_start_json="$(python3 - "$CAPTURE_DAEMON" "$ABS_VIDEO" "$SECONDS_MAX" "$HD_FLAG" "$MAX_HEIGHT" "$BITRATE" <<'PY' 2>/dev/null || true
import json, sys, urllib.request
url, out_path, max_sec = sys.argv[1].rstrip("/"), sys.argv[2], float(sys.argv[3])
hd_flag, max_h_raw, bitrate_raw = sys.argv[4] == "1", sys.argv[5].strip(), sys.argv[6].strip()
payload = {"out": out_path, "seconds": max_sec}
if hd_flag:
    payload["hd"] = True
if max_h_raw:
    payload["max_height"] = int(max_h_raw)
if bitrate_raw:
    payload["bitrate"] = int(bitrate_raw)
req = urllib.request.Request(
    f"{url}/record/start",
    data=json.dumps(payload).encode("utf-8"),
    method="POST",
    headers={"Content-Type": "application/json"},
)
with urllib.request.urlopen(req, timeout=3.0) as resp:
    print(resp.read().decode("utf-8"))
PY
)"
  if [[ -n "$daemon_start_json" ]]; then
    daemon_ok="$(python3 -c 'import json, sys; d=json.loads(sys.argv[1]); print("1" if d.get("ok") else "0")' "$daemon_start_json" 2>/dev/null || echo "0")"
    if [[ "$daemon_ok" == "1" ]]; then
      USING_DAEMON=1
      RECORD_TRANSPORT="capture_daemon"
      VIDEO_START_MS="$(python3 -c 'import json, sys; d=json.loads(sys.argv[1]); print(int(d.get("start_epoch_ms") or 0))' "$daemon_start_json")"
      trap stop_daemon_if_active EXIT
    fi
  fi
fi

if [[ "$USING_DAEMON" -eq 0 ]]; then
  RECORD_TRANSPORT=$([[ "$PLATFORM" == "android" ]] && echo "adb" || echo "oneshot")
  "${rec_cmd[@]}" >"$REC_LOG" 2>&1 &
  REC_PID=$!

  # Wait for the recorder's first frame before dispatching gestures (up to 7s on iOS).
  if [[ "$PLATFORM" == "ios" ]]; then
    started=0
    for _ in $(seq 1 35); do
      if grep -q "Recording started" "$REC_LOG" 2>/dev/null; then
        VIDEO_START_MS="$(python3 -c 'import time; print(int(time.time() * 1000))')"
        started=1
        break
      fi
      if ! kill -0 "$REC_PID" 2>/dev/null; then
        echo "Error: recorder exited before first frame:" >&2
        tail -n 20 "$REC_LOG" >&2 || true
        exit 1
      fi
      sleep 0.2
    done
    if [[ "$started" -eq 0 ]]; then
      echo "Error: timed out waiting for 'Recording started' in $REC_LOG" >&2
      tail -n 20 "$REC_LOG" >&2 || true
      kill -INT "$REC_PID" 2>/dev/null || true
      wait "$REC_PID" || true
      exit 1
    fi
  else
    sleep 1.0
  fi
fi

if [[ $# -gt 0 ]]; then
  act_args=(--platform "$PLATFORM" --timeline "$TIMELINE")
  [[ "$PLATFORM" == "ios" && -n "$BRIDGE_URL" ]] && act_args+=(--bridge "$BRIDGE_URL")
  [[ "$WAIT_ACK" -eq 1 ]] && act_args+=(--wait)
  bash "$SCRIPT_DIR/act.sh" "${act_args[@]}" "$@" >/dev/null
fi

sleep "$POST_WAIT"
if [[ "$USING_DAEMON" -eq 1 ]]; then
  stop_daemon_if_active
  trap - EXIT
else
  if kill -0 "$REC_PID" 2>/dev/null; then
    kill -INT "$REC_PID" 2>/dev/null || true
  fi
  wait "$REC_PID" || true
fi

if [[ ! -s "$VIDEO" ]]; then
  echo "Error: recording failed or empty video at $VIDEO" >&2
  tail -n 20 "$REC_LOG" >&2 || true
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

python3 "$SCRIPT_DIR/build_montage.py" "${mont_args[@]}" >/dev/null &
MONT_PID=$!
python3 "$SCRIPT_DIR/analyze_video.py" "${ana_args[@]}" >/dev/null &
ANA_PID=$!

MONT_RC=0
ANA_RC=0
wait "$MONT_PID" || MONT_RC=$?
wait "$ANA_PID" || ANA_RC=$?
if [[ "$MONT_RC" -ne 0 || "$ANA_RC" -ne 0 ]]; then
  echo "Error: post-processing failed (montage_rc=$MONT_RC analyze_rc=$ANA_RC)" >&2
  exit 1
fi

python3 - "$CASE_ID" "$VIDEO" "$MONTAGE" "$METRICS" "$TIMELINE" "$REC_LOG" "$RECORD_TRANSPORT" <<'PY'
import json, sys
from pathlib import Path
cid, video, montage, metrics_p, timeline, rec_log, rec_transport = sys.argv[1:8]
metrics = json.loads(Path(metrics_p).read_text(encoding="utf-8")) if Path(metrics_p).is_file() else None
print(json.dumps({
    "id": cid,
    "record_transport": rec_transport,
    "video": video,
    "montage": montage,
    "metrics_json": metrics_p,
    "timeline": timeline if Path(timeline).is_file() else None,
    "rec_log": rec_log,
    "metrics": metrics,
}, indent=2, ensure_ascii=False))
PY
