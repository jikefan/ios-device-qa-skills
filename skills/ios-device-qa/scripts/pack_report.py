#!/usr/bin/env python3
"""Aggregate scenario *_result.json artifacts into a PR/tracker-ready Markdown QA report."""
from __future__ import annotations

import argparse
import datetime as dt
import json
import sys
from pathlib import Path


def _rel_link(path_str: str | None, base_dir: Path) -> str:
    if not path_str:
        return "—"
    p = Path(path_str)
    try:
        rel = p.resolve().relative_to(base_dir.resolve())
        return f"[{p.name}]({rel.as_posix()})"
    except ValueError:
        return f"`{p.name}`"


def render_report(
    results: list[dict],
    base_dir: Path,
    title: str = "Device QA Acceptance Report",
    build: str = "",
    commit: str = "",
    device: str = "",
) -> str:
    counts = {"PASS": 0, "FAIL": 0, "NEEDS_VISUAL_REVIEW": 0}
    for item in results:
        st = str(item.get("status", "NEEDS_VISUAL_REVIEW"))
        counts[st] = counts.get(st, 0) + 1

    lines = [
        f"# {title}",
        "",
        f"- **Generated**: {dt.datetime.now(dt.timezone.utc).strftime('%Y-%m-%d %H:%M UTC')}",
    ]
    if build:
        lines.append(f"- **Build**: `{build}`")
    if commit:
        lines.append(f"- **Commit**: `{commit}`")
    if device:
        lines.append(f"- **Device**: {device}")
    lines.append(
        f"- **Summary**: {len(results)} case(s) — "
        f"`PASS`: {counts.get('PASS', 0)}, "
        f"`NEEDS_VISUAL_REVIEW`: {counts.get('NEEDS_VISUAL_REVIEW', 0)}, "
        f"`FAIL`: {counts.get('FAIL', 0)}"
    )
    lines.extend([
        "",
        "## Overview",
        "",
        "| Issue | Scenario | Platform | Status | First Paint | Settle | Bursts | Montage | Video |",
        "| :--- | :--- | :--- | :--- | ---: | ---: | ---: | :--- | :--- |",
    ])

    for item in results:
        metrics = item.get("metrics") or {}
        clicks = metrics.get("click_metrics") or []
        fp_ms = f"{clicks[0]['first_paint_ms']} ms" if clicks and clicks[0].get("first_paint_ms") is not None else "—"
        st_ms = f"{clicks[0]['settle_ms']} ms" if clicks and clicks[0].get("settle_ms") is not None else "—"
        bursts = str(len(metrics.get("motion_bursts", []))) if metrics else "—"
        lines.append(
            f"| `{item.get('issue_id', '—')}` "
            f"| {item.get('name', '—')} "
            f"| {item.get('platform', '—')} "
            f"| **{item.get('status', '—')}** "
            f"| {fp_ms} | {st_ms} | {bursts} "
            f"| {_rel_link(item.get('montage'), base_dir)} "
            f"| {_rel_link(item.get('video'), base_dir)} |"
        )

    lines.extend(["", "## Details", ""])
    for item in results:
        lines.append(f"### `{item.get('issue_id', '—')}` — {item.get('name', '—')}")
        lines.append(f"- **Status**: `{item.get('status', '—')}` ({item.get('duration_sec', 0)}s)")
        if item.get("error"):
            lines.append(f"- **Error**: `{item['error']}`")
        if item.get("assertion_failures"):
            lines.append(f"- **Assertion Failures**: {', '.join(item['assertion_failures'])}")
        metrics = item.get("metrics") or {}
        if metrics:
            lines.append(
                f"- **Video Metrics**: duration `{metrics.get('duration_sec')}s`, "
                f"fps `{metrics.get('effective_fps')}`, "
                f"max jank `{metrics.get('max_jank_ms')} ms`, "
                f"replay suspected `{metrics.get('replay_suspected')}`"
            )
        lines.append("")

    return "\n".join(lines).rstrip() + "\n"


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--results-dir", type=Path, default=None, help="Directory to scan for *_result.json")
    ap.add_argument("--result", type=Path, action="append", default=[], help="Explicit result JSON path (repeatable)")
    ap.add_argument("--title", default="Device QA Acceptance Report")
    ap.add_argument("--build", default="")
    ap.add_argument("--commit", default="")
    ap.add_argument("--device", default="")
    ap.add_argument("--out", required=True, type=Path, help="Output Markdown report path")
    args = ap.parse_args(argv)

    paths: list[Path] = list(args.result)
    if args.results_dir and args.results_dir.exists():
        paths.extend(sorted(args.results_dir.rglob("*_result.json")))

    if not paths:
        print("No result JSON files found.", file=sys.stderr)
        return 1

    results = [json.loads(p.read_text(encoding="utf-8")) for p in paths]
    report = render_report(
        results,
        base_dir=args.out.parent,
        title=args.title,
        build=args.build,
        commit=args.commit,
        device=args.device,
    )
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(report, encoding="utf-8")
    print(f"REPORT {args.out} ({len(results)} case(s))")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
