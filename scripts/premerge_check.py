#!/usr/bin/env python3
from __future__ import annotations

import argparse
from datetime import datetime, timedelta, timezone
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

REPOSITORY = "metask-ai/metacodes"
CREATION_SLACK = timedelta(minutes=2)
# The PR labels CI's "Layer baseline only shrinks" step turns into layer:check options.
LAYER_LABELS = {
    "cli-internal-growth": "-Dlayer-allow-cli-internal-growth=true",
    "layer-widening": "-Dlayer-allow-widening=true",
}


def git(root, *args):
    return subprocess.check_output(["git", *args], cwd=root, text=True).strip()


def parse_time(value: str) -> datetime:
    return datetime.fromisoformat(value.replace("Z", "+00:00"))


def last_ci_run(runs, head: str):
    own = [run for run in runs if run.get("head_sha") == head and run.get("event") == "pull_request"]
    return max(own, key=lambda run: parse_time(run["created_at"]), default=None)


def main_commits_since(root, main_ref: str, created_at: datetime):
    cutoff = (created_at - CREATION_SLACK).astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    out = git(root, "log", "--first-parent", "--format=%H %cI %s", "--since=" + cutoff, main_ref)
    return [line for line in out.splitlines() if line]


def ci_runs(repository: str, head: str):
    out = subprocess.check_output(
        ["gh", "api", "repos/%s/actions/workflows/ci.yml/runs?event=pull_request&head_sha=%s&per_page=100" % (repository, head)],
        text=True)
    return json.loads(out)["workflow_runs"]


def repository_url(repository: str) -> str:
    return "https://github.com/%s.git" % repository


def fetch_target(root, source: str, pr: int) -> str:
    git(root, "fetch", "-q", "--no-tags", source,
        "+refs/heads/main:refs/premerge-check/main", "+refs/pull/%d/head:refs/premerge-check/head" % pr)
    return git(root, "rev-parse", "refs/premerge-check/main")


def pr_head(repository: str, pr: int) -> str:
    return subprocess.check_output(
        ["gh", "pr", "view", str(pr), "--repo", repository, "--json", "headRefOid", "--jq", ".headRefOid"],
        text=True).strip()


def pr_labels(repository: str, pr: int):
    out = subprocess.check_output(
        ["gh", "pr", "view", str(pr), "--repo", repository, "--json", "labels", "--jq", ".labels[].name"],
        text=True)
    return set(out.split())


def gate_command(main_ref: str, labels):
    # layer:check compares against main as CI compares a PR against its base;
    # left alone it would pick where HEAD left the local origin/main.
    return (["zig", "build", "gate:static", "-Dlayer-base=" + main_ref]
            + [flag for label, flag in LAYER_LABELS.items() if label in labels])


def merged_worktree(root, main_ref: str, head: str, path: Path) -> bool:
    git(root, "worktree", "add", "--detach", "-q", str(path), main_ref)
    merge = subprocess.run(
        ["git", "-c", "user.name=premerge-check", "-c", "user.email=premerge-check@invalid",
         "merge", "--no-ff", "--no-edit", "-q", head],
        cwd=path, text=True)
    return merge.returncode == 0


def main(argv=None):
    parser = argparse.ArgumentParser(
        description="Before merging a reviewed PR: when main has moved since its last CI run, "
                    "run zig build gate:static on the head merged with the current main.")
    parser.add_argument("--pr", type=int, required=True)
    parser.add_argument("--head", required=True, help="the full reviewed head SHA")
    parser.add_argument("--repository", default=REPOSITORY)
    parser.add_argument("--source", help="where to fetch main and the PR head; the repository's GitHub URL by default")
    parser.add_argument("--keep", action="store_true", help="keep the merge worktree")
    args = parser.parse_args(argv)
    root = Path(git(Path.cwd(), "rev-parse", "--show-toplevel"))

    current = pr_head(args.repository, args.pr)
    if current != args.head:
        print("PR #%d head is %s, not the reviewed %s: review and validate the new head first" % (args.pr, current, args.head))
        return 1
    main_ref = fetch_target(root, args.source or repository_url(args.repository), args.pr)

    run = last_ci_run(ci_runs(args.repository, args.head), args.head)
    if run is None:
        print("no pull_request CI run of ci.yml for %s: checking the merge with main %s" % (args.head[:12], main_ref[:12]))
    else:
        newer = main_commits_since(root, main_ref, parse_time(run["created_at"]))
        if not newer:
            print("main %s has no commit since CI run %s (created %s): no check needed"
                  % (main_ref[:12], run["id"], run["created_at"]))
            return 0
        print("main moved since CI run %s (created %s):" % (run["id"], run["created_at"]))
        for line in newer:
            print("  " + line)

    path = Path(tempfile.mkdtemp(prefix="premerge-%d-" % args.pr))
    try:
        if not merged_worktree(root, main_ref, args.head, path):
            print("%s does not merge cleanly onto main %s: merge main into the branch first" % (args.head[:12], main_ref[:12]))
            return 1
        print("running zig build gate:static on %s + main %s in %s" % (args.head[:12], main_ref[:12], path))
        command = gate_command(main_ref, pr_labels(args.repository, args.pr))
        if subprocess.run(command, cwd=path).returncode != 0:
            print("gate:static fails on the merge with main %s: merge main into the branch, fix, and let CI run again" % main_ref[:12])
            return 1
        print("gate:static passes on the merge with main %s" % main_ref[:12])
        return 0
    finally:
        if not args.keep:
            subprocess.run(["git", "worktree", "remove", "--force", str(path)], cwd=root, stderr=subprocess.DEVNULL)
            shutil.rmtree(path, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
