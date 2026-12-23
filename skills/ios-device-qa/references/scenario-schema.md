# YAML Scenario Schema & Regression Runner

[run_scenario.py](../scripts/run_scenario.py) executes repeatable real-device acceptance flows on both **iOS** and **Android**, automatically capturing videos, timelines, smart contact sheets, performance metrics, and structured JSON results consumed by [pack_report.py](../scripts/pack_report.py).

## Example Scenario

```yaml
name: "Save Photo Loading & Latency"
issue_id: "QA-036"
platform: ios            # ios | android
out_dir: ./qa-out

record:
  enabled: true
  mode: usb              # usb (iOS CoreMediaIO) | adb (Android screenrecord)
  seconds: 45
  device_name: MyPhone   # optional substring match for record_iphone
  recorder_bin: ./record_iphone

steps:
  - probe: before_save
    grid: true
  - act:
      - "tapn 0.50 0.50"
      - "wait 0.4"
      - "tapn 0.72 0.86"
    wait: true           # wait for runner JSON ack on iOS
  - chaos:
      url: http://127.0.0.1:4173
      endpoint: /__qa/throttle
      payload:
        delayMs: 600
        pathPrefix: /api/upload
  - sleep: 4.0
  - act:
      - "home"
      - "wait 1.5"
      - "activate"

montage:
  enabled: true
  mode: smart            # smart | fixed
  step: 0.25
  max_frames: 12
  cols: 4

analyze:
  enabled: true
  max_first_paint_ms: 400
  max_settle_ms: 3000
  max_motion_bursts: 2
```

## Field Reference

- **`name` / `issue_id`** *(required strings)*: Human-readable title and tracker key (sanitized for artifact filenames).
- **`platform`**: `ios` (default) or `android`.
- **`record`**: Controls video recording lifecycle. When omitted, defaults to `usb` on iOS and `adb` on Android.
- **`steps`**: Ordered list of actions. Each step contains one of:
  - `act`: List of commands passed to [act.sh](../scripts/act.sh) with `--timeline` enabled automatically. Set `wait: true` on iOS to enforce synchronous ack receipts.
  - `probe`: Captures a quick thumbnail via [screen.py](../scripts/screen.py); set `grid: true` for coordinate ruler overlay.
  - `chaos`: Sends a `POST` JSON request to a loopback [qa_proxy.mjs](../scripts/qa_proxy.mjs) endpoint (`/__qa/throttle`, `/__qa/fault`, `/__qa/drop-ws`, `/__qa/reset`).
  - `sleep`: Pauses execution for `N` seconds.
- **`montage`**: Options forwarded to [build_montage.py](../scripts/build_montage.py).
- **`analyze`**: Optional objective pass/fail thresholds checked against [analyze_video.py](../scripts/analyze_video.py). Even when numeric assertions pass, final status is `NEEDS_VISUAL_REVIEW` so an agent or human always verifies the contact sheet before declaring `PASS`.

## Running & Reporting

```bash
# Validate schema and emit plan JSON without touching a device
python3 skills/ios-device-qa/scripts/run_scenario.py scenario.yaml --dry-run

# Run on live hardware
python3 skills/ios-device-qa/scripts/run_scenario.py scenario.yaml --out-dir ./qa-out

# Aggregate all *_result.json files into one Markdown report
python3 skills/ios-device-qa/scripts/pack_report.py \
  --results-dir ./qa-out/results \
  --title "Batch Acceptance Report" \
  --build "1.2.3" --commit "abc1234" --device "iPhone 15" \
  --out ./qa-out/REPORT.md
```
