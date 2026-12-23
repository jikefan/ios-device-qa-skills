# iOS Device QA Skills

[![Validate plugin package](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml/badge.svg)](https://github.com/jikefan/ios-device-qa-skills/actions/workflows/validate.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

面向 AI Coding Agent 的**极速 iOS 真机自动化、常驻遥控器与录屏关键帧批量验收工作流**。专治 Agent 做真机验收时「每试一个坐标就改 Swift 重编」「用 40s 高清录屏盲探坐标」「WKWebView 遍历无障碍树触发 CoreDevice 卡死」「单测绿了就口头宣称修好」以及「高清大图撑爆上下文」五类高频痛点。

[English](README.en.md)

## 为什么快一个数量级

| 维度 | 传统 Agent 真机做法 | 本方案（`ios-device-qa`） |
| :--- | :--- | :--- |
| **驱动架构** | 一条用例一个函数，改坐标 → 重编 → 重连 Runner（30–60s/次） | **常驻 XCUITest 遥控器**编 1 次保活 20 分钟，`act.sh` **1s 推指令** |
| **屏幕探索** | 录 30–60s MP4 → 抽帧找位置 | **DVT 秒级截屏** `screen.py` 输出 `365×620` **~40KB 缩略图**，到位再录屏 |
| **WKWebView** | `snapshot()` / `descendants()` 遍历整棵树，慢且易超时 | **纯坐标点击**（参考点位 / 归一化坐标），零无障碍树遍历 |
| **批量节奏** | 改一条、编一次、录一次 | 正交 worktree **并行修** → 1 个集成包 → **串行 1 趟**全量录完 |
| **可信度** | 只看单测或只生成未查看的视频 | **`build_montage.py` 抽密集/里程碑关键帧**，实际看图才准签 PASS |

## 配套工具清单 (`ios-device-qa`)

| 工具 | 作用 |
| :--- | :--- |
| [InteractiveDeviceDriverTests.swift](skills/ios-device-qa/scripts/InteractiveDeviceDriverTests.swift) | 常驻命令驱动 XCUITest 遥控模板（支持 `tap`/`tapn`/`press`/`drag`/`wait`/`activate`/`terminate`/`bundle`/`shot`/`stop`，环境变量可配） |
| [act.sh](skills/ios-device-qa/scripts/act.sh) | 通过 `xcrun devicectl device copy to` 秒级推送命令批次到 runner 沙盒（支持 `--dry-run`） |
| [screen.py](skills/ios-device-qa/scripts/screen.py) | 基于 `pymobiledevice3` 的 DVT 瞬时截屏 / 连拍工具，自动生成紧凑 `-small.jpg` 缩略图 |
| [patch_xctestrun.py](skills/ios-device-qa/scripts/patch_xctestrun.py) | 兼容 XCTestRun v1/v2，一键打开 `keepAlways` 附件保留并注入环境变量 |
| [run_record.sh](skills/ios-device-qa/scripts/run_record.sh) | 从预构建 `.xctestrun` 启动驱动并在结束时自动导出 `.xcresult` 附件 |
| [record_iphone.swift](skills/ios-device-qa/scripts/record_iphone.swift) | 通用 macOS CoreMediaIO + `AVFoundation` 60fps USB iPhone 录屏工具（支持 `--list`、`SIGINT` 安全封尾、零 `ffmpeg` 依赖） |
| [build_montage.py](skills/ios-device-qa/scripts/build_montage.py) | 用 macOS `AVFoundation`（或跨平台 `--frames-dir`）生成带时间戳的紧凑 `.jpg`/`.png` 关键帧拼图 |

配套方法论文档：
- [SKILL.md](skills/ios-device-qa/SKILL.md)：核心铁律与 5 步端到端工作流
- [interactive-driver-guide.md](skills/ios-device-qa/references/interactive-driver-guide.md)：一次性构建、指令协议、双录屏模式与排障
- [batch-qa-playbook.md](skills/ios-device-qa/references/batch-qa-playbook.md)：并行修复泳道、单趟真机验收、分类判定门禁与证据回填

## 安装

### Codex / Claude Code / Antigravity Plugin

```bash
codex plugin marketplace add jikefan/ios-device-qa-skills
codex plugin add ios-device-qa@jikefan-ios-device-qa-skills
```

也可直接将 `skills/ios-device-qa/` 复制到工作区的 `.agents/skills/` 或 `.claude/skills/`。

### 运行环境要求

- **真机控制与录屏（macOS）**：Xcode（含 `xcrun devicectl`）、已配对信任的 iOS 真机
- **秒级 DVT 缩略图（可选）**：建议在独立 `.venv` 中安装 `pymobiledevice3` 与 `Pillow`
- **本地校验与拼图（跨平台）**：Python 3.10+、依赖见 `requirements-dev.txt`

```bash
pip install -r requirements-dev.txt
```

## 本地自检

```bash
python3 scripts/sync_manifests.py --check
python3 scripts/validate.py
bash -n skills/ios-device-qa/scripts/*.sh
python3 -m unittest discover -s tests -v
```

## License

[MIT](LICENSE)
