# Interactive Device Driver Setup Guide (iOS & Android, v1.3)

This guide covers zero-`xcodegen` driver bootstrapping, the hot-stream CoreMediaIO capture daemon (`capture_daemon.sh`) with compact 720p FastStart MP4s and GPU-scaled snapshots, pre-compiled hardware-scaled frame extraction (`extract_frames.swift`), USB-first `usbmuxd` control forwarding with automatic Wi-Fi fallback (`driver_bridge.mjs`), and Android `adb` parity.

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

## 4. Hot-Stream Capture Daemon (`capture_daemon.sh`), FastStart MP4 & Parallel Extraction

- **Start once per session**: `bash skills/ios-device-qa/scripts/capture_daemon.sh start` keeps CoreMediaIO warm in memory on `127.0.0.1:4191` (`/health`, `/snapshot?max_height=640`, `/record/start`, `/record/stop`, `/shutdown`; auto-exits after 30 min idle). The daemon is only used when already running (no silent auto-spawn).
- **GPU-scaled probe**: `screen.py --out ./probes/p1 --grid` automatically passes `?max_height=640` to the running daemon (pass `--full-res` for native resolution), falling back to one-shot `record_iphone --snapshot` and then DVT.
- **Compact 720p FastStart MP4**: Both `capture_daemon.sh` and one-shot `record_iphone` default to `--max-height 1280` (e.g. `592×1280`) at `1.5 Mbps` with `shouldOptimizeForNetworkUse = true` (`moov` atom at file head for instant browser/Feishu playback and ~65% smaller uploads). Pass `--hd` to record native resolution at `3.5 Mbps`.
- **Pre-compiled hardware-scaled extraction (parallel)**: `build_montage.py` and `analyze_video.py` share the cached `extract_frames` binary (built from `extract_frames.swift` using `AVAssetImageGenerator.maximumSize` + JPEG output), and `record_and_inspect.sh` / `run_scenario.py` run both concurrently:
  ```bash
  bash skills/ios-device-qa/scripts/record_and_inspect.sh \
    --id case01 --title "Case 01" --seconds 35 --post-wait 1.5 --out-dir ./qa-out \
    -- "tapn 0.50 0.50" "wait 0.35" "dragn 0.96 0.78 0.96 0.22 1800"
  ```
- **Shutdown cleanly**: `bash skills/ios-device-qa/scripts/capture_daemon.sh stop`.
