from __future__ import annotations

import contextlib
import json
import os
import shlex
import shutil
import subprocess
import uuid
from dataclasses import dataclass
from pathlib import Path, PurePosixPath
from typing import Optional

ROOT = Path.home() / ".cache" / "metacodes-bench" / "harnesses"
REMOTE = PurePosixPath("/opt/metacodes-harness")
BIN = PurePosixPath("/usr/local/bin")
NVM_SHIM = ": metacodes-harness"
NODE_IMAGE = "node:22-bookworm-slim"
COMPLETE = ".complete"
LAUNCHERS = "launch"
ATTEMPTS = 2
INSTALL_TIMEOUT = 900
PI_RENAMED_IN = (0, 74, 0)


@dataclass(frozen=True)
class Harness:
    name: str
    version: str
    package: str
    npm_flags: tuple = ()

    @property
    def key(self) -> str:
        return f"{self.name}-{self.version}"

    @property
    def directory(self) -> Path:
        return ROOT / self.key


def pi_package(version: str) -> str:
    with contextlib.suppress(ValueError):
        if tuple(int(part) for part in version.split(".")) < PI_RENAMED_IN:
            return "@mariozechner/pi-coding-agent"
    return "@earendil-works/pi-coding-agent"


def harness(name: str, version: Optional[str]) -> Optional[Harness]:
    if not version:
        return None
    if name == "codex":
        return Harness(name, version, "@openai/codex")
    if name == "claude-code":
        return Harness(name, version, "@anthropic-ai/claude-code")
    if name == "pi":
        return Harness(name, version, pi_package(version), ("--ignore-scripts",))
    return None


def for_trial(trial_config) -> Optional[Harness]:
    from bench.harbor.command import HARNESSES
    agent = getattr(trial_config, "agent", None)
    paths = {getattr(agent, "import_path", None), getattr(agent, "name", None)}
    names = [name for name, entry in HARNESSES.items() if entry["agent"] in paths]
    if not names:
        return None
    return harness(names[0], (getattr(agent, "kwargs", None) or {}).get("version"))


def npm_registry(trial_config) -> Optional[str]:
    environment = getattr(trial_config, "environment", None)
    registry = None
    for overlay in getattr(environment, "extra_docker_compose", None) or []:
        try:
            services = json.loads(Path(overlay).read_text(encoding="utf-8")).get("services") or {}
        except (OSError, ValueError, AttributeError):
            continue
        variables = ((services.get("main") or {}).get("environment")) if isinstance(services, dict) else None
        if isinstance(variables, dict) and variables.get("NPM_CONFIG_REGISTRY"):
            registry = variables["NPM_CONFIG_REGISTRY"]
    return registry


def prepared(spec: Harness) -> bool:
    return (spec.directory / COMPLETE).is_file()


def install_script(spec: Harness) -> str:
    flags = " ".join(spec.npm_flags)
    return (f"npm install -g --prefix /out {flags} {shlex.quote(spec.package + '@' + spec.version)} "
            '&& cp "$(command -v node)" /out/bin/node')


def write_launchers(directory: Path) -> None:
    launchers = directory / LAUNCHERS
    launchers.mkdir()
    for entry in sorted((directory / "bin").iterdir()):
        if entry.name == "node":
            continue
        target = PurePosixPath(REMOTE, entry.resolve().relative_to(directory.resolve()).as_posix())
        with entry.open("rb") as handle:
            first_line = handle.readline()
        command = shlex.quote(str(target))
        if first_line.startswith(b"#!") and b"node" in first_line:
            command = shlex.quote(str(REMOTE / "bin" / "node")) + " " + command
        launcher = launchers / entry.name
        launcher.write_text(f'#!/bin/sh\nexec {command} "$@"\n', encoding="utf-8")
        launcher.chmod(0o755)
    if not any(launchers.iterdir()):
        raise RuntimeError("npm 安装后 bin 目录里没有命令")


def build(spec: Harness, registry: Optional[str], staging: Path, runner=subprocess.run) -> None:
    environment = ["-e", "HOME=/tmp"] + (["-e", "NPM_CONFIG_REGISTRY=" + registry] if registry else [])
    argv = ["docker", "run", "--rm", "-u", f"{os.getuid()}:{os.getgid()}", *environment,
            "-v", f"{staging}:/out", NODE_IMAGE, "sh", "-c", install_script(spec)]
    error = ""
    for _ in range(ATTEMPTS):
        done = runner(argv, stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=INSTALL_TIMEOUT)
        if done.returncode == 0:
            write_launchers(staging)
            return
        error = (done.stderr or done.stdout or "")[-600:]
        shutil.rmtree(staging)
        staging.mkdir()
    raise RuntimeError(f"安装 {spec.package}@{spec.version} 失败：{error}")


def prepare(spec: Harness, registry: Optional[str], runner=subprocess.run) -> dict:
    import fcntl

    if prepared(spec):
        return {"status": "present"}
    ROOT.mkdir(parents=True, exist_ok=True)
    with open(ROOT / (spec.key + ".lock"), "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if prepared(spec):
            return {"status": "present"}
        staging = ROOT / f".{spec.key}.{uuid.uuid4().hex[:8]}"
        staging.mkdir()
        try:
            build(spec, registry, staging, runner)
            (staging / COMPLETE).touch()
            shutil.rmtree(spec.directory, ignore_errors=True)
            os.replace(staging, spec.directory)
        finally:
            shutil.rmtree(staging, ignore_errors=True)
    return {"status": "built"}


def launcher_targets(body: str) -> str:
    return (f"for launcher in {shlex.quote(str(REMOTE / LAUNCHERS))}/*; do "
            f"target={shlex.quote(str(BIN))}/\"$(basename \"$launcher\")\"; {body}; done")


async def place(agent, environment, spec: Optional[Harness]) -> bool:
    if spec is None or not prepared(spec):
        return False
    remote = shlex.quote(str(REMOTE))
    await agent.exec_as_root(environment, command=f"rm -rf {remote} && mkdir -p {remote}")
    await environment.upload_dir(spec.directory, str(REMOTE))
    link = 'if [ ! -e "$target" ] && [ ! -L "$target" ]; then ln -s "$launcher" "$target"; fi'
    await agent.exec_as_root(
        environment,
        command=f"chmod -R a+rX {remote} && mkdir -p {shlex.quote(str(BIN))} && {launcher_targets(link)}")
    await agent.exec_as_agent(
        environment,
        command=(f'[ -e "$HOME/.nvm/nvm.sh" ] || {{ mkdir -p "$HOME/.nvm" && '
                 f'echo {shlex.quote(NVM_SHIM)} > "$HOME/.nvm/nvm.sh"; }}'))
    return True


async def withdraw(agent, environment) -> None:
    unlink = 'if [ "$(readlink "$target")" = "$launcher" ]; then rm -f "$target"; fi'
    await agent.exec_as_root(
        environment, command=f"{launcher_targets(unlink)}; rm -rf {shlex.quote(str(REMOTE))}")
    await agent.exec_as_agent(
        environment,
        command=(f'if [ "$(cat "$HOME/.nvm/nvm.sh" 2>/dev/null)" = {shlex.quote(NVM_SHIM)} ]; then '
                 'rm -f "$HOME/.nvm/nvm.sh"; rmdir "$HOME/.nvm" 2>/dev/null || true; fi'))
