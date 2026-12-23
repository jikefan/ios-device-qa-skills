#!/usr/bin/env python3
"""Generate host compatibility manifests from the canonical plugin.json."""
from __future__ import annotations

import argparse
import json
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MARKETPLACE_NAME = "jikefan-ios-device-qa-skills"


def expected_manifests(root: Path) -> dict[str, dict]:
    plugin = json.loads((root / "plugin.json").read_text(encoding="utf-8"))
    identity = {
        key: plugin[key]
        for key in (
            "name",
            "version",
            "description",
            "author",
            "homepage",
            "repository",
            "license",
            "keywords",
        )
    }
    claude = {**identity, "skills": "./skills/"}
    codex = {
        **identity,
        "skills": "./skills/",
        **plugin["extensions"]["com.openai"],
    }
    claude_marketplace = {
        "name": MARKETPLACE_NAME,
        "description": "High-speed real iOS device automation, video recording & batch QA skills by jikefan",
        "owner": plugin["author"],
        "plugins": [
            {
                "name": plugin["name"],
                "version": plugin["version"],
                "description": plugin["description"],
                "source": "./",
            }
        ],
    }
    codex_marketplace = {
        "name": MARKETPLACE_NAME,
        "interface": {"displayName": "jikefan iOS Device QA Skills"},
        "plugins": [
            {
                "name": plugin["name"],
                "source": {"source": "local", "path": "./"},
                "policy": {"installation": "AVAILABLE", "authentication": "ON_INSTALL"},
                "category": "Development",
            }
        ],
    }
    return {
        ".claude-plugin/plugin.json": claude,
        ".codex-plugin/plugin.json": codex,
        ".claude-plugin/marketplace.json": claude_marketplace,
        ".agents/plugins/marketplace.json": codex_marketplace,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Fail instead of writing stale manifests")
    args = parser.parse_args()
    stale = []
    for relative, value in expected_manifests(ROOT).items():
        path = ROOT / relative
        if args.check:
            try:
                current = json.loads(path.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                current = None
            if current != value:
                stale.append(relative)
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    if stale:
        print("Stale manifests: " + ", ".join(stale))
        print("Run: python scripts/sync_manifests.py")
        return 1
    print("Compatibility manifests are in sync." if args.check else "Generated compatibility manifests.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
