#!/usr/bin/env python3
"""Quantify UI responsiveness, motion bursts, and replay anomalies from video or frame folders."""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from PIL import Image, ImageChops, ImageStat

SWIFT_SAMPLER = r"""
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
let videoPath = args[1]
let outDir = args[2]
let fps = max(1.0, Double(args[3]) ?? 10.0)
let maxFrames = Int(args[4]) ?? 400

let url = URL(fileURLWithPath: videoPath)
let asset = AVURLAsset(url: url)
let gen = AVAssetImageGenerator(asset: asset)
gen.appliesPreferredTrackTransform = true
gen.requestedTimeToleranceBefore = .zero
gen.requestedTimeToleranceAfter = .zero

let duration = CMTimeGetSeconds(asset.duration)
let step = 1.0 / fps
let fm = FileManager.default
try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

var t = 0.0
var count = 0
while t < duration && count < maxFrames {
    let cm = CMTime(seconds: t, preferredTimescale: 600)
    var actual = CMTime.zero
    if let img = try? gen.copyCGImage(at: cm, actualTime: &actual) {
        let ms = Int((CMTimeGetSeconds(actual) * 1000.0).rounded())
        let outURL = URL(fileURLWithPath: String(format: "%@/%08d.png", outDir, ms))
        if let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(dest, img, nil)
            CGImageDestinationFinalize(dest)
            count += 1
        }
    }
    t += step
}
print(String(format: "SAMPLED count=%d duration=%.3f", count, duration))
"""


def _pair_mae(a: Image.Image, b: Image.Image) -> float:
    return float(ImageStat.Stat(ImageChops.difference(a, b)).mean[0])


def load_frames_from_dir(frames_dir: Path, fps: float | None = None) -> list[tuple[float, Image.Image]]:
    """Load grayscale downsampled frames with timestamps parsed from millisecond filenames."""
    files = sorted(
        p for p in frames_dir.iterdir()
        if p.is_file() and p.suffix.lower() in {".png", ".jpg", ".jpeg", ".webp"}
    )
    out: list[tuple[float, Image.Image]] = []
    dt = (1.0 / fps) if (fps and fps > 0) else 0.1
    for idx, fp in enumerate(files):
        m = re.fullmatch(r"\d+", fp.stem)
        t_sec = (int(fp.stem) / 1000.0) if m else (idx * dt)
        with Image.open(fp) as im:
            small = im.convert("L").resize((96, 192), Image.Resampling.BILINEAR)
        out.append((t_sec, small))
    return out


def load_clicks_from_timeline(timeline_path: Path, video_start_epoch_ms: int | None = None) -> list[float]:
    clicks: list[float] = []
    records: list[dict] = []
    for line in timeline_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            records.append(json.loads(line))
        except json.JSONDecodeError:
            continue
    if not records:
        return []
    base_ms = video_start_epoch_ms if video_start_epoch_ms is not None else int(records[0].get("ts_epoch_ms", 0))
    for rec in records:
        cmds = rec.get("commands") or []
        if any(str(c).startswith(("tap", "tapn", "press", "drag")) for c in cmds):
            clicks.append(max(0.0, (int(rec.get("ts_epoch_ms", base_ms)) - base_ms) / 1000.0))
    return clicks


def analyze_frame_series(
    frames: list[tuple[float, Image.Image]],
    clicks_sec: list[float] | None = None,
    change_threshold: float = 2.5,
    settle_threshold: float = 0.8,
    settle_hold_sec: float = 0.4,
    replay_gap_sec: float = 0.8,
) -> dict:
    """Compute objective responsiveness metrics, motion bursts, and replay suspicion."""
    if len(frames) < 2:
        raise ValueError("Need at least 2 frames to analyze")

    deltas: list[tuple[float, float]] = []
    gaps_ms: list[float] = []
    for (t_prev, im_prev), (t_cur, im_cur) in zip(frames, frames[1:]):
        dt = max(0.001, t_cur - t_prev)
        gaps_ms.append(dt * 1000.0)
        deltas.append((t_cur, _pair_mae(im_prev, im_cur)))

    duration_sec = max(0.0, frames[-1][0] - frames[0][0])
    effective_fps = (len(frames) - 1) / duration_sec if duration_sec > 0 else 0.0
    max_jank_ms = max(gaps_ms) if gaps_ms else 0.0

    # Group contiguous active deltas into motion bursts.
    bursts: list[dict] = []
    active_start: float | None = None
    active_end: float | None = None
    peak_mae = 0.0

    for t_cur, mae in deltas:
        if mae >= change_threshold:
            if active_start is None:
                active_start = t_cur
                active_end = t_cur
                peak_mae = mae
            elif active_end is not None and (t_cur - active_end) <= replay_gap_sec:
                active_end = t_cur
                peak_mae = max(peak_mae, mae)
            else:
                bursts.append({
                    "start_sec": round(active_start, 3),
                    "end_sec": round(active_end or active_start, 3),
                    "peak_mae": round(peak_mae, 2),
                })
                active_start = t_cur
                active_end = t_cur
                peak_mae = mae
        elif active_start is not None and active_end is not None and (t_cur - active_end) > replay_gap_sec:
            bursts.append({
                "start_sec": round(active_start, 3),
                "end_sec": round(active_end, 3),
                "peak_mae": round(peak_mae, 2),
            })
            active_start = None
            active_end = None
            peak_mae = 0.0

    if active_start is not None:
        bursts.append({
            "start_sec": round(active_start, 3),
            "end_sec": round(active_end or active_start, 3),
            "peak_mae": round(peak_mae, 2),
        })

    # Per-click responsiveness metrics.
    click_metrics: list[dict] = []
    for click_t in (clicks_sec or []):
        first_paint_t: float | None = None
        settle_t: float | None = None
        click_peak = 0.0
        calm_since: float | None = None

        for t_cur, mae in deltas:
            if t_cur < click_t - 0.001:
                continue
            click_peak = max(click_peak, mae)
            if first_paint_t is None and mae >= change_threshold:
                first_paint_t = t_cur
                calm_since = None
                continue
            if first_paint_t is not None and settle_t is None:
                if mae <= settle_threshold:
                    if calm_since is None:
                        calm_since = t_cur
                    if (t_cur - calm_since) >= settle_hold_sec - 0.001:
                        settle_t = calm_since
                        break
                else:
                    calm_since = None

        click_metrics.append({
            "click_t_sec": round(click_t, 3),
            "first_paint_ms": round((first_paint_t - click_t) * 1000.0, 1) if first_paint_t is not None else None,
            "settle_ms": round((settle_t - click_t) * 1000.0, 1) if settle_t is not None else None,
            "peak_mae": round(click_peak, 2),
        })

    return {
        "frame_count": len(frames),
        "duration_sec": round(duration_sec, 3),
        "effective_fps": round(effective_fps, 2),
        "max_jank_ms": round(max_jank_ms, 1),
        "motion_bursts": bursts,
        "replay_suspected": len(bursts) >= 2,
        "click_metrics": click_metrics,
    }


def _sample_video_avfoundation(video: Path, frames_dir: Path, sample_fps: float, max_frames: int) -> None:
    with tempfile.TemporaryDirectory() as tmp:
        swift_file = Path(tmp) / "sample.swift"
        swift_file.write_text(SWIFT_SAMPLER, encoding="utf-8")
        subprocess.run(
            ["swift", str(swift_file), str(video), str(frames_dir), str(sample_fps), str(max_frames)],
            capture_output=True,
            text=True,
            check=True,
        )


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("video", nargs="?", default="", help="Path to MP4/MOV video (omit when using --frames-dir)")
    ap.add_argument("--frames-dir", default="", help="Directory of pre-extracted frames (cross-platform)")
    ap.add_argument("--sample-fps", type=float, default=10.0, help="Sampling FPS for video input (default: 10)")
    ap.add_argument("--max-frames", type=int, default=400, help="Maximum sampled frames")
    ap.add_argument("--timeline", default="", help="Optional act.sh JSONL timeline")
    ap.add_argument("--video-start-epoch-ms", type=int, default=None, help="Video start epoch ms for timeline alignment")
    ap.add_argument("--click", type=float, action="append", default=[], help="Click timestamp in seconds (repeatable)")
    ap.add_argument("--change-threshold", type=float, default=2.5, help="MAE threshold for visual change")
    ap.add_argument("--settle-threshold", type=float, default=0.8, help="MAE threshold for settled frame")
    ap.add_argument("--settle-hold-sec", type=float, default=0.4, help="Hold duration to confirm settled state")
    ap.add_argument("--replay-gap-sec", type=float, default=0.8, help="Gap between motion bursts to suspect replay")
    ap.add_argument("--out-json", default="", help="Optional output path for JSON metrics report")
    args = ap.parse_args(argv)

    clicks = list(args.click)
    if args.timeline:
        tp = Path(args.timeline)
        if tp.exists():
            clicks.extend(load_clicks_from_timeline(tp, video_start_epoch_ms=args.video_start_epoch_ms))

    if args.frames_dir:
        frames = load_frames_from_dir(Path(args.frames_dir), fps=args.sample_fps)
    elif args.video:
        with tempfile.TemporaryDirectory() as tmp:
            fdir = Path(tmp) / "frames"
            _sample_video_avfoundation(Path(args.video), fdir, args.sample_fps, max(2, args.max_frames))
            frames = load_frames_from_dir(fdir, fps=args.sample_fps)
    else:
        print("Provide either a video path or --frames-dir.", file=sys.stderr)
        return 2

    report = analyze_frame_series(
        frames,
        clicks_sec=sorted(clicks),
        change_threshold=args.change_threshold,
        settle_threshold=args.settle_threshold,
        settle_hold_sec=args.settle_hold_sec,
        replay_gap_sec=args.replay_gap_sec,
    )

    if args.out_json:
        out_path = Path(args.out_json)
        out_path.parent.mkdir(parents=True, exist_ok=True)
        out_path.write_text(json.dumps(report, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    print(json.dumps(report, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
