#!/usr/bin/env bash
set -euo pipefail

# Zero-config bootstrap for the persistent iOS XCUITest driver (XcodeGen + devicectl + build-for-testing).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOF'
Usage: setup_driver.sh --target-bundle <bundle_id> [options]

Options:
  --target-bundle <id>   Target app bundle ID to control (required)
  --udid <udid>          iPhone UDID (auto-detected if omitted)
  --device-id <id>       CoreDevice identifier (auto-detected if omitted)
  --team-id <id>         Apple Development Team ID (auto-detected from local codesign identities)
  --bundle-prefix <pfx>  Prefix for driver host/test bundles (default: dev.iosqa.driver)
  --work-dir <dir>       Directory to materialize project & derived data (default: ./qa-driver)
  --dry-run              Print planned setup steps without running Xcode/XcodeGen
  -h, --help             Show this help message

Outputs:
  <work-dir>/.env.device  Sourceable env vars (UDID, DEVICE_ID, RUNNER_BUNDLE_ID, XCTESTRUN, TARGET_BUNDLE_ID)
EOF
}

TARGET_BUNDLE=""
UDID_VAL="${UDID:-}"
DEVICE_ID_VAL="${DEVICE_ID:-}"
TEAM_ID=""
BUNDLE_PREFIX="dev.iosqa.driver"
WORK_DIR="./qa-driver"
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target-bundle) TARGET_BUNDLE="${2:?missing value for --target-bundle}"; shift 2 ;;
    --udid) UDID_VAL="${2:?missing value for --udid}"; shift 2 ;;
    --device-id) DEVICE_ID_VAL="${2:?missing value for --device-id}"; shift 2 ;;
    --team-id) TEAM_ID="${2:?missing value for --team-id}"; shift 2 ;;
    --bundle-prefix) BUNDLE_PREFIX="${2:?missing value for --bundle-prefix}"; shift 2 ;;
    --work-dir) WORK_DIR="${2:?missing value for --work-dir}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "$TARGET_BUNDLE" ]]; then
  echo "Error: --target-bundle is required." >&2
  usage >&2
  exit 2
fi

RUNNER_BUNDLE="${BUNDLE_PREFIX}.UITests.xctrunner"

if [[ "$DRY_RUN" -eq 1 ]]; then
  cat <<EOF
DRY_RUN SETUP PLAN:
  work_dir:        $WORK_DIR
  target_bundle:   $TARGET_BUNDLE
  bundle_prefix:   $BUNDLE_PREFIX
  runner_bundle:   $RUNNER_BUNDLE
  template_source: $SCRIPT_DIR/driver-template
  driver_source:   $SCRIPT_DIR/InteractiveDeviceDriverTests.swift
  steps:
    1. Copy driver-template + InteractiveDeviceDriverTests.swift into $WORK_DIR
    2. Run xcodegen generate
    3. Run xcodebuild build-for-testing (derivedDataPath=$WORK_DIR/ui-derived)
    4. Run patch_xctestrun.py -> $WORK_DIR/ui-derived/Build/Products/patched.xctestrun
    5. Write $WORK_DIR/.env.device
EOF
  exit 0
fi

command -v xcodegen >/dev/null 2>&1 || {
  echo "Error: xcodegen is required (brew install xcodegen)." >&2
  exit 1
}
command -v xcrun >/dev/null 2>&1 || {
  echo "Error: Xcode command line tools (xcrun) are required." >&2
  exit 1
}

if [[ -z "$TEAM_ID" ]]; then
  TEAM_ID="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*(\([A-Z0-9]\{10\}\))".*/\1/p' | head -n 1 || true)"
fi
if [[ -z "$TEAM_ID" ]]; then
  echo "Error: could not auto-detect Apple Development Team ID; pass --team-id <10-char ID>." >&2
  exit 1
fi

if [[ -z "$DEVICE_ID_VAL" || -z "$UDID_VAL" ]]; then
  tmp_json="$(mktemp -t devicectl_list.XXXXXX)"
  trap 'rm -f "$tmp_json"' EXIT
  xcrun devicectl list devices --json-output "$tmp_json" >/dev/null
  read -r detected_id detected_udid < <(python3 - "$tmp_json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
devices = data.get("result", {}).get("devices", [])
for d in devices:
    hw = d.get("hardwareProperties", {})
    cp = d.get("connectionProperties", {})
    if hw.get("platform") == "iOS" and cp.get("pairingState") == "paired":
        if cp.get("tunnelState") in {"connected", "available", None} or d.get("visibilityClass"):
            print(d.get("identifier", ""), hw.get("udid", ""))
            raise SystemExit(0)
print("", "")
PY
)
  [[ -z "$DEVICE_ID_VAL" ]] && DEVICE_ID_VAL="$detected_id"
  [[ -z "$UDID_VAL" ]] && UDID_VAL="$detected_udid"
fi

if [[ -z "$UDID_VAL" ]]; then
  echo "Error: no paired iPhone found; pass --udid and --device-id." >&2
  exit 1
fi

mkdir -p "$WORK_DIR/HostApp" "$WORK_DIR/UITests"
cp -R "$SCRIPT_DIR/driver-template/." "$WORK_DIR/"
cp "$SCRIPT_DIR/InteractiveDeviceDriverTests.swift" "$WORK_DIR/UITests/InteractiveDeviceDriverTests.swift"

export DEVELOPMENT_TEAM="$TEAM_ID"
export DRIVER_BUNDLE_PREFIX="$BUNDLE_PREFIX"

(
  cd "$WORK_DIR"
  xcodegen generate
  xcodebuild build-for-testing \
    -project DeviceQADriver.xcodeproj \
    -scheme DeviceQADriverUITests \
    -destination "id=$UDID_VAL" \
    -derivedDataPath "$PWD/ui-derived" \
    -allowProvisioningUpdates
)

raw_xctestrun="$(find "$WORK_DIR/ui-derived/Build/Products" -maxdepth 1 -name '*.xctestrun' ! -name 'patched.xctestrun' | head -n 1)"
if [[ -z "$raw_xctestrun" ]]; then
  echo "Error: generated .xctestrun not found under $WORK_DIR/ui-derived/Build/Products" >&2
  exit 1
fi

patched_xctestrun="$WORK_DIR/ui-derived/Build/Products/patched.xctestrun"
python3 "$SCRIPT_DIR/patch_xctestrun.py" \
  --input "$raw_xctestrun" \
  --output "$patched_xctestrun" \
  --env "TARGET_BUNDLE_ID=$TARGET_BUNDLE"

cat > "$WORK_DIR/.env.device" <<EOF
export PLATFORM="ios"
export UDID="$UDID_VAL"
export DEVICE_ID="${DEVICE_ID_VAL:-$UDID_VAL}"
export RUNNER_BUNDLE_ID="$RUNNER_BUNDLE"
export TARGET_BUNDLE_ID="$TARGET_BUNDLE"
export XCTESTRUN="$patched_xctestrun"
export TEST_ID="DeviceQADriverUITests/InteractiveDeviceDriverTests/testInteractive"
EOF

echo "Driver ready! Source environment with: source $WORK_DIR/.env.device"
