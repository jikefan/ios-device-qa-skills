#!/usr/bin/env bash
set -euo pipefail

# Run a prebuilt XCUITest session from a patched .xctestrun with optional auto-restart watchdog.

usage() {
  cat <<'EOF'
Usage: run_record.sh [options]

Options:
  --run-id <name>        Result bundle prefix (default: session)
  --udid <udid>          Target iOS device UDID (env: UDID)
  --xctestrun <path>     Path to .xctestrun file (env: XCTESTRUN)
  --test-id <id>         -only-testing selector (env: TEST_ID, default: InteractiveDeviceDriverTests/testInteractive)
  --out-dir <dir>        Output directory for .xcresult and exported attachments (env: OUT_DIR, default: .)
  --auto-restart         Automatically restart runner if it disconnects before DEVICE_QA_STOP
  --max-restarts <N>     Maximum auto-restart attempts (default: 5)
  -h, --help             Show this help message
EOF
}

RUN_ID="session"
TARGET_UDID="${UDID:-}"
RUN_FILE="${XCTESTRUN:-}"
ONLY_TEST="${TEST_ID:-InteractiveDeviceDriverTests/testInteractive}"
OUT_DIR="${OUT_DIR:-.}"
AUTO_RESTART=0
MAX_RESTARTS=5

while [[ $# -gt 0 ]]; do
  case "$1" in
    --run-id) RUN_ID="${2:?missing value for --run-id}"; shift 2 ;;
    --udid) TARGET_UDID="${2:?missing value for --udid}"; shift 2 ;;
    --xctestrun) RUN_FILE="${2:?missing value for --xctestrun}"; shift 2 ;;
    --test-id) ONLY_TEST="${2:?missing value for --test-id}"; shift 2 ;;
    --out-dir) OUT_DIR="${2:?missing value for --out-dir}"; shift 2 ;;
    --auto-restart) AUTO_RESTART=1; shift ;;
    --max-restarts) MAX_RESTARTS="${2:?missing value for --max-restarts}"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$TARGET_UDID" || -z "$RUN_FILE" ]]; then
  echo "Error: --udid (or UDID) and --xctestrun (or XCTESTRUN) are required." >&2
  usage >&2
  exit 2
fi

mkdir -p "$OUT_DIR"
RESULT_BUNDLE="$OUT_DIR/${RUN_ID}.xcresult"
RUN_LOG="$OUT_DIR/${RUN_ID}.log"
ATTACH_DIR="$OUT_DIR/${RUN_ID}-attachments"
EXPORT_LOG="$OUT_DIR/${RUN_ID}-export.log"

attempt=0
while true; do
  rm -rf "$RESULT_BUNDLE" "$ATTACH_DIR"
  set +e
  xcodebuild test-without-building \
    -xctestrun "$RUN_FILE" \
    -destination "platform=iOS,id=$TARGET_UDID" \
    -only-testing:"$ONLY_TEST" \
    -resultBundlePath "$RESULT_BUNDLE" \
    -test-timeouts-enabled NO \
    > "$RUN_LOG" 2>&1
  rc=$?
  set -e

  if [[ "$rc" -eq 0 ]]; then
    break
  fi

  if grep -q "DEVICE_QA_STOP" "$RUN_LOG" 2>/dev/null; then
    break
  fi

  if [[ "$AUTO_RESTART" -eq 1 && "$attempt" -lt "$MAX_RESTARTS" ]]; then
    attempt=$(( attempt + 1 ))
    echo "Runner exited (rc=$rc); auto-restarting attempt ${attempt}/${MAX_RESTARTS}..." >&2
    sleep 1.5
    continue
  fi

  tail -n 20 "$RUN_LOG" >&2
  exit "$rc"
done

mkdir -p "$ATTACH_DIR"
xcrun xcresulttool export attachments \
  --path "$RESULT_BUNDLE" \
  --output-path "$ATTACH_DIR" \
  > "$EXPORT_LOG" 2>&1 || true

du -sh "$ATTACH_DIR" 2>/dev/null || true
