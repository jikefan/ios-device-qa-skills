# iOS Device QA Skills

[![Validate plugin package](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml/badge.svg)](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A **high-speed real iOS & Android device QA engine (v1.3.0)** for AI coding agents — featuring a zero-`xcodegen` embedded driver with persistent cache, native `usbmuxd` USB-first control bridge with automatic Wi-Fi fallback, hot-stream CoreMediaIO capture daemon (GPU-scaled snapshots, compact 720p FastStart MP4), pre-compiled hardware-scaled frame extraction, parallel post-processing, smart keyframe sheets, video responsiveness metrics, LAN chaos proxy, YAML scenarios, and Markdown reports.

[中文](README.md)

## v1.3.0 Feature Matrix

| Area | Capability | Tool | Impact |
| :--- | :--- | :--- | :--- |
| **Fast bootstrap** | One-command doctor & cache | [doctor.sh](skills/ios-device-qa/scripts/doctor.sh) | Discovers devices/signing/USB forwarding/daemon & caches `record_iphone` + `extract_frames` |
| **Zero `xcodegen`** | Embedded `.xcodeproj` + SHA cache | [setup_driver.sh](skills/ios-device-qa/scripts/setup_driver.sh) + [DeviceQADriver.xcodeproj](skills/ios-device-qa/scripts/driver-template/DeviceQADriver.xcodeproj/project.pbxproj) | Zero external generators; bakes `DRIVER_USB_PORT=18766` by default |
| **USB-first transport** | Native `usbmuxd` + Wi-Fi fallback | [usbmux.mjs](skills/ios-device-qa/scripts/usbmux.mjs) + [driver_bridge.mjs](skills/ios-device-qa/scripts/driver_bridge.mjs) + [InteractiveDeviceDriverTests.swift](skills/ios-device-qa/scripts/InteractiveDeviceDriverTests.swift) | Zero-dep USB forwarding bypasses isolated Wi-Fi; falls back automatically |
| **Hot daemon + FastStart** | GPU-scaled probe & 720p MP4 | [capture_daemon.sh](skills/ios-device-qa/scripts/capture_daemon.sh) + [record_iphone.swift](skills/ios-device-qa/scripts/record_iphone.swift) + [screen.py](skills/ios-device-qa/scripts/screen.py) | `/snapshot?max_height=640` GPU scale; default `1280px / 1.5Mbps` FastStart (`--hd` for native) |
| **Parallel post-processing** | Cached hardware-scaled extractor | [extract_frames.swift](skills/ios-device-qa/scripts/extract_frames.swift) + [record_and_inspect.sh](skills/ios-device-qa/scripts/record_and_inspect.sh) | `AVAssetImageGenerator.maximumSize` JPEG extraction + concurrent montage & metrics |
| **Evidence & perf** | Smart idle-collapse + metrics | [build_montage.py](skills/ios-device-qa/scripts/build_montage.py) + [analyze_video.py](skills/ios-device-qa/scripts/analyze_video.py) | `idle +Xs`, action badges, `first_paint_ms`, `settle_ms`, `replay_suspected` |
| **Chaos proxy** | LAN overlay + fault injection | [qa_proxy.mjs](skills/ios-device-qa/scripts/qa_proxy.mjs) | Zero-dep, secret-safe logs, loopback `/__qa/throttle`, `/fault`, `/drop-ws` |
| **Regression** | YAML scenarios + report + Android | [run_scenario.py](skills/ios-device-qa/scripts/run_scenario.py) + [pack_report.py](skills/ios-device-qa/scripts/pack_report.py) + [record_android.sh](skills/ios-device-qa/scripts/record_android.sh) | Unified `--platform ios|android` & PR-ready Markdown reports |

Docs: [SKILL.md](skills/ios-device-qa/SKILL.md) | [interactive-driver-guide.md](skills/ios-device-qa/references/interactive-driver-guide.md) | [batch-qa-playbook.md](skills/ios-device-qa/references/batch-qa-playbook.md) | [scenario-schema.md](skills/ios-device-qa/references/scenario-schema.md)

## Installation

```bash
codex plugin marketplace add jikefan/ios-device-qa-skills
codex plugin add ios-device-qa@jikefan-ios-device-qa-skills
```

Or copy `skills/ios-device-qa/` into `.agents/skills/` or `.claude/skills/`.

## Local Validation

```bash
python3 scripts/sync_manifests.py --check
python3 scripts/validate.py
bash -n skills/ios-device-qa/scripts/*.sh
node --check skills/ios-device-qa/scripts/qa_proxy.mjs skills/ios-device-qa/scripts/driver_bridge.mjs skills/ios-device-qa/scripts/usbmux.mjs
python3 -m unittest discover -s tests -v
```

## License

[MIT](LICENSE)
