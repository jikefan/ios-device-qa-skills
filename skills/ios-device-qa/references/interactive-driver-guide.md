# Interactive Device Driver Setup Guide (iOS & Android, v1.1)

This guide covers zero-`xcodegen` driver bootstrapping, the low-latency HTTP long-poll bridge (`driver_bridge.mjs`), `record_iphone --snapshot`, and Android `adb` parity.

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

## 2. Dual-Transport Control Channel (`driver_bridge.mjs` vs File Poll)

When recording USB 60fps video concurrently, frequent `xcrun devicectl device copy` calls can compete for CoreDevice transport and trigger `Mercury.error` disconnects. Start the zero-dependency HTTP bridge once:

```bash
node skills/ios-device-qa/scripts/driver_bridge.mjs \
  --port 4189 --state-file ~/.cache/ios-device-qa/bridge.json --print-token-json
```

Pass `--bridge-url http://<LAN_IP>:4189 --bridge-token <tok>` to `setup_driver.sh`. It bakes the LAN URL into `patched.xctestrun` for the iPhone (supported via `NSAllowsLocalNetworking` in both embedded `Info.plist` files) and splits `.env.device` into `DRIVER_BRIDGE_LAN_URL` (phone) and `DRIVER_BRIDGE_URL=http://127.0.0.1:4189` (Mac `act.sh`). `act.sh` also auto-normalizes non-loopback `--bridge` hosts to `127.0.0.1` unless `--bridge-remote` is passed.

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

## 4. Instant Probe (`--snapshot --grid`) & Single-Turn Pipeline

- **Probe**: `screen.py --out ./probes/p1 --grid` automatically prefers `record_iphone --snapshot` (~0.8s, zero `pymobiledevice3` venv needed), falling back to DVT if unavailable.
- **Record + montage + analyze in one call**:
  ```bash
  bash skills/ios-device-qa/scripts/record_and_inspect.sh \
    --id case01 --title "Case 01" --seconds 35 --post-wait 1.5 --out-dir ./qa-out \
    -- "tapn 0.50 0.50" "wait 0.35" "dragn 0.96 0.78 0.96 0.22 1800"
  ```
- **First-frame countdown fix**: `record_iphone` now waits for the first captured video frame before starting the `--seconds` countdown, preventing 0-frame failures on short captures.
