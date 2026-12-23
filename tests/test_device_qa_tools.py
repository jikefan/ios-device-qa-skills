"""Unit tests for all iOS & Android Device QA tools (cross-platform, zero hardware required)."""
import http.server
import io
import json
import plistlib
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "skills/ios-device-qa/scripts"
sys.path.insert(0, str(SCRIPTS))

import analyze_video  # noqa: E402
import build_montage  # noqa: E402
import pack_report  # noqa: E402
import patch_xctestrun  # noqa: E402
import run_scenario  # noqa: E402
import screen  # noqa: E402


class DeviceQaToolsTests(unittest.TestCase):
    def test_patch_xctestrun_v1(self):
        v1 = {
            "__xctestrun_metadata__": {"FormatVersion": 1},
            "DemoUITests": {
                "TestBundlePath": "__TESTHOST__/PlugIns/DemoUITests.xctest",
                "EnvironmentVariables": {"EXISTING": "1"},
            },
        }
        patched, count = patch_xctestrun.patch_xctestrun_data(
            v1, env_overrides={"TARGET_BUNDLE_ID": "com.example.app"}
        )
        self.assertEqual(count, 1)
        tgt = patched["DemoUITests"]
        self.assertEqual(tgt["SystemAttachmentLifetime"], "keepAlways")
        self.assertEqual(tgt["UserAttachmentLifetime"], "keepAlways")
        self.assertEqual(tgt["EnvironmentVariables"]["EXISTING"], "1")
        self.assertEqual(tgt["EnvironmentVariables"]["TARGET_BUNDLE_ID"], "com.example.app")

    def test_patch_xctestrun_v2(self):
        v2 = {
            "__xctestrun_metadata__": {"FormatVersion": 2},
            "TestConfigurations": [
                {
                    "Name": "Default",
                    "TestTargets": [
                        {"BlueprintName": "UITargetA"},
                        {"BlueprintName": "UITargetB", "EnvironmentVariables": {"FOO": "bar"}},
                    ],
                }
            ],
        }
        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp) / "in.xctestrun"
            dst = Path(tmp) / "out.xctestrun"
            src.write_bytes(plistlib.dumps(v2))
            rc = patch_xctestrun.main(
                ["--input", str(src), "--output", str(dst), "--env", "TARGET_BUNDLE_ID=com.example.v2"]
            )
            self.assertEqual(rc, 0)
            loaded = plistlib.loads(dst.read_bytes())
            targets = loaded["TestConfigurations"][0]["TestTargets"]
            self.assertEqual(len(targets), 2)
            for tgt in targets:
                self.assertEqual(tgt["SystemAttachmentLifetime"], "keepAlways")
                self.assertEqual(tgt["UserAttachmentLifetime"], "keepAlways")
                self.assertEqual(tgt["EnvironmentVariables"]["TARGET_BUNDLE_ID"], "com.example.v2")

    def test_screen_save_thumbnail_with_grid_overlay(self):
        solid = Image.new("RGB", (1170, 2532), (240, 240, 240))
        buf = io.BytesIO()
        solid.save(buf, format="PNG")
        with tempfile.TemporaryDirectory() as tmp:
            plain_jpg = Path(tmp) / "plain.jpg"
            grid_jpg = Path(tmp) / "grid.jpg"
            w1, h1 = screen.save_thumbnail(buf.getvalue(), plain_jpg, max_size=(365, 620), fmt="JPEG", grid=False)
            w2, h2 = screen.save_thumbnail(buf.getvalue(), grid_jpg, max_size=(365, 620), fmt="JPEG", grid=True)
            self.assertEqual((w1, h1), (w2, h2))
            self.assertLessEqual(w2, 365)
            self.assertLessEqual(h2, 620)
            # Grid overlay adds visible ruler lines & labels, so JPEG must be larger than solid image.
            self.assertGreater(grid_jpg.stat().st_size, plain_jpg.stat().st_size)

    def test_act_sh_dry_run_ios_and_android_with_timeline(self):
        with tempfile.TemporaryDirectory() as tmp:
            tl = Path(tmp) / "timeline.jsonl"
            ios_res = subprocess.run(
                [
                    "bash",
                    str(SCRIPTS / "act.sh"),
                    "--platform", "ios",
                    "--device", "sample-device",
                    "--runner", "com.example.DriverUITests.xctrunner",
                    "--wait",
                    "--timeline", str(tl),
                    "--dry-run",
                    "tap 195 422",
                    "type hello world",
                    "home",
                    "openurl myapp://home",
                    "shot check",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("PAYLOAD:", ios_res.stdout)
            self.assertIn("ACK_POLL: Documents/device_qa_ack", ios_res.stdout)
            self.assertIn("type hello world", ios_res.stdout)
            self.assertIn("openurl myapp://home", ios_res.stdout)

            and_res = subprocess.run(
                [
                    "bash",
                    str(SCRIPTS / "act.sh"),
                    "--platform", "android",
                    "--device", "emulator-5554",
                    "--timeline", str(tl),
                    "--dry-run",
                    "tapn 0.5 0.5",
                    "type hi there",
                    "home",
                    "openurl myapp://home",
                ],
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertIn("PLATFORM: android", and_res.stdout)
            self.assertIn("shell input tap 540 1200", and_res.stdout)
            self.assertIn("input keyevent 3", and_res.stdout)
            self.assertIn("am start -a android.intent.action.VIEW", and_res.stdout)

            rows = [json.loads(line) for line in tl.read_text(encoding="utf-8").splitlines() if line.strip()]
            self.assertEqual(len(rows), 2)
            self.assertEqual(rows[0]["platform"], "ios")
            self.assertEqual(rows[1]["platform"], "android")

    def test_help_and_setup_dry_run(self):
        for script in ("run_record.sh", "record_android.sh"):
            res = subprocess.run(["bash", str(SCRIPTS / script), "--help"], capture_output=True, text=True, check=True)
            self.assertIn("Usage:", res.stdout)

        setup_res = subprocess.run(
            ["bash", str(SCRIPTS / "setup_driver.sh"), "--target-bundle", "com.example.app", "--dry-run"],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertIn("DRY_RUN SETUP PLAN:", setup_res.stdout)
        self.assertIn("com.example.app", setup_res.stdout)

    def test_build_montage_smart_mode_collapses_idle_and_stamps_watermark(self):
        with tempfile.TemporaryDirectory() as tmp:
            frames_dir = Path(tmp) / "frames"
            frames_dir.mkdir()
            # 0..3000ms static dark, 3500ms sudden bright transition, 4000..7000ms static bright
            for ms in (0, 1000, 2000, 3000):
                Image.new("RGB", (390, 844), (20, 20, 24)).save(frames_dir / f"{ms:08d}.png")
            Image.new("RGB", (390, 844), (240, 240, 245)).save(frames_dir / "00003500.png")
            for ms in (4000, 5000, 6000, 7000):
                Image.new("RGB", (390, 844), (240, 240, 245)).save(frames_dir / f"{ms:08d}.png")

            raw = build_montage._collect_existing_frames(frames_dir, max_frames=12, smart=True)
            selected = build_montage.select_smart_keyframes(raw, max_frames=8, diff_threshold=6.0, min_idle_sec=2.0)
            self.assertLess(len(selected), len(raw))
            self.assertTrue(any("idle +" in item[2] for item in selected))

            tl = Path(tmp) / "timeline.jsonl"
            tl.write_text(
                json.dumps({"ts_epoch_ms": 1000, "commands": ["tapn 0.5 0.5"]}) + "\n"
                + json.dumps({"ts_epoch_ms": 4500, "commands": ["tapn 0.8 0.9"]}) + "\n",
                encoding="utf-8",
            )
            out_jpg = Path(tmp) / "smart.jpg"
            rc = build_montage.main([
                "--frames-dir", str(frames_dir),
                "--mode", "smart",
                "--title", "Smart Sheet",
                "--timeline", str(tl),
                "--video-start-epoch-ms", "1000",
                "--cols", "3",
                "--thumb-w", "220",
                str(out_jpg),
            ])
            self.assertEqual(rc, 0)
            self.assertTrue(out_jpg.exists() and out_jpg.stat().st_size > 0)

    def test_analyze_video_detects_latency_and_replay_bursts(self):
        # 0.0..1.0 dark -> click at 1.0 -> 1.2 bright change -> 1.4..2.2 bright settled
        # -> 3.0 sudden dark burst (replay!) -> 3.2..3.8 dark settled
        dark = Image.new("L", (96, 192), 15)
        mid = Image.new("L", (96, 192), 120)
        bright = Image.new("L", (96, 192), 235)
        series = [
            (0.0, dark), (0.2, dark), (0.4, dark), (0.6, dark), (0.8, dark), (1.0, dark),
            (1.2, mid), (1.4, bright), (1.6, bright), (1.8, bright), (2.0, bright), (2.2, bright),
            (2.4, bright), (2.6, bright), (2.8, bright),
            (3.0, dark), (3.2, dark), (3.4, dark), (3.6, dark), (3.8, dark),
        ]
        report = analyze_video.analyze_frame_series(
            series,
            clicks_sec=[1.0],
            change_threshold=2.5,
            settle_threshold=0.8,
            settle_hold_sec=0.4,
            replay_gap_sec=0.6,
        )
        self.assertEqual(report["frame_count"], len(series))
        self.assertEqual(len(report["motion_bursts"]), 2)
        self.assertTrue(report["replay_suspected"])
        cm = report["click_metrics"][0]
        self.assertAlmostEqual(cm["first_paint_ms"], 200.0, delta=5.0)
        self.assertAlmostEqual(cm["settle_ms"], 600.0, delta=5.0)

    def test_qa_proxy_static_throttle_fault_reset_and_secret_hygiene(self):
        class StubHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                body = json.dumps({"ok": True, "path": self.path}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format, *args):
                return

        with socketserver.TCPServer(("127.0.0.1", 0), StubHandler) as upstream:
            up_port = upstream.server_address[1]
            up_thread = threading.Thread(target=upstream.serve_forever, daemon=True)
            up_thread.start()

            with tempfile.TemporaryDirectory() as tmp:
                dist = Path(tmp) / "dist"
                dist.mkdir()
                (dist / "index.html").write_text("<h1>hello-qa</h1>", encoding="utf-8")

                # Pick an ephemeral port for qa_proxy.mjs
                with socketserver.TCPServer(("127.0.0.1", 0), StubHandler) as tmp_sock:
                    proxy_port = tmp_sock.server_address[1]

                proc = subprocess.Popen(
                    [
                        "node",
                        str(SCRIPTS / "qa_proxy.mjs"),
                        "--upstream", f"http://127.0.0.1:{up_port}",
                        "--dist", str(dist),
                        "--host", "127.0.0.1",
                        "--port", str(proxy_port),
                    ],
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    text=True,
                )
                try:
                    base = f"http://127.0.0.1:{proxy_port}"
                    # Wait until ready
                    for _ in range(40):
                        try:
                            with urllib.request.urlopen(f"{base}/__qa/status", timeout=1) as resp:
                                if resp.status == 200:
                                    break
                        except Exception:
                            time.sleep(0.05)

                    # 1. Static serving
                    html = urllib.request.urlopen(f"{base}/app/").read().decode("utf-8")
                    self.assertIn("hello-qa", html)

                    # 2. Normal proxy with Authorization header (must never be logged!)
                    secret_val = "super-secret-qa-token-xyz987"
                    req = urllib.request.Request(f"{base}/api/ping", headers={"Authorization": f"Bearer {secret_val}"})
                    data = json.loads(urllib.request.urlopen(req).read().decode("utf-8"))
                    self.assertEqual(data, {"ok": True, "path": "/api/ping"})

                    # 3. Inject 1-shot 502 fault
                    fault_req = urllib.request.Request(
                        f"{base}/__qa/fault",
                        data=json.dumps({"status": 502, "pathPrefix": "/api/fail", "count": 1}).encode("utf-8"),
                        method="POST",
                        headers={"Content-Type": "application/json"},
                    )
                    urllib.request.urlopen(fault_req).read()
                    with self.assertRaises(urllib.error.HTTPError) as ctx:
                        urllib.request.urlopen(f"{base}/api/fail")
                    self.assertEqual(ctx.exception.code, 502)
                    # Second call passes through after count=1 expires
                    ok_after = json.loads(urllib.request.urlopen(f"{base}/api/fail").read().decode("utf-8"))
                    self.assertTrue(ok_after["ok"])

                    # 4. Inject latency throttle
                    th_req = urllib.request.Request(
                        f"{base}/__qa/throttle",
                        data=json.dumps({"delayMs": 150, "pathPrefix": "/api/slow"}).encode("utf-8"),
                        method="POST",
                        headers={"Content-Type": "application/json"},
                    )
                    urllib.request.urlopen(th_req).read()
                    t0 = time.monotonic()
                    urllib.request.urlopen(f"{base}/api/slow").read()
                    self.assertGreaterEqual((time.monotonic() - t0) * 1000.0, 120.0)

                    # 5. Reset clears rules
                    reset_req = urllib.request.Request(f"{base}/__qa/reset", data=b"{}", method="POST")
                    urllib.request.urlopen(reset_req).read()
                    status = json.loads(urllib.request.urlopen(f"{base}/__qa/status").read().decode("utf-8"))
                    self.assertIsNone(status["throttle"])
                    self.assertEqual(status["faults"], [])
                finally:
                    proc.terminate()
                    out, err = proc.communicate(timeout=5)
                    self.assertNotIn("super-secret-qa-token-xyz987", out)
                    self.assertNotIn("super-secret-qa-token-xyz987", err)
            upstream.shutdown()

    def test_run_scenario_dry_run_and_pack_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "out"
            scenario_file = Path(tmp) / "case01.yaml"
            scenario_file.write_text(
                """
name: "Save Loading Check"
issue_id: "QA-101"
platform: ios
record:
  enabled: true
  mode: usb
  seconds: 30
steps:
  - probe: before_tap
    grid: true
  - act:
      - "tapn 0.5 0.5"
    wait: true
  - sleep: 2.0
analyze:
  enabled: true
  max_first_paint_ms: 400
""",
                encoding="utf-8",
            )
            rc = run_scenario.main([str(scenario_file), "--out-dir", str(out_dir), "--dry-run"])
            self.assertEqual(rc, 0)
            plan = json.loads((out_dir / "plans/QA-101_plan.json").read_text(encoding="utf-8"))
            self.assertEqual(len(plan["steps"]), 3)
            self.assertIn("--grid", plan["steps"][0]["cmd"])

            results_dir = out_dir / "results"
            results_dir.mkdir(parents=True)
            (results_dir / "QA-101_result.json").write_text(
                json.dumps({
                    "issue_id": "QA-101",
                    "name": "Save Loading Check",
                    "platform": "ios",
                    "status": "PASS",
                    "duration_sec": 12.4,
                    "montage": str(out_dir / "montages/QA-101.jpg"),
                    "video": str(out_dir / "videos/QA-101.mp4"),
                    "metrics": {
                        "duration_sec": 10.0,
                        "effective_fps": 10.0,
                        "max_jank_ms": 110.0,
                        "replay_suspected": False,
                        "motion_bursts": [{"start_sec": 1.2, "end_sec": 1.6, "peak_mae": 22.1}],
                        "click_metrics": [{"click_t_sec": 1.0, "first_paint_ms": 180.0, "settle_ms": 620.0}],
                    },
                }),
                encoding="utf-8",
            )
            report_path = out_dir / "REPORT.md"
            rep_rc = pack_report.main([
                "--results-dir", str(results_dir),
                "--title", "Batch QA",
                "--build", "1.0.0",
                "--commit", "abc1234",
                "--device", "iPhone Test",
                "--out", str(report_path),
            ])
            self.assertEqual(rep_rc, 0)
            text = report_path.read_text(encoding="utf-8")
            self.assertIn("QA-101", text)
            self.assertIn("180.0 ms", text)
            self.assertIn("620.0 ms", text)
            self.assertIn("montages/QA-101.jpg", text)


if __name__ == "__main__":
    unittest.main()
