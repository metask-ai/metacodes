#!/usr/bin/env python3
import argparse
import json
import subprocess
import sys
from pathlib import Path

CRATE = Path(__file__).resolve().parent.parent
VENDORED = CRATE / "third_party"
LICENSE_PREFIXES = ("license", "licence", "copying", "notice", "unlicense")


def runtime_packages(metadata: dict) -> list[dict]:
    packages = {package["id"]: package for package in metadata["packages"]}
    nodes = {node["id"]: node for node in metadata["resolve"]["nodes"]}
    seen: set[str] = set()
    pending = [metadata["resolve"]["root"]]
    while pending:
        current = pending.pop()
        if current in seen:
            continue
        seen.add(current)
        for dep in nodes[current]["deps"]:
            if any(kind["kind"] is None for kind in dep["dep_kinds"]):
                pending.append(dep["pkg"])
    chosen = [packages[package_id] for package_id in seen if packages[package_id].get("source") or vendored(packages[package_id])]
    return sorted(chosen, key=lambda package: (package["name"], package["version"]))


def vendored(package: dict) -> bool:
    return VENDORED.resolve() in Path(package["manifest_path"]).resolve().parents


def license_cell(package: dict) -> str:
    licence = package.get("license") or "see below"
    if package.get("source") is None:
        where = Path(package["manifest_path"]).resolve().parent.relative_to(CRATE.resolve()).as_posix()
        return f"{licence}; vendored with a patch in `{where}` (see {package['name']} above)"
    return licence


def license_texts(package: dict) -> list[tuple[str, str]]:
    root = Path(package["manifest_path"]).parent
    texts = []
    named = package.get("license_file")
    candidates = [root / named] if named else []
    candidates.extend(sorted(path for path in root.iterdir() if path.is_file() and path.name.lower().startswith(LICENSE_PREFIXES)))
    for path in dict.fromkeys(candidates):
        if path.is_file():
            texts.append((path.name, path.read_text(encoding="utf-8", errors="replace").strip()))
    return texts


def render(packages: list[dict]) -> tuple[str, list[str]]:
    parts = [
        "# metacodes-tui third-party notices",
        "",
        "`bin/metacodes-tui` is the terminal interface written in Rust (`apps/cli/tui-rs`).",
        "It links the AgentCore library built from this release's source and the crates below.",
        "",
        (CRATE / "THIRD_PARTY.md").read_text(encoding="utf-8").strip(),
        "",
        "## metacode-rust LICENSE",
        "",
        "```",
        (CRATE / "third_party/metacode-rust/LICENSE").read_text(encoding="utf-8").strip(),
        "```",
        "",
        "## metacode-rust NOTICE",
        "",
        "```",
        (CRATE / "third_party/metacode-rust/NOTICE").read_text(encoding="utf-8").strip(),
        "```",
        "",
        "## Rust crates",
        "",
        "| Crate | Version | License |",
        "|---|---|---|",
    ]
    parts.extend(f"| {package['name']} | {package['version']} | {license_cell(package)} |" for package in packages)
    printed: dict[str, str] = {}
    for package in packages:
        texts = license_texts(package)
        if not texts:
            parts.extend(["", f"### {package['name']} {package['version']}", "", f"License {package.get('license')}; the crate ships no licence file. Source: {package.get('repository') or package['name']}"])
            continue
        for name, text in texts:
            heading = f"{package['name']} {package['version']}: {name}"
            if text in printed:
                parts.extend(["", f"### {heading}", "", f"Same text as {printed[text]}."])
                continue
            printed[text] = heading
            parts.extend(["", f"### {heading}", "", "```", text, "```"])
    unlicensed = [f"{package['name']} {package['version']}" for package in packages if not package.get("license") and not license_texts(package)]
    return "\n".join(parts) + "\n", unlicensed


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--target", required=True)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    metadata = json.loads(
        subprocess.run(
            ["cargo", "metadata", "--format-version", "1", "--locked", "--filter-platform", args.target, "--features", "kernel"],
            cwd=CRATE,
            check=True,
            capture_output=True,
            text=True,
        ).stdout
    )
    text, unlicensed = render(runtime_packages(metadata))
    if unlicensed:
        print("no licence for: " + ", ".join(unlicensed), file=sys.stderr)
        return 1
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(text, encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
