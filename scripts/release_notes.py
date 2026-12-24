#!/usr/bin/env python3
"""Print one release's section of CHANGELOG.md (`## <version> — <date>` up to
the next `## ` heading), or of sdk/CHANGELOG.md for an `agentcore-vX.Y.Z` tag,
as the GitHub release notes.

`release.yml`'s publish job pipes this into `gh release create --notes-file`;
doc/RELEASE_AUTOMATION_DESIGN.md stage C. A section over GitHub's release body
limit is cut after the last whole entry that fits and ends with a pointer to
the full text. AgentCore's own release (`agentcore-vX.Y.Z`) prints its version,
ABI revision and package versions, then its changes and migration steps from
`sdk/CHANGELOG.md`.
Python 3.9, stdlib only.
"""
from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import agentcore_contract  # noqa: E402
import npm_publish  # noqa: E402
import release_cut  # noqa: E402

# GitHub refuses a longer release body (125,000 characters); measured in UTF-8
# bytes like release_cut.PR_BODY_LIMIT, which never undercounts it.
RELEASE_BODY_LIMIT = 125000


def fit_notes(section: str, version: str, limit: int = RELEASE_BODY_LIMIT, tail_for=None) -> str:
    """The section unchanged, or, over `limit`, its heading and entries up to
    the last whole `- ` entry or `### ` subsection that fits, then a pointer."""
    if release_cut.body_size(section) <= limit:
        return section
    lines = section.rstrip("\n").splitlines()
    prefix = [0]
    for line in lines:
        prefix.append(prefix[-1] + release_cut.body_size(line) + 1)
    cuts = [k for k in range(len(lines) - 1, 0, -1) if k == 1 or lines[k].startswith(("- ", "### "))]
    for k in cuts:
        tail = (tail_for or pointer)(version, len(lines) - k)
        if prefix[k] + release_cut.body_size(tail) <= limit:
            return "\n".join(lines[:k]).rstrip("\n") + "\n" + tail
    raise release_cut.CutError(f"the notes for {version} do not fit GitHub's {limit:,} even as a heading and a pointer")


def pointer(version: str, dropped: int) -> str:
    return (
        f"\n_The notes stop here: {dropped} more lines do not fit a GitHub release. The full section is in "
        f"`CHANGELOG.md` at tag `{version}`, and every archive below carries it as "
        f"`share/doc/CHANGELOG-{version}.md`._\n"
    )


def agentcore_notes(root: Path, version: str) -> str:
    entry = agentcore_contract.load_ledger(root).by_version(version)
    if entry is None:
        raise release_cut.CutError(f"{agentcore_contract.LEDGER} has no AgentCore {version}")
    lines = [
        f"## AgentCore {entry.version}",
        "",
        f"AgentCore **{entry.version}** is the C ABI library, binary ABI v{entry.abi_version} revision {entry.abi_revision}: "
        f"the `metask-agentcore-{entry.version}-*` archives (library, `metask/agentcore.h` and the Zig and Rust bindings) for C, C++, Zig and Rust, "
        f"the self-contained `metacodes_base-{entry.version}.tar.gz` Zig source package, "
        f"`metacodes` {agentcore_contract.python_version(entry.version)} on Python and `{npm_publish.package_name(npm_publish.AGENTCORE)}` {agentcore_contract.node_version(entry.version)} on npm.",
        "",
    ]
    section = release_cut.release_section(
        release_cut.read(root, agentcore_contract.SDK_CHANGELOG), entry.version, agentcore_contract.SDK_CHANGELOG
    ).rstrip("\n").splitlines()[1:]
    if "### Migration" not in section:
        section += ["", "### Migration", "", "- No migration steps."]
    body = "\n".join(line if not line.startswith("### ") else "#" + line for line in section).strip("\n")
    block = "\n".join(lines) + "\n" + body + "\n"
    return fit_notes(block, entry.version, RELEASE_BODY_LIMIT, sdk_pointer)


def sdk_pointer(version: str, dropped: int) -> str:
    return f"\n_{dropped} more lines of AgentCore's notes do not fit here. The full section is in `{agentcore_contract.SDK_CHANGELOG}` at this tag, under `## {version}`._\n\n"


def release_notes(root: Path, tag: str) -> str:
    match = agentcore_contract.RELEASE_TAG_RE.match(tag)
    if match:
        return agentcore_notes(root, match.group(1))
    return fit_notes(release_cut.release_section(release_cut.read(root, release_cut.CHANGELOG), tag), tag)


def main(argv: list) -> int:
    if len(argv) != 2 or not (release_cut.TAG_RE.match(argv[1]) or agentcore_contract.RELEASE_TAG_RE.match(argv[1])):
        print("usage: release_notes.py X.Y.Z|agentcore-vX.Y.Z", file=sys.stderr)
        return 2
    root = Path(__file__).resolve().parents[1]
    try:
        sys.stdout.write(release_notes(root, argv[1]))
    except release_cut.CutError as exc:
        print(f"release_notes: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
