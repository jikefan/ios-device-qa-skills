#!/usr/bin/env python3
"""Validate package consistency, self-contained links, and public hygiene without network calls."""
from __future__ import annotations

import argparse
import json
import re
from pathlib import Path
from urllib.parse import unquote

import yaml

from sync_manifests import expected_manifests

ROOT = Path(__file__).resolve().parents[1]
IGNORED = {".git", ".venv", "__pycache__"}
PRIVATE_PATTERNS = (
    re.compile(r"/(?:Users|home)/[^\s\"'<>]+"),
    re.compile(r"\bgh[pousr]_[A-Za-z0-9]{24,}\b"),
    re.compile(r"\bgithub_pat_[A-Za-z0-9_]{24,}\b"),
    re.compile(r"\bsk-proj-[A-Za-z0-9_-]{20,}\b"),
    re.compile(r"-----BEGIN (?:RSA |OPENSSH |EC )?PRIVATE KEY-----"),
    re.compile(r"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{16}\b"),
    re.compile(r"\b[0-9A-Fa-f]{40}\b"),
    re.compile(r"\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\b"),
)
TEXT_SUFFIXES = {".md", ".json", ".yaml", ".yml", ".py", ".sh", ".swift", ".mjs", ".plist", ".pbxproj", ".xcscheme", ".txt"}


def inside(path: Path, parent: Path) -> bool:
    try:
        path.resolve().relative_to(parent.resolve())
        return True
    except ValueError:
        return False


def validate_repository(root: Path) -> list[str]:
    root = root.resolve()
    errors: list[str] = []
    try:
        plugin = json.loads((root / "plugin.json").read_text(encoding="utf-8"))
        assert plugin["$schema"] == "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json"
        assert re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", plugin["name"])
        assert re.fullmatch(r"\d+\.\d+\.\d+", plugin["version"])
        assert plugin["description"].strip()
        assert plugin["license"] == "MIT"
        expected = expected_manifests(root)
    except (OSError, ValueError, KeyError, TypeError, AssertionError) as exc:
        return [f"Invalid canonical plugin.json: {type(exc).__name__}: {exc}"]

    for relative, value in expected.items():
        try:
            current = json.loads((root / relative).read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            errors.append(f"{relative}: {exc}")
            continue
        if current != value:
            errors.append(f"{relative}: differs from canonical manifest; run scripts/sync_manifests.py")

    skills = sorted((root / "skills").glob("*/SKILL.md"))
    if {p.parent.name for p in skills} != {"ios-device-qa"}:
        errors.append("Expected discoverable ios-device-qa skill directory")
    for skill in skills:
        text = skill.read_text(encoding="utf-8")
        parts = text.split("---", 2)
        if len(parts) != 3 or parts[0].strip():
            errors.append(f"{skill.relative_to(root)}: missing YAML frontmatter")
            continue
        try:
            front = yaml.safe_load(parts[1])
            if not isinstance(front, dict):
                raise ValueError("frontmatter must be a mapping")
            if front.get("name") != skill.parent.name:
                raise ValueError("name must match its directory")
            if not isinstance(front.get("description"), str) or not front["description"].strip():
                raise ValueError("description must be a nonempty string")
            if not parts[2].strip():
                raise ValueError("skill body is empty")
            meta = yaml.safe_load((skill.parent / "agents/openai.yaml").read_text(encoding="utf-8"))
            interface = meta["interface"]
            if not 25 <= len(interface["short_description"]) <= 64:
                raise ValueError("UI short_description must be 25-64 characters")
            if f"${front['name']}" not in interface["default_prompt"]:
                raise ValueError("UI default_prompt must mention the skill")
        except (yaml.YAMLError, OSError, ValueError, KeyError, TypeError) as exc:
            errors.append(f"{skill.relative_to(root)}: {exc}")

    for path in sorted(root.rglob("*")):
        if any(part in IGNORED for part in path.relative_to(root).parts):
            continue
        if path.is_symlink():
            errors.append(f"{path.relative_to(root)}: symlinks are not portable package resources")
            continue
        if not path.is_file() or path.suffix not in TEXT_SUFFIXES:
            continue
        text = path.read_text(encoding="utf-8")
        for pattern in PRIVATE_PATTERNS:
            if pattern.search(text):
                errors.append(f"{path.relative_to(root)}: possible private path/token/device ID; inspect before publishing")
        if path.suffix != ".md":
            continue
        if text.count("```") % 2:
            errors.append(f"{path.relative_to(root)}: unbalanced code fences")
        for match in re.finditer(r"\[[^\]]+\]\(([^\s)]+)(?:\s+[^)]*)?\)", text):
            target = match.group(1).strip("<>")
            if re.match(r"[a-zA-Z][a-zA-Z0-9+.-]*:", target) or target.startswith("#"):
                continue
            relative = unquote(target.split("#", 1)[0])
            resolved = (path.parent / relative).resolve()
            if not inside(resolved, root):
                errors.append(f"{path.relative_to(root)}: reference escapes package: {target}")
                continue
            if not resolved.exists():
                errors.append(f"{path.relative_to(root)}: missing reference: {target}")
            if "skills" in path.relative_to(root).parts:
                skill_root = root / "skills" / path.relative_to(root).parts[1]
                if not inside(resolved, skill_root):
                    errors.append(f"{path.relative_to(root)}: skill reference is not self-contained: {target}")
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    args = parser.parse_args()
    errors = validate_repository(args.root)
    if errors:
        for error in errors:
            print("ERROR:", error)
        return 1
    print("Validated: portable manifest, host catalogs, self-contained ios-device-qa skill, links and hygiene checks.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
