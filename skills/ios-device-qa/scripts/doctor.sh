#!/usr/bin/env bash
set -euo pipefail

# Single-command environment check & warm-cache bootstrapper (replaces 10-15 discovery turns).

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CACHE_ROOT="${IOS_QA_CACHE_DIR:-$HOME/.cache/ios-device-qa}"
TARGET_BUNDLE=""
BUILD_MISSING=0
NO_COMPILE=0

usage() {
  cat <<'EOF'
Usage: doctor.sh [options]

Options:
  --target-bundle <id>  Optional app bundle ID to check/build driver cache for
  --cache-dir <dir>     Cache directory (default: ~/.cache/ios-device-qa)
  --build-missing       If iOS driver cache is missing and --target-bundle is set, run setup_driver.sh
  --no-compile          Do not compile record_iphone binary if missing
  --json                Output JSON summary (default)
  -h, --help            Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --target-bundle) TARGET_BUNDLE="${2:?missing value for --target-bundle}"; shift 2 ;;
    --cache-dir) CACHE_ROOT="${2:?missing value for --cache-dir}"; shift 2 ;;
    --build-missing) BUILD_MISSING=1; shift ;;
    --no-compile) NO_COMPILE=1; shift ;;
    --json) shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

BIN_DIR="$CACHE_ROOT/bin"
DRIVER_DIR="$CACHE_ROOT/driver"
RECORDER_BIN="$BIN_DIR/record_iphone"
EXTRACTOR_BIN="$BIN_DIR/extract_frames"
ENV_FILE="$DRIVER_DIR/.env.device"
OS_NAME="$(uname -s)"

if [[ "$OS_NAME" == "Darwin" && "$NO_COMPILE" -eq 0 && -x "$(command -v swiftc || true)" ]]; then
  mkdir -p "$BIN_DIR"
  if [[ ! -x "$RECORDER_BIN" || "$SCRIPT_DIR/record_iphone.swift" -nt "$RECORDER_BIN" ]]; then
    swiftc -O "$SCRIPT_DIR/record_iphone.swift" -o "$RECORDER_BIN.tmp" >/dev/null 2>&1 && mv -f "$RECORDER_BIN.tmp" "$RECORDER_BIN" || rm -f "$RECORDER_BIN.tmp"
  fi
  if [[ ! -x "$EXTRACTOR_BIN" || "$SCRIPT_DIR/extract_frames.swift" -nt "$EXTRACTOR_BIN" ]]; then
    swiftc -O "$SCRIPT_DIR/extract_frames.swift" -o "$EXTRACTOR_BIN.tmp" >/dev/null 2>&1 && mv -f "$EXTRACTOR_BIN.tmp" "$EXTRACTOR_BIN" || rm -f "$EXTRACTOR_BIN.tmp"
  fi
fi

if [[ "$BUILD_MISSING" -eq 1 && -n "$TARGET_BUNDLE" && "$OS_NAME" == "Darwin" ]]; then
  if [[ ! -f "$ENV_FILE" ]]; then
    IOS_QA_CACHE_DIR="$CACHE_ROOT" bash "$SCRIPT_DIR/setup_driver.sh" --target-bundle "$TARGET_BUNDLE" --work-dir "$DRIVER_DIR" >&2 || true
  fi
fi

python3 - "$OS_NAME" "$CACHE_ROOT" "$RECORDER_BIN" "$EXTRACTOR_BIN" "$ENV_FILE" "$TARGET_BUNDLE" "$SCRIPT_DIR" <<'PY'
import json, os, re, shutil, subprocess, sys
from pathlib import Path

os_name, cache_root, recorder_bin, extractor_bin, env_file, target_bundle, script_dir = sys.argv[1:8]

def has_cmd(name):
    return shutil.which(name) is not None

def has_py(mod):
    try:
        __import__(mod)
        return True
    except Exception:
        return False

devices = []
team_id = ""
capture_devices = []
if os_name == "Darwin" and has_cmd("xcrun"):
    try:
        import tempfile
        with tempfile.NamedTemporaryFile(suffix=".json", delete=False) as tf:
            tmp_path = tf.name
        subprocess.run(["xcrun", "devicectl", "list", "devices", "--json-output", tmp_path], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        data = json.loads(Path(tmp_path).read_text(encoding="utf-8"))
        Path(tmp_path).unlink(missing_ok=True)
        for d in data.get("result", {}).get("devices", []):
            hw = d.get("hardwareProperties", {})
            cp = d.get("connectionProperties", {})
            if hw.get("platform") == "iOS" and cp.get("pairingState") == "paired":
                devices.append({
                    "name": d.get("deviceProperties", {}).get("name", ""),
                    "identifier": d.get("identifier", ""),
                    "udid": hw.get("udid", ""),
                    "model": hw.get("marketingName", ""),
                    "tunnelState": cp.get("tunnelState", ""),
                })
    except Exception:
        pass

    try:
        out = subprocess.check_output(["security", "find-identity", "-v", "-p", "codesigning"], text=True, stderr=subprocess.DEVNULL)
        m = re.search(r"\(([A-Z0-9]{10})\)\"", out)
        if m:
            team_id = m.group(1)
    except Exception:
        pass

    if Path(recorder_bin).is_file() and os.access(recorder_bin, os.X_OK):
        try:
            out = subprocess.check_output([recorder_bin, "--list"], text=True, stderr=subprocess.DEVNULL, timeout=8)
            for line in out.splitlines():
                if "\t" in line:
                    capture_devices.append(line.split("\t")[0])
        except Exception:
            pass

driver_ready = Path(env_file).is_file()
driver_dir = Path(env_file).parent
patched_xctestrun = driver_dir / "ui-derived/Build/Products/patched.xctestrun"
stamp_file = driver_dir / "driver.sha256"
driver_src = Path(script_dir) / "InteractiveDeviceDriverTests.swift"
driver_usb_ready = False
driver_stale = False
if driver_ready:
    try:
        xc_text = patched_xctestrun.read_text(encoding="utf-8", errors="ignore") if patched_xctestrun.is_file() else ""
        driver_usb_ready = "DRIVER_USB_PORT" in xc_text
    except Exception:
        driver_usb_ready = False
    src_newer = False
    try:
        if stamp_file.is_file() and driver_src.is_file():
            src_newer = driver_src.stat().st_mtime > stamp_file.stat().st_mtime
        elif not stamp_file.is_file():
            src_newer = True
    except Exception:
        src_newer = False
    driver_stale = (not driver_usb_ready) or src_newer

usbmuxd_available = Path("/var/run/usbmuxd").exists()
iproxy_available = has_cmd("iproxy")
pymobiledevice3_available = has_py("pymobiledevice3")

def _read_live_daemon_state(state_path: Path):
    info = {"running": False, "url": None, "pid": None}
    if state_path.is_file():
        try:
            ds = json.loads(state_path.read_text(encoding="utf-8"))
            durl = str(ds.get("url") or "").strip().rstrip("/")
            dpid = ds.get("pid")
            alive = False
            if isinstance(dpid, int) and dpid > 0:
                try:
                    os.kill(dpid, 0)
                    alive = True
                except OSError:
                    alive = False
            info = {"running": alive, "url": durl or None, "pid": dpid if alive else None}
        except Exception:
            pass
    return info

capture_daemon_info = _read_live_daemon_state(Path(cache_root) / "capture_daemon.json")
driver_bridge_info = _read_live_daemon_state(Path(cache_root) / "bridge.json")

report = {
    "os": os_name,
    "cache_dir": cache_root,
    "tools": {
        "python3": True,
        "pyyaml": has_py("yaml"),
        "pillow": has_py("PIL"),
        "pymobiledevice3": pymobiledevice3_available,
        "iproxy": iproxy_available,
        "usbmuxd": usbmuxd_available,
        "usb_forwarding_ready": usbmuxd_available or iproxy_available or pymobiledevice3_available,
        "node": has_cmd("node"),
        "swiftc": has_cmd("swiftc"),
        "xcrun": has_cmd("xcrun"),
        "adb": has_cmd("adb"),
    },
    "ios": {
        "team_id_detected": bool(team_id),
        "paired_devices": devices,
        "capture_devices": capture_devices,
        "recorder_bin": recorder_bin if Path(recorder_bin).is_file() else None,
        "extractor_bin": extractor_bin if Path(extractor_bin).is_file() else None,
        "capture_daemon": capture_daemon_info,
        "driver_bridge": driver_bridge_info,
        "env_file": env_file if driver_ready else None,
        "driver_cached": driver_ready,
        "driver_usb_ready": driver_usb_ready,
        "driver_stale": driver_stale,
    },
    "target_bundle": target_bundle or None,
}
print(json.dumps(report, indent=2, ensure_ascii=False))
PY
