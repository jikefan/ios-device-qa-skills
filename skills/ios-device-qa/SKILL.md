---
name: ios-device-qa
description: >-
  High-speed real iOS & Android device automation, persistent command-driven XCUITest
  remote with JSON acks and timeline logging, coordinate-grid thumbnail probing,
  60fps USB / adb video recording, smart idle-collapsing keyframe contact sheets with
  action watermarks, video responsiveness analytics, LAN chaos proxy, YAML scenario
  runner, and Markdown QA report generation. Use for batch bug fixing and real-device
  video acceptance (「真机批量验收」「iOS/Android 真机录屏验收」「常驻 XCUITest 驱动」).
user-invocable: true
---

# High-Speed Real iOS & Android Device QA Engine (v1.0)

把**批量修 Bug**和**物理真机视频验收**压成一套高速、低上下文开销、可量化、可复跑的闭环引擎。核心思想：**并行改代码、串行一趟过真机、常驻遥控带回执、标尺小图一次点准、智能抽帧 + 客观性能指标、YAML 剧本永久回归**。

## 为什么传统 Agent 真机验收这么慢

| 环节 | 慢做法（常见反模式） | 本 Skill 的快做法（v1.0） |
| :--- | :--- | :--- |
| **首次接入** | 手动建 Xcode UITest 工程、查 UDID 与证书 | [setup_driver.sh](./scripts/setup_driver.sh) 一条命令生成并编译 `.env.device` |
| **真机操控** | 改坐标 → 重编 Swift → 盲 `sleep` | [InteractiveDeviceDriverTests.swift](./scripts/InteractiveDeviceDriverTests.swift) + [act.sh](./scripts/act.sh) `--wait` 同步回执 & `timeline.jsonl`（支持 `type`/`home`/`openurl` + Android `adb`） |
| **探查坐标** | 看着白图盲估，经常偏 20–40px 重试 2–3 轮 | [screen.py](./scripts/screen.py) `--grid` 叠加 `0.1–0.9` 与点位标尺，一次点准 |
| **Hybrid / 弱网** | 改一点 CSS 就重编 iOS 包，无法复现断网/502 | [qa_proxy.mjs](./scripts/qa_proxy.mjs) 零依赖局域网反代 + 脱敏日志 + 混沌注入 |
| **抽帧看视频** | 手工猜 `--start/--end/--step`，反复重抽 | [build_montage.py](./scripts/build_montage.py) `--mode smart --timeline ...` 自动折叠静止段并印动作水印 |
| **性能判定** | 肉眼猜“是不是变快了、有没有重播” | [analyze_video.py](./scripts/analyze_video.py) 量化 `first_paint_ms`、`settle_ms`、`motion_bursts` 与重播告警 |
| **回归与汇报** | 一次性手工操作、口头写结论 | [run_scenario.py](./scripts/run_scenario.py) YAML 剧本复跑 + [pack_report.py](./scripts/pack_report.py) 自动出 Markdown 验收单 |

## 6 条铁律（不可违背）

1. **编一次，一直控（Compile Once, Drive Forever）**：启动一次常驻 `testInteractive`（默认保活 20 分钟），全程用 `act.sh --wait --timeline ...` 推指令并拿 JSON 回执。
2. **先标尺探路，再一次录成（Grid Probe First, Record Once）**：调坐标一律用 `screen.py --grid` 产出带标尺缩略图（~40–60KB）；确认无误后再录最终 MP4。
3. **复杂 WKWebView 禁遍历无障碍树**：禁止在 WKWebView 里调 `app.snapshot()` / `descendants()`，只用点位或归一化坐标。
4. **代码并行、真机串行**：正交 git worktree 并行修 + CI 全绿 → 1 个集成验证包（或 `qa_proxy.mjs` 热更前端）→ 单趟串行录完。
5. **客观指标 + 关键帧双门禁**：先跑 `analyze_video.py` 校验耗时/重播告警，再用 `build_montage.py --mode smart` 实际看关键帧，未查图绝不签 PASS。
6. **上下文卫生与干净收尾**：探路图用 `.jpg`（`<= 60KB`），拼图默认 `.jpg`；验收完发送 `act.sh "stop"`、重置测试库和 `qa_proxy.mjs` 规则、清理临时 worktree。

## 标准 6 步工作流

### Step 1：按正交目录拆分并行修复泳道

参考 [batch-qa-playbook.md](./references/batch-qa-playbook.md)：先排除无关项与他方负责人项，把缺陷拆到互不冲突的 git worktree 并行修复，全部 CI 绿灯后再合入集成验证环境。

### Step 2：一条命令初始化真机驱动（iOS / Android）

完整说明见 [interactive-driver-guide.md](./references/interactive-driver-guide.md)。

```bash
# iOS：自动探测已配对 iPhone 与本机签名，一键生成、编译、打补丁并输出 .env.device
bash skills/ios-device-qa/scripts/setup_driver.sh \
  --target-bundle com.example.app \
  --work-dir ./qa-driver
source ./qa-driver/.env.device

# 编译 macOS USB 60fps 录屏工具（无 ffmpeg 依赖）
swiftc -O skills/ios-device-qa/scripts/record_iphone.swift -o ./record_iphone
```

> Android 无需编译驱动，直接设置 `export PLATFORM="android"` 与 `export DEVICE_ID="<adb-serial>"` 即可复用 `act.sh`、`screen.py` 和 [record_android.sh](./scripts/record_android.sh)。

### Step 3：启动常驻驱动 + 用 `--grid` 标尺小图快速探路

```bash
bash skills/ios-device-qa/scripts/run_record.sh \
  --run-id sweep1 --udid "$UDID" --xctestrun "$XCTESTRUN" --test-id "$TEST_ID" --out-dir ./qa-runs &

# 秒级截带标尺缩略图（一次看准坐标）
.venv/bin/python skills/ios-device-qa/scripts/screen.py --out ./probes/step1 --grid

# 带 JSON 回执 + 自动记录 timeline.jsonl
bash skills/ios-device-qa/scripts/act.sh --wait --timeline ./timelines/case01.jsonl \
  "tapn 0.50 0.50" "wait 0.4" "type hello" "home" "wait 1.0" "activate"
```

### Step 4：（可选）启动零依赖局域网反代与混沌注入

测 Hybrid WebView 热更、弱网延迟、断网重连或接口 502 容错时使用：

```bash
node skills/ios-device-qa/scripts/qa_proxy.mjs \
  --upstream https://staging.example.com --dist ./web/dist --port 4173 &

# 本机回环注入混沌（不记录 Authorization / Cookie）
curl -s -X POST http://127.0.0.1:4173/__qa/throttle -d '{"delayMs":800,"pathPrefix":"/api/"}'
curl -s -X POST http://127.0.0.1:4173/__qa/fault -d '{"status":502,"pathPrefix":"/api/save","count":1}'
curl -s -X POST http://127.0.0.1:4173/__qa/drop-ws
curl -s -X POST http://127.0.0.1:4173/__qa/reset
```

### Step 5：用智能关键帧 + 客观性能分析一次验收

```bash
# 智能折叠静止段 + 叠加操作水印
python3 skills/ios-device-qa/scripts/build_montage.py \
  ./videos/case01.mp4 ./montages/case01_smart.jpg \
  --mode smart --title "Case 01" --timeline ./timelines/case01.jsonl

# 量化 Click-to-First-Paint / Settle / 掉帧 / 异常重播
python3 skills/ios-device-qa/scripts/analyze_video.py \
  ./videos/case01.mp4 --timeline ./timelines/case01.jsonl --out-json ./metrics/case01.json
```

### Step 6：沉淀为 YAML 回归剧本 & 自动生成验收单

剧本格式详见 [scenario-schema.md](./references/scenario-schema.md)。

```bash
# 复跑单条剧本（先 --dry-run 校验）
python3 skills/ios-device-qa/scripts/run_scenario.py scenarios/case01.yaml --dry-run
python3 skills/ios-device-qa/scripts/run_scenario.py scenarios/case01.yaml --out-dir ./qa-out

# 汇总所有结果输出可贴 PR / 飞书的 Markdown 报告
python3 skills/ios-device-qa/scripts/pack_report.py \
  --results-dir ./qa-out/results --title "Release QA" \
  --build "1.2.3" --commit "$(git rev-parse --short HEAD)" \
  --device "iPhone 15" --out ./qa-out/REPORT.md
```
