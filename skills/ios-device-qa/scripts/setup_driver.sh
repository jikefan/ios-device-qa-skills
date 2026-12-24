#!/usr/bin/env bash
set -euo pipefail

# Zero-config, zero-xcodegen bootstrap for the persistent iOS XCUITest driver.
# Uses the embedded DeviceQADriver.xcodeproj and caches builds under ~/.cache/ios-device-qa/.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CACHE_ROOT="${IOS_QA_CACHE_DIR:-$HOME/.cache/ios-device-qa}"

usage() {
  cat <<'EOF'
Usage: setup_driver.sh --target-bundle <bundle_id> [options]

Options:
  --target-bundle <id>   Target app bundle ID to control (required)
  --udid <udid>          iPhone UDID (auto-detected if omitted)
  --device-id <id>       CoreDevice identifier (auto-detected if omitted)
  --team-id <id>         Apple Development Team ID (auto-detected from local codesign identities)
  --bundle-prefix <pfx>  Prefix for driver host/test bundles (default: dev.iosqa.driver)
  --work-dir <dir>       Cache/build directory (default: ~/.cache/ios-device-qa/driver)
  --bridge-url <url>     Optional driver_bridge.mjs LAN URL baked into .xctestrun (Wi-Fi fallback)
  --bridge-token <tok>   Optional driver_bridge.mjs token baked into .xctestrun
  --usb-port <N>         On-device loopback HTTP port for direct USB forwarding (default: 18766; 0 disables)
  --force                Force rebuild even if cached driver fingerprint matches
  --dry-run              Print planned setup steps without running Xcode
  -h, --help             Show this help message

Outputs:
  <work-dir>/.env.device  Sourceable env vars (UDID, DEVICE_ID, RUNNER_BUNDLE_ID, XCTESTRUN, RECORD_IPHONE_BIN)
EOF
}

TARGET_BUNDLE=""
UDID_VAL="${UDID:-}"
DEVICE_ID_VAL="${DEVICE_ID:-}"
TEAM_ID=""
BUNDLE_PREFIX="dev.iosqa.driver"
WORK_DIR="$CACHE_ROOT/driver"
BRIDGE_URL=""
BRIDGE_TOKEN=""
USB_PORT="${DRIVER_USB_PORT:-18766}"
FORCE_BUILD=0
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target-bundle) TARGET_BUNDLE="${2:?missing value for --target-bundle}"; shift 2 ;;
    --udid) UDID_VAL="${2:?missing value for --udid}"; shift 2 ;;
    --device-id) DEVICE_ID_VAL="${2:?missing value for --device-id}"; shift 2 ;;
    --team-id) TEAM_ID="${2:?missing value for --team-id}"; shift 2 ;;
    --bundle-prefix) BUNDLE_PREFIX="${2:?missing value for --bundle-prefix}"; shift 2 ;;
    --work-dir) WORK_DIR="${2:?missing value for --work-dir}"; shift 2 ;;
    --bridge-url) BRIDGE_URL="${2:?missing value for --bridge-url}"; shift 2 ;;
    --bridge-token) BRIDGE_TOKEN="${2:?missing value for --bridge-token}"; shift 2 ;;
    --usb-port) USB_PORT="${2:?missing value for --usb-port}"; shift 2 ;;
    --force) FORCE_BUILD=1; shift ;;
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
BIN_DIR="$CACHE_ROOT/bin"
RECORDER_BIN="$BIN_DIR/record_iphone"

if [[ "$DRY_RUN" -eq 1 ]]; then
  cat <<EOF
DRY_RUN SETUP PLAN:
  work_dir:        $WORK_DIR
  cache_root:      $CACHE_ROOT
  target_bundle:   $TARGET_BUNDLE
  bundle_prefix:   $BUNDLE_PREFIX
  runner_bundle:   $RUNNER_BUNDLE
  recorder_bin:    $RECORDER_BIN
  xcodegen:        NOT REQUIRED (uses embedded DeviceQADriver.xcodeproj)
  template_source: $SCRIPT_DIR/driver-template/DeviceQADriver.xcodeproj
  driver_source:   $SCRIPT_DIR/InteractiveDeviceDriverTests.swift
  steps:
    1. Check driver.sha256 cache fingerprint (skip build when unchanged)
    2. Copy embedded DeviceQADriver.xcodeproj + InteractiveDeviceDriverTests.swift into $WORK_DIR
    3. Run xcodebuild build-for-testing (derivedDataPath=$WORK_DIR/ui-derived)
    4. Run patch_xctestrun.py -> $WORK_DIR/ui-derived/Build/Products/patched.xctestrun
    5. Compile/cache record_iphone -> $RECORDER_BIN
    6. Write $WORK_DIR/.env.device
EOF
  exit 0
fi

command -v xcrun >/dev/null 2>&1 || {
  echo "Error: Xcode command line tools (xcrun) are required." >&2
  exit 1
}

if [[ -z "$TEAM_ID" ]]; then
  TEAM_ID="$(python3 - <<'PY'
import datetime, glob, os, plistlib
paths = glob.glob(os.path.expanduser("~/Library/Developer/Xcode/UserData/Provisioning Profiles/*.mobileprovision")) + \
        glob.glob(os.path.expanduser("~/Library/MobileDevice/Provisioning Profiles/*.mobileprovision"))
paths.sort(key=os.path.getmtime, reverse=True)
now = datetime.datetime.now(datetime.timezone.utc)
for p in paths:
    try:
        raw = open(p, "rb").read()
        s, e = raw.find(b"<?xml"), raw.find(b"</plist>")
        if s == -1 or e == -1:
            continue
        d = plistlib.loads(raw[s:e+8])
        exp = d.get("ExpirationDate")
        if exp is not None:
            if exp.tzinfo is None:
                exp = exp.replace(tzinfo=datetime.timezone.utc)
            if exp < now:
                continue
        tids = d.get("TeamIdentifier") or []
        if tids and len(tids[0]) == 10:
            print(tids[0])
            raise SystemExit(0)
    except Exception:
        continue
PY
)"
fi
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
  detected_pair="$(python3 - "$tmp_json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
devices = data.get("result", {}).get("devices", [])
candidates = []
for d in devices:
    hw = d.get("hardwareProperties", {})
    cp = d.get("connectionProperties", {})
    if hw.get("platform") == "iOS" and cp.get("pairingState") == "paired":
        state = cp.get("tunnelState") or ""
        if state in {"connected", "available"}:
            print(d.get("identifier", ""), hw.get("udid", ""))
            raise SystemExit(0)
        if state == "disconnected":
            candidates.append((d.get("identifier", ""), hw.get("udid", "")))
if candidates:
    print(candidates[0][0], candidates[0][1])
else:
    print("", "")
PY
)"
  detected_id=""
  detected_udid=""
  read -r detected_id detected_udid <<< "$detected_pair"
  [[ -z "$DEVICE_ID_VAL" ]] && DEVICE_ID_VAL="$detected_id"
  [[ -z "$UDID_VAL" ]] && UDID_VAL="$detected_udid"
fi

if [[ -z "$UDID_VAL" ]]; then
  echo "Error: no paired available iPhone found; pass --udid and --device-id." >&2
  exit 1
fi

mkdir -p "$WORK_DIR" "$BIN_DIR"

# Pre-compile/cache record_iphone and extract_frames once on macOS.
EXTRACTOR_BIN="$BIN_DIR/extract_frames"
if command -v swiftc >/dev/null 2>&1; then
  if [[ ! -x "$RECORDER_BIN" || "$SCRIPT_DIR/record_iphone.swift" -nt "$RECORDER_BIN" ]]; then
    swiftc -O "$SCRIPT_DIR/record_iphone.swift" -o "$RECORDER_BIN.tmp" && mv -f "$RECORDER_BIN.tmp" "$RECORDER_BIN"
  fi
  if [[ ! -x "$EXTRACTOR_BIN" || "$SCRIPT_DIR/extract_frames.swift" -nt "$EXTRACTOR_BIN" ]]; then
    swiftc -O "$SCRIPT_DIR/extract_frames.swift" -o "$EXTRACTOR_BIN.tmp" && mv -f "$EXTRACTOR_BIN.tmp" "$EXTRACTOR_BIN"
  fi
fi

driver_hash="$(python3 - "$SCRIPT_DIR/InteractiveDeviceDriverTests.swift" "$SCRIPT_DIR/driver-template/DeviceQADriver.xcodeproj/project.pbxproj" "$UDID_VAL" "$BUNDLE_PREFIX" "$TEAM_ID" <<'PY'
import hashlib, sys
from pathlib import Path
h = hashlib.sha256()
for p in sys.argv[1:3]:
    h.update(Path(p).read_bytes())
for s in sys.argv[3:]:
    h.update(s.encode("utf-8"))
print(h.hexdigest())
PY
)"

stamp_file="$WORK_DIR/driver.sha256"
patched_xctestrun="$WORK_DIR/ui-derived/Build/Products/patched.xctestrun"

if [[ "$FORCE_BUILD" -eq 0 && -f "$stamp_file" && "$(cat "$stamp_file")" == "$driver_hash" && -d "$WORK_DIR/ui-derived/Build/Products" ]]; then
  echo "Reusing cached driver build ($WORK_DIR)"
else
  mkdir -p "$WORK_DIR/HostApp" "$WORK_DIR/UITests"
  cp -R "$SCRIPT_DIR/driver-template/." "$WORK_DIR/"
  cp "$SCRIPT_DIR/InteractiveDeviceDriverTests.swift" "$WORK_DIR/UITests/InteractiveDeviceDriverTests.swift"
  (
    cd "$WORK_DIR"
    xcodebuild build-for-testing \
      -project DeviceQADriver.xcodeproj \
      -scheme DeviceQADriverUITests \
      -destination "id=$UDID_VAL" \
      -derivedDataPath "$PWD/ui-derived" \
      -allowProvisioningUpdates \
      DEVELOPMENT_TEAM="$TEAM_ID" \
      DRIVER_BUNDLE_PREFIX="$BUNDLE_PREFIX"
  )
  echo "$driver_hash" > "$stamp_file"
fi

raw_xctestrun="$(find "$WORK_DIR/ui-derived/Build/Products" -maxdepth 1 -name '*.xctestrun' ! -name 'patched.xctestrun' | head -n 1)"
if [[ -z "$raw_xctestrun" ]]; then
  echo "Error: generated .xctestrun not found under $WORK_DIR/ui-derived/Build/Products" >&2
  exit 1
fi

if [[ -z "$BRIDGE_URL" && -z "$BRIDGE_TOKEN" && -f "$CACHE_ROOT/bridge.json" ]]; then
  _bridge_pair="$(python3 - "$CACHE_ROOT/bridge.json" <<'PY'
import json, os, sys
from pathlib import Path
try:
    d = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    pid = d.get("pid")
    if isinstance(pid, int) and pid > 0:
        os.kill(pid, 0)
    lan = str(d.get("lanUrl") or "").strip()
    tok = str(d.get("token") or "").strip()
    if lan and tok:
        print(f"{lan}\t{tok}")
except Exception:
    pass
PY
)"
  if [[ -n "$_bridge_pair" ]]; then
    BRIDGE_URL="${_bridge_pair%%$'\t'*}"
    BRIDGE_TOKEN="${_bridge_pair#*$'\t'}"
  fi
fi

patch_args=(
  --input "$raw_xctestrun"
  --output "$patched_xctestrun"
  --env "TARGET_BUNDLE_ID=$TARGET_BUNDLE"
  --env "DRIVER_USB_PORT=$USB_PORT"
)
[[ -n "$BRIDGE_URL" ]] && patch_args+=(--env "DRIVER_BRIDGE_URL=$BRIDGE_URL")
[[ -n "$BRIDGE_TOKEN" ]] && patch_args+=(--env "DRIVER_BRIDGE_TOKEN=$BRIDGE_TOKEN")
python3 "$SCRIPT_DIR/patch_xctestrun.py" "${patch_args[@]}"

cat > "$WORK_DIR/.env.device" <<EOF
export PLATFORM="ios"
export UDID="$UDID_VAL"
export DEVICE_ID="${DEVICE_ID_VAL:-$UDID_VAL}"
export RUNNER_BUNDLE_ID="$RUNNER_BUNDLE"
export TARGET_BUNDLE_ID="$TARGET_BUNDLE"
export XCTESTRUN="$patched_xctestrun"
export TEST_ID="DeviceQADriverUITests/InteractiveDeviceDriverTests/testInteractive"
export RECORD_IPHONE_BIN="$RECORDER_BIN"
export DRIVER_USB_PORT="$USB_PORT"
export CAPTURE_DAEMON_PORT="4191"
EOF
if [[ -n "$BRIDGE_URL" ]]; then
  bridge_port="$(python3 - "$BRIDGE_URL" <<'PY'
import sys
from urllib.parse import urlparse
u = urlparse(sys.argv[1])
print(u.port or (443 if u.scheme == "https" else 80))
PY
)"
  echo "export DRIVER_BRIDGE_LAN_URL=\"$BRIDGE_URL\"" >> "$WORK_DIR/.env.device"
  echo "export DRIVER_BRIDGE_URL=\"http://127.0.0.1:${bridge_port}\"" >> "$WORK_DIR/.env.device"
fi

echo "Driver ready! Source environment with: source $WORK_DIR/.env.device"
