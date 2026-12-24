# Interactive Device Driver Setup Guide (iOS & Android, v1.2)

This guide covers zero-`xcodegen` driver bootstrapping, the hot-stream CoreMediaIO capture daemon (`capture_daemon.sh`), USB-first `usbmuxd` control forwarding with automatic Wi-Fi fallback (`driver_bridge.mjs`), and Android `adb` parity.

## 1. Zero-`xcodegen` iOS Setup & Persistent Cache (`setup_driver.sh`)

No `xcodegen` needed — `driver-template/DeviceQADriver.xcodeproj` is bundled directly. Builds and compiled `record_iphone` are cached under `~/.cache/ios-device-qa/` and reused instantly across sessions.

```bash
# 1) One-command environment discovery & recorder pre-compile
bash skills/ios-device-qa/scripts/doctor.sh --target-bundle com.example.app --json

# 2) Build once into ~/.cache/ios-device-qa/driver (skips rebuild when fingerprint matches)
bash skills/ios-device-qa/scripts/setup_driver.sh --target-bundle com.example.app
source ~/.cache/ios-device-qa/driver/.env.device
```

Use `--force` to rebuild explicitly, or `--dry-run` to preview without calling Xcode.

## 2. Tri-Transport Control Channel (USB-First `usbmuxd` → Wi-Fi Long-Poll → File Poll)

When recording USB 60fps video concurrently, frequent `xcrun devicectl device copy` calls can compete for CoreDevice transport and trigger `Mercury.error` disconnects. `driver_bridge.mjs` now defaults to **`--transport auto`**:

1. **Direct USB forwarding (preferred)**: Zero-dependency `usbmux.mjs` talks directly to `/var/run/usbmuxd` on macOS (or `127.0.0.1:<port>` if `--usb-local-port` is set for `iproxy` / `pymobiledevice3 usbmux forward`), reaching the driver's on-device loopback HTTP server (`127.0.0.1:18766`). Works even on isolated corporate/guest Wi-Fi with zero packet loss.
2. **Wi-Fi HTTP long-poll (automatic fallback)**: If USB forwarding is unavailable, `POST /cmd` seamlessly queues into the existing Wi-Fi long-poll channel.
3. **File-poll fallback**: When `DRIVER_BRIDGE_URL` is omitted and USB is unused, `Documents/device_qa_cmd` remains supported.

Start the bridge once:

```bash
node skills/ios-device-qa/scripts/driver_bridge.mjs \
  --port 4189 --transport auto --state-file ~/.cache/ios-device-qa/bridge.json --print-token-json
```

Pass `--bridge-url http://<LAN_IP>:4189 --bridge-token <tok>` to `setup_driver.sh` (it always bakes `DRIVER_USB_PORT=18766` as well, configurable via `--usb-port`). It splits `.env.device` into `DRIVER_BRIDGE_LAN_URL` (phone Wi-Fi fallback) and `DRIVER_BRIDGE_URL=http://127.0.0.1:4189` (Mac `act.sh` use), supported by `NSAllowsLocalNetworking` in both embedded `Info.plist` files. Check active transport anytime via `GET http://127.0.0.1:4189/status` (`"transport": "usb" | "wifi" | "none"`).

Start the persistent runner with auto-restart enabled:

```bash
bash skills/ios-device-qa/scripts/run_record.sh \
  --run-id sweep1 --udid "$UDID" --xctestrun "$XCTESTRUN" --test-id "$TEST_ID" \
  --out-dir ./qa-runs --auto-restart --max-restarts 5 &
```

When `DRIVER_BRIDGE_URL` is omitted, the runner seamlessly falls back to `Documents/device_qa_cmd` polling.

## 3. Command Protocol

| Command | Arguments | Behavior (iOS / Android) |
| :--- | :--- | :--- |
| `bundle` | `<bundle_id>` | Switch target app at runtime |
| `activate` / `terminate` | `[pkg]` | Bring to foreground or kill target app |
| `tap` / `tapn` | `<x> <y>` | Tap in reference points or normalized `[0..1]` |
| `press` / `pressn` | `<x> <y> <sec>` | Long press |
| `drag` / `dragn` | `<x1> <y1> <x2> <y2> <vel>` | Drag gesture (use `nx=0.96` right gutter to avoid center widgets & left swipe-back) |
| `type` | `<text...>` | Type text into focused field |
| `home` | — | Send app to background |
| `openurl` | `<url>` | Open URL / deep link (`iOS 16.4+` / `am start` on Android) |
| `info` | — | Report active window dimensions & foreground status |
| `wait` | `<sec>` | Sleep up to 120s |
| `shot` | `<name>` | Attach screenshot (`keepAlways`, iOS) |
| `stop` | — | Exit loop cleanly & finalize `.xcresult` |

## 4. Hot-Stream Capture Daemon (`capture_daemon.sh`) & Single-Turn Pipeline

- **Start once per session**: `bash skills/ios-device-qa/scripts/capture_daemon.sh start` keeps CoreMediaIO warm in memory on `127.0.0.1:4191` (`/health`, `/snapshot`, `/record/start`, `/record/stop`, `/shutdown`; auto-exits after 30 min idle).
- **Sub-80ms Probe**: `screen.py --out ./probes/p1 --grid` automatically hits the running daemon first (<80ms, no USB cold start), falling back to one-shot `record_iphone --snapshot` (~0.8s) and then DVT.
- **0ms cold-start recording**: `record_and_inspect.sh` and `run_scenario.py` automatically use `/record/start` + `/record/stop` when the daemon is live, falling back seamlessly to one-shot `record_iphone`:
  ```bash
  bash skills/ios-device-qa/scripts/record_and_inspect.sh \
    --id case01 --title "Case 01" --seconds 35 --post-wait 1.5 --out-dir ./qa-out \
    -- "tapn 0.50 0.50" "wait 0.35" "dragn 0.96 0.78 0.96 0.22 1800"
  ```
- **Shutdown cleanly**: `bash skills/ios-device-qa/scripts/capture_daemon.sh stop`.
- **First-frame guarantee**: Daemon recordings immediately seed `t=0.0` from the cached hot frame; one-shot `record_iphone` waits for the first captured video frame before starting the `--seconds` countdown.
