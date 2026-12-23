# Interactive Device Driver Setup Guide

This guide explains how to wire up [InteractiveDeviceDriverTests.swift](../scripts/InteractiveDeviceDriverTests.swift) once and reuse it across every batch QA session.

## 1. Prerequisites

- macOS with Xcode & `xcrun devicectl` paired to your test iPhone.
- Python 3.10+ with `Pillow` (and optionally `pymobiledevice3` in a dedicated `.venv` for instant DVT thumbnails via [screen.py](../scripts/screen.py)).
- A tiny throwaway Xcode UI Testing target (e.g., `MyDriver.xcodeproj` with scheme `MyDriverUITests`) whose runner bundle ID you know (e.g., `com.example.MyDriverUITests.xctrunner`).

> Tip: Keep the UI test target separate from your main app target so it compiles in seconds and never triggers app rebuilds when you tweak QA flows.

## 2. One-Time Build & `.xctestrun` Patch

Copy [InteractiveDeviceDriverTests.swift](../scripts/InteractiveDeviceDriverTests.swift) into your `UITests/` directory, then build once:

```bash
xcodebuild build-for-testing \
  -project MyDriver.xcodeproj \
  -scheme MyDriverUITests \
  -destination "id=<UDID>" \
  -derivedDataPath ./ui-derived \
  -allowProvisioningUpdates
```

Patch the generated `.xctestrun` so screenshots/attachments are preserved and your target bundle ID is passed at runtime:

```bash
python3 skills/ios-device-qa/scripts/patch_xctestrun.py \
  --input ui-derived/Build/Products/MyDriverUITests_*.xctestrun \
  --output ui-derived/Build/Products/patched.xctestrun \
  --env TARGET_BUNDLE_ID=com.example.app \
  --env DRIVER_REF_WIDTH=390 \
  --env DRIVER_REF_HEIGHT=844
```

Both XCTestRun v1 (top-level target dictionaries) and v2 (`TestConfigurations[*].TestTargets[*]`) are supported automatically.

## 3. Command Protocol

Each push via [act.sh](../scripts/act.sh) writes a file to `Documents/<DRIVER_CMD_FILE>` inside the runner sandbox:
- Line 1: unique monotonic nanosecond nonce (`python3 -c 'import time; print(time.time_ns())'`)
- Lines 2+: one command per line

| Command | Arguments | Behavior |
| :--- | :--- | :--- |
| `bundle` | `<bundle_id>` | Switch target `XCUIApplication` at runtime |
| `activate` | — | Launch or bring target app to foreground |
| `terminate` | — | Kill target app (for cold-start tests) |
| `tap` | `<x> <y>` | Tap using reference point coordinates (`DRIVER_REF_WIDTH x DRIVER_REF_HEIGHT`) |
| `tapn` | `<nx> <ny>` | Tap using normalized coordinates (`0.0–1.0`) |
| `press` / `pressn` | `<x> <y> <sec>` | Long press in points or normalized coordinates |
| `drag` / `dragn` | `<x1> <y1> <x2> <y2> <vel>` | Drag gesture with velocity (points/sec) |
| `wait` | `<sec>` | Sleep up to 120s (supports long camera/background stay tests) |
| `shot` | `<name>` | Attach `XCUIScreen.main.screenshot()` (`keepAlways`) |
| `stop` | — | Exit loop cleanly and finalize `.xcresult` |

Example:

```bash
./skills/ios-device-qa/scripts/act.sh \
  --device "<COREDEVICE_ID>" \
  --runner "com.example.MyDriverUITests.xctrunner" \
  "tapn 0.50 0.50" "wait 0.4" "drag 195 620 195 260 1200" "wait 0.8" "shot scrolled"
```

## 4. Choosing Capture Modes

| Mode | Tool | Best For | Output |
| :--- | :--- | :--- | :--- |
| **Explore / find coordinates** | [screen.py](../scripts/screen.py) | Fast 1–2s UI probing | Full `.png` + compact `-small.jpg` (~40KB) |
| **USB 60fps video proof** | [record_iphone.swift](../scripts/record_iphone.swift) | Animations, loading states, multi-step E2E acceptance | H.264 `.mp4` (`SIGINT` finalizes cleanly) |
| **Wireless / no-USB fallback** | [run_record.sh](../scripts/run_record.sh) + `shot` | Quick verification screenshots without USB capture | `.xcresult` + exported attachments |

## 5. Troubleshooting

- **`DEVICE_QA_NOT_FOREGROUND`**: The screen locked, a system permission sheet took focus, or another app came to front. Send `activate` and unlock the device.
- **Dimmed / auto-sleeping screens ignore the first tap**: Prefix taps on idle screens with `"tapn 0.50 0.50" "wait 0.35"`.
- **WKWebView stalls or `CoreDevice Mercury 1001`**: Avoid adding `app.snapshot()` or `descendants()` back into the driver. Coordinate-only commands keep WKWebView interactions instant and reliable.
- **`record_iphone` cannot find the device**: Run `./record_iphone --list` after plugging in USB and unlocking/trusting the Mac; pass `--device-id <uniqueID>` or `--name <substr>`.
- **Large burst screenshots**: When using `screen.py --seconds N`, stitch the folder into a compact grid with `build_montage.py --frames-dir <dir> out.jpg`.
