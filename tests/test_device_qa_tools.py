"""Unit tests for the companion iOS QA scripts (cross-platform, no device required)."""
import io
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from PIL import Image

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "skills/ios-device-qa/scripts"
sys.path.insert(0, str(SCRIPTS))

import build_montage  # noqa: E402
import patch_xctestrun  # noqa: E402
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
            rc = patch_xctestrun.main(["--input", str(src), "--output", str(dst), "--env", "TARGET_BUNDLE_ID=com.example.v2"])
            self.assertEqual(rc, 0)
            loaded = plistlib.loads(dst.read_bytes())
            targets = loaded["TestConfigurations"][0]["TestTargets"]
            self.assertEqual(len(targets), 2)
            for tgt in targets:
                self.assertEqual(tgt["SystemAttachmentLifetime"], "keepAlways")
                self.assertEqual(tgt["UserAttachmentLifetime"], "keepAlways")
                self.assertEqual(tgt["EnvironmentVariables"]["TARGET_BUNDLE_ID"], "com.example.v2")

    def test_screen_save_thumbnail_downscales_to_compact_jpeg(self):
        big = Image.new("RGB", (1170, 2532), (245, 160, 100))
        buf = io.BytesIO()
        big.save(buf, format="PNG")
        with tempfile.TemporaryDirectory() as tmp:
            out_jpg = Path(tmp) / "probe-small.jpg"
            w, h = screen.save_thumbnail(buf.getvalue(), out_jpg, max_size=(365, 620), fmt="JPEG", quality=78)
            self.assertLessEqual(w, 365)
            self.assertLessEqual(h, 620)
            self.assertTrue(out_jpg.exists())
            self.assertLess(out_jpg.stat().st_size, 30_000)

    def test_build_montage_from_frames_dir_jpg_and_png(self):
        with tempfile.TemporaryDirectory() as tmp:
            frames_dir = Path(tmp) / "frames"
            frames_dir.mkdir()
            for ms, color in [(0, (255, 80, 80)), (500, (80, 255, 80)), (1000, (80, 80, 255)), (1500, (255, 220, 80))]:
                Image.new("RGB", (390, 844), color).save(frames_dir / f"{ms:08d}.png")
            out_jpg = Path(tmp) / "sheet.jpg"
            out_png = Path(tmp) / "sheet.png"
            rc_jpg = build_montage.main(["--frames-dir", str(frames_dir), "--title", "Sample", "--cols", "2", "--thumb-w", "200", str(out_jpg)])
            rc_png = build_montage.main(["--frames-dir", str(frames_dir), "--cols", "4", "--thumb-w", "160", str(out_png)])
            self.assertEqual(rc_jpg, 0)
            self.assertEqual(rc_png, 0)
            self.assertTrue(out_jpg.exists() and out_jpg.stat().st_size > 0)
            self.assertTrue(out_png.exists() and out_png.stat().st_size > 0)
            with Image.open(out_jpg) as img:
                self.assertGreater(img.width, 400)
                self.assertGreater(img.height, 800)

    def test_act_sh_dry_run_and_run_record_help(self):
        act_res = subprocess.run(
            [
                "bash",
                str(SCRIPTS / "act.sh"),
                "--device",
                "sample-device",
                "--runner",
                "com.example.DriverUITests.xctrunner",
                "--dry-run",
                "tap 195 422",
                "wait 0.5",
                "shot check",
            ],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertIn("PAYLOAD:", act_res.stdout)
        self.assertIn("tap 195 422", act_res.stdout)
        self.assertIn("Documents/device_qa_cmd", act_res.stdout)
        self.assertIn("com.example.DriverUITests.xctrunner", act_res.stdout)

        help_res = subprocess.run(
            ["bash", str(SCRIPTS / "run_record.sh"), "--help"],
            capture_output=True,
            text=True,
            check=True,
        )
        self.assertIn("Usage: run_record.sh", help_res.stdout)


if __name__ == "__main__":
    unittest.main()
