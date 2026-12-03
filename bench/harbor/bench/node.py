"""`metacodes-bench node`: this installation as a Bench node another one drives over SSH.

Every machine with `metacodes` installed is a node. A workbench reaches
another node the way an editor reaches a remote host: it runs that node's
own `metacodes` over SSH and talks to it on the channel's stdin/stdout.

    metacodes-bench node info [--json] [--peer NAME]
    metacodes-bench node peers [--json]
    metacodes-bench node run <spec.json>
    metacodes-bench node attach <spec.json>
    metacodes-bench node upgrade <spec.json | runs-dir>
    metacodes-bench node build                   # {"ref", "repo"} on stdin
    metacodes-bench node results <summary|final|job|log|trial> <job-dir> [trial]
    metacodes-bench node manifest <job-dir>
    metacodes-bench node pack <job-dir>          # JSON items on stdin
    metacodes-bench node egress-probe <json>

`info` describes this node from its own point of view: version, protocol,
machine, and the WorkBuddy-Bench commit installed in its Harbor environment.
`--peer` names the workbench asking, which this node remembers, so either
side can list the other (`peers`).

`run` executes one run on this node: the Harbor argv the workbench built
(remote.py). The channel protocol is remote.py's: the first stdin line carries the secrets,
later lines a refreshed token or `cancel`; stdout carries JSON events.
`attach` reconnects a new session to a run whose session was lost.
`upgrade` hands each running run (one spec, or every run in a runs
directory) to a driver of this node's version without interrupting it; it is
what setup runs after updating the node.
`build` builds one git revision's Linux unit in this node's own Docker,
exactly as `metacodes-bench build` does on its own machine (builds.py), and
prints the unit as the last stdout line; closing stdin cancels it.
`manifest`, `pack` and `egress-probe` are remote.py's job copy-back and
setup's container egress check.

Python 3.9, stdlib only.
"""
from __future__ import annotations

import json
import os
import platform
import socket
import sys
import threading
from pathlib import Path

from bench.harbor.bench import builds, executors, remote
from bench.harbor.bench.runner import atomic_json, now, settings
from bench.workbuddy import harbor_receipt, installed_commit

# Raised whenever the workbench and a node stop understanding each other's
# `info` or `run`; the workbench refuses a node with another protocol.
PROTOCOL = 16
PEERS = "peers.json"


class Node:
    def __init__(self, state_root: Path, version: str):
        self.root = Path(state_root) / "bench"
        self.version = version or "unknown"
        self.cfg = settings(self.root / "workbench.json")

    def info(self):
        harbor = executors.local_facts(executors.LocalExecutor(executors.DEFAULT_LOCAL, self.cfg.get("harbor")))
        return {"protocol": PROTOCOL, "version": self.version, "host": socket.gethostname(),
                "os": platform.system(), "arch": platform.machine(),
                "workbuddy": installed_commit(harbor_receipt(harbor.get("harbor")))}

    def remember(self, peer: str):
        if not executors.HOST.fullmatch(peer or ""):
            return
        known = settings(self.root / PEERS)
        known[peer] = {"last_seen": now()}
        atomic_json(self.root / PEERS, known)

    def peers(self):
        outgoing = []
        try:
            configured, _ = executors.configured(self.cfg)
            outgoing = [e.public() for e in configured if isinstance(e, executors.SshExecutor)]
        except ValueError:
            pass
        incoming = [{"name": name, **value} for name, value in sorted(settings(self.root / PEERS).items())
                    if isinstance(value, dict)]
        return {"outgoing": outgoing, "incoming": incoming}

    def run(self, spec_path: str) -> int:
        spec = json.loads(Path(spec_path).read_text(encoding="utf-8"))
        if spec.get("worker_results"):
            from bench.harbor.store.config import for_workbench
            path = Path(spec_path).resolve().parent / "result-store.json"
            if not path.exists():
                atomic_json(path, for_workbench(self.cfg, self.root / "workbench.json").to_json())
        return remote.run(spec_path)

    def build(self) -> int:
        try:
            request = json.loads(sys.stdin.buffer.readline())
            ref, repo = request["ref"], request.get("repo")
        except (ValueError, KeyError, TypeError):
            print("missing build request line", file=sys.stderr)
            return 2
        stop = threading.Event()

        def hang_up():
            while sys.stdin.buffer.read(1 << 16):
                pass
            stop.set()

        threading.Thread(target=hang_up, daemon=True).start()
        try:
            unit, info = builds.bundle(ref, self.root, repo if isinstance(repo, str) else None, cancelled=stop.is_set)
        except builds.BuildError as exc:
            print(f"{socket.gethostname()}：{exc}", file=sys.stderr, flush=True)
            return 1
        print(json.dumps({"bundle": unit.name, "path": str(unit), **info}, ensure_ascii=False), flush=True)
        return 0


def main(argv, state_root, version) -> int:
    os.environ["PATH"] = executors.search_path()
    args = list(argv)
    node = Node(state_root, version)
    action = args.pop(0) if args else ""
    if action == "info":
        if "--peer" in args[:-1]:
            node.remember(args[args.index("--peer") + 1])
        value = node.info()
        print(json.dumps(value, ensure_ascii=False) if "--json" in args else render_info(value))
        return 0
    if action == "peers":
        value = node.peers()
        print(json.dumps(value, ensure_ascii=False) if "--json" in args else render_peers(value))
        return 0
    if action == "results" and len(args) in (2, 3):
        from bench.harbor.bench.results import worker_result
        print(json.dumps(worker_result(node, *args), allow_nan=False))
        return 0
    if action == "run" and len(args) == 1:
        code = node.run(args[0])
        # The control channel's reader may still block on stdin, which the
        # workbench closes only after this process ends: exit without the
        # interpreter's shutdown waiting on that thread's buffer lock.
        sys.stdout.flush()
        sys.stderr.flush()
        os._exit(code)
    if action == "upgrade" and len(args) == 1:
        return remote.upgrade(args[0])
    if action == "attach" and len(args) == 1:
        code = remote.attach(args[0])
        sys.stdout.flush()
        os._exit(code)
    if action == "build" and not args:
        code = node.build()
        sys.stdout.flush()
        sys.stderr.flush()
        os._exit(code)
    if action in ("manifest", "pack", "egress-probe") and len(args) == 1:
        return remote.main([action, args[0]])
    print("usage: metacodes-bench node info [--json] | peers [--json] | run <spec> | attach <spec> | "
          "upgrade <spec|runs-dir> | build | "
          "results <summary|final|job|log|trial> <dir> [trial] | manifest <dir> | pack <dir> | egress-probe <json>", file=sys.stderr)
    return 2


def render_info(value) -> str:
    lines = [f"Bench {value['version']} 节点 {value['host']}（{value['os']} {value['arch']}，协议 {value['protocol']}）"]
    lines.append("  Harbor 中的 WorkBuddy-Bench：" + (value["workbuddy"] or "未安装"))
    return "\n".join(lines)


def render_peers(value) -> str:
    lines = ["本节点连接的执行机器："]
    lines += ["  " + e["label"] for e in value["outgoing"]] or ["  （无）"]
    lines.append("连接过本节点的工作台：")
    lines += [f"  {p['name']}（最近 {p.get('last_seen', '?')}）" for p in value["incoming"]] or ["  （无）"]
    return "\n".join(lines)
