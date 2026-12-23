---
name: ios-device-qa
description: >-
  High-speed real iOS device automation, persistent command-driven XCUITest remote,
  low-overhead DVT thumbnail probing, 60fps USB / xcresult video recording, and
  keyframe-audited batch QA workflow for AI coding agents. Use when batch-fixing
  mobile/hybrid/WKWebView bugs and verifying fixes on a physical iPhone with
  trustworthy video evidence (「真机批量验收」「iOS真机录屏验收」「常驻XCUITest驱动」).
user-invocable: true
---

# High-Speed Real iOS Device Batch QA

把**批量修 Bug**和**物理 iPhone 真机视频验收**压成一套高速、低上下文开销、高可信度的闭环工作流。核心思想：**并行改代码、串行一次过真机、常驻遥控秒级点按、小图探路后再录屏、看关键帧拼图才准签 PASS**。

## 为什么传统 Agent 真机验收这么慢

| 环节 | 慢做法（常见反模式） | 本 Skill 的快做法 |
| :--- | :--- | :--- |
| **真机操控** | 每试一个坐标就改 Swift、重跑 `xcodebuild`、重连 CoreDevice（单次试错 30–60s） | **编 1 次常驻遥控器** [InteractiveDeviceDriverTests.swift](./scripts/InteractiveDeviceDriverTests.swift)，用 [act.sh](./scripts/act.sh) 1s 推指令 |
| **探查屏幕** | 动辄录 30–60s 高清 MP4 再抽帧找坐标，上下文迅速膨胀 | 用 [screen.py](./scripts/screen.py) **1–2s 截 ~40KB 缩略图**探路，到位后再开录屏 |
| **WKWebView 操作** | `app.snapshot()` / `descendants()` 遍历整棵无障碍树，极慢且易触发 CoreDevice 挂死 | **纯坐标点击**（`tap` / `tapn` / `drag`），零无障碍树遍历 |
| **批量验证** | 改一条 → 编一次 → 录一次 | 正交 git worktree **并行修** → 合并成 1 个集成包 → **串行 1 趟**全量录完 |
| **结果判定** | 凭“单测绿了 / 视频录出来了”就口头宣称 PASS | 必须用 [build_montage.py](./scripts/build_montage.py) 出紧凑拼图并**实际查看关键帧** |

## 6 条铁律（不可违背）

1. **编一次，一直控（Compile Once, Drive Forever）**：启动一次 [InteractiveDeviceDriverTests.swift](./scripts/InteractiveDeviceDriverTests.swift)（默认保活 20 分钟），全程通过 [act.sh](./scripts/act.sh) 往 runner 沙盒推送指令文件，禁止每换一个点击位置就改 Swift 或重编 Xcode 工程。
2. **先廉价探路，再一次录成（Probe Cheap, Record Once）**：找入口、试滚动、调坐标一律用 [screen.py](./scripts/screen.py) 的 `<name>-small.jpg`（`365×620` 缩略图）；确认页面和路径 100% 准确后，再启动 [record_iphone.swift](./scripts/record_iphone.swift)（USB 60fps MP4）或 [run_record.sh](./scripts/run_record.sh)（`xcresult` 附件）一次性录出最终验收视频。
3. **复杂 WKWebView 禁遍历无障碍树**：在 Hybrid App / 嵌入 WebView 页面里禁止调用 `app.snapshot()` 或 `descendants()`，直接用参考点位（`390×844`）或归一化坐标 `[0..1]` 驱动。
4. **代码并行、真机串行（Parallel Lanes, One Device Sweep）**：按互斥目录拆多条并行修复泳道（独立 worktree + 各自 CI 全绿），再集成为 1 个验证包（或对 Hybrid WebView 挂局域网反代），集中一趟扫完所有用例。
5. **不看关键帧不许判 PASS（Keyframe-First Verdict）**：短动画/交互按 `0.25s–0.5s` 密集抽帧，长流程/切后台/断网重连按里程碑抽帧，**实际查看拼图**确认文案、状态、动效零退化后才可标 PASS 并回填追踪表。
6. **上下文卫生与干净收尾**：日常探路图保持 `<= 60KB`，核验拼图默认输出 `.jpg`（`--thumb-w 280`）；验收结束恢复非生产测试数据、停后台代理、删临时 worktree。

## 标准 5 步工作流

### Step 1：把批量问题拆成正交并行泳道

先分类，再开工（详见 [batch-qa-playbook.md](./references/batch-qa-playbook.md)）：
- 排除项 / 他人负责项明确列清，避免误动；
- 独立代码缺陷按目录互斥拆到并行 worktree 并发修复、各自跑完单测/CI；
- 共用核心文件的相邻问题并入同一泳道、分独立 commit（如先修稳定性，再做性能优化）；
- 准备好**最小 1 个集成验证包**（纯 WebView 改动可直接起局域网反代省去重编 App）。

### Step 2：一次性编译常驻遥控器与准备录屏工具

完整配置步骤见 [interactive-driver-guide.md](./references/interactive-driver-guide.md)。核心命令：

```bash
# 1) 一次性构建 UI Test Runner（只做这一次）
xcodebuild build-for-testing \
  -project MyDriver.xcodeproj \
  -scheme MyDriverUITests \
  -destination "id=$UDID" \
  -derivedDataPath ./ui-derived \
  -allowProvisioningUpdates

# 2) 给 .xctestrun 打开附件保留并注入目标 App Bundle ID
python3 skills/ios-device-qa/scripts/patch_xctestrun.py \
  --input ui-derived/Build/Products/MyDriverUITests_*.xctestrun \
  --output ui-derived/Build/Products/patched.xctestrun \
  --env TARGET_BUNDLE_ID=com.example.app

# 3) 按需编译 macOS USB 60fps 录屏工具（无 ffmpeg 依赖）
swiftc -O skills/ios-device-qa/scripts/record_iphone.swift -o ./record_iphone
./record_iphone --list
```

### Step 3：启动常驻驱动 + 用秒级小图快速探路

后台启动常驻 `testInteractive`（出现 `DEVICE_QA_DRIVER_READY` 即就绪）：

```bash
export UDID="<device-udid>"
export DEVICE_ID="<coredevice-id-or-name>"
export RUNNER_BUNDLE_ID="com.example.MyDriverUITests.xctrunner"

bash skills/ios-device-qa/scripts/run_record.sh \
  --run-id sweep1 \
  --udid "$UDID" \
  --xctestrun ui-derived/Build/Products/patched.xctestrun \
  --test-id MyDriverUITests/InteractiveDeviceDriverTests/testInteractive \
  --out-dir ./qa-runs &
```

用 `act.sh` 推指令 + `screen.py` 秒级截小图确认位置（每步 ~2s，不重编、不录大视频）：

```bash
bash skills/ios-device-qa/scripts/act.sh "tap 195 422" "wait 0.8"
.venv/bin/python skills/ios-device-qa/scripts/screen.py --out ./probes/step1 --udid "$UDID"
# 查看 ./probes/step1-small.jpg（~40KB）确认界面与坐标
```

### Step 4：路径确认后一次性录制验收视频

对每条用例独立录制短 MP4（便于复盘与逐行挂到追踪表），避免超长混剪：

```bash
./record_iphone --output ./videos/case_01.mp4 --seconds 40 --name MyPhone &
REC_PID=$!
sleep 1.2
bash skills/ios-device-qa/scripts/act.sh "tapn 0.50 0.50" "wait 0.4" "tapn 0.26 0.15" "wait 3.0"
sleep 4.0
kill -INT "$REC_PID" && wait "$REC_PID"
```

> 若没有 USB 线连接，可直接用 `act.sh ... "shot case_01"` 配合 `run_record.sh` 在结束时通过 `xcrun xcresulttool export attachments` 导出截图附件。

### Step 5：抽关键帧拼图 → 实际看图判定 → 上传回填与清理

无需安装 `ffmpeg`，直接用 macOS `AVFoundation` + Pillow 产出紧凑 `.jpg` 拼图：

```bash
# 动画/微交互：0.25s 密集抽帧
python3 skills/ios-device-qa/scripts/build_montage.py \
  ./videos/case_01.mp4 ./montages/case_01_dense.jpg \
  --title "Case 01: Card Print" --start 10 --end 14 --step 0.25 --max-frames 12 --cols 4

# 长流程/切后台：按 1s–3s 跨度抽里程碑帧
python3 skills/ios-device-qa/scripts/build_montage.py \
  ./videos/case_02.mp4 ./montages/case_02_flow.jpg \
  --title "Case 02: Camera Stay 48s" --start 0 --step 5 --max-frames 12 --cols 4
```

判定与收尾清单：
- 实际查看拼图；凡发现遮挡、错字、闪退、重复播动画、无 Loading 或超时，立刻判 **FAIL** 退回修复；
- 仅对**实测通过**的条目上传视频与拼图到追踪表（飞书 / Notion / GitHub PR / Jira），写清包版本、commit SHA、录屏链接与关键帧结论；写入后读回校验行号未错位；
- 发送 `act.sh "stop"` 结束常驻驱动，恢复测试环境数据与临时开关，清理后台反代和临时 worktree。
