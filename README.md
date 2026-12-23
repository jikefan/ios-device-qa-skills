# iOS Device QA Skills

[![Validate plugin package](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml/badge.svg)](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

面向 AI Coding Agent 的**极速 iOS & Android 真机自动化、常驻遥控器、智能关键帧、客观性能量化与 YAML 回归验收引擎（v1.0.0）**。专治「反复改 Swift 重编」「盲估坐标重试」「WKWebView 卡死」「无法测弱网/断网/502」「肉眼猜性能」「单测绿了就口头宣称修好」六大真机验收痛点。

[English](README.en.md)

## 三梯队全量能力矩阵（v1.0.0）

| 梯队 | 能力 | 对应工具 | 解决什么问题 |
| :--- | :--- | :--- | :--- |
| **第一梯队** | 坐标标尺网格探路 | [screen.py](skills/ios-device-qa/scripts/screen.py) `--grid` | 在 ~40KB 缩略图叠加 `0.1–0.9` + 点位刻度，一次点准不盲试 |
| **第一梯队** | 常驻遥控 + `type`/`home`/`openurl` + 同步回执 | [InteractiveDeviceDriverTests.swift](skills/ios-device-qa/scripts/InteractiveDeviceDriverTests.swift) + [act.sh](skills/ios-device-qa/scripts/act.sh) `--wait --timeline` | 消除盲 `sleep`，精确记录每次点击时间戳到 `timeline.jsonl` |
| **第一梯队** | 零配置 Driver 一键脚手架 | [setup_driver.sh](skills/ios-device-qa/scripts/setup_driver.sh) + [driver-template](skills/ios-device-qa/scripts/driver-template/project.yml) | 自动探测真机与证书，一键生成/编译/补丁并产出 `.env.device` |
| **第二梯队** | 智能转折点抽帧 + 动作水印 | [build_montage.py](skills/ios-device-qa/scripts/build_montage.py) `--mode smart --timeline` | 自动折叠静止段并标注 `idle +Xs`，变化段保留密集帧且印操作标签 |
| **第二梯队** | 视频客观性能量化器 | [analyze_video.py](skills/ios-device-qa/scripts/analyze_video.py) | 自动算出 `first_paint_ms`、`settle_ms`、`max_jank_ms`、`motion_bursts` 与重播告警 |
| **第二梯队** | 零依赖局域网反代与混沌注入 | [qa_proxy.mjs](skills/ios-device-qa/scripts/qa_proxy.mjs) | 热更 Hybrid 前端 + 脱敏日志 + 本机回环 `/__qa/throttle` `/__qa/fault` `/__qa/drop-ws` |
| **第三梯队** | 声明式 YAML 真机剧本 runner | [run_scenario.py](skills/ios-device-qa/scripts/run_scenario.py) | 探索流程沉淀为可复跑回归资产，支持 `--dry-run` 校验与自动断言 |
| **第三梯队** | 一键证据归档 Markdown 报告 | [pack_report.py](skills/ios-device-qa/scripts/pack_report.py) | 汇总 Build/Commit/耗时/拼图/视频链接，直接贴进 PR / 飞书 / Notion |
| **第三梯队** | iOS + Android 双端统一接口 | [act.sh](skills/ios-device-qa/scripts/act.sh) / [screen.py](skills/ios-device-qa/scripts/screen.py) / [record_android.sh](skills/ios-device-qa/scripts/record_android.sh) | 同一套指令与 YAML 剧本支持 `--platform ios|android` |

配套基础工具与文档：
- [record_iphone.swift](skills/ios-device-qa/scripts/record_iphone.swift)：macOS CoreMediaIO 60fps USB 录屏（支持 `--list`、`SIGINT` 安全封尾、零 `ffmpeg` 依赖）
- [patch_xctestrun.py](skills/ios-device-qa/scripts/patch_xctestrun.py) & [run_record.sh](skills/ios-device-qa/scripts/run_record.sh)：v1/v2 `.xctestrun` 补丁与 `.xcresult` 附件导出
- [SKILL.md](skills/ios-device-qa/SKILL.md)｜[interactive-driver-guide.md](skills/ios-device-qa/references/interactive-driver-guide.md)｜[batch-qa-playbook.md](skills/ios-device-qa/references/batch-qa-playbook.md)｜[scenario-schema.md](skills/ios-device-qa/references/scenario-schema.md)

## 安装

```bash
codex plugin marketplace add jikefan/ios-device-qa-skills
codex plugin add ios-device-qa@jikefan-ios-device-qa-skills
```

也可直接将 `skills/ios-device-qa/` 复制到工作区的 `.agents/skills/` 或 `.claude/skills/`。

## 运行环境要求

- **iOS 真机控制/录屏（macOS）**：Xcode（含 `xcrun devicectl`）、`xcodegen`（用于 `setup_driver.sh`）、已配对信任的 iPhone；秒级 DVT 缩略图可选装 `pymobiledevice3`
- **Android 控制/录屏（跨平台）**：`adb`
- **局域网反代（可选）**：Node.js 18+（零 npm 依赖）
- **本地校验/拼图/性能分析/剧本/报告**：Python 3.10+、`requirements-dev.txt`

```bash
pip install -r requirements-dev.txt
```

## 本地自检

```bash
python3 scripts/sync_manifests.py --check
python3 scripts/validate.py
bash -n skills/ios-device-qa/scripts/*.sh
node --check skills/ios-device-qa/scripts/qa_proxy.mjs
python3 -m unittest discover -s tests -v
```

## License

[MIT](LICENSE)
