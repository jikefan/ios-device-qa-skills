# iOS Device QA Skills

[![Validate plugin package](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml/badge.svg)](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

面向 AI Coding Agent 的**极速 iOS & Android 真机批量验收引擎（v1.1.0）**。基于多轮真机压测与实战复盘打造：**零 `xcodegen` 内嵌工程、跨会话缓存复用、HTTP 长轮询控制桥告别 CoreDevice 掉线、0.8s 标尺快照探路、单轮 `record_and_inspect` 直出拼图与性能指标、YAML 剧本回归**。

[English](README.en.md)

## v1.1.0 核心能力矩阵

| 环节 | 能力 | 对应工具 | 解决什么痛点 |
| :--- | :--- | :--- | :--- |
| **秒级冷启** | 一键体检 + 预编译缓存 | [doctor.sh](skills/ios-device-qa/scripts/doctor.sh) | 1 条命令摸清设备/签名/工具/缓存（替代 10+ 轮摸底） |
| **零依赖构建** | 内嵌 `.xcodeproj` + 指纹缓存 | [setup_driver.sh](skills/ios-device-qa/scripts/setup_driver.sh) + [DeviceQADriver.xcodeproj](skills/ios-device-qa/scripts/driver-template/DeviceQADriver.xcodeproj/project.pbxproj) | **无需 `xcodegen`**，固定缓存于 `~/.cache/ios-device-qa/` 跨会话 0 秒复用 |
| **稳如磐石控制** | HTTP 长轮询控制桥 + 自动重连 | [driver_bridge.mjs](skills/ios-device-qa/scripts/driver_bridge.mjs) + [InteractiveDeviceDriverTests.swift](skills/ios-device-qa/scripts/InteractiveDeviceDriverTests.swift) + [run_record.sh](skills/ios-device-qa/scripts/run_record.sh) `--auto-restart` | 摆脱 `devicectl copy` 抢 USB 隧道引发的 `Mercury.error` 掉线，延迟 `<100ms` |
| **0.8s 标尺探路** | `--snapshot` + `--grid` 自动降级 | [record_iphone.swift](skills/ios-device-qa/scripts/record_iphone.swift) + [screen.py](skills/ios-device-qa/scripts/screen.py) | 零 `pymobiledevice3` 依赖直接出 ~40KB 标尺缩略图；修好短录屏首帧 0-frame 问题 |
| **单轮流水线** | 录屏→抽帧→性能分析一条龙 | [record_and_inspect.sh](skills/ios-device-qa/scripts/record_and_inspect.sh) | 每段视频省去 2 轮 LLM 等待，直接返回拼图路径与量化 JSON |
| **智能视觉 & 量化** | 静止段折叠 + 水印 + 延迟/重播指标 | [build_montage.py](skills/ios-device-qa/scripts/build_montage.py) + [analyze_video.py](skills/ios-device-qa/scripts/analyze_video.py) | 自动标注 `idle +Xs`、动作徽章、`first_paint_ms`、`settle_ms`、`replay_suspected` |
| **混沌反代** | 局域网热更 + 弱网/502/断网 | [qa_proxy.mjs](skills/ios-device-qa/scripts/qa_proxy.mjs) | 零 npm 依赖、脱敏日志、本机回环 `/__qa/throttle` `/fault` `/drop-ws` |
| **回归 & 汇报** | YAML 剧本 + Markdown 验收单 + Android | [run_scenario.py](skills/ios-device-qa/scripts/run_scenario.py) + [pack_report.py](skills/ios-device-qa/scripts/pack_report.py) + [record_android.sh](skills/ios-device-qa/scripts/record_android.sh) | 支持 `--platform ios|android`，沉淀永久回归套件并一键输出 PR/飞书报告 |

文档：[SKILL.md](skills/ios-device-qa/SKILL.md)｜[interactive-driver-guide.md](skills/ios-device-qa/references/interactive-driver-guide.md)｜[batch-qa-playbook.md](skills/ios-device-qa/references/batch-qa-playbook.md)｜[scenario-schema.md](skills/ios-device-qa/references/scenario-schema.md)

## 安装

```bash
codex plugin marketplace add jikefan/ios-device-qa-skills
codex plugin add ios-device-qa@jikefan-ios-device-qa-skills
```

也可直接将 `skills/ios-device-qa/` 复制到 `.agents/skills/` 或 `.claude/skills/`。

## 本地自检

```bash
python3 scripts/sync_manifests.py --check
python3 scripts/validate.py
bash -n skills/ios-device-qa/scripts/*.sh
node --check skills/ios-device-qa/scripts/qa_proxy.mjs skills/ios-device-qa/scripts/driver_bridge.mjs
python3 -m unittest discover -s tests -v
```

## License

[MIT](LICENSE)
