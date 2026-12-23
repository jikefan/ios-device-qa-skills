# Interactive Device Driver Setup Guide (iOS & Android)

This guide explains how to bootstrap [InteractiveDeviceDriverTests.swift](../scripts/InteractiveDeviceDriverTests.swift) once and reuse it across every batch QA session, plus how to switch seamlessly to Android via `adb`.

## 1. Zero-Config iOS Setup (`setup_driver.sh`)

Prerequisites on macOS: Xcode (`xcrun devicectl`), a paired unlocked iPhone, and `xcodegen` (`brew install xcodegen`).

```bash
bash skills/ios-device-qa/scripts/setup_driver.sh \
  --target-bundle com.example.app \
  --work-dir ./qa-driver

source ./qa-driver/.env.device
```

What `setup_driver.sh` automates:
1. Auto-detects your Apple Development Team ID via `security find-identity` (or pass `--team-id`).
2. Auto-detects a paired iOS device via `xcrun devicectl list devices --json-output` (or pass `--udid` / `--device-id`).
3. Materializes the minimal `driver-template/` + `InteractiveDeviceDriverTests.swift`.
4. Runs `xcodegen generate` and one-time `xcodebuild build-for-testing`.
5. Patches the generated `.xctestrun` (v1 or v2) via [patch_xctestrun.py](../scripts/patch_xctestrun.py) to force `keepAlways` attachments and inject `TARGET_BUNDLE_ID`.
6. Writes `<work-dir>/.env.device` ready to `source`.

Use `--dry-run` to preview the exact plan without running Xcode.

## 2. Command Protocol & Sync Ack Receipts

Each push via [act.sh](../scripts/act.sh) writes a file to `Documents/<DRIVER_CMD_FILE>` inside the runner sandbox:
- Line 1: unique monotonic nanosecond nonce
- Lines 2+: one command per line

After every batch, the driver writes a JSON receipt to `Documents/<DRIVER_ACK_FILE>` containing `nonce`, `status`, `started_ms`, `finished_ms`, `duration_ms`, `bundle`, `foreground`, `screen` (`[w, h]`), and `commands`.

| Command | Arguments | Behavior (iOS / Android) |
| :--- | :--- | :--- |
| `bundle` | `<bundle_id>` | Switch target app at runtime |
| `activate` | `[pkg]` | Bring target app to foreground (`monkey` on Android) |
| `terminate` | `[pkg]` | Kill target app (`am force-stop` on Android) |
| `tap` / `tapn` | `<x> <y>` | Tap in reference points or normalized `[0..1]` |
| `press` / `pressn` | `<x> <y> <sec>` | Long press in points or normalized `[0..1]` |
| `drag` / `dragn` | `<x1> <y1> <x2> <y2> <vel>` | Drag gesture with velocity |
| `type` | `<text...>` | Type text into focused field (`input text` on Android) |
| `home` | — | Send app to background (`input keyevent 3` on Android) |
| `openurl` | `<url>` | Open URL / deep link (`iOS 16.4+` / `am start` on Android) |
| `info` | — | Report active window dimensions & foreground status (`wm size` on Android) |
| `wait` | `<sec>` | Sleep up to 120s (supports long camera/background-stay tests) |
| `shot` | `<name>` | Attach screenshot (`keepAlways`, iOS) |
| `stop` | — | Exit persistent loop cleanly & finalize `.xcresult` |

Example with sync ack + timeline logging:

```bash
bash skills/ios-device-qa/scripts/act.sh --wait --timeline ./timelines/demo.jsonl \
  "tapn 0.50 0.50" "wait 0.4" "type hello world" "home" "wait 1.0" "activate"
```

## 3. Coordinate-Grid Probing (`screen.py --grid`)

```bash
# iOS (DVT instant thumbnail with 0.1..0.9 ruler grid)
.venv/bin/python skills/ios-device-qa/scripts/screen.py --out ./probes/step1 --grid

# Android (adb exec-out screencap)
python3 skills/ios-device-qa/scripts/screen.py --platform android --out ./probes/step1 --grid
```

## 4. Capture Modes

| Mode | Tool | Best For |
| :--- | :--- | :--- |
| **Explore / align coords** | [screen.py](../scripts/screen.py) `--grid` | 1–2s UI probing with ~40–60KB JPEG ruler thumbnails |
| **iOS USB 60fps video** | [record_iphone.swift](../scripts/record_iphone.swift) | Animations, loading states, E2E acceptance MP4 (`SIGINT` safe finalize) |
| **Android video** | [record_android.sh](../scripts/record_android.sh) | `adb screenrecord` MP4 capture with automatic pull & cleanup |
| **iOS wireless fallback** | [run_record.sh](../scripts/run_record.sh) + `shot` | Export `.xcresult` screenshot attachments without USB |

## 5. LAN Reverse-Proxy & Chaos Injection (`qa_proxy.mjs`)

For Hybrid / WKWebView apps, serve your newly built frontend bundle over LAN while proxying API/WS traffic to a non-prod staging backend:

```bash
node skills/ios-device-qa/scripts/qa_proxy.mjs \
  --upstream https://staging.example.com --dist ./web/dist --port 4173
```

Loopback-only (`127.0.0.1`) chaos endpoints (never logs `Authorization` / `Cookie` headers):
- `GET /__qa/status`
- `POST /__qa/throttle` (`{"delayMs": 800, "pathPrefix": "/api/"}`)
- `POST /__qa/fault` (`{"status": 502, "pathPrefix": "/api/save", "count": 1}`)
- `POST /__qa/drop-ws`
- `POST /__qa/reset`

## 6. Troubleshooting

- **`DEVICE_QA_NOT_FOREGROUND`**: Device locked or system dialog took focus; send `activate` after unlocking.
- **Dimmed screens ignore the first tap**: Prefix taps on idle screens with `"tapn 0.50 0.50" "wait 0.35"`.
- **WKWebView stalls / `CoreDevice Mercury 1001`**: Never re-introduce `app.snapshot()` or `descendants()` into the driver loop.
- **Recording not found**: Run `./record_iphone --list` after plugging in USB and trusting the Mac.
