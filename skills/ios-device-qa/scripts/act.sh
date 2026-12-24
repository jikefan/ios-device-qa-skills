#!/usr/bin/env bash
set -euo pipefail

# Unified command dispatcher for iOS (HTTP bridge or devicectl copy) and Android (adb).
# Supports synchronous ack receipts (--wait) and JSONL timeline logging (--timeline).

usage() {
  cat <<'EOF'
Usage: act.sh [options] <cmd1> [cmd2 ...]

Options:
  --platform <p>        Target platform: ios | android (env: PLATFORM, default: ios)
  --bridge <url>        Low-latency driver_bridge.mjs URL (env: DRIVER_BRIDGE_URL; auto-maps LAN IP to 127.0.0.1)
  --bridge-remote       Keep non-loopback host in --bridge URL as-is
  --device <id>         CoreDevice ID (iOS) or adb serial (Android) (env: DEVICE_ID)
  --runner <bundle_id>  UITest runner bundle ID (iOS file mode, env: RUNNER_BUNDLE_ID)
  --cmd-file <name>     Command filename under Documents/ (env: CMD_FILE, default: device_qa_cmd)
  --ack-file <name>     Ack filename under Documents/ (env: ACK_FILE, default: device_qa_ack)
  --wait                Wait for runner JSON ack matching pushed nonce (iOS)
  --wait-timeout <sec>  Timeout in seconds when --wait is enabled (default: 15)
  --timeline <path>     Append JSONL action timeline record (env: QA_TIMELINE)
  --ref-width <px>      Reference width for point/norm mapping (default: 390 iOS / 1080 Android)
  --ref-height <px>     Reference height for point/norm mapping (default: 844 iOS / 2400 Android)
  --timeout <sec>       devicectl copy timeout in seconds (default: 15)
  --dry-run             Print generated payload and commands without executing
  -h, --help            Show this help message

Supported commands:
  tap <x> <y> | tapn <nx> <ny>
  press <x> <y> <sec> | pressn <nx> <ny> <sec>
  drag <x1> <y1> <x2> <y2> <vel> | dragn <nx1> <ny1> <nx2> <ny2> <vel>
  type <text> | home | openurl <url> | info | wait <sec>
  bundle <id> | activate | terminate | shot <name> | stop
EOF
}

PLATFORM="${PLATFORM:-ios}"
BRIDGE_URL="${DRIVER_BRIDGE_URL:-}"
BRIDGE_REMOTE=0
DEVICE="${DEVICE_ID:-}"
RUNNER="${RUNNER_BUNDLE_ID:-}"
FILE_NAME="${CMD_FILE:-device_qa_cmd}"
ACK_FILE="${ACK_FILE:-device_qa_ack}"
WAIT_ACK=0
WAIT_TIMEOUT=15
TIMELINE_PATH="${QA_TIMELINE:-}"
REF_W=""
REF_H=""
TIMEOUT_SEC=15
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --platform) PLATFORM="${2:?missing value for --platform}"; shift 2 ;;
    --bridge) BRIDGE_URL="${2:?missing value for --bridge}"; shift 2 ;;
    --bridge-remote) BRIDGE_REMOTE=1; shift ;;
    --device) DEVICE="${2:?missing value for --device}"; shift 2 ;;
    --runner) RUNNER="${2:?missing value for --runner}"; shift 2 ;;
    --cmd-file) FILE_NAME="${2:?missing value for --cmd-file}"; shift 2 ;;
    --ack-file) ACK_FILE="${2:?missing value for --ack-file}"; shift 2 ;;
    --wait) WAIT_ACK=1; shift ;;
    --wait-timeout) WAIT_TIMEOUT="${2:?missing value for --wait-timeout}"; shift 2 ;;
    --timeline) TIMELINE_PATH="${2:?missing value for --timeline}"; shift 2 ;;
    --ref-width) REF_W="${2:?missing value for --ref-width}"; shift 2 ;;
    --ref-height) REF_H="${2:?missing value for --ref-height}"; shift 2 ;;
    --timeout) TIMEOUT_SEC="${2:?missing value for --timeout}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    *) break ;;
  esac
done

if [[ $# -eq 0 ]]; then
  usage >&2
  exit 2
fi

if [[ "$PLATFORM" != "ios" && "$PLATFORM" != "android" ]]; then
  echo "Error: --platform must be 'ios' or 'android', got '$PLATFORM'." >&2
  exit 2
fi

if [[ -z "$REF_W" ]]; then
  [[ "$PLATFORM" == "android" ]] && REF_W=1080 || REF_W=390
fi
if [[ -z "$REF_H" ]]; then
  [[ "$PLATFORM" == "android" ]] && REF_H=2400 || REF_H=844
fi

NONCE="$(python3 -c 'import time; print(time.time_ns())')"
TS_MS="$(python3 -c 'import time; print(int(time.time() * 1000))')"
ACK_JSON=""

append_timeline() {
  local target_path="$1"
  local ack_raw="$2"
  shift 2
  [[ -z "$target_path" ]] && return 0
  python3 - "$target_path" "$TS_MS" "$PLATFORM" "$NONCE" "$ack_raw" "$@" <<'PY'
import json, sys
from pathlib import Path

out_path = Path(sys.argv[1])
ts_ms = int(sys.argv[2])
platform = sys.argv[3]
nonce = sys.argv[4]
ack_raw = sys.argv[5]
cmds = sys.argv[6:]
ack_obj = None
if ack_raw.strip():
    try:
        ack_obj = json.loads(ack_raw)
    except Exception:
        ack_obj = {"raw": ack_raw.strip()}
rec = {
    "ts_epoch_ms": ts_ms,
    "platform": platform,
    "nonce": nonce,
    "commands": cmds,
    "ack": ack_obj,
}
out_path.parent.mkdir(parents=True, exist_ok=True)
with out_path.open("a", encoding="utf-8") as fh:
    fh.write(json.dumps(rec, ensure_ascii=False) + "\n")
PY
}

# Auto-discover running driver_bridge.mjs from cache when neither --bridge nor devicectl args are given.
if [[ "$PLATFORM" == "ios" && -z "$BRIDGE_URL" && -z "$DEVICE" && -z "$RUNNER" ]]; then
  _cache_root="${IOS_QA_CACHE_DIR:-$HOME/.cache/ios-device-qa}"
  if [[ -f "$_cache_root/bridge.json" ]]; then
    BRIDGE_URL="$(python3 - "$_cache_root/bridge.json" <<'PY'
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

# --- iOS HTTP bridge fast path (zero devicectl contention) ---
if [[ "$PLATFORM" == "ios" && -n "$BRIDGE_URL" ]]; then
  if [[ "$BRIDGE_REMOTE" -eq 0 ]]; then
    norm_bridge="$(python3 - "$BRIDGE_URL" <<'PY'
import sys
from urllib.parse import urlparse, urlunparse
raw = sys.argv[1].rstrip("/")
u = urlparse(raw)
if u.hostname and u.hostname not in {"127.0.0.1", "localhost", "::1"}:
    port = f":{u.port}" if u.port else ""
    u = u._replace(netloc=f"127.0.0.1{port}")
print(urlunparse(u).rstrip("/"))
PY
)"
  else
    norm_bridge="${BRIDGE_URL%/}"
  fi
  timeout_ms=$(( WAIT_TIMEOUT * 1000 ))
  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "TRANSPORT: http_bridge"
    echo "ENDPOINT: ${norm_bridge}/cmd?wait=${WAIT_ACK}&timeoutMs=${timeout_ms}"
    echo "NONCE: $NONCE"
    printf 'CMD: %s\n' "$@"
    append_timeline "$TIMELINE_PATH" '{"status":"dry_run"}' "$@"
    exit 0
  fi

  ACK_JSON="$(python3 - "$norm_bridge" "$NONCE" "$WAIT_ACK" "$timeout_ms" "$@" <<'PY'
import json, sys, urllib.request
bridge, nonce, wait_flag, timeout_ms = sys.argv[1], sys.argv[2], sys.argv[3], int(sys.argv[4])
cmds = sys.argv[5:]
url = f"{bridge}/cmd?wait={wait_flag}&timeoutMs={timeout_ms}"
body = json.dumps({"nonce": nonce, "commands": cmds}).encode("utf-8")
req = urllib.request.Request(url, data=body, method="POST", headers={"Content-Type": "application/json"})
with urllib.request.urlopen(req, timeout=(timeout_ms / 1000.0) + 5.0) as resp:
    data = json.loads(resp.read().decode("utf-8"))
if "ack" in data and isinstance(data["ack"], dict):
    print(json.dumps(data["ack"], ensure_ascii=False))
else:
    print(json.dumps(data, ensure_ascii=False))
PY
)"
  echo "$ACK_JSON"
  append_timeline "$TIMELINE_PATH" "$ACK_JSON" "$@"
  exit 0
fi

# --- Android adb path ---
if [[ "$PLATFORM" == "android" ]]; then
  adb_prefix=(adb)
  [[ -n "$DEVICE" ]] && adb_prefix+=(-s "$DEVICE")

  android_cmds="$(python3 - "$REF_W" "$REF_H" "$@" <<'PY'
import shlex, sys
w, h = float(sys.argv[1]), float(sys.argv[2])
for raw in sys.argv[3:]:
    parts = raw.split()
    if not parts:
        continue
    op = parts[0]
    if op == "tap" and len(parts) == 3:
        print(f"shell input tap {round(float(parts[1]))} {round(float(parts[2]))}")
    elif op == "tapn" and len(parts) == 3:
        print(f"shell input tap {round(float(parts[1]) * w)} {round(float(parts[2]) * h)}")
    elif op == "press" and len(parts) == 4:
        x, y, ms = round(float(parts[1])), round(float(parts[2])), max(100, round(float(parts[3]) * 1000))
        print(f"shell input swipe {x} {y} {x} {y} {ms}")
    elif op == "pressn" and len(parts) == 4:
        x, y, ms = round(float(parts[1]) * w), round(float(parts[2]) * h), max(100, round(float(parts[3]) * 1000))
        print(f"shell input swipe {x} {y} {x} {y} {ms}")
    elif op == "drag" and len(parts) == 6:
        x1, y1, x2, y2 = [round(float(v)) for v in parts[1:5]]
        print(f"shell input swipe {x1} {y1} {x2} {y2} 320")
    elif op == "dragn" and len(parts) == 6:
        x1, y1 = round(float(parts[1]) * w), round(float(parts[2]) * h)
        x2, y2 = round(float(parts[3]) * w), round(float(parts[4]) * h)
        print(f"shell input swipe {x1} {y1} {x2} {y2} 320")
    elif op == "type":
        txt = raw[4:].strip().replace(" ", "%s")
        print(f"shell input text {shlex.quote(txt)}")
    elif op == "home":
        print("shell input keyevent 3")
    elif op == "openurl" and len(parts) >= 2:
        print(f"shell am start -a android.intent.action.VIEW -d {shlex.quote(parts[1])}")
    elif op == "activate" and len(parts) >= 2:
        print(f"shell monkey -p {shlex.quote(parts[1])} -c android.intent.category.LAUNCHER 1")
    elif op == "terminate" and len(parts) >= 2:
        print(f"shell am force-stop {shlex.quote(parts[1])}")
    elif op == "wait" and len(parts) == 2:
        print(f"SLEEP {parts[1]}")
    elif op == "info":
        print("shell wm size")
    elif op == "stop":
        print("NOOP stop")
    else:
        print(f"NOOP {raw}")
PY
)"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "PLATFORM: android"
    echo "NONCE: $NONCE"
    while IFS= read -r line; do
      [[ -z "$line" ]] && continue
      if [[ "$line" == SLEEP\ * ]]; then
        echo "COMMAND: sleep ${line#SLEEP }"
      elif [[ "$line" == NOOP\ * ]]; then
        echo "SKIP: ${line#NOOP }"
      else
        echo "COMMAND: ${adb_prefix[*]} $line"
      fi
    done <<< "$android_cmds"
    append_timeline "$TIMELINE_PATH" '{"status":"dry_run"}' "$@"
    exit 0
  fi

  while IFS= read -r line; do
    [[ -z "$line" ]] && continue
    if [[ "$line" == SLEEP\ * ]]; then
      sleep "${line#SLEEP }"
    elif [[ "$line" == NOOP\ * ]]; then
      continue
    else
      # shellcheck disable=SC2086
      "${adb_prefix[@]}" $line >/dev/null
    fi
  done <<< "$android_cmds"
  append_timeline "$TIMELINE_PATH" '{"status":"ok"}' "$@"
  exit 0
fi

# --- iOS devicectl file-poll fallback ---
if [[ -z "$DEVICE" || -z "$RUNNER" ]]; then
  echo "Error: pass --bridge <url>, or both --device (DEVICE_ID) and --runner (RUNNER_BUNDLE_ID)." >&2
  exit 2
fi

tmp_file="$(mktemp -t device_qa_cmd.XXXXXX)"
ack_tmp="$(mktemp -t device_qa_ack.XXXXXX)"
trap 'rm -f "$tmp_file" "$ack_tmp"' EXIT

{
  printf '%s\n' "$NONCE"
  printf '%s\n' "$@"
} > "$tmp_file"

copy_cmd=(
  xcrun devicectl device copy to
  --device "$DEVICE"
  --domain-type appDataContainer
  --domain-identifier "$RUNNER"
  --source "$tmp_file"
  --destination "Documents/$FILE_NAME"
  --timeout "$TIMEOUT_SEC"
  --quiet
)

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "PAYLOAD:"
  cat "$tmp_file"
  echo "COMMAND:"
  printf '%q ' "${copy_cmd[@]}"
  echo
  if [[ "$WAIT_ACK" -eq 1 ]]; then
    echo "ACK_POLL: Documents/$ACK_FILE (timeout=${WAIT_TIMEOUT}s)"
  fi
  append_timeline "$TIMELINE_PATH" '{"status":"dry_run"}' "$@"
  exit 0
fi

"${copy_cmd[@]}"

if [[ "$WAIT_ACK" -eq 1 ]]; then
  deadline=$(( $(date +%s) + WAIT_TIMEOUT ))
  matched=0
  while (( $(date +%s) <= deadline )); do
    if xcrun devicectl device copy from \
      --device "$DEVICE" \
      --domain-type appDataContainer \
      --domain-identifier "$RUNNER" \
      --source "Documents/$ACK_FILE" \
      --destination "$ack_tmp" \
      --timeout 5 \
      --quiet >/dev/null 2>&1; then
      if python3 - "$ack_tmp" "$NONCE" <<'PY'
import json, sys
from pathlib import Path
try:
    obj = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
except Exception:
    raise SystemExit(1)
raise SystemExit(0 if str(obj.get("nonce", "")) == sys.argv[2] else 1)
PY
      then
        ACK_JSON="$(cat "$ack_tmp")"
        echo "$ACK_JSON"
        matched=1
        break
      fi
    fi
    sleep 0.25
  done
  if [[ "$matched" -ne 1 ]]; then
    echo "Error: timed out waiting for ack nonce $NONCE after ${WAIT_TIMEOUT}s" >&2
    append_timeline "$TIMELINE_PATH" '{"status":"ack_timeout"}' "$@"
    exit 1
  fi
fi

append_timeline "$TIMELINE_PATH" "$ACK_JSON" "$@"
