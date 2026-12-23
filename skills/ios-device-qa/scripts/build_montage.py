#!/usr/bin/env python3
"""Build compact labeled keyframe contact sheets from an MP4 video or pre-extracted frames."""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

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
let maxFrames = Int(args[6]) ?? 12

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
    while t <= endSec + 0.001 && times.count < 240 {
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
        let fname = String(format: "f_%02d_%.2fs.png", i, CMTimeGetSeconds(actual))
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


def compose_contact_sheet(
    frames: list[tuple[Path, str]],
    out_image: Path,
    title: str = "",
    cols: int = 4,
    thumb_w: int = 280,
    quality: int = 82,
) -> tuple[int, int]:
    """Compose (image_path, label) pairs into a compact labeled contact sheet."""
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
    label_font = load_font(15)

    if title:
        draw.text((pad, 14), title, fill=(254, 247, 238), font=title_font)

    for idx, (fp, label) in enumerate(frames):
        r = idx // eff_cols
        c = idx % eff_cols
        x = pad + c * (thumb_w + pad)
        y = header_h + r * (th + label_h + pad)
        with Image.open(fp) as im:
            resized = im.convert("RGB").resize((thumb_w, th), Image.Resampling.LANCZOS)
        canvas.paste(resized, (x, y))
        draw.rectangle([x, y, x + thumb_w, y + th], outline=(86, 78, 70), width=2)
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
    max_frames: int,
) -> tuple[str, list[tuple[Path, str]]]:
    with tempfile.TemporaryDirectory() as tmp:
        swift_file = Path(tmp) / "extract.swift"
        swift_file.write_text(SWIFT_EXTRACTOR, encoding="utf-8")
        res = subprocess.run(
            ["swift", str(swift_file), str(video), str(frames_dir), str(start), str(end), str(step), str(max_frames)],
            capture_output=True,
            text=True,
            check=True,
        )
    duration = ""
    frames: list[tuple[Path, str]] = []
    for line in res.stdout.splitlines():
        if line.startswith("DURATION="):
            duration = line.split("=", 1)[1]
        elif line.startswith("FRAME "):
            _, fname, ts, _dims = line.split()
            frames.append((frames_dir / fname, f"#{len(frames) + 1}  t={float(ts):.2f}s"))
    return duration, frames


def _collect_existing_frames(frames_dir: Path, max_frames: int) -> list[tuple[Path, str]]:
    files = sorted(
        p for p in frames_dir.iterdir()
        if p.is_file() and p.suffix.lower() in {".png", ".jpg", ".jpeg", ".webp"}
    )
    if not files:
        return []
    if len(files) > max_frames:
        sampled = [files[int(i * (len(files) - 1) / (max_frames - 1))] for i in range(max_frames)]
    else:
        sampled = files

    frames: list[tuple[Path, str]] = []
    for idx, fp in enumerate(sampled, start=1):
        match = re.fullmatch(r"\d+", fp.stem)
        if match:
            label = f"#{idx}  t={int(fp.stem) / 1000:.2f}s"
        else:
            label = f"#{idx}  {fp.stem[:20]}"
        frames.append((fp, label))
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
    args = ap.parse_args(argv)

    max_frames = max(1, args.max_frames)
    if args.frames_dir:
        frames = _collect_existing_frames(Path(args.frames_dir), max_frames)
        if not frames:
            print(f"No images found in {args.frames_dir}", file=sys.stderr)
            return 1
        banner = f"{args.title}  ({len(frames)} frames)" if args.title else ""
        cw, ch = compose_contact_sheet(frames, Path(args.out_image), banner, args.cols, args.thumb_w, args.quality)
        print(f"SAVED {args.out_image} ({cw}x{ch}, {len(frames)} frames, {Path(args.out_image).stat().st_size} bytes)")
        return 0

    if not args.video:
        print("Provide either a video path or --frames-dir.", file=sys.stderr)
        return 2

    with tempfile.TemporaryDirectory() as tmp:
        target_frames_dir = Path(args.keep_frames_dir) if args.keep_frames_dir else (Path(tmp) / "frames")
        target_frames_dir.mkdir(parents=True, exist_ok=True)
        duration, frames = _extract_with_avfoundation(
            Path(args.video), target_frames_dir, args.start, args.end, args.step, max_frames
        )
        if not frames:
            print("No frames extracted from video.", file=sys.stderr)
            return 1
        banner = f"{args.title}  (duration {duration}s, {len(frames)} frames)" if args.title else ""
        cw, ch = compose_contact_sheet(frames, Path(args.out_image), banner, args.cols, args.thumb_w, args.quality)
        print(
            f"SAVED {args.out_image} ({cw}x{ch}, {len(frames)} frames, dur={duration}s, "
            f"{Path(args.out_image).stat().st_size} bytes)"
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
