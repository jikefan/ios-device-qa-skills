#!/usr/bin/env python3
"""Fast iOS (record_iphone --snapshot or DVT) and Android (adb) screenshot probe with grid ruler."""
from __future__ import annotations

import argparse
import asyncio
import io
import json
import os
import shutil
import subprocess
import time
import urllib.request
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont


def _load_font(size: int) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    for candidate in (
        "/System/Library/Fonts/Helvetica.ttc",
        "/System/Library/Fonts/PingFang.ttc",
        "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    ):
        if os.path.exists(candidate):
            try:
                return ImageFont.truetype(candidate, size)
            except Exception:
                pass
    return ImageFont.load_default()


def draw_coordinate_grid(
    img: Image.Image,
    ref_width: int = 390,
    ref_height: int = 844,
) -> Image.Image:
    """Overlay semi-transparent 0.1..0.9 normalized grid lines and reference point labels."""
    base = img.convert("RGBA")
    overlay = Image.new("RGBA", base.size, (0, 0, 0, 0))
    draw = ImageDraw.Draw(overlay)
    w, h = base.size
    font = _load_font(max(9, min(12, w // 32)))

    line_color = (255, 110, 48, 130)
    center_color = (0, 220, 255, 160)
    pill_bg = (16, 16, 20, 195)
    label_fg = (255, 240, 220, 245)

    for step in range(1, 10):
        frac = step / 10.0
        color = center_color if step == 5 else line_color
        width = 2 if step == 5 else 1

        x = int(round(w * frac))
        draw.line([(x, 0), (x, h)], fill=color, width=width)
        x_pt = int(round(ref_width * frac))
        x_txt = f".{step}" if step % 2 == 1 else f".{step}/{x_pt}"
        bbox = draw.textbbox((0, 0), x_txt, font=font)
        tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
        lx = max(2, min(w - tw - 4, x - tw // 2 - 2))
        ly = 2 if step % 2 == 0 else th + 7
        draw.rectangle([lx, ly, lx + tw + 4, ly + th + 3], fill=pill_bg)
        draw.text((lx + 2, ly + 1), x_txt, fill=label_fg, font=font)

        y = int(round(h * frac))
        draw.line([(0, y), (w, y)], fill=color, width=width)
        y_pt = int(round(ref_height * frac))
        y_txt = f".{step}/{y_pt}"
        bbox = draw.textbbox((0, 0), y_txt, font=font)
        tw, th = bbox[2] - bbox[0], bbox[3] - bbox[1]
        ly = max(2, min(h - th - 4, y - th // 2 - 1))
        draw.rectangle([2, ly, tw + 6, ly + th + 3], fill=pill_bg)
        draw.text((4, ly + 1), y_txt, fill=label_fg, font=font)

    return Image.alpha_composite(base, overlay)


def save_thumbnail(
    image_bytes: bytes,
    out_path: Path,
    max_size: tuple[int, int] = (365, 620),
    fmt: str = "JPEG",
    quality: int = 78,
    grid: bool = False,
    ref_width: int = 390,
    ref_height: int = 844,
) -> tuple[int, int]:
    """Write a compact agent-friendly thumbnail (optionally with coordinate ruler grid)."""
    out_path = Path(out_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with Image.open(io.BytesIO(image_bytes)) as img:
        work = img.copy()
        work.thumbnail(max_size, Image.Resampling.LANCZOS)
        if grid:
            work = draw_coordinate_grid(work, ref_width=ref_width, ref_height=ref_height)
        normalized_fmt = fmt.upper()
        if normalized_fmt == "JPG":
            normalized_fmt = "JPEG"
        if normalized_fmt == "JPEG":
            work = work.convert("RGB")
            work.save(out_path, format="JPEG", quality=quality, optimize=True)
        else:
            work.save(out_path, format="PNG", optimize=True)
        return work.size


def find_recorder_binary(explicit: str | None = None) -> str | None:
    """Locate pre-compiled record_iphone binary without rebuilding."""
    candidates = [
        explicit,
        os.environ.get("RECORD_IPHONE_BIN"),
        str(Path(os.environ.get("IOS_QA_CACHE_DIR", Path.home() / ".cache/ios-device-qa")) / "bin/record_iphone"),
        "./record_iphone",
        shutil.which("record_iphone"),
    ]
    for cand in candidates:
        if cand and Path(cand).is_file() and os.access(cand, os.X_OK):
            return str(Path(cand))
    return None


def find_capture_daemon_url(explicit: str | None = None) -> str | None:
    """Locate a running capture daemon URL from explicit arg, env, or cache state file."""
    for raw in (explicit, os.environ.get("CAPTURE_DAEMON_URL")):
        if raw and raw.strip():
            return raw.strip().rstrip("/")
    state_file = Path(os.environ.get("IOS_QA_CACHE_DIR", Path.home() / ".cache/ios-device-qa")) / "capture_daemon.json"
    if not state_file.is_file():
        return None
    try:
        data = json.loads(state_file.read_text(encoding="utf-8"))
        url = str(data.get("url") or "").strip().rstrip("/")
        pid = data.get("pid")
        if not url:
            return None
        if isinstance(pid, int) and pid > 0:
            try:
                os.kill(pid, 0)
            except OSError:
                return None
        return url
    except Exception:
        return None


def capture_via_daemon(
    out_prefix: str,
    daemon_url: str,
    thumb_size: tuple[int, int],
    thumb_format: str,
    quality: int,
    grid: bool,
    ref_width: int,
    ref_height: int,
    full_res: bool = False,
) -> None:
    """Fetch instant frame directly from the hot-stream capture daemon (GPU-scaled when not full_res)."""
    fmt = "png" if thumb_format.lower() == "png" else "jpg"
    q_norm = max(0.4, min(0.95, quality / 100.0))
    req_url = f"{daemon_url.rstrip('/')}/snapshot?format={fmt}&quality={q_norm:.2f}"
    if not full_res:
        max_h = max(thumb_size[1], 640)
        req_url += f"&max_height={max_h}"
    t0 = time.monotonic()
    with urllib.request.urlopen(req_url, timeout=2.5) as resp:
        data = resp.read()
    elapsed = time.monotonic() - t0
    if not data:
        raise RuntimeError("capture daemon returned empty snapshot")
    _write_captures(
        out_prefix,
        [(elapsed, data)],
        0.0,
        thumb_size,
        thumb_format,
        quality,
        grid,
        ref_width,
        ref_height,
    )


def _write_captures(
    out_prefix: str,
    shots: list[tuple[float, bytes]],
    seconds: float,
    thumb_size: tuple[int, int],
    thumb_format: str,
    quality: int,
    grid: bool,
    ref_width: int,
    ref_height: int,
) -> None:
    prefix_path = Path(out_prefix)
    if seconds <= 0:
        prefix_path.parent.mkdir(parents=True, exist_ok=True)
        full_path = Path(f"{out_prefix}.png")
        full_path.write_bytes(shots[-1][1])
        print(f"SAVED {full_path} (1 shot, {shots[-1][0]:.2f}s)")
    else:
        prefix_path.mkdir(parents=True, exist_ok=True)
        for elapsed, data in shots:
            (prefix_path / f"{int(elapsed * 1000):08d}.png").write_bytes(data)
        print(f"SAVED {prefix_path}/ ({len(shots)} shots, {shots[-1][0]:.2f}s)")

    ext = "jpg" if thumb_format.lower() in {"jpg", "jpeg"} else "png"
    thumb_path = Path(f"{out_prefix}-small.{ext}")
    tw, th = save_thumbnail(
        shots[-1][1],
        thumb_path,
        max_size=thumb_size,
        fmt=thumb_format,
        quality=quality,
        grid=grid,
        ref_width=ref_width,
        ref_height=ref_height,
    )
    print(f"THUMB {thumb_path} ({tw}x{th}, {thumb_path.stat().st_size} bytes, grid={grid})")


def capture_via_record_iphone(
    out_prefix: str,
    recorder_bin: str,
    device_name: str | None,
    device_id: str | None,
    thumb_size: tuple[int, int],
    thumb_format: str,
    quality: int,
    grid: bool,
    ref_width: int,
    ref_height: int,
) -> None:
    full_path = Path(f"{out_prefix}.png")
    full_path.parent.mkdir(parents=True, exist_ok=True)
    cmd = [recorder_bin, "--snapshot", str(full_path)]
    if device_id:
        cmd.extend(["--device-id", device_id])
    elif device_name:
        cmd.extend(["--name", device_name])
    t0 = time.monotonic()
    subprocess.run(cmd, check=True)
    elapsed = time.monotonic() - t0
    _write_captures(
        out_prefix,
        [(elapsed, full_path.read_bytes())],
        0.0,
        thumb_size,
        thumb_format,
        quality,
        grid,
        ref_width,
        ref_height,
    )


async def capture_dvt(
    out_prefix: str,
    udid: str | None,
    seconds: float,
    max_shots: int,
    thumb_size: tuple[int, int],
    thumb_format: str,
    quality: int,
    grid: bool,
    ref_width: int,
    ref_height: int,
) -> None:
    try:
        from pymobiledevice3.remote.native_tunnel import establish_native_rsd
        from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
        from pymobiledevice3.services.dvt.instruments.screenshot import Screenshot
    except ImportError as exc:
        raise RuntimeError(
            "Neither record_iphone (--snapshot) nor pymobiledevice3 DVT is available. "
            "Run doctor.sh to pre-compile record_iphone or install pymobiledevice3."
        ) from exc

    serial = udid or os.environ.get("UDID") or None
    rsd = await establish_native_rsd(serial=serial)
    try:
        async with DvtProvider(rsd) as dvt, Screenshot(dvt) as shot:
            shots: list[tuple[float, bytes]] = []
            start = time.monotonic()
            while len(shots) < max_shots:
                data = await shot.get_screenshot()
                shots.append((time.monotonic() - start, data))
                if seconds <= 0 or (time.monotonic() - start) >= seconds:
                    break
            _write_captures(
                out_prefix, shots, seconds, thumb_size, thumb_format, quality, grid, ref_width, ref_height
            )
    finally:
        await rsd.close()


def capture_android(
    out_prefix: str,
    serial: str | None,
    seconds: float,
    max_shots: int,
    thumb_size: tuple[int, int],
    thumb_format: str,
    quality: int,
    grid: bool,
    ref_width: int,
    ref_height: int,
) -> None:
    base = ["adb"]
    target = serial or os.environ.get("DEVICE_ID") or ""
    if target:
        base.extend(["-s", target])
    cmd = [*base, "exec-out", "screencap", "-p"]

    shots: list[tuple[float, bytes]] = []
    start = time.monotonic()
    while len(shots) < max_shots:
        proc = subprocess.run(cmd, capture_output=True, check=True)
        if not proc.stdout:
            raise RuntimeError("adb exec-out screencap -p returned empty output")
        shots.append((time.monotonic() - start, proc.stdout))
        if seconds <= 0 or (time.monotonic() - start) >= seconds:
            break

    _write_captures(
        out_prefix, shots, seconds, thumb_size, thumb_format, quality, grid, ref_width, ref_height
    )


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", required=True, help="Output file prefix (e.g. ./probes/home)")
    ap.add_argument("--platform", choices=("ios", "android"), default=os.environ.get("PLATFORM", "ios"))
    ap.add_argument("--backend", choices=("auto", "daemon", "record_iphone", "dvt", "adb"), default="auto")
    ap.add_argument("--daemon-url", default=None, help="Hot-stream capture daemon URL (env: CAPTURE_DAEMON_URL)")
    ap.add_argument("--full-res", action="store_true", help="Request unscaled native resolution from capture daemon")
    ap.add_argument("--recorder-bin", default=None, help="Path to record_iphone binary (env: RECORD_IPHONE_BIN)")
    ap.add_argument("--device-name", default=None, help="Substring match for record_iphone --name")
    ap.add_argument("--udid", "--serial", dest="udid", default=None, help="Device UDID (iOS) or adb serial (Android)")
    ap.add_argument("--device-id", default=None, help="CoreMediaIO device ID for record_iphone")
    ap.add_argument("--seconds", type=float, default=0.0, help="0 for single shot, >0 for burst capture")
    ap.add_argument("--max-shots", type=int, default=500, help="Safety cap for burst capture")
    ap.add_argument("--thumb-w", type=int, default=365, help="Thumbnail max width in px")
    ap.add_argument("--thumb-h", type=int, default=620, help="Thumbnail max height in px")
    ap.add_argument("--thumb-format", choices=("jpg", "png"), default="jpg", help="Thumbnail image format")
    ap.add_argument("--quality", type=int, default=78, help="JPEG quality for thumbnail")
    ap.add_argument("--grid", action="store_true", help="Overlay 0.1..0.9 coordinate ruler grid on thumbnail")
    ap.add_argument("--ref-width", type=int, default=390, help="Reference point width for grid labels")
    ap.add_argument("--ref-height", type=int, default=844, help="Reference point height for grid labels")
    return ap.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    common = dict(
        out_prefix=args.out,
        thumb_size=(max(64, args.thumb_w), max(64, args.thumb_h)),
        thumb_format=args.thumb_format,
        quality=max(40, min(95, args.quality)),
        grid=args.grid,
        ref_width=max(1, args.ref_width),
        ref_height=max(1, args.ref_height),
    )
    if args.platform == "android" or args.backend == "adb":
        capture_android(serial=args.udid, seconds=args.seconds, max_shots=max(1, args.max_shots), **common)
        return 0

    if args.seconds <= 0 and args.backend in ("auto", "daemon"):
        daemon_url = find_capture_daemon_url(args.daemon_url)
        if daemon_url:
            try:
                capture_via_daemon(daemon_url=daemon_url, full_res=args.full_res, **common)
                return 0
            except Exception as exc:
                if args.backend == "daemon":
                    raise SystemExit(f"Error: capture daemon snapshot failed ({daemon_url}): {exc}") from exc
        elif args.backend == "daemon":
            raise SystemExit("Error: capture daemon not running; start it with capture_daemon.sh start or pass --daemon-url.")

    if args.seconds <= 0 and args.backend in ("auto", "record_iphone"):
        rec_bin = find_recorder_binary(args.recorder_bin)
        if rec_bin:
            capture_via_record_iphone(
                recorder_bin=rec_bin,
                device_name=args.device_name,
                device_id=args.device_id,
                **common,
            )
            return 0
        if args.backend == "record_iphone":
            raise SystemExit("Error: record_iphone binary not found; pass --recorder-bin or run doctor.sh.")

    asyncio.run(capture_dvt(udid=args.udid, seconds=args.seconds, max_shots=max(1, args.max_shots), **common))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
