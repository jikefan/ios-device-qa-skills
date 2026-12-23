#!/usr/bin/env python3
"""Fast iOS screenshot & compact thumbnail probe over Apple DVT (pymobiledevice3)."""
from __future__ import annotations

import argparse
import asyncio
import io
import os
import sys
import time
from pathlib import Path

from PIL import Image


def save_thumbnail(
    image_bytes: bytes,
    out_path: Path,
    max_size: tuple[int, int] = (365, 620),
    fmt: str = "JPEG",
    quality: int = 78,
) -> tuple[int, int]:
    """Write a compact agent-friendly thumbnail and return its (width, height)."""
    out_path = Path(out_path)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    with Image.open(io.BytesIO(image_bytes)) as img:
        work = img.copy()
        work.thumbnail(max_size, Image.Resampling.LANCZOS)
        normalized_fmt = fmt.upper()
        if normalized_fmt == "JPG":
            normalized_fmt = "JPEG"
        if normalized_fmt == "JPEG":
            work = work.convert("RGB")
            work.save(out_path, format="JPEG", quality=quality, optimize=True)
        else:
            work.save(out_path, format="PNG", optimize=True)
        return work.size


async def capture_dvt(
    out_prefix: str,
    udid: str | None,
    seconds: float,
    max_shots: int,
    thumb_size: tuple[int, int],
    thumb_format: str,
    quality: int,
) -> None:
    try:
        from pymobiledevice3.remote.native_tunnel import establish_native_rsd
        from pymobiledevice3.services.dvt.instruments.dvt_provider import DvtProvider
        from pymobiledevice3.services.dvt.instruments.screenshot import Screenshot
    except ImportError as exc:
        raise RuntimeError(
            "pymobiledevice3 is required for live DVT screenshots. "
            "Install it in a virtualenv: pip install pymobiledevice3 pillow"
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
            )
            print(f"THUMB {thumb_path} ({tw}x{th}, {thumb_path.stat().st_size} bytes)")
    finally:
        await rsd.close()


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", required=True, help="Output file prefix (e.g. ./probes/home)")
    ap.add_argument("--udid", default=None, help="Target iOS device UDID (env: UDID)")
    ap.add_argument("--seconds", type=float, default=0.0, help="0 for single shot, >0 for burst capture")
    ap.add_argument("--max-shots", type=int, default=500, help="Safety cap for burst capture")
    ap.add_argument("--thumb-w", type=int, default=365, help="Thumbnail max width in px")
    ap.add_argument("--thumb-h", type=int, default=620, help="Thumbnail max height in px")
    ap.add_argument("--thumb-format", choices=("jpg", "png"), default="jpg", help="Thumbnail image format")
    ap.add_argument("--quality", type=int, default=78, help="JPEG quality for thumbnail")
    return ap.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    asyncio.run(
        capture_dvt(
            out_prefix=args.out,
            udid=args.udid,
            seconds=args.seconds,
            max_shots=max(1, args.max_shots),
            thumb_size=(max(64, args.thumb_w), max(64, args.thumb_h)),
            thumb_format=args.thumb_format,
            quality=max(40, min(95, args.quality)),
        )
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
