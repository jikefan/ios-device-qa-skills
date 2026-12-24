"""Unit tests for all iOS & Android Device QA tools (cross-platform, zero hardware required)."""
import http.server
import io
import json
import os
import plistlib
import socket
import socketserver
import struct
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


def _pick_free_port() -> int:
    class _Noop(http.server.BaseHTTPRequestHandler):
        pass

    with socketserver.TCPServer(("127.0.0.1", 0), _Noop) as s:
        return s.server_address[1]


class DeviceQaToolsTests(unittest.TestCase):
    def test_embedded_xcodeproj_template_exists(self):
        pbx = SCRIPTS / "driver-template/DeviceQADriver.xcodeproj/project.pbxproj"
        scheme = SCRIPTS / "driver-template/DeviceQADriver.xcodeproj/xcshareddata/xcschemes/DeviceQADriverUITests.xcscheme"
        self.assertTrue(pbx.is_file())
        self.assertTrue(scheme.is_file())
        text = pbx.read_text(encoding="utf-8")
        self.assertIn("DeviceQADriverHost", text)
        self.assertIn("DeviceQADriverUITests", text)
        self.assertIn("InteractiveDeviceDriverTests.swift", text)
        for plist_rel in ("driver-template/HostApp/Info.plist", "driver-template/UITests/Info.plist"):
            plist_data = plistlib.loads((SCRIPTS / plist_rel).read_bytes())
            ats = plist_data.get("NSAppTransportSecurity", {})
            self.assertTrue(ats.get("NSAllowsLocalNetworking"), f"Missing NSAllowsLocalNetworking in {plist_rel}")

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

    def test_screen_save_thumbnail_with_grid_overlay_and_stub_recorder(self):
        solid = Image.new("RGB", (1170, 2532), (240, 240, 240))
        buf = io.BytesIO()
        solid.save(buf, format="PNG")
        with tempfile.TemporaryDirectory() as tmp:
            plain_jpg = Path(tmp) / "plain.jpg"
            grid_jpg = Path(tmp) / "grid.jpg"
            w1, h1 = screen.save_thumbnail(buf.getvalue(), plain_jpg, max_size=(365, 620), fmt="JPEG", grid=False)
            w2, h2 = screen.save_thumbnail(buf.getvalue(), grid_jpg, max_size=(365, 620), fmt="JPEG", grid=True)
            self.assertEqual((w1, h1), (w2, h2))
            self.assertGreater(grid_jpg.stat().st_size, plain_jpg.stat().st_size)

            # Verify --backend record_iphone invokes --snapshot and generates grid thumbnail
            src_png = Path(tmp) / "src.png"
            src_png.write_bytes(buf.getvalue())
            stub = Path(tmp) / "stub_recorder.py"
            stub.write_text(
                f"#!/usr/bin/env python3\nimport shutil, sys\nidx = sys.argv.index('--snapshot')\nshutil.copy('{src_png.as_posix()}', sys.argv[idx+1])\n",
                encoding="utf-8",
            )
            os.chmod(stub, 0o755)
            out_pfx = Path(tmp) / "snap"
            rc = screen.main(["--out", str(out_pfx), "--backend", "record_iphone", "--recorder-bin", str(stub), "--grid"])
            self.assertEqual(rc, 0)
            self.assertTrue(Path(f"{out_pfx}.png").is_file())
            self.assertTrue(Path(f"{out_pfx}-small.jpg").is_file())

    def test_act_sh_dry_run_ios_bridge_and_android(self):
        with tempfile.TemporaryDirectory() as tmp:
            tl = Path(tmp) / "timeline.jsonl"
            bridge_res = subprocess.run(
                [
                    "bash", str(SCRIPTS / "act.sh"),
                    "--bridge", "http://10.1.2.3:4189",
                    "--wait", "--timeline", str(tl), "--dry-run",
                    "tapn 0.5 0.5", "type hello",
                ],
                capture_output=True, text=True, check=True,
            )
            self.assertIn("TRANSPORT: http_bridge", bridge_res.stdout)
            self.assertIn("http://127.0.0.1:4189/cmd?wait=1", bridge_res.stdout)

            and_res = subprocess.run(
                [
                    "bash", str(SCRIPTS / "act.sh"),
                    "--platform", "android", "--device", "emulator-5554",
                    "--timeline", str(tl), "--dry-run",
                    "tapn 0.5 0.5", "home", "openurl myapp://home",
                ],
                capture_output=True, text=True, check=True,
            )
            self.assertIn("PLATFORM: android", and_res.stdout)
            self.assertIn("shell input tap 540 1200", and_res.stdout)

            rows = [json.loads(line) for line in tl.read_text(encoding="utf-8").splitlines() if line.strip()]
            self.assertEqual(len(rows), 2)

    def test_driver_bridge_live_roundtrip_and_act_sh_integration(self):
        port = _pick_free_port()
        secret = "bridge-secret-token-abc123"
        proc = subprocess.Popen(
            ["node", str(SCRIPTS / "driver_bridge.mjs"), "--host", "127.0.0.1", "--port", str(port), "--token", secret, "--no-state-file"],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        try:
            base = f"http://127.0.0.1:{port}"
            for _ in range(40):
                try:
                    with urllib.request.urlopen(f"{base}/status", timeout=1) as resp:
                        if resp.status == 200:
                            break
                except Exception:
                    time.sleep(0.05)

            # Wrong token must fail with 401
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(f"{base}/poll?token=wrong&timeoutMs=200")
            self.assertEqual(ctx.exception.code, 401)

            # Fake runner thread long-polls /poll and immediately replies /ack
            def fake_runner():
                poll_url = f"{base}/poll?token={secret}&timeoutMs=4000"
                batch = json.loads(urllib.request.urlopen(poll_url, timeout=5).read().decode("utf-8"))
                ack_body = json.dumps({"nonce": batch["nonce"], "status": "ok", "commands": batch["commands"]}).encode("utf-8")
                ack_req = urllib.request.Request(
                    f"{base}/ack?token={secret}",
                    data=ack_body,
                    method="POST",
                    headers={"Content-Type": "application/json"},
                )
                urllib.request.urlopen(ack_req, timeout=5).read()

            t = threading.Thread(target=fake_runner, daemon=True)
            t.start()
            time.sleep(0.1)

            with tempfile.TemporaryDirectory() as tmp:
                tl = Path(tmp) / "tl.jsonl"
                res = subprocess.run(
                    [
                        "bash", str(SCRIPTS / "act.sh"),
                        "--bridge", base, "--wait", "--timeline", str(tl),
                        "tapn 0.5 0.5",
                    ],
                    capture_output=True, text=True, check=True,
                )
                ack = json.loads(res.stdout)
                self.assertEqual(ack["status"], "ok")
                self.assertEqual(ack["commands"], ["tapn 0.5 0.5"])
                self.assertTrue(tl.is_file())
            t.join(timeout=3)
        finally:
            proc.terminate()
            out, err = proc.communicate(timeout=5)
            self.assertNotIn(secret, out)
            self.assertNotIn(secret, err)

    def test_doctor_setup_and_record_and_inspect_dry_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            doc_res = subprocess.run(
                ["bash", str(SCRIPTS / "doctor.sh"), "--cache-dir", tmp, "--no-compile", "--json"],
                capture_output=True, text=True, check=True,
            )
            info = json.loads(doc_res.stdout)
            self.assertIn("tools", info)
            self.assertIn("ios", info)
            self.assertIn("extractor_bin", info["ios"])
            self.assertIn("driver_stale", info["ios"])
            self.assertIn("driver_usb_ready", info["ios"])
            self.assertIn("driver_bridge", info["ios"])
            self.assertFalse(info["ios"]["driver_cached"])
            self.assertTrue((SCRIPTS / "extract_frames.swift").is_file())

            # Mock stale driver lacking DRIVER_USB_PORT -> doctor must report driver_stale=True
            drv_dir = Path(tmp) / "driver"
            (drv_dir / "ui-derived/Build/Products").mkdir(parents=True)
            (drv_dir / ".env.device").write_text("export PLATFORM=ios\n", encoding="utf-8")
            (drv_dir / "ui-derived/Build/Products/patched.xctestrun").write_text("<plist><dict/></plist>\n", encoding="utf-8")
            stale_res = subprocess.run(
                ["bash", str(SCRIPTS / "doctor.sh"), "--cache-dir", tmp, "--no-compile", "--json"],
                capture_output=True, text=True, check=True,
            )
            stale_info = json.loads(stale_res.stdout)
            self.assertTrue(stale_info["ios"]["driver_cached"])
            self.assertFalse(stale_info["ios"]["driver_usb_ready"])
            self.assertTrue(stale_info["ios"]["driver_stale"])

            setup_res = subprocess.run(
                ["bash", str(SCRIPTS / "setup_driver.sh"), "--target-bundle", "com.example.app", "--dry-run"],
                capture_output=True, text=True, check=True,
            )
            self.assertIn("NOT REQUIRED", setup_res.stdout)
            self.assertIn("DeviceQADriver.xcodeproj", setup_res.stdout)

            env_with_coredevice = dict(os.environ, DEVICE_ID="COREDEVICE-UUID-SHOULD-NOT-LEAK")
            rai_res = subprocess.run(
                [
                    "bash", str(SCRIPTS / "record_and_inspect.sh"),
                    "--id", "demo01", "--out-dir", tmp, "--dry-run", "--", "tapn 0.5 0.5",
                ],
                capture_output=True, text=True, check=True, env=env_with_coredevice,
            )
            plan = json.loads(rai_res.stdout)
            self.assertTrue(plan["dry_run"])
            self.assertEqual(plan["commands"], ["tapn 0.5 0.5"])
            self.assertTrue(plan["wait_ack"])
            self.assertTrue(plan["video"].endswith("/demo01.mp4"), plan["video"])
            self.assertNotIn("COREDEVICE-UUID-SHOULD-NOT-LEAK", plan["record_cmd"])

            # Unknown option must fail loudly with exit code 2 (never silently swallowed)
            bad_res = subprocess.run(
                ["bash", str(SCRIPTS / "record_and_inspect.sh"), "--unknown-flag", "foo", "--", "tapn 0.5 0.5"],
                capture_output=True, text=True,
            )
            self.assertEqual(bad_res.returncode, 2)

            # act.sh auto-discovers live bridge.json from IOS_QA_CACHE_DIR
            bridge_state = Path(tmp) / "bridge.json"
            bridge_state.write_text(
                json.dumps({"url": "http://127.0.0.1:4999", "lanUrl": "http://10.0.0.2:4999", "pid": os.getpid()}),
                encoding="utf-8",
            )
            auto_env = dict(os.environ, IOS_QA_CACHE_DIR=tmp)
            auto_env.pop("DRIVER_BRIDGE_URL", None)
            auto_res = subprocess.run(
                ["bash", str(SCRIPTS / "act.sh"), "--dry-run", "tapn 0.5 0.5"],
                capture_output=True, text=True, check=True, env=auto_env,
            )
            self.assertIn("TRANSPORT: http_bridge", auto_res.stdout)
            self.assertIn("http://127.0.0.1:4999/cmd?wait=0", auto_res.stdout)

    def test_build_montage_smart_mode_collapses_idle_and_stamps_watermark(self):
        with tempfile.TemporaryDirectory() as tmp:
            frames_dir = Path(tmp) / "frames"
            frames_dir.mkdir()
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
                json.dumps({"ts_epoch_ms": 1000, "commands": ["tapn 0.5 0.5"]}) + "\n",
                encoding="utf-8",
            )
            out_jpg = Path(tmp) / "smart.jpg"
            rc = build_montage.main([
                "--frames-dir", str(frames_dir), "--mode", "smart",
                "--title", "Smart Sheet", "--timeline", str(tl),
                "--video-start-epoch-ms", "1000", "--cols", "3", "--thumb-w", "220", str(out_jpg),
            ])
            self.assertEqual(rc, 0)
            self.assertTrue(out_jpg.exists() and out_jpg.stat().st_size > 0)

    def test_analyze_video_detects_latency_and_replay_bursts(self):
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
            series, clicks_sec=[1.0], change_threshold=2.5, settle_threshold=0.8, settle_hold_sec=0.4, replay_gap_sec=0.6
        )
        self.assertEqual(len(report["motion_bursts"]), 2)
        self.assertTrue(report["replay_suspected"])
        self.assertAlmostEqual(report["click_metrics"][0]["first_paint_ms"], 200.0, delta=5.0)
        self.assertAlmostEqual(report["click_metrics"][0]["settle_ms"], 600.0, delta=5.0)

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
            threading.Thread(target=upstream.serve_forever, daemon=True).start()
            with tempfile.TemporaryDirectory() as tmp:
                dist = Path(tmp) / "dist"
                dist.mkdir()
                (dist / "index.html").write_text("<h1>hello-qa</h1>", encoding="utf-8")
                proxy_port = _pick_free_port()
                proc = subprocess.Popen(
                    [
                        "node", str(SCRIPTS / "qa_proxy.mjs"),
                        "--upstream", f"http://127.0.0.1:{up_port}",
                        "--dist", str(dist), "--host", "127.0.0.1", "--port", str(proxy_port),
                    ],
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                )
                try:
                    base = f"http://127.0.0.1:{proxy_port}"
                    for _ in range(40):
                        try:
                            with urllib.request.urlopen(f"{base}/__qa/status", timeout=1) as resp:
                                if resp.status == 200:
                                    break
                        except Exception:
                            time.sleep(0.05)

                    self.assertIn("hello-qa", urllib.request.urlopen(f"{base}/app/").read().decode("utf-8"))
                    secret_val = "super-secret-qa-token-xyz987"
                    req = urllib.request.Request(f"{base}/api/ping", headers={"Authorization": f"Bearer {secret_val}"})
                    self.assertEqual(json.loads(urllib.request.urlopen(req).read().decode("utf-8")), {"ok": True, "path": "/api/ping"})

                    fault_req = urllib.request.Request(
                        f"{base}/__qa/fault",
                        data=json.dumps({"status": 502, "pathPrefix": "/api/fail", "count": 1}).encode("utf-8"),
                        method="POST", headers={"Content-Type": "application/json"},
                    )
                    urllib.request.urlopen(fault_req).read()
                    with self.assertRaises(urllib.error.HTTPError) as ctx:
                        urllib.request.urlopen(f"{base}/api/fail")
                    self.assertEqual(ctx.exception.code, 502)
                    self.assertTrue(json.loads(urllib.request.urlopen(f"{base}/api/fail").read().decode("utf-8"))["ok"])

                    th_req = urllib.request.Request(
                        f"{base}/__qa/throttle",
                        data=json.dumps({"delayMs": 150, "pathPrefix": "/api/slow"}).encode("utf-8"),
                        method="POST", headers={"Content-Type": "application/json"},
                    )
                    urllib.request.urlopen(th_req).read()
                    t0 = time.monotonic()
                    urllib.request.urlopen(f"{base}/api/slow").read()
                    self.assertGreaterEqual((time.monotonic() - t0) * 1000.0, 120.0)

                    urllib.request.urlopen(urllib.request.Request(f"{base}/__qa/reset", data=b"{}", method="POST")).read()
                    status = json.loads(urllib.request.urlopen(f"{base}/__qa/status").read().decode("utf-8"))
                    self.assertIsNone(status["throttle"])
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
                "name: Save Check\nissue_id: QA-101\nplatform: ios\nsteps:\n  - probe: before\n    grid: true\n  - act: ['tapn 0.5 0.5']\n    wait: true\n",
                encoding="utf-8",
            )
            self.assertEqual(run_scenario.main([str(scenario_file), "--out-dir", str(out_dir), "--dry-run"]), 0)
            results_dir = out_dir / "results"
            results_dir.mkdir(parents=True)
            (results_dir / "QA-101_result.json").write_text(
                json.dumps({"issue_id": "QA-101", "name": "Save Check", "platform": "ios", "status": "PASS", "duration_sec": 8.0}),
                encoding="utf-8",
            )
            report_path = out_dir / "REPORT.md"
            self.assertEqual(pack_report.main(["--results-dir", str(results_dir), "--out", str(report_path)]), 0)
            self.assertIn("QA-101", report_path.read_text(encoding="utf-8"))

    def test_capture_daemon_fast_path_and_fallback(self):
        solid = Image.new("RGB", (390, 844), (30, 140, 220))
        img_buf = io.BytesIO()
        solid.save(img_buf, format="JPEG", quality=85)
        img_bytes = img_buf.getvalue()
        hits = {"snapshot": 0, "paths": []}

        class DaemonHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path.startswith("/health"):
                    body = json.dumps({"ok": True, "ready": True, "recording": False}).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                elif self.path.startswith("/snapshot"):
                    hits["snapshot"] += 1
                    hits["paths"].append(self.path)
                    self.send_response(200)
                    self.send_header("Content-Type", "image/jpeg")
                    self.send_header("Content-Length", str(len(img_bytes)))
                    self.end_headers()
                    self.wfile.write(img_bytes)
                else:
                    self.send_response(404)
                    self.end_headers()

            def log_message(self, format, *args):
                return

        with socketserver.TCPServer(("127.0.0.1", 0), DaemonHandler) as daemon:
            d_port = daemon.server_address[1]
            daemon_url = f"http://127.0.0.1:{d_port}"
            threading.Thread(target=daemon.serve_forever, daemon=True).start()
            try:
                with tempfile.TemporaryDirectory() as tmp:
                    # 1) Live daemon fast path sends max_height=640 by default and skips one-shot stub
                    out1 = Path(tmp) / "fast"
                    rc = screen.main(["--out", str(out1), "--backend", "auto", "--daemon-url", daemon_url, "--grid"])
                    self.assertEqual(rc, 0)
                    self.assertEqual(hits["snapshot"], 1)
                    self.assertIn("max_height=640", hits["paths"][0])
                    self.assertTrue(Path(f"{out1}-small.jpg").is_file())

                    # 1b) --full-res omits max_height
                    out1b = Path(tmp) / "full"
                    rc1b = screen.main(["--out", str(out1b), "--backend", "auto", "--daemon-url", daemon_url, "--full-res"])
                    self.assertEqual(rc1b, 0)
                    self.assertNotIn("max_height=", hits["paths"][1])

                    # 2) Dry-run record_and_inspect selects capture_daemon transport, propagates --hd & --bridge
                    rai_res = subprocess.run(
                        [
                            "bash", str(SCRIPTS / "record_and_inspect.sh"),
                            "--id", "d01", "--out-dir", tmp,
                            "--capture-daemon", daemon_url, "--bridge", "http://127.0.0.1:4189",
                            "--hd", "--dry-run", "--", "tapn 0.5 0.5",
                        ],
                        capture_output=True, text=True, check=True,
                    )
                    plan = json.loads(rai_res.stdout)
                    self.assertEqual(plan["record_transport"], "capture_daemon")
                    self.assertEqual(plan["capture_daemon"], daemon_url)
                    self.assertEqual(plan["bridge"], "http://127.0.0.1:4189")
                    self.assertTrue(plan["wait_ack"])
                    self.assertTrue(plan["video"].endswith("/d01.mp4"), plan["video"])
                    self.assertTrue(plan["hd"])
                    self.assertIn("--hd", plan["record_cmd"])

                    # 3) Dead daemon URL must transparently fall back to one-shot record_iphone stub
                    dead_port = _pick_free_port()
                    src_png = Path(tmp) / "src.png"
                    solid.save(src_png, format="PNG")
                    stub = Path(tmp) / "stub_rec.py"
                    stub.write_text(
                        f"#!/usr/bin/env python3\nimport shutil, sys\nidx = sys.argv.index('--snapshot')\nshutil.copy('{src_png.as_posix()}', sys.argv[idx+1])\n",
                        encoding="utf-8",
                    )
                    os.chmod(stub, 0o755)
                    out2 = Path(tmp) / "fallback"
                    rc2 = screen.main([
                        "--out", str(out2), "--backend", "auto",
                        "--daemon-url", f"http://127.0.0.1:{dead_port}",
                        "--recorder-bin", str(stub), "--grid",
                    ])
                    self.assertEqual(rc2, 0)
                    self.assertTrue(Path(f"{out2}-small.jpg").is_file())
            finally:
                daemon.shutdown()

    def test_driver_bridge_usb_first_then_wifi_fallback(self):
        if not hasattr(socket, "AF_UNIX"):
            self.skipTest("AF_UNIX not available on this platform")

        secret = "usb-wifi-secret-token-xyz789"
        usb_state = {"alive": True, "cmds": []}

        class MockDeviceHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                if self.headers.get("X-Bridge-Token") != secret:
                    self.send_response(401)
                    self.end_headers()
                    return
                if self.path == "/health":
                    body = json.dumps({"ok": True, "transport": "usb"}).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404)
                    self.end_headers()

            def do_POST(self):
                if self.headers.get("X-Bridge-Token") != secret:
                    self.send_response(401)
                    self.end_headers()
                    return
                length = int(self.headers.get("Content-Length") or 0)
                payload = json.loads(self.rfile.read(length).decode("utf-8"))
                usb_state["cmds"].append(payload["commands"])
                ack = {
                    "nonce": payload["nonce"],
                    "status": "ok",
                    "via": "usb",
                    "commands": payload["commands"],
                }
                body = json.dumps(ack).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, format, *args):
                return

        def _send_mux(conn, xml_str, tag):
            data = xml_str.encode("utf-8")
            conn.sendall(struct.pack("<IIII", 16 + len(data), 1, 8, tag) + data)

        def _recv_mux(conn):
            hdr = b""
            while len(hdr) < 16:
                chunk = conn.recv(16 - len(hdr))
                if not chunk:
                    return None, None
                hdr += chunk
            total_len, _ver, _mtype, tag = struct.unpack("<IIII", hdr)
            body = b""
            while len(body) < total_len - 16:
                chunk = conn.recv(total_len - 16 - len(body))
                if not chunk:
                    return None, None
                body += chunk
            return tag, body.decode("utf-8")

        def _relay(a, b):
            try:
                while True:
                    data = a.recv(4096)
                    if not data:
                        break
                    b.sendall(data)
            except Exception:
                pass
            finally:
                for s in (a, b):
                    try:
                        s.close()
                    except Exception:
                        pass

        with socketserver.TCPServer(("127.0.0.1", 0), MockDeviceHandler) as mock_dev, tempfile.TemporaryDirectory() as tmp:
            dev_port = mock_dev.server_address[1]
            threading.Thread(target=mock_dev.serve_forever, daemon=True).start()
            mux_path = str(Path(tmp) / "usbmuxd.sock")
            mux_srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            mux_srv.bind(mux_path)
            mux_srv.listen(8)
            stop_mux = threading.Event()

            def _serve_mux():
                mux_srv.settimeout(0.2)
                while not stop_mux.is_set():
                    try:
                        conn, _ = mux_srv.accept()
                    except socket.timeout:
                        continue
                    except OSError:
                        break

                    def _handle(c):
                        tag, xml = _recv_mux(c)
                        if not xml:
                            c.close()
                            return
                        if "ListDevices" in xml:
                            resp = (
                                '<?xml version="1.0" encoding="UTF-8"?>'
                                '<plist version="1.0"><dict><key>DeviceList</key><array><dict>'
                                '<key>DeviceID</key><integer>7</integer><key>MessageType</key><string>Attached</string>'
                                '<key>Properties</key><dict><key>ConnectionType</key><string>USB</string>'
                                '<key>DeviceID</key><integer>7</integer>'
                                '<key>SerialNumber</key><string>SIM-UDID-001</string>'
                                '</dict></dict></array></dict></plist>'
                            )
                            _send_mux(c, resp, tag)
                            c.close()
                        elif "Connect" in xml:
                            if not usb_state["alive"]:
                                resp = '<plist version="1.0"><dict><key>MessageType</key><string>Result</string><key>Number</key><integer>3</integer></dict></plist>'
                                _send_mux(c, resp, tag)
                                c.close()
                                return
                            upstream = socket.create_connection(("127.0.0.1", dev_port), timeout=2.0)
                            resp = '<plist version="1.0"><dict><key>MessageType</key><string>Result</string><key>Number</key><integer>0</integer></dict></plist>'
                            _send_mux(c, resp, tag)
                            threading.Thread(target=_relay, args=(c, upstream), daemon=True).start()
                            threading.Thread(target=_relay, args=(upstream, c), daemon=True).start()
                        else:
                            c.close()

                    threading.Thread(target=_handle, args=(conn,), daemon=True).start()

            threading.Thread(target=_serve_mux, daemon=True).start()
            bridge_port = _pick_free_port()
            proc = subprocess.Popen(
                [
                    "node", str(SCRIPTS / "driver_bridge.mjs"),
                    "--host", "127.0.0.1", "--port", str(bridge_port),
                    "--transport", "auto", "--udid", "SIM-UDID-001",
                    "--usb-device-port", str(dev_port),
                    "--usbmux-socket", mux_path,
                    "--token", secret,
                    "--no-state-file",
                ],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
            )
            try:
                base = f"http://127.0.0.1:{bridge_port}"
                for _ in range(40):
                    try:
                        with urllib.request.urlopen(f"{base}/status", timeout=1) as resp:
                            if resp.status == 200:
                                break
                    except Exception:
                        time.sleep(0.05)

                # 1) USB healthy -> /status reports usb & /cmd executes over USB
                st = json.loads(urllib.request.urlopen(f"{base}/status", timeout=2).read().decode("utf-8"))
                self.assertTrue(st["connected"])
                self.assertEqual(st["transport"], "usb")
                self.assertTrue(st["usb"]["connected"])

                res_usb = subprocess.run(
                    ["bash", str(SCRIPTS / "act.sh"), "--bridge", base, "--wait", "tapn 0.5 0.5"],
                    capture_output=True, text=True, check=True,
                )
                ack_usb = json.loads(res_usb.stdout)
                self.assertEqual(ack_usb["status"], "ok")
                self.assertEqual(ack_usb["via"], "usb")

                # 2) Simulate USB unavailable -> auto fallback to Wi-Fi long-poll
                usb_state["alive"] = False

                def fake_wifi_runner():
                    poll_url = f"{base}/poll?token={secret}&timeoutMs=4000"
                    batch = json.loads(urllib.request.urlopen(poll_url, timeout=5).read().decode("utf-8"))
                    ack_body = json.dumps({
                        "nonce": batch["nonce"],
                        "status": "ok",
                        "via": "wifi",
                        "commands": batch["commands"],
                    }).encode("utf-8")
                    req = urllib.request.Request(
                        f"{base}/ack?token={secret}",
                        data=ack_body, method="POST",
                        headers={"Content-Type": "application/json"},
                    )
                    urllib.request.urlopen(req, timeout=5).read()

                t = threading.Thread(target=fake_wifi_runner, daemon=True)
                t.start()
                time.sleep(0.1)

                res_wifi = subprocess.run(
                    ["bash", str(SCRIPTS / "act.sh"), "--bridge", base, "--wait", "tapn 0.2 0.8"],
                    capture_output=True, text=True, check=True,
                )
                ack_wifi = json.loads(res_wifi.stdout)
                self.assertEqual(ack_wifi["status"], "ok")
                self.assertEqual(ack_wifi["via"], "wifi")
                t.join(timeout=3)
            finally:
                stop_mux.set()
                mux_srv.close()
                proc.terminate()
                out, err = proc.communicate(timeout=5)
                mock_dev.shutdown()
                self.assertNotIn(secret, out)
                self.assertNotIn(secret, err)


if __name__ == "__main__":
    unittest.main()
