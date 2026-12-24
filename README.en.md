# iOS Device QA Skills

[![Validate plugin package](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml/badge.svg)](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A **high-speed real iOS & Android device QA engine (v1.1.0)** for AI coding agents — featuring a zero-`xcodegen` embedded driver with persistent cache, low-latency HTTP long-poll control bridge, instant USB `--snapshot --grid` probing, single-turn `record_and_inspect` pipeline, smart keyframe sheets, video responsiveness metrics, LAN chaos proxy, YAML scenarios, and Markdown reports.

[中文](README.md)

## v1.1.0 Feature Matrix

| Area | Capability | Tool | Impact |
| :--- | :--- | :--- | :--- |
| **Fast bootstrap** | One-command doctor & cache | [doctor.sh](skills/ios-device-qa/scripts/doctor.sh) | Discovers devices/signing/tools & pre-compiles recorder in 1 call |
| **Zero `xcodegen`** | Embedded `.xcodeproj` + SHA cache | [setup_driver.sh](skills/ios-device-qa/scripts/setup_driver.sh) + [DeviceQADriver.xcodeproj](skills/ios-device-qa/scripts/driver-template/DeviceQADriver.xcodeproj/project.pbxproj) | Zero external generators; cached under `~/.cache/ios-device-qa/` |
| **Stable transport** | HTTP long-poll bridge + watchdog | [driver_bridge.mjs](skills/ios-device-qa/scripts/driver_bridge.mjs) + [InteractiveDeviceDriverTests.swift](skills/ios-device-qa/scripts/InteractiveDeviceDriverTests.swift) + [run_record.sh](skills/ios-device-qa/scripts/run_record.sh) `--auto-restart` | Eliminates `devicectl copy` contention & `Mercury.error` disconnects (<100ms ack) |
| **Instant probe** | `--snapshot` + `--grid` fallback | [record_iphone.swift](skills/ios-device-qa/scripts/record_iphone.swift) + [screen.py](skills/ios-device-qa/scripts/screen.py) | ~0.8s ruler thumbnails with zero `pymobiledevice3` dep; first-frame countdown fix |
| **Single-turn QA** | Record → montage → analyze | [record_and_inspect.sh](skills/ios-device-qa/scripts/record_and_inspect.sh) | Cuts 2 LLM round-trips per video clip |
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
node --check skills/ios-device-qa/scripts/qa_proxy.mjs skills/ios-device-qa/scripts/driver_bridge.mjs
python3 -m unittest discover -s tests -v
```

## License

[MIT](LICENSE)
