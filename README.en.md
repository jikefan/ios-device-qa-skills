# iOS Device QA Skills

[![Validate plugin package](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml/badge.svg)](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A **high-speed real iOS & Android device QA engine (v1.0.0)** for AI coding agents — combining a persistent XCUITest/`adb` remote with sync acks, coordinate-grid thumbnail probing, zero-config driver scaffolding, smart idle-collapsing keyframe sheets with action watermarks, video responsiveness metrics, a zero-dependency LAN chaos proxy, declarative YAML regression scenarios, and automated Markdown reports.

[中文](README.md)

## Full Feature Matrix (v1.0.0)

| Tier | Capability | Tool | Impact |
| :--- | :--- | :--- | :--- |
| **Tier 1** | Coordinate-grid probe thumbnails | [screen.py](skills/ios-device-qa/scripts/screen.py) `--grid` | Semi-transparent `0.1–0.9` & point ruler eliminates blind coordinate retries |
| **Tier 1** | Enhanced persistent remote + sync ack | [InteractiveDeviceDriverTests.swift](skills/ios-device-qa/scripts/InteractiveDeviceDriverTests.swift) + [act.sh](skills/ios-device-qa/scripts/act.sh) `--wait --timeline` | Adds `type`/`home`/`openurl`/`info`, JSON ack receipts, and `timeline.jsonl` |
| **Tier 1** | Zero-config driver scaffolding | [setup_driver.sh](skills/ios-device-qa/scripts/setup_driver.sh) + [driver-template](skills/ios-device-qa/scripts/driver-template/project.yml) | Auto-detects device & signing team; builds and emits `.env.device` in one command |
| **Tier 2** | Smart keyframes + action watermarks | [build_montage.py](skills/ios-device-qa/scripts/build_montage.py) `--mode smart --timeline` | Collapses static idle spans (`idle +Xs`), preserves transitions, stamps actions |
| **Tier 2** | Video responsiveness analyzer | [analyze_video.py](skills/ios-device-qa/scripts/analyze_video.py) | Quantifies `first_paint_ms`, `settle_ms`, `max_jank_ms`, `motion_bursts`, replay risk |
| **Tier 2** | Zero-dep LAN reverse-proxy & chaos | [qa_proxy.mjs](skills/ios-device-qa/scripts/qa_proxy.mjs) | Live WebView overlay + secret-safe logs + loopback `/__qa/throttle`, `/fault`, `/drop-ws` |
| **Tier 3** | Declarative YAML scenario runner | [run_scenario.py](skills/ios-device-qa/scripts/run_scenario.py) | Turns verified sweeps into repeatable regressions with `--dry-run` & assertions |
| **Tier 3** | Markdown evidence report builder | [pack_report.py](skills/ios-device-qa/scripts/pack_report.py) | Aggregates build/commit/device/metrics/links into PR-ready Markdown |
| **Tier 3** | Unified iOS + Android interface | [act.sh](skills/ios-device-qa/scripts/act.sh) / [screen.py](skills/ios-device-qa/scripts/screen.py) / [record_android.sh](skills/ios-device-qa/scripts/record_android.sh) | Same CLI & YAML scenarios across `--platform ios|android` |

Supporting tools & docs:
- [record_iphone.swift](skills/ios-device-qa/scripts/record_iphone.swift): macOS CoreMediaIO 60fps USB H.264 recorder (`--list`, clean `SIGINT` finalize, zero `ffmpeg`)
- [patch_xctestrun.py](skills/ios-device-qa/scripts/patch_xctestrun.py) & [run_record.sh](skills/ios-device-qa/scripts/run_record.sh): XCTestRun v1/v2 patching & `.xcresult` attachment export
- [SKILL.md](skills/ios-device-qa/SKILL.md) | [interactive-driver-guide.md](skills/ios-device-qa/references/interactive-driver-guide.md) | [batch-qa-playbook.md](skills/ios-device-qa/references/batch-qa-playbook.md) | [scenario-schema.md](skills/ios-device-qa/references/scenario-schema.md)

## Installation

```bash
codex plugin marketplace add jikefan/ios-device-qa-skills
codex plugin add ios-device-qa@jikefan-ios-device-qa-skills
```

Or copy `skills/ios-device-qa/` into `.agents/skills/` or `.claude/skills/`.

## Prerequisites

- **iOS live control & USB capture (macOS)**: Xcode (`xcrun devicectl`), `xcodegen` (for `setup_driver.sh`), paired unlocked iPhone; optional `pymobiledevice3` for instant DVT thumbnails.
- **Android control & capture**: `adb`.
- **LAN chaos proxy (optional)**: Node.js 18+ (zero npm dependencies).
- **Validation, montages, metrics, scenarios & reports**: Python 3.10+ and `requirements-dev.txt`.

```bash
pip install -r requirements-dev.txt
```

## Local Validation

```bash
python3 scripts/sync_manifests.py --check
python3 scripts/validate.py
bash -n skills/ios-device-qa/scripts/*.sh
node --check skills/ios-device-qa/scripts/qa_proxy.mjs
python3 -m unittest discover -s tests -v
```

## License

[MIT](LICENSE)
