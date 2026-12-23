#!/usr/bin/env python3
"""Patch an .xctestrun plist so attachments/videos are kept and optional env vars are injected."""
from __future__ import annotations

import argparse
import plistlib
from pathlib import Path


def _is_target_dict(obj: object) -> bool:
    return isinstance(obj, dict) and any(
        key in obj for key in ("TestBundlePath", "TestHostPath", "UITargetAppPath", "BlueprintName")
    )


def patch_xctestrun_data(
    plist_data: dict,
    env_overrides: dict[str, str] | None = None,
    lifetime: str = "keepAlways",
) -> tuple[dict, int]:
    """Mutate a copy of an XCTestRun v1 or v2 plist dict and return (patched_dict, target_count)."""
    updated = plistlib.loads(plistlib.dumps(plist_data))
    env_overrides = env_overrides or {}
    targets: list[dict] = []

    # XCTestRun v2: TestConfigurations[*].TestTargets[*]
    configs = updated.get("TestConfigurations")
    if isinstance(configs, list):
        for cfg in configs:
            if isinstance(cfg, dict) and isinstance(cfg.get("TestTargets"), list):
                for tgt in cfg["TestTargets"]:
                    if isinstance(tgt, dict):
                        targets.append(tgt)

    # XCTestRun v1: top-level target dicts
    if not targets:
        for key, value in updated.items():
            if key == "__xctestrun_metadata__":
                continue
            if _is_target_dict(value):
                targets.append(value)

    for tgt in targets:
        tgt["SystemAttachmentLifetime"] = lifetime
        tgt["UserAttachmentLifetime"] = lifetime
        if env_overrides:
            env_map = dict(tgt.get("EnvironmentVariables") or {})
            env_map.update(env_overrides)
            tgt["EnvironmentVariables"] = env_map

    return updated, len(targets)


def parse_env_pairs(pairs: list[str]) -> dict[str, str]:
    parsed: dict[str, str] = {}
    for item in pairs:
        if "=" not in item:
            raise ValueError(f"Expected KEY=VALUE for --env, got: {item!r}")
        key, val = item.split("=", 1)
        if not key.strip():
            raise ValueError(f"Empty env var name in: {item!r}")
        parsed[key.strip()] = val
    return parsed


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--input", required=True, type=Path, help="Input .xctestrun path")
    ap.add_argument("--output", required=True, type=Path, help="Output patched .xctestrun path")
    ap.add_argument(
        "--env",
        action="append",
        default=[],
        help="Environment variable KEY=VALUE to inject into each test target (repeatable)",
    )
    ap.add_argument(
        "--lifetime",
        default="keepAlways",
        choices=("keepAlways", "deleteOnSuccess", "never"),
        help="Attachment lifetime policy (default: keepAlways)",
    )
    args = ap.parse_args(argv)

    env_overrides = parse_env_pairs(args.env)
    raw = plistlib.loads(args.input.read_bytes())
    patched, count = patch_xctestrun_data(raw, env_overrides=env_overrides, lifetime=args.lifetime)
    if count == 0:
        raise SystemExit(f"No test targets found in {args.input}")

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(plistlib.dumps(patched))
    print(f"Patched {count} target(s) -> {args.output} (lifetime={args.lifetime}, env_keys={sorted(env_overrides)})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
