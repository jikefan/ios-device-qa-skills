#!/usr/bin/env python3
"""Declarative YAML scenario runner for repeatable iOS & Android video acceptance."""
from __future__ import annotations

import argparse
import json
import signal
import subprocess
import sys
import time
import urllib.request
from pathlib import Path

import yaml

SCRIPTS_DIR = Path(__file__).resolve().parent


def validate_scenario(data: dict) -> list[str]:
    errors: list[str] = []
    if not isinstance(data, dict):
        return ["Scenario YAML must be a mapping"]
    for key in ("name", "issue_id"):
        if not isinstance(data.get(key), str) or not data[key].strip():
            errors.append(f"Missing required string field: {key}")
    platform = data.get("platform", "ios")
    if platform not in {"ios", "android"}:
        errors.append(f"platform must be 'ios' or 'android', got {platform!r}")
    steps = data.get("steps")
    if not isinstance(steps, list) or not steps:
        errors.append("steps must be a non-empty list")
    else:
        for idx, step in enumerate(steps, start=1):
            if not isinstance(step, dict):
                errors.append(f"step #{idx} must be a mapping")
                continue
            known = {"act", "probe", "chaos", "sleep"}
            if not (known & set(step.keys())):
                errors.append(f"step #{idx} must contain one of {sorted(known)}")
    return errors


def build_execution_plan(data: dict, out_dir: Path) -> dict:
    issue_id = data["issue_id"].strip()
    safe_id = "".join(ch if ch.isalnum() or ch in "-_" else "_" for ch in issue_id)
    platform = data.get("platform", "ios")
    rec_cfg = data.get("record") or {}
    mont_cfg = data.get("montage") or {}
    ana_cfg = data.get("analyze") or {}

    video_path = out_dir / "videos" / f"{safe_id}.mp4"
    timeline_path = out_dir / "timelines" / f"{safe_id}.jsonl"
    montage_path = Path(mont_cfg.get("out") or (out_dir / "montages" / f"{safe_id}.jpg"))
    metrics_path = out_dir / "metrics" / f"{safe_id}.json"

    planned_steps: list[dict] = []
    for step in data.get("steps", []):
        if "act" in step:
            cmd = ["bash", str(SCRIPTS_DIR / "act.sh"), "--platform", platform, "--timeline", str(timeline_path)]
            if step.get("wait"):
                cmd.append("--wait")
            cmd.extend(str(c) for c in step["act"])
            planned_steps.append({"type": "act", "cmd": cmd})
        elif "probe" in step:
            cmd = [
                sys.executable,
                str(SCRIPTS_DIR / "screen.py"),
                "--platform",
                platform,
                "--out",
                str(out_dir / "probes" / str(step["probe"])),
            ]
            if step.get("grid"):
                cmd.append("--grid")
            planned_steps.append({"type": "probe", "cmd": cmd})
        elif "chaos" in step:
            planned_steps.append({"type": "chaos", "spec": step["chaos"]})
        elif "sleep" in step:
            planned_steps.append({"type": "sleep", "seconds": float(step["sleep"])})

    return {
        "name": data["name"],
        "issue_id": issue_id,
        "safe_id": safe_id,
        "platform": platform,
        "video": str(video_path),
        "timeline": str(timeline_path),
        "montage": str(montage_path),
        "metrics": str(metrics_path),
        "record": rec_cfg,
        "montage_cfg": mont_cfg,
        "analyze_cfg": ana_cfg,
        "steps": planned_steps,
    }


def _trigger_chaos(spec: dict) -> None:
    url = str(spec["url"]).rstrip("/") + str(spec["endpoint"])
    payload = json.dumps(spec.get("payload") or {}).encode("utf-8")
    req = urllib.request.Request(url, data=payload, method="POST", headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=10) as resp:
        resp.read()


def _evaluate_assertions(metrics: dict, ana_cfg: dict) -> tuple[bool, list[str]]:
    failures: list[str] = []
    max_bursts = ana_cfg.get("max_motion_bursts")
    if max_bursts is not None and len(metrics.get("motion_bursts", [])) > int(max_bursts):
        failures.append(f"motion_bursts {len(metrics['motion_bursts'])} > max {max_bursts}")

    clicks = metrics.get("click_metrics") or []
    max_fp = ana_cfg.get("max_first_paint_ms")
    max_settle = ana_cfg.get("max_settle_ms")
    if clicks:
        first = clicks[0]
        if max_fp is not None and first.get("first_paint_ms") is not None and first["first_paint_ms"] > float(max_fp):
            failures.append(f"first_paint_ms {first['first_paint_ms']} > max {max_fp}")
        if max_settle is not None and first.get("settle_ms") is not None and first["settle_ms"] > float(max_settle):
            failures.append(f"settle_ms {first['settle_ms']} > max {max_settle}")
    return (not failures), failures


def _find_capture_daemon_url(rec_cfg: dict) -> str | None:
    import os

    raw = rec_cfg.get("daemon_url") or os.environ.get("CAPTURE_DAEMON_URL")
    if raw and str(raw).strip():
        return str(raw).strip().rstrip("/")
    state_file = Path(os.environ.get("IOS_QA_CACHE_DIR", Path.home() / ".cache/ios-device-qa")) / "capture_daemon.json"
    if not state_file.is_file():
        return None
    try:
        data = json.loads(state_file.read_text(encoding="utf-8"))
        url = str(data.get("url") or "").strip().rstrip("/")
        pid = data.get("pid")
        if isinstance(pid, int) and pid > 0:
            os.kill(pid, 0)
        return url or None
    except Exception:
        return None


def _daemon_post(daemon_url: str, endpoint: str, payload: dict, timeout: float = 15.0) -> dict:
    req = urllib.request.Request(
        f"{daemon_url.rstrip('/')}{endpoint}",
        data=json.dumps(payload).encode("utf-8"),
        method="POST",
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def execute_scenario(plan: dict, out_dir: Path) -> dict:
    for sub in ("videos", "timelines", "montages", "metrics", "probes", "results"):
        (out_dir / sub).mkdir(parents=True, exist_ok=True)

    started_wall = time.monotonic()
    video_start_epoch_ms = int(time.time() * 1000)
    rec_cfg = plan["record"]
    rec_proc: subprocess.Popen | None = None
    daemon_url: str | None = None

    if rec_cfg.get("enabled", True):
        mode = rec_cfg.get("mode", "adb" if plan["platform"] == "android" else "usb")
        seconds = float(rec_cfg.get("seconds", 60))
        if mode == "adb":
            rec_cmd = ["bash", str(SCRIPTS_DIR / "record_android.sh"), "--output", plan["video"], "--seconds", str(int(seconds))]
            if rec_cfg.get("device_id"):
                rec_cmd.extend(["--device", str(rec_cfg["device_id"])])
            rec_proc = subprocess.Popen(rec_cmd)
            video_start_epoch_ms = int(time.time() * 1000)
            time.sleep(1.0)
        elif mode == "usb":
            import os
            cand_daemon = _find_capture_daemon_url(rec_cfg)
            if cand_daemon and not rec_cfg.get("device_name") and not rec_cfg.get("device_id"):
                try:
                    resp = _daemon_post(
                        cand_daemon,
                        "/record/start",
                        {"out": str(Path(plan["video"]).resolve()), "seconds": seconds},
                        timeout=3.0,
                    )
                    if resp.get("ok"):
                        daemon_url = cand_daemon
                        video_start_epoch_ms = int(resp.get("start_epoch_ms") or (time.time() * 1000))
                except Exception:
                    daemon_url = None
            if daemon_url is None:
                cache_bin = Path(os.environ.get("IOS_QA_CACHE_DIR", Path.home() / ".cache/ios-device-qa")) / "bin/record_iphone"
                recorder_bin = rec_cfg.get("recorder_bin") or os.environ.get("RECORD_IPHONE_BIN") or (
                    str(cache_bin) if cache_bin.is_file() else "./record_iphone"
                )
                rec_cmd = [str(recorder_bin), "--output", plan["video"], "--seconds", str(int(seconds))]
                if rec_cfg.get("device_name"):
                    rec_cmd.extend(["--name", str(rec_cfg["device_name"])])
                if rec_cfg.get("device_id"):
                    rec_cmd.extend(["--device-id", str(rec_cfg["device_id"])])
                rec_proc = subprocess.Popen(rec_cmd)
                video_start_epoch_ms = int(time.time() * 1000)
                time.sleep(1.0)

    error_msg = ""
    try:
        for step in plan["steps"]:
            stype = step["type"]
            if stype in {"act", "probe"}:
                subprocess.run(step["cmd"], check=True)
            elif stype == "chaos":
                _trigger_chaos(step["spec"])
            elif stype == "sleep":
                time.sleep(step["seconds"])
    except Exception as exc:
        error_msg = str(exc)
    finally:
        if daemon_url is not None:
            try:
                _daemon_post(daemon_url, "/record/stop", {}, timeout=15.0)
            except Exception:
                pass
        if rec_proc is not None and rec_proc.poll() is None:
            rec_proc.send_signal(signal.SIGINT)
            try:
                rec_proc.wait(timeout=20)
            except subprocess.TimeoutExpired:
                rec_proc.kill()

    video_exists = Path(plan["video"]).exists()
    montage_created = False
    mont_cfg = plan["montage_cfg"]
    ana_cfg = plan["analyze_cfg"]
    run_montage = video_exists and mont_cfg.get("enabled", True)
    run_analyze = video_exists and ana_cfg.get("enabled", True)
    mont_proc: subprocess.Popen | None = None
    ana_proc: subprocess.Popen | None = None

    if run_montage:
        mcmd = [
            sys.executable,
            str(SCRIPTS_DIR / "build_montage.py"),
            plan["video"],
            plan["montage"],
            "--title",
            f"{plan['issue_id']}: {plan['name']}",
            "--mode",
            str(mont_cfg.get("mode", "smart")),
            "--step",
            str(mont_cfg.get("step", 0.5)),
            "--max-frames",
            str(mont_cfg.get("max_frames", 12)),
            "--cols",
            str(mont_cfg.get("cols", 4)),
        ]
        if Path(plan["timeline"]).exists():
            mcmd.extend(["--timeline", plan["timeline"], "--video-start-epoch-ms", str(video_start_epoch_ms)])
        mont_proc = subprocess.Popen(mcmd)

    if run_analyze:
        acmd = [
            sys.executable,
            str(SCRIPTS_DIR / "analyze_video.py"),
            plan["video"],
            "--out-json",
            plan["metrics"],
        ]
        if Path(plan["timeline"]).exists():
            acmd.extend(["--timeline", plan["timeline"], "--video-start-epoch-ms", str(video_start_epoch_ms)])
        ana_proc = subprocess.Popen(acmd)

    if mont_proc is not None and mont_proc.wait() != 0:
        raise subprocess.CalledProcessError(mont_proc.returncode, mont_proc.args)
    if run_montage:
        montage_created = Path(plan["montage"]).exists()

    metrics: dict | None = None
    assertion_failures: list[str] = []
    if ana_proc is not None and ana_proc.wait() != 0:
        raise subprocess.CalledProcessError(ana_proc.returncode, ana_proc.args)
    if run_analyze:
        metrics = json.loads(Path(plan["metrics"]).read_text(encoding="utf-8"))
        ok, assertion_failures = _evaluate_assertions(metrics, ana_cfg)
        status = "FAIL" if (error_msg or not ok) else "NEEDS_VISUAL_REVIEW"
    else:
        status = "FAIL" if error_msg else "NEEDS_VISUAL_REVIEW"

    result = {
        "issue_id": plan["issue_id"],
        "name": plan["name"],
        "platform": plan["platform"],
        "status": status,
        "duration_sec": round(time.monotonic() - started_wall, 2),
        "video": plan["video"] if video_exists else None,
        "montage": plan["montage"] if montage_created else None,
        "timeline": plan["timeline"] if Path(plan["timeline"]).exists() else None,
        "metrics": metrics,
        "assertion_failures": assertion_failures,
        "error": error_msg or None,
    }
    res_path = out_dir / "results" / f"{plan['safe_id']}_result.json"
    res_path.write_text(json.dumps(result, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
    print(f"RESULT {res_path} status={status}")
    return result


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("scenario", type=Path, help="Path to YAML scenario file")
    ap.add_argument("--out-dir", type=Path, default=None, help="Override scenario out_dir")
    ap.add_argument("--dry-run", action="store_true", help="Validate schema and write execution plan JSON only")
    args = ap.parse_args(argv)

    data = yaml.safe_load(args.scenario.read_text(encoding="utf-8"))
    errors = validate_scenario(data)
    if errors:
        for err in errors:
            print(f"ERROR: {err}", file=sys.stderr)
        return 2

    out_dir = args.out_dir or Path(data.get("out_dir") or "./qa-output")
    plan = build_execution_plan(data, out_dir)
    if args.dry_run:
        plan_dir = out_dir / "plans"
        plan_dir.mkdir(parents=True, exist_ok=True)
        plan_path = plan_dir / f"{plan['safe_id']}_plan.json"
        plan_path.write_text(json.dumps(plan, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        print(f"DRY_RUN PLAN {plan_path} ({len(plan['steps'])} steps)")
        return 0

    result = execute_scenario(plan, out_dir)
    return 1 if result["status"] == "FAIL" else 0


if __name__ == "__main__":
    raise SystemExit(main())
