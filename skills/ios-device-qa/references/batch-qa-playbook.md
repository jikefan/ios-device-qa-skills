# Batch Fix & Real-Device Video Acceptance Playbook

Use this playbook when handling 10–40 tracked bugs or UI refinements in one coordinated release pass.

## Phase 1: Triage & Zero-Conflict Parallel Lanes

1. **Snapshot the live tracker** (spreadsheet, issue list, PR tracker) before touching code. Separate:
   - **Out of scope / owned elsewhere** (record explicitly so agents never touch them)
   - **Already implemented, needs device video proof**
   - **Needs code fix / feature work**
2. **Group code fixes into orthogonal lanes** by directory ownership:
   - Give each lane its own git worktree and branch.
   - If two tickets edit the same core file (e.g., stability fix + performance refactor on the same uploader), **merge them into one lane with separate commits** (fix correctness first, optimize second).
   - Require unit tests + lint/typecheck + PR CI green before integration.

## Phase 2: One Integration Target (Avoid Repeated Rebuilds)

- **Native / Shell changes**: Merge verified branches into a temporary local integration worktree, build & install **once** onto the test device, and record the build number + commit SHA.
- **Hybrid / WebView-heavy apps**: Serve the integrated bundle via [qa_proxy.mjs](../scripts/qa_proxy.mjs) over LAN pointing to your non-prod staging API so you can iterate without rebuilding the app binary, and inject latency / 502 / WebSocket disconnects deterministically.
- **Never test or mutate production**: Only seed test records on non-prod staging environments, and back up exact prior row states before editing anything.

## Phase 3: Single Serial Device Sweep

Run one persistent `testInteractive` session against the connected iPhone (or `PLATFORM=android` against an Android device):

1. **Probe with coordinate ruler**: `screen.py --grid` (`-small.jpg`) eliminates blind coordinate guessing.
2. **Drive with sync ack + timeline**: Use `act.sh --wait --timeline ./timelines/<id>.jsonl` so every tap is logged with exact timestamps and zero blind `sleep` loops.
3. **Record one focused MP4 per item** via [record_iphone.swift](../scripts/record_iphone.swift) or [record_android.sh](../scripts/record_android.sh).
4. **Save repeatable flows as YAML scenarios** (see [scenario-schema.md](./scenario-schema.md)) so future release sweeps run unattended via [run_scenario.py](../scripts/run_scenario.py).
5. **If a real bug surfaces on device**: Fix on the relevant PR branch, re-run CI, deploy/reload, and re-record only that item.

## Phase 4: Smart Keyframes + Objective Performance Gates

Always run both tools before marking any item PASS:

1. **Smart contact sheet with action watermarks**:
   ```bash
   python3 skills/ios-device-qa/scripts/build_montage.py \
     ./videos/case01.mp4 ./montages/case01_smart.jpg \
     --mode smart --timeline ./timelines/case01.jsonl --title "Case 01"
   ```
2. **Objective responsiveness & replay metrics**:
   ```bash
   python3 skills/ios-device-qa/scripts/analyze_video.py \
     ./videos/case01.mp4 --timeline ./timelines/case01.jsonl --out-json ./metrics/case01.json
   ```

| Defect Category | Hard PASS Criteria |
| :--- | :--- |
| **Short animation / card transition** | Smooth start-to-settle, zero skipped frames, `motion_bursts == 1` (`replay_suspected == false`) |
| **Copy / layout / dark mode** | Exact copy, no clipped text, no floating-button overlap, no stray focus ring |
| **Multi-device / WS kick / reconnect** | Neutral prompt (no error alarm), clean recovery after `/__qa/drop-ws` or secondary login |
| **Camera / picker stay / backgrounding** | Overlay remains alive after `home` / picker stay >= 45s; photo uploads cleanly |
| **Save loading & perceived latency** | Instant `first_paint_ms` loading modal on first tap, double-tap safe, acceptable `settle_ms` |
| **Persistence / cold restart** | State survives `terminate` → `activate` and matches backend |
| **Privacy / role gating** | Fields visible when unlocked, strictly hidden when masked (zero leakage) |

## Phase 5: Automated Report, Writeback & Clean Teardown

1. Run [pack_report.py](../scripts/pack_report.py) to aggregate all `*_result.json` files into a Markdown acceptance report with build/commit/device metadata and relative artifact links.
2. Upload only **visually verified** `.mp4` clips and contact sheets to your tracker/PR (prefer **3–4 concurrent uploads** when pushing a batch — compact 720p FastStart clips upload ~3–4× faster and play immediately online); re-read live tracker row IDs right before writing to prevent misalignment.
3. **Teardown checklist**:
   - Send `act.sh "stop"` to finish the XCUITest session cleanly.
   - Reset [qa_proxy.mjs](../scripts/qa_proxy.mjs) (`/__qa/reset`) and stop background daemons.
   - Restore non-prod database rows and temporary debug flags from your pre-run backup.
   - Remove temporary verification worktrees and scratch driver edits.
