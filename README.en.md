# iOS Device QA Skills

[![Validate plugin package](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml/badge.svg)](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

A **high-speed real iOS device automation, persistent XCUITest remote, and keyframe-audited video QA workflow** for AI coding agents. Built to eliminate the classic bottlenecks of agent-driven mobile QA: recompiling Swift for every coordinate tweak, blindly recording 40s videos just to probe a screen, stalling WKWebView with accessibility-tree dumps, claiming PASS without watching evidence, and blowing up context windows with full-res PNGs.

[中文](README.md)

## Why It Is Dramatically Faster

| Stage | Naive Agent Loop | `ios-device-qa` Workflow |
| :--- | :--- | :--- |
| **Device control** | One test method per flow: edit Swift → rebuild → reconnect (30–60s/try) | **One persistent XCUITest remote** kept alive 20 min; `act.sh` pushes commands in **~1s** |
| **Screen probing** | Record 30–60s MP4s just to find coordinates | **Instant DVT screenshots** via `screen.py` producing **~40KB `365×620` thumbnails** |
| **WKWebView** | `app.snapshot()` / `descendants()` stalls or triggers CoreDevice timeouts | **Coordinate-only actions** (reference points or normalized `[0..1]`) |
| **Batch cadence** | Fix one → rebuild → record one | Parallel orthogonal worktrees → **1 integrated build** → **1 serial device sweep** |
| **Trustworthiness** | Trust unit tests or uninspected MP4 files | **Inspect labeled keyframe contact sheets** (`build_montage.py`) before marking PASS |

## Included Toolkit (`ios-device-qa`)

| Tool | Purpose |
| :--- | :--- |
| [InteractiveDeviceDriverTests.swift](skills/ios-device-qa/scripts/InteractiveDeviceDriverTests.swift) | Persistent env-configurable XCUITest remote (`tap`/`tapn`/`press`/`drag`/`wait`/`activate`/`terminate`/`bundle`/`shot`/`stop`) |
| [act.sh](skills/ios-device-qa/scripts/act.sh) | Push timestamped command batches to the runner sandbox via `xcrun devicectl device copy to` (supports `--dry-run`) |
| [screen.py](skills/ios-device-qa/scripts/screen.py) | Instant DVT screenshot & burst probe using `pymobiledevice3`, outputting compact `-small.jpg` thumbnails |
| [patch_xctestrun.py](skills/ios-device-qa/scripts/patch_xctestrun.py) | Patch XCTestRun v1/v2 plists to force `keepAlways` attachments and inject env vars |
| [run_record.sh](skills/ios-device-qa/scripts/run_record.sh) | Run prebuilt `.xctestrun` sessions and auto-export `.xcresult` attachments |
| [record_iphone.swift](skills/ios-device-qa/scripts/record_iphone.swift) | Generalized macOS CoreMediaIO + `AVFoundation` 60fps USB iPhone H.264 recorder (`--list`, clean `SIGINT` finalize, no `ffmpeg` needed) |
| [build_montage.py](skills/ios-device-qa/scripts/build_montage.py) | Build compact labeled `.jpg`/`.png` keyframe contact sheets via macOS `AVFoundation` or cross-platform `--frames-dir` |

Documentation:
- [SKILL.md](skills/ios-device-qa/SKILL.md): Iron rules and 5-step end-to-end workflow
- [interactive-driver-guide.md](skills/ios-device-qa/references/interactive-driver-guide.md): One-time build, command protocol, capture modes, troubleshooting
- [batch-qa-playbook.md](skills/ios-device-qa/references/batch-qa-playbook.md): Parallel fix lanes, single device sweep, Pass/Fail gates, tracker writeback

## Installation

```bash
codex plugin marketplace add jikefan/ios-device-qa-skills
codex plugin add ios-device-qa@jikefan-ios-device-qa-skills
```

Or copy `skills/ios-device-qa/` into your workspace `.agents/skills/` or `.claude/skills/`.

## Prerequisites

- **Live device control & USB recording (macOS)**: Xcode (with `xcrun devicectl`) and a paired, unlocked iOS device.
- **Instant DVT thumbnails (optional)**: Install `pymobiledevice3` and `Pillow` inside a dedicated virtualenv.
- **Package checks & frame stitching (cross-platform)**: Python 3.10+ and `requirements-dev.txt`.

```bash
pip install -r requirements-dev.txt
```

## Local Validation

```bash
python3 scripts/sync_manifests.py --check
python3 scripts/validate.py
bash -n skills/ios-device-qa/scripts/*.sh
python3 -m unittest discover -s tests -v
```

## License

[MIT](LICENSE)
