#!/usr/bin/env python3
"""Build compact labeled keyframe contact sheets with smart idle-collapsing & timeline watermarks."""
from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFont, ImageStat

SWIFT_EXTRACTOR = r"""
import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
let videoPath = args[1]
let outDir = args[2]
let startSec = Double(args[3]) ?? 0.0
let endArg = Double(args[4]) ?? -1.0
let stepSec = Double(args[5]) ?? 1.0
let maxFrames = Int(args[6]) ?? 240

let url = URL(fileURLWithPath: videoPath)
let asset = AVURLAsset(url: url)
let gen = AVAssetImageGenerator(asset: asset)
gen.appliesPreferredTrackTransform = true
gen.requestedTimeToleranceBefore = .zero
gen.requestedTimeToleranceAfter = .zero

let duration = CMTimeGetSeconds(asset.duration)
let endSec = (endArg < 0 || endArg > duration) ? max(0, duration - 0.05) : endArg
print(String(format: "DURATION=%.2f", duration))

let fm = FileManager.default
try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)

var times: [Double] = []
if endSec <= startSec {
    times = [max(0, min(startSec, max(0, duration - 0.05)))]
} else {
    var t = startSec
    while t <= endSec + 0.001 && times.count < 360 {
        times.append(t)
        t += max(0.05, stepSec)
    }
}
if times.count > maxFrames {
    var sampled: [Double] = []
    for i in 0..<maxFrames {
        let idx = Int(Double(i) * Double(times.count - 1) / Double(maxFrames - 1))
        sampled.append(times[idx])
    }
    times = sampled
}

for (i, sec) in times.enumerated() {
    let cm = CMTime(seconds: sec, preferredTimescale: 600)
    do {
        var actual = CMTime.zero
        let img = try gen.copyCGImage(at: cm, actualTime: &actual)
        let fname = String(format: "f_%03d_%.2fs.png", i, CMTimeGetSeconds(actual))
        let outURL = URL(fileURLWithPath: "\(outDir)/\(fname)")
        let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, img, nil)
        CGImageDestinationFinalize(dest)
        print(String(format: "FRAME %@ %.2f %dx%d", fname, CMTimeGetSeconds(actual), img.width, img.height))
    } catch {
        print("ERR \(sec): \(error)")
    }
}
"""


def load_font(size: int) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    for candidate in (
        "/System/Library/Fonts/PingFang.ttc",
        "/System/Library/Fonts/STHeiti Medium.ttc",
        "/System/Library/Fonts/Helvetica.ttc",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    ):
        if os.path.exists(candidate):
            try:
                return ImageFont.truetype(candidate, size)
            except Exception:
                pass
    return ImageFont.load_default()


def compute_pair_mae(
    img_a: Image.Image,
    img_b: Image.Image,
    sample_size: tuple[int, int] = (96, 192),
) -> float:
    """Compute mean absolute grayscale pixel delta (0..255) on downsampled frames."""
    a = img_a.convert("L").resize(sample_size, Image.Resampling.BILINEAR)
    b = img_b.convert("L").resize(sample_size, Image.Resampling.BILINEAR)
    diff = ImageChops.difference(a, b)
    return float(ImageStat.Stat(diff).mean[0])


def select_smart_keyframes(
    frames: list[tuple[Path, float, str]],
    max_frames: int = 12,
    diff_threshold: float = 6.0,
    min_idle_sec: float = 2.0,
) -> list[tuple[Path, float, str]]:
    """Collapse static idle stretches and keep motion-burst transition frames."""
    if not frames:
        return []
    if len(frames) <= 2:
        return list(frames)

    thumbs: list[Image.Image] = []
    for fp, _ts, _label in frames:
        with Image.open(fp) as im:
            thumbs.append(im.convert("L").resize((96, 192), Image.Resampling.BILINEAR))

    selected: list[tuple[Path, float, str]] = []
    idle_start_ts: float | None = None
    idle_start_idx: int | None = None

    def flush_idle(end_ts: float) -> None:
        nonlocal idle_start_ts, idle_start_idx
        if idle_start_ts is not None and idle_start_idx is not None:
            span = max(0.0, end_ts - idle_start_ts)
            if span >= min_idle_sec:
                fp, ts, label = frames[idle_start_idx]
                tagged = (fp, ts, f"{label} [idle +{span:.1f}s]")
                for pos, existing in enumerate(selected):
                    if existing[0] == fp:
                        selected[pos] = tagged
                        break
                else:
                    selected.append(tagged)
        idle_start_ts = None
        idle_start_idx = None

    # Always keep the first frame.
    selected.append(frames[0])
    last_kept_idx = 0

    for idx in range(1, len(frames) - 1):
        diff = ImageChops.difference(thumbs[idx - 1], thumbs[idx])
        mae = float(ImageStat.Stat(diff).mean[0])
        if mae >= diff_threshold:
            flush_idle(frames[idx - 1][1])
            if last_kept_idx != idx - 1 and (not selected or selected[-1][0] != frames[idx - 1][0]):
                selected.append(frames[idx - 1])
            selected.append(frames[idx])
            last_kept_idx = idx
        else:
            if idle_start_ts is None:
                idle_start_ts = frames[idx - 1][1]
                idle_start_idx = idx - 1

    flush_idle(frames[-1][1])

    # Always keep the final frame.
    if not selected or selected[-1][0] != frames[-1][0]:
        selected.append(frames[-1])

    # Deduplicate while preserving order.
    deduped: list[tuple[Path, float, str]] = []
    seen: set[Path] = set()
    for item in selected:
        if item[0] in seen:
            continue
        seen.add(item[0])
        deduped.append(item)

    if len(deduped) > max_frames:
        sampled: list[tuple[Path, float, str]] = []
        for i in range(max_frames):
            pick = int(round(i * (len(deduped) - 1) / max(1, max_frames - 1)))
            sampled.append(deduped[pick])
        deduped = sampled

    # Re-index labels cleanly.
    reindexed: list[tuple[Path, float, str]] = []
    for idx, (fp, ts, raw_label) in enumerate(deduped, start=1):
        idle_tag = ""
        m = re.search(r"(\[idle \+[\d.]+s\])", raw_label)
        if m:
            idle_tag = f" {m.group(1)}"
        reindexed.append((fp, ts, f"#{idx}  t={ts:.2f}s{idle_tag}"))
    return reindexed


def load_timeline_events(timeline_path: Path, video_start_epoch_ms: int | None = None) -> list[tuple[float, str]]:
    """Load act.sh JSONL timeline records and map them to video-relative seconds."""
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

    base_ms = video_start_epoch_ms
    if base_ms is None:
        base_ms = int(records[0].get("ts_epoch_ms", 0))

    events: list[tuple[float, str]] = []
    for rec in records:
        ts_ms = int(rec.get("ts_epoch_ms", base_ms))
        rel_sec = max(0.0, (ts_ms - base_ms) / 1000.0)
        cmds = rec.get("commands") or []
        summary = ", ".join(str(c) for c in cmds[:2])
        if len(summary) > 30:
            summary = summary[:27] + "..."
        if summary:
            events.append((rel_sec, summary))
    return events


def match_timeline_badge(ts_sec: float, events: list[tuple[float, str]], window_sec: float = 0.85) -> str:
    best_text = ""
    best_dist = window_sec + 0.001
    for ev_t, ev_text in events:
        dist = abs(ts_sec - ev_t)
        if dist <= window_sec and dist < best_dist:
            best_dist = dist
            best_text = ev_text
    return best_text


def compose_contact_sheet(
    frames: list[tuple[Path, str]] | list[tuple[Path, str, str]],
    out_image: Path,
    title: str = "",
    cols: int = 4,
    thumb_w: int = 280,
    quality: int = 82,
) -> tuple[int, int]:
    """Compose (image_path, label[, badge]) tuples into a compact labeled contact sheet."""
    if not frames:
        raise ValueError("frames must be non-empty")

    out_image = Path(out_image)
    out_image.parent.mkdir(parents=True, exist_ok=True)

    with Image.open(frames[0][0]) as sample_im:
        th = max(1, int(round(thumb_w * sample_im.height / max(1, sample_im.width))))

    eff_cols = max(1, min(cols, len(frames)))
    rows = (len(frames) + eff_cols - 1) // eff_cols
    pad = 12
    label_h = 26
    header_h = 48 if title else 12
    cw = eff_cols * thumb_w + (eff_cols + 1) * pad
    ch = header_h + rows * (th + label_h + pad) + pad

    canvas = Image.new("RGB", (cw, ch), (24, 21, 18))
    draw = ImageDraw.Draw(canvas)
    title_font = load_font(20)
    label_font = load_font(14)
    badge_font = load_font(12)

    if title:
        draw.text((pad, 14), title, fill=(254, 247, 238), font=title_font)

    for idx, item in enumerate(frames):
        fp = item[0]
        label = item[1]
        badge = item[2] if len(item) >= 3 else ""
        r = idx // eff_cols
        c = idx % eff_cols
        x = pad + c * (thumb_w + pad)
        y = header_h + r * (th + label_h + pad)
        with Image.open(fp) as im:
            resized = im.convert("RGB").resize((thumb_w, th), Image.Resampling.LANCZOS)
        canvas.paste(resized, (x, y))
        draw.rectangle([x, y, x + thumb_w, y + th], outline=(86, 78, 70), width=2)
        if badge:
            bb = draw.textbbox((0, 0), badge, font=badge_font)
            bw, bh = bb[2] - bb[0], bb[3] - bb[1]
            draw.rectangle([x + 4, y + 4, min(x + thumb_w - 4, x + bw + 14), y + bh + 10], fill=(215, 76, 30))
            draw.text((x + 9, y + 6), badge, fill=(255, 250, 245), font=badge_font)
        draw.text((x + 6, y + th + 4), label, fill=(235, 215, 195), font=label_font)

    if out_image.suffix.lower() in {".jpg", ".jpeg"}:
        canvas.save(out_image, format="JPEG", quality=max(40, min(95, quality)), optimize=True)
    else:
        canvas.save(out_image, format="PNG", optimize=True)
    return cw, ch


def _extract_with_avfoundation(
    video: Path,
    frames_dir: Path,
    start: float,
    end: float,
    step: float,
    max_extract: int,
) -> tuple[str, list[tuple[Path, float, str]]]:
    with tempfile.TemporaryDirectory() as tmp:
        swift_file = Path(tmp) / "extract.swift"
        swift_file.write_text(SWIFT_EXTRACTOR, encoding="utf-8")
        res = subprocess.run(
            ["swift", str(swift_file), str(video), str(frames_dir), str(start), str(end), str(step), str(max_extract)],
            capture_output=True,
            text=True,
            check=True,
        )
    duration = ""
    frames: list[tuple[Path, float, str]] = []
    for line in res.stdout.splitlines():
        if line.startswith("DURATION="):
            duration = line.split("=", 1)[1]
        elif line.startswith("FRAME "):
            _, fname, ts, _dims = line.split()
            t_sec = float(ts)
            frames.append((frames_dir / fname, t_sec, f"#{len(frames) + 1}  t={t_sec:.2f}s"))
    return duration, frames


def _collect_existing_frames(frames_dir: Path, max_frames: int, smart: bool) -> list[tuple[Path, float, str]]:
    files = sorted(
        p for p in frames_dir.iterdir()
        if p.is_file() and p.suffix.lower() in {".png", ".jpg", ".jpeg", ".webp"}
    )
    if not files:
        return []
    if not smart and len(files) > max_frames:
        files = [files[int(i * (len(files) - 1) / (max_frames - 1))] for i in range(max_frames)]

    frames: list[tuple[Path, float, str]] = []
    for idx, fp in enumerate(files, start=1):
        match = re.fullmatch(r"\d+", fp.stem)
        if match:
            t_sec = int(fp.stem) / 1000.0
            label = f"#{idx}  t={t_sec:.2f}s"
        else:
            t_sec = float(idx - 1)
            label = f"#{idx}  {fp.stem[:20]}"
        frames.append((fp, t_sec, label))
    return frames


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("video", nargs="?", default="", help="Path to MP4/MOV video (omit when using --frames-dir)")
    ap.add_argument("out_image", help="Output contact sheet path (.jpg recommended for compact agent context)")
    ap.add_argument("--frames-dir", default="", help="Use pre-extracted images from this directory (cross-platform)")
    ap.add_argument("--keep-frames-dir", default="", help="Optional directory to persist AVFoundation-extracted PNGs")
    ap.add_argument("--title", default="", help="Banner title")
    ap.add_argument("--start", type=float, default=0.0, help="Start timestamp in seconds")
    ap.add_argument("--end", type=float, default=-1.0, help="End timestamp in seconds (-1 = end of video)")
    ap.add_argument("--step", type=float, default=1.0, help="Sampling interval in seconds")
    ap.add_argument("--max-frames", type=int, default=12, help="Maximum frames on the sheet")
    ap.add_argument("--cols", type=int, default=4, help="Grid column count")
    ap.add_argument("--thumb-w", type=int, default=280, help="Per-frame tile width in px")
    ap.add_argument("--quality", type=int, default=82, help="JPEG quality when output ends in .jpg/.jpeg")
    ap.add_argument("--mode", choices=("fixed", "smart"), default="fixed", help="fixed sampling or smart idle-collapse")
    ap.add_argument("--diff-threshold", type=float, default=6.0, help="Smart mode MAE threshold (0..255)")
    ap.add_argument("--min-idle-sec", type=float, default=2.0, help="Smart mode minimum idle stretch to annotate")
    ap.add_argument("--timeline", default="", help="Optional act.sh JSONL timeline for action watermarks")
    ap.add_argument("--video-start-epoch-ms", type=int, default=None, help="Video start epoch ms for timeline alignment")
    args = ap.parse_args(argv)

    max_frames = max(1, args.max_frames)
    events: list[tuple[float, str]] = []
    if args.timeline:
        tp = Path(args.timeline)
        if tp.exists():
            events = load_timeline_events(tp, video_start_epoch_ms=args.video_start_epoch_ms)

    def finalize(raw_frames: list[tuple[Path, float, str]], duration_str: str) -> int:
        chosen = (
            select_smart_keyframes(
                raw_frames,
                max_frames=max_frames,
                diff_threshold=args.diff_threshold,
                min_idle_sec=args.min_idle_sec,
            )
            if args.mode == "smart"
            else raw_frames
        )
        tiles: list[tuple[Path, str, str]] = []
        for fp, ts, label in chosen:
            badge = match_timeline_badge(ts, events) if events else ""
            tiles.append((fp, label, badge))

        if duration_str:
            banner = f"{args.title}  (duration {duration_str}s, {len(tiles)} frames)" if args.title else ""
        else:
            banner = f"{args.title}  ({len(tiles)} frames)" if args.title else ""
        cw, ch = compose_contact_sheet(tiles, Path(args.out_image), banner, args.cols, args.thumb_w, args.quality)
        extra = f", dur={duration_str}s" if duration_str else ""
        print(
            f"SAVED {args.out_image} ({cw}x{ch}, {len(tiles)} frames, mode={args.mode}{extra}, "
            f"{Path(args.out_image).stat().st_size} bytes)"
        )
        return 0

    if args.frames_dir:
        raw_frames = _collect_existing_frames(Path(args.frames_dir), max_frames, smart=(args.mode == "smart"))
        if not raw_frames:
            print(f"No images found in {args.frames_dir}", file=sys.stderr)
            return 1
        return finalize(raw_frames, "")

    if not args.video:
        print("Provide either a video path or --frames-dir.", file=sys.stderr)
        return 2

    extract_cap = 240 if args.mode == "smart" else max_frames
    step = min(args.step, 0.25) if args.mode == "smart" and args.step >= 1.0 else args.step

    with tempfile.TemporaryDirectory() as tmp:
        target_frames_dir = Path(args.keep_frames_dir) if args.keep_frames_dir else (Path(tmp) / "frames")
        target_frames_dir.mkdir(parents=True, exist_ok=True)
        duration, raw_frames = _extract_with_avfoundation(
            Path(args.video), target_frames_dir, args.start, args.end, step, extract_cap
        )
        if not raw_frames:
            print("No frames extracted from video.", file=sys.stderr)
            return 1
        return finalize(raw_frames, duration)


if __name__ == "__main__":
    raise SystemExit(main())
