#!/usr/bin/env bash
set -euo pipefail

# Push a batch of gesture/lifecycle commands to a running InteractiveDeviceDriverTests session.

usage() {
  cat <<'EOF'
Usage: act.sh [options] <cmd1> [cmd2 ...]

Options:
  --device <id>         CoreDevice identifier or name (env: DEVICE_ID)
  --runner <bundle_id>  UITest runner bundle ID (env: RUNNER_BUNDLE_ID)
  --cmd-file <name>     Command filename under Documents/ (env: CMD_FILE, default: device_qa_cmd)
  --timeout <sec>       devicectl copy timeout in seconds (default: 15)
  --dry-run             Print generated payload and devicectl command without executing
  -h, --help            Show this help message

Examples:
  DEVICE_ID=<device-id> RUNNER_BUNDLE_ID=com.example.DriverUITests.xctrunner \
    ./act.sh "tap 195 422" "wait 0.8" "shot after_tap"
  ./act.sh --device <device-id> --runner com.example.DriverUITests.xctrunner \
    --dry-run "activate" "tapn 0.5 0.5"
EOF
}

DEVICE="${DEVICE_ID:-}"
RUNNER="${RUNNER_BUNDLE_ID:-}"
FILE_NAME="${CMD_FILE:-device_qa_cmd}"
TIMEOUT_SEC=15
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --device)
      DEVICE="${2:?missing value for --device}"
      shift 2
      ;;
    --runner)
      RUNNER="${2:?missing value for --runner}"
      shift 2
      ;;
    --cmd-file)
      FILE_NAME="${2:?missing value for --cmd-file}"
      shift 2
      ;;
    --timeout)
      TIMEOUT_SEC="${2:?missing value for --timeout}"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    *)
      break
      ;;
  esac
done

if [[ $# -eq 0 ]]; then
  usage >&2
  exit 2
fi

if [[ -z "$DEVICE" || -z "$RUNNER" ]]; then
  echo "Error: --device (or DEVICE_ID) and --runner (or RUNNER_BUNDLE_ID) are required." >&2
  exit 2
fi

tmp_file="$(mktemp -t device_qa_cmd.XXXXXX)"
trap 'rm -f "$tmp_file"' EXIT

{
  python3 -c 'import time; print(time.time_ns())'
  printf '%s\n' "$@"
} > "$tmp_file"

cmd=(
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
  printf '%q ' "${cmd[@]}"
  echo
  exit 0
fi

"${cmd[@]}"
