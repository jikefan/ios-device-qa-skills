---
name: ios-device-qa
description: >-
  High-speed real iOS & Android device automation with zero-xcodegen embedded
  XCUITest driver, low-latency HTTP long-poll control bridge, instant USB
  --snapshot + --grid probing, single-turn record_and_inspect video pipeline,
  smart idle-collapsing keyframe contact sheets with action watermarks, video
  responsiveness analytics, LAN chaos proxy, YAML scenario runner, and Markdown
  QA report generation. Use for batch bug fixing and real-device video acceptance
  (「真机批量验收」「iOS/Android 真机录屏验收」「常驻 XCUITest 驱动」).
user-invocable: true
---

# High-Speed Real iOS & Android Device QA Engine (v1.1)

把**批量修 Bug**和**物理真机视频验收**压成 **4 分钟级**的闭环引擎。核心原则：**1 命令摸底、零 `xcodegen` 缓存复用、HTTP 长轮询告别 CoreDevice 掉线、0.8s 标尺快照一次点准、录屏+抽帧+性能分析单轮完成**。

## ⚡ 3 命令极速速查（无需读脚本源码）

```bash
S=~/.agents/skills/ios-device-qa/scripts

# 1) 单命令摸底 + 自动编译缓存 record_iphone + 检测已配对真机与驱动缓存（替代 10+ 轮摸底）
bash "$S/doctor.sh" --target-bundle com.example.app --json
# 首次若 driver_cached=false，直接加 --build-missing 或跑 setup_driver.sh（无需 xcodegen！）
bash "$S/setup_driver.sh" --target-bundle com.example.app && source ~/.cache/ios-device-qa/driver/.env.device

# 2) 秒级带标尺缩略图探路（自动优先用 record_iphone --snapshot，零 pymobiledevice3 依赖）
python3 "$S/screen.py" --out ./probes/step1 --grid

# 3) 单轮完成 录屏 → 执行手势 → 封尾 → 智能抽帧拼图 → 性能分析 JSON（每段省 2 轮 LLM 往返）
bash "$S/record_and_inspect.sh" --id case01 --title "Case 01" --seconds 35 --post-wait 1.5 \
  --out-dir ./qa-out -- "tapn 0.50 0.50" "wait 0.35" "dragn 0.96 0.78 0.96 0.22 1800"
```

## 常用参数速查

- **`driver_bridge.mjs`**：`node "$S/driver_bridge.mjs" --port 4189 --state-file ./bridge.json --print-token-json`（给 `setup_driver.sh` 传 `--bridge-url http://<LAN_IP>:4189 --bridge-token <tok>`，指令延迟 `<100ms` 且不抢 CoreDevice 隧道）
- **`run_record.sh`**：`--run-id <id> --udid <udid> --xctestrun <path> --test-id <id> --out-dir <dir> --auto-restart --max-restarts 5`
- **`act.sh`**：`[--platform ios|android] [--bridge <url>] [--wait] [--timeline <jsonl>] [--dry-run] <cmd...>`
  - 指令：`tap x y`｜`tapn nx ny`｜`press x y sec`｜`drag x1 y1 x2 y2 vel`｜`type text`｜`home`｜`openurl url`｜`info`｜`wait sec`｜`activate`｜`terminate`｜`shot name`｜`stop`
- **`record_iphone`**：`--list`｜`--snapshot out.png`｜`--output out.mp4 --seconds N [--name substr|--device-id id]`（**收到第 1 帧后才开始倒计时**；`record_and_inspect.sh` 里 iOS 采集设备 ID 请用 `--capture-id`，避免与 CoreDevice `DEVICE_ID` 混淆）
- **`driver_bridge.mjs`**：`setup_driver.sh --bridge-url http://<LAN_IP>:4189` 会同时在 `.env.device` 拆分写入 `DRIVER_BRIDGE_LAN_URL`（手机用）和 `DRIVER_BRIDGE_URL=http://127.0.0.1:4189`（Mac `act.sh` 用），并内置 `NSAllowsLocalNetworking=true`，不会再撞 403 或 ATS 拦截。
- **`screen.py`**：`--out <prefix> [--platform ios|android] [--backend auto|record_iphone|dvt|adb] [--grid] [--ref-width 390] [--ref-height 844]`
- **`build_montage.py`**：`<video> <out.jpg> --mode smart|fixed --step 0.25 --max-frames 12 --cols 4 [--timeline <jsonl>]`
- **`analyze_video.py`**：`<video> [--timeline <jsonl>] [--out-json <file>]`
- **`qa_proxy.mjs`**：`--upstream <https://...> --dist <dir> --port 4173`（回环混沌：`/__qa/throttle`、`/__qa/fault`、`/__qa/drop-ws`、`/__qa/reset`）
- **`run_scenario.py` / `pack_report.py`**：YAML 剧本复跑与 Markdown 验收单生成（见 [scenario-schema.md](./references/scenario-schema.md)）

## 6 条铁律 + 真实真机避坑

1. **先跑 `doctor.sh` 再动手**：跨会话直接复用 `~/.cache/ios-device-qa/` 里的已编驱动与 `record_iphone`，禁止再去 DerivedData 里翻旧版 `zf42cmd` 驱动。
2. **优先 HTTP 控制桥**：USB 并发录屏时用 [driver_bridge.mjs](./scripts/driver_bridge.mjs) 推指令，避免 `devicectl copy` 抢隧道引发 `CoreDevice Mercury` 掉线；启动 `run_record.sh` 时加 `--auto-restart`。
3. **滚屏走右侧安全边缘**：遇到中间带物理拖拽/轮播卡片的长页面，纵向滑屏优先用 **`nx=0.96`（`x=376`）**，既避开中间控件拦截，又避开左侧 `iOS` 侧滑返回。
4. **熄屏/暗屏先唤醒**：静态页可能自动调暗并吞掉首击，操作顶部按钮前先 `"tapn 0.50 0.50" "wait 0.35"`。
5. **复杂 WKWebView 禁遍历无障碍树**：禁止 `app.snapshot()` / `descendants()`，只用点位或归一化坐标。
6. **双门禁 + 干净收尾**：必须看 [build_montage.py](./scripts/build_montage.py) 智能拼图 + [analyze_video.py](./scripts/analyze_video.py) 客观指标后才能签 PASS；收尾发 `act.sh "stop"`、重置测试数据与混沌规则。

## 参考文档

- [interactive-driver-guide.md](./references/interactive-driver-guide.md)：零 `xcodegen` 构建、HTTP 控制桥、Android `adb` 与排障
- [batch-qa-playbook.md](./references/batch-qa-playbook.md)：并行修复泳道、单趟真机扫盘、分类门禁与证据回填
- [scenario-schema.md](./references/scenario-schema.md)：声明式 YAML 剧本字段说明与报告汇总
