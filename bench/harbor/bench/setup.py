"""One-click setup of a Bench execution machine (`metacodes-bench setup`).

Each step checks first, installs only what is missing, then verifies, and
logs every command it runs. `dry_run` executes the read-only checks and lists
the exact commands an install would run. Results the readiness checks need
(Harbor path, Linux release bundle) are written to `workbench.json`; no secret
is ever stored or printed. Steps that need root run only with passwordless
sudo; otherwise the step reports the exact command for the user. Signing in to
Metask always stays with the user (`metacodes login`, or the page's 登录
button, which shows the device code).

    python3 -m bench.harbor.bench.setup --config <workbench.json> \
        [--executor NAME] [--dry-run] [--progress FILE]

Python 3.9, stdlib only.
"""
from __future__ import annotations

import datetime as dt
import getopt
import hashlib
import ipaddress
import json
import os
import re
import shlex
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.request
import uuid
from pathlib import Path, PurePosixPath
from typing import Callable, Dict, List, Optional

from bench.harbor import gateway as gateway_script
from bench.harbor.command import DEFAULT_EXECUTABLE, check_bundle, resolve_executable
from bench.harbor.bench import data, executors
from bench.harbor.bench.executors import LocalExecutor, SshExecutor, display, shell_argv
from bench import workbuddy

UV_VERSION = "0.13.9"
HARBOR_VERSION = "0.26.0"
HARBOR_PYTHON = "3.12"
PSYCOPG = "psycopg[binary]==3.2.13" if sys.version_info < (3, 10) else "psycopg[binary]==3.3.9"
RELEASE_BASE = "https://github.com/metask-ai/metacodes/releases"
RELEASE_API = "https://api.github.com/repos/metask-ai/metacodes/releases/latest"
RELEASES_API = "https://api.github.com/repos/metask-ai/metacodes/releases?per_page=100"
RELEASES_TTL = 600
LINUX_TARGET = "x86_64-linux-gnu"          # release asset target (release.yml)
CROSS_TARGET = "x86_64-linux-gnu.2.31"     # its cli_target: glibc baseline
SEMVER = r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)"
RELEASE = re.compile(rf"^{SEMVER}$")
AGENTCORE_RELEASE = re.compile(rf"^agentcore-v({SEMVER})$")
MIN_AGENTCORE_RELEASE = (0, 21, 2)
ROSETTA = "${METACODES_BENCH_ROSETTA_DIR:-/Library/Apple/usr/libexec/oah/RosettaLinux}"
COLIMA_DEFAULTS = {"emulation": "rosetta", "cpu": 4, "memory": 8, "disk": 100}
# Docker on Colima: containers reach the Mac's loopback through the VM's
# user-mode gateway (host.lima.internal).
COLIMA_HOST = "192.168.5.2"
PROBE_IMAGE = "alpine:3.20"
FINAL = {"ok", "done", "planned", "manual", "failed", "skipped"}


def now():
    return dt.datetime.now(dt.timezone.utc).isoformat()


class Manual(Exception):
    """The step needs the user: `command` is what they should run."""

    def __init__(self, message, command=None):
        super().__init__(message)
        self.command = command


class Failed(Exception):
    pass


class Skip(Exception):
    pass


class Setup:
    """State and command runner shared by the steps of one setup run."""

    def __init__(self, config_path, executor_name=None, *, dry_run=False, on_change=None,
                 runner=subprocess.run, popen=subprocess.Popen, options=None):
        self.config_path = Path(config_path)
        self.cfg = self.settings()
        self.executor = executors.find(self.cfg, executor_name)
        self.dry_run = dry_run
        self.on_change = on_change or (lambda progress: None)
        self.runner, self.popen = runner, popen
        self.options = options or {}
        self.facts: Dict[str, str] = {}
        self.proposed: Dict = {}  # executor settings a dry run would write
        self.step: Optional[Dict] = None
        self.progress = {"schema_version": 1, "id": uuid.uuid4().hex[:12], "executor": self.executor.name,
                         "kind": self.executor.kind, "dry_run": dry_run, "status": "running",
                         "started_at": now(), "finished_at": None, "steps": []}
        self.lock = threading.Lock()

    # ----------------------------------------------------------- recording
    def settings(self):
        value = data.read_json(self.config_path) or {}
        return value if isinstance(value, dict) else {}

    def log(self, text):
        with self.lock:
            if self.step is not None:
                self.step["log"].append(text)
                del self.step["log"][:-200]
        self.on_change(self.progress)

    def run(self, argv, *, mutate, input=None, timeout=1800, check=False):
        """Run (or, in a dry run, list) one command. Mutating commands are
        never executed in a dry run."""
        line = display(argv)
        with self.lock:
            self.step["commands"].append({"command": line, "mutates": mutate,
                                          "executed": not (mutate and self.dry_run)})
        if mutate and self.dry_run:
            self.log("将执行：" + line)
            return None
        self.log("$ " + line)
        try:
            done = self.runner(argv, input=input, capture_output=True, text=True, timeout=timeout,
                               **({} if input is not None else {"stdin": subprocess.DEVNULL}))
        except subprocess.TimeoutExpired:
            raise Failed("命令超时：" + line) from None
        except OSError as exc:
            raise Failed(f"无法运行 {argv[0]}：{exc}") from None
        output = ((done.stdout or "") + (done.stderr or "")).strip()
        if output:
            self.log(output[-2000:])
        if check and done.returncode != 0:
            raise Failed(f"命令失败（{done.returncode}）：{line}")
        return done

    def sh(self, script, *, mutate=False, **kwargs):
        return self.run(shell_argv(self.executor, script), mutate=mutate, **kwargs)

    def out(self, script):
        """stdout of a read-only check, '' when it fails."""
        done = self.sh(script)
        return (done.stdout or "").strip() if done and done.returncode == 0 else ""

    def found(self, name):
        return self.out("command -v " + shlex.quote(name) + " 2>/dev/null")

    def note_action(self, text):
        """A non-command action (file write, download): listed in dry runs."""
        with self.lock:
            self.step["commands"].append({"command": text, "mutates": True, "executed": not self.dry_run})
        self.log(("将执行：" if self.dry_run else "") + text)
        return not self.dry_run

    def update_config(self, describe, change: Callable[[Dict], None]):
        """Read-modify-write workbench.json, keeping keys others own."""
        cfg = self.cfg if self.dry_run else self.settings()
        write = self.note_action("更新 " + str(self.config_path) + "：" + describe)
        updated = executors.update_config(self.config_path, cfg, self.executor.name, change, write=write)
        self.cfg = updated
        self.executor = executors.find(updated, self.executor.name)

    def entry(self) -> Dict:
        """The executor's own entry in workbench.json, as written."""
        for entry in self.cfg.get("executors") or []:
            if isinstance(entry, dict) and entry.get("name") == self.executor.name:
                return entry
        return {}

    def effective(self, key):
        """An executor setting, including a value a dry run only proposed."""
        if key in self.proposed:
            return self.proposed[key]
        return self.executor.egress_value() if key == "egress" else getattr(self.executor, key)

    def set_executor_value(self, key, value):
        """Persist an executor-scoped value (local Harbor goes top level,
        where the readiness check and launch already read it)."""
        def change(cfg):
            entries = cfg.get("executors")
            if isinstance(self.executor, LocalExecutor) and key == "harbor":
                cfg["harbor"] = value
            if isinstance(entries, list):
                for entry in entries:
                    if isinstance(entry, dict) and entry.get("name") == self.executor.name:
                        if not (isinstance(self.executor, LocalExecutor) and key == "harbor"):
                            entry[key] = value
        self.update_config(f"{self.executor.name}.{key} = {value}", change)

    # ----------------------------------------------------------- running
    def execute(self, plan):
        for step_id, title, function in plan:
            record = {"id": step_id, "title": title, "status": "running", "detail": "", "command": None,
                      "commands": [], "log": []}
            with self.lock:
                self.progress["steps"].append(record)
                self.step = record
            self.on_change(self.progress)
            try:
                status, detail = function(self)
            except Manual as exc:
                status, detail = "manual", str(exc)
                record["command"] = exc.command
            except Skip as exc:
                status, detail = "skipped", str(exc)
            except Failed as exc:
                status, detail = "failed", str(exc)
            except (OSError, ValueError, subprocess.SubprocessError) as exc:
                status, detail = "failed", f"{type(exc).__name__}: {exc}"
            record.update(status=status, detail=detail)
            self.on_change(self.progress)
        statuses = {s["status"] for s in self.progress["steps"]}
        self.progress["status"] = ("failed" if "failed" in statuses else
                                   "needs_user" if "manual" in statuses else
                                   "planned" if self.dry_run and "planned" in statuses else "ready")
        self.progress["finished_at"] = now()
        self.step = None
        self.on_change(self.progress)
        return self.progress

    @property
    def remote(self):
        return isinstance(self.executor, SshExecutor)

    def require_shell(self):
        if self.remote and self.facts.get("error"):
            raise Skip("需要先解决 SSH 访问")

    def os_name(self):
        if "os" not in self.facts:
            self.facts["os"] = self.out("uname -s") or "unknown"
        return self.facts["os"]


# ===================================================================== steps

def step_ssh(s: Setup):
    facts = executors.probe(s.executor, runner=s.runner)
    s.log("$ " + display(shell_argv(s.executor, "<probe>")))
    s.facts = dict(facts)
    problems = executors.reasons(s.executor, facts) if facts.get("error") else []
    if problems:
        hint = ["ssh", "-p", str(s.executor.port)] + (["-i", s.executor.identity_file] if s.executor.identity_file else [])
        raise Manual(problems[0], display(hint + [s.executor.destination, "true"]))
    if facts.get("os") != "Linux":
        raise Manual(s.executor.name + " 不是 Linux（uname -s = " + str(facts.get("os")) + "）")
    return "ok", f"已连接（{facts.get('os')} {facts.get('arch')}）"


def step_python(s: Setup):
    s.require_shell()
    python = s.executor.python
    check = shlex.quote(python) + " -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)'"
    if s.sh(check).returncode == 0:
        return "ok", s.out(shlex.quote(python) + " --version")
    if s.found("apt-get") and sudo_available(s):
        s.sh("sudo -n apt-get install -y python3", mutate=True, check=True)
        return verified(s, s.sh(check) if not s.dry_run else None, "python3")
    raise Manual(s.executor.name + " 需要 Python 3.9+", "sudo apt-get install -y python3")


def sudo_available(s: Setup):
    done = s.sh("sudo -n true 2>/dev/null")
    return done is not None and done.returncode == 0


def verified(s: Setup, done, what):
    if s.dry_run:
        return "planned", "将安装 " + what
    if done is None or done.returncode != 0:
        raise Failed(what + " 安装后验证失败")
    return "done", "已安装 " + what


def step_uv(s: Setup):
    s.require_shell()
    if s.found("uv"):
        return "ok", s.out("uv --version")
    system = s.os_name()
    if system == "Darwin" and s.found("brew"):
        # Homebrew's formula follows its own release; the version is logged.
        s.run(["brew", "install", "uv"], mutate=True, check=True)
    elif s.found("curl"):
        s.sh(f"curl -LsSf https://astral.sh/uv/{UV_VERSION}/install.sh | "
             'env UV_INSTALL_DIR="$HOME/.local/bin" UV_NO_MODIFY_PATH=1 sh', mutate=True, check=True)
    elif s.found("wget"):
        s.sh(f"wget -qO- https://astral.sh/uv/{UV_VERSION}/install.sh | "
             'env UV_INSTALL_DIR="$HOME/.local/bin" UV_NO_MODIFY_PATH=1 sh', mutate=True, check=True)
    else:
        raise Manual("需要 curl 或 wget 才能安装 uv",
                     f"curl -LsSf https://astral.sh/uv/{UV_VERSION}/install.sh | sh")
    if s.dry_run:
        return "planned", "将用 Homebrew 安装 uv（版本随 Homebrew）" if system == "Darwin" and s.found("brew") else f"将安装 uv {UV_VERSION}（官方安装脚本，~/.local/bin）"
    version = s.out("uv --version")
    if not version:
        raise Failed("uv 安装后仍不可用")
    return "done", version


def harbor_state(s: Setup):
    listing = s.out("uv tool list 2>/dev/null")
    version = next((line.split()[1].lstrip("v") for line in listing.splitlines()
                    if line.startswith("harbor ") and len(line.split()) > 1), "")
    path = s.out('command -v harbor 2>/dev/null || { test -x "$HOME/.local/bin/harbor" && echo "$HOME/.local/bin/harbor"; }')
    if path and not version:
        text = s.out(shlex.quote(path) + " --version 2>&1")
        match = re.search(r"\d+\.\d+\.\d+", text)
        version = match.group(0) if match else ""
    return path, version


def record_harbor(s: Setup, path):
    """Save the Harbor path an executor reported. An SSH executor's entry
    must still parse afterwards: a path it would refuse is reported instead
    of written, so it cannot make the executors list unreadable."""
    if s.remote and not executors.remote_path_ok(path, executable=True):
        raise Failed(f"找到的 Harbor 路径 {path!r} 含有执行机器配置不接受的字符；"
                     "请把 Harbor 装到普通路径，或在 executors 中手工填写 harbor")
    s.set_executor_value("harbor", path)


def harbor_workbuddy(s: Setup, path) -> str:
    if not path:
        return ""
    if s.remote:
        receipt = s.out(f'cat "$(dirname "$(readlink -f {shlex.quote(path)})")/../uv-receipt.toml" 2>/dev/null')
    else:
        receipt = workbuddy.harbor_receipt(path)
    return workbuddy.installed_commit(receipt) or ""


def workbuddy_package(s: Setup) -> str:
    root = workbuddy.source(s.config_path.parent)
    if not s.remote:
        return str(root)
    destination = s.executor.remote("workbuddy", workbuddy.source_name())
    executors.ship(s.executor, root, workbuddy.package_files(root), destination, log=s.log,
                   runner=s.runner, popen=s.popen)
    return destination


def step_harbor(s: Setup):
    s.require_shell()
    path, version = harbor_state(s)
    recorded = s.executor.harbor if s.remote else s.cfg.get("harbor")
    pinned = workbuddy.WORKBUDDY_PINNED_COMMIT
    label = f"Harbor {HARBOR_VERSION} + WorkBuddy-Bench {pinned[:12]}"
    installed = harbor_workbuddy(s, path) if path and version == HARBOR_VERSION else ""
    if installed == pinned:
        if recorded != path:
            record_harbor(s, path)
        return "ok", f"{label}（{path}）"
    if not s.found("uv") and not s.dry_run:
        raise Failed("需要先安装 uv")
    if s.dry_run:
        s.log(f"将获取 WorkBuddy-Bench {pinned[:12]} 并装进 Harbor 的 uv tool 环境")
        package = (s.executor.remote("workbuddy", workbuddy.source_name()) if s.remote
                   else str(s.config_path.parent / "workbuddy" / workbuddy.source_name()))
    else:
        try:
            package = workbuddy_package(s)
        except ValueError as exc:
            raise Failed(str(exc)) from None
    # An executor's pypi_index (e.g. a PyPI mirror where pypi.org is slow)
    # serves this install only; nothing else on the host changes.
    index = s.effective("pypi_index") if s.remote else None
    prefix = f"env UV_DEFAULT_INDEX={shlex.quote(index)} " if index else ""
    s.sh(f"{prefix}uv tool install --force --python {HARBOR_PYTHON} harbor=={HARBOR_VERSION} "
         f"--with {shlex.quote(package)}", mutate=True, check=True)
    if s.dry_run:
        return "planned", (f"将把 Harbor {version} 换成 {label}" if version else f"将安装 {label}")
    path, version = harbor_state(s)
    if not path or version != HARBOR_VERSION or harbor_workbuddy(s, path) != pinned:
        raise Failed(f"Harbor 安装后验证失败（找到 {path or '无'} {version}，WorkBuddy-Bench "
                     f"{harbor_workbuddy(s, path)[:12] or '无'}）")
    record_harbor(s, path)
    return "done", f"{label}（{path}）"


# ----------------------------------------------------------------- docker

def docker_config_add_plugin_dir(s: Setup, plugin_dir):
    """Homebrew's compose/buildx plugins live outside Docker's default
    plugin path; Docker reads `cliPluginsExtraDirs` from its config."""
    path = Path.home() / ".docker" / "config.json"
    try:
        current = json.loads(path.read_text(encoding="utf-8")) if path.exists() else {}
    except ValueError:
        raise Failed(str(path) + " 不是有效 JSON，请手动修复") from None
    dirs = current.get("cliPluginsExtraDirs") or []
    if plugin_dir in dirs:
        return
    if not s.note_action(f"在 {path} 的 cliPluginsExtraDirs 加入 {plugin_dir}"):
        return
    current["cliPluginsExtraDirs"] = dirs + [plugin_dir]
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_name(path.name + ".bench-setup.tmp")
    temporary.write_text(json.dumps(current, indent=2) + "\n", encoding="utf-8")
    temporary.replace(path)


def colima_settings(s: Setup):
    value = {**COLIMA_DEFAULTS, **(s.cfg.get("colima") or {})}
    if value["emulation"] not in ("rosetta", "qemu"):
        raise Failed("colima.emulation 只能是 rosetta 或 qemu")
    for key in ("cpu", "memory", "disk"):
        if type(value[key]) is not int or value[key] <= 0:
            raise Failed(f"colima.{key} 必须是正整数")
    return value


def colima_start_argv(s: Setup, settings):
    argv = ["colima", "start", "--runtime", "docker", "--cpu", str(settings["cpu"]),
            "--memory", str(settings["memory"]), "--disk", str(settings["disk"])]
    if settings["emulation"] == "rosetta":
        # Native arm64 VM; linux/amd64 containers run through Rosetta's
        # binfmt handler (fast, but not every x86 extension is translated).
        argv += ["--vm-type", "vz", "--vz-rosetta", "--arch", "aarch64", "--mount-type", "virtiofs"]
    else:
        # A whole x86_64 VM under QEMU: exact amd64, several times slower.
        argv += ["--vm-type", "qemu", "--arch", "x86_64"]
    # Harbor bind-mounts trial directories under the jobs dir.
    home = Path.home().resolve()
    mounts = [str(home)]
    jobs = Path(s.cfg["jobs_dir"]).resolve() if s.cfg.get("jobs_dir") else None
    if jobs and jobs != home and home not in jobs.parents:
        mounts.append(str(jobs))
    for mount in mounts:
        argv += ["--mount", mount + ":w"]
    return argv


def relay_reachable(s: Setup):
    """A container can reach a listener on the Mac's loopback through Colima's
    gateway: the path the timing relay uses."""
    if s.dry_run:
        s.run(["docker", "run", "--rm", PROBE_IMAGE, "nc", "-z", "-w", "5", COLIMA_HOST, "<临时端口>"], mutate=True)
        return True
    listener = socket.socket()
    listener.bind(("127.0.0.1", 0))
    listener.listen(1)
    listener.settimeout(0.5)
    port = listener.getsockname()[1]
    stop = threading.Event()

    def accept():
        while not stop.is_set():
            try:
                listener.accept()[0].close()
                return
            except socket.timeout:
                continue
            except OSError:
                return
    thread = threading.Thread(target=accept, daemon=True)
    thread.start()
    try:
        done = s.run(["docker", "run", "--rm", PROBE_IMAGE, "nc", "-z", "-w", "5", COLIMA_HOST, str(port)],
                     mutate=True, timeout=300)
        return done is None or done.returncode == 0
    finally:
        from bench.harbor.bench.egress import stop_listening
        stop_listening(listener, stop, thread)


def step_docker_macos(s: Setup):
    settings = colima_settings(s)
    brew = s.found("brew")
    wanted = ["docker", "docker-compose", "docker-buildx", "colima"]
    if settings["emulation"] == "qemu":
        wanted += ["qemu", "lima-additional-guestagents"]
    if settings["emulation"] == "rosetta" and s.found("sysctl") and s.out("sysctl -n kern.hv_support 2>/dev/null") == "0":
        # A macOS guest without nested virtualization (e.g. a cloud Mac VM)
        # cannot start the vz VM Colima needs; fail before installing anything.
        raise Failed("这台 Mac 本身是虚拟机，没有嵌套虚拟化（kern.hv_support=0），Colima 无法启动，"
                     "本机不能运行 Docker。请在 workbench.json 的 executors 配置一台 Linux SSH 执行机器")
    installed = set(s.out("brew list --formula -1 2>/dev/null").split()) if brew else set()
    missing = [f for f in wanted if f not in installed]
    if missing and not brew:
        if s.found("docker") and s.sh("docker info >/dev/null 2>&1").returncode == 0:
            return "ok", "Docker 可用（非 Homebrew 安装）"
        raise Manual("macOS 上用 Homebrew 安装 Colima 和 docker CLI；请先安装 Homebrew（需要管理员密码）",
                     '/bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"')
    changed = False
    if missing:
        s.run(["brew", "install"] + missing, mutate=True, check=True)
        changed = True
    prefix = s.out("brew --prefix") or "/opt/homebrew"
    docker_config_add_plugin_dir(s, prefix + "/lib/docker/cli-plugins")
    if settings["emulation"] == "rosetta" and s.sh(f'test -d "{ROSETTA}"').returncode != 0:
        raise Manual("Colima 的 Rosetta 模式需要 Rosetta（Linux 虚拟机版）。安装后重试；或在 workbench.json 设 colima.emulation=qemu",
                     "softwareupdate --install-rosetta --agree-to-license")
    running = s.sh("colima status >/dev/null 2>&1")
    if running is None or running.returncode != 0:
        s.run(colima_start_argv(s, settings), mutate=True, check=True, timeout=1800)
        changed = True
    if s.dry_run:
        if not s.found("docker") or s.sh("docker info >/dev/null 2>&1").returncode != 0:
            s.run(["docker", "context", "use", "colima"], mutate=True)
        s.run(["docker", "run", "--rm", "--platform", "linux/amd64", PROBE_IMAGE, "uname", "-m"], mutate=True)
        relay_reachable(s)
        s.update_config(f"metrics_bind = 127.0.0.1, metrics_host = {COLIMA_HOST}", lambda cfg: None)
        return ("planned" if changed or missing else "ok"), "Colima（" + settings["emulation"] + "）"
    if s.sh("docker info >/dev/null 2>&1").returncode != 0:
        s.run(["docker", "context", "use", "colima"], mutate=True, check=True)
    if s.sh("docker info >/dev/null 2>&1").returncode != 0:
        raise Failed("Colima 已启动，但 docker 仍连不上 daemon")
    for plugin in ("compose", "buildx"):
        if s.sh(f"docker {plugin} version >/dev/null 2>&1").returncode != 0:
            raise Failed(f"docker {plugin} 插件不可用（检查 ~/.docker/config.json 的 cliPluginsExtraDirs）")
    arch = s.run(["docker", "run", "--rm", "--platform", "linux/amd64", PROBE_IMAGE, "uname", "-m"],
                 mutate=True, timeout=600)
    if arch.returncode != 0 or (arch.stdout or "").strip() != "x86_64":
        raise Failed("Colima 无法运行 linux/amd64 镜像（uname -m = " + (arch.stdout or "").strip() + "）")
    if not relay_reachable(s):
        raise Failed(f"容器无法访问本机 {COLIMA_HOST}（凭据 relay 的回连地址）")

    def relay(cfg):
        cfg["metrics_bind"] = "127.0.0.1"
        cfg["metrics_host"] = COLIMA_HOST
    if s.cfg.get("metrics_bind") != "127.0.0.1" or s.cfg.get("metrics_host") != COLIMA_HOST:
        s.update_config(f"metrics_bind = 127.0.0.1, metrics_host = {COLIMA_HOST}", relay)
    return ("done" if changed else "ok"), "Colima（" + settings["emulation"] + "），linux/amd64 可运行"


def step_docker_linux(s: Setup):
    sudo = sudo_available(s)
    changed = False

    def root(command, manual):
        nonlocal changed
        if not sudo:
            raise Manual(manual, command)
        s.sh("sudo -n sh -c " + shlex.quote(command), mutate=True, check=True)
        changed = True

    if not s.found("docker"):
        root("curl -fsSL https://get.docker.com | sh", "需要 root 安装 Docker（无免密 sudo）")
    if not s.dry_run or s.found("docker"):
        info = s.sh("docker info 2>&1 >/dev/null")
        message = (info.stdout or "") + (info.stderr or "") if info else ""
        if info is not None and info.returncode != 0:
            if "ermission" in message:
                root('usermod -aG docker "$SUDO_USER"', "当前用户需要加入 docker 组")
                s.log("已加入 docker 组：新的登录会话生效（SSH 执行机器下次连接即生效）")
            else:
                root("systemctl enable --now docker", "Docker daemon 未运行，需要 root 启动")
        for plugin in ("compose", "buildx"):
            if s.sh(f"docker {plugin} version >/dev/null 2>&1").returncode != 0:
                package = f"docker-{plugin}-plugin"
                installer = f"apt-get install -y {package}" if s.found("apt-get") else f"dnf install -y {package}"
                root(installer, f"缺少 docker {plugin} 插件")
    arch = s.out("uname -m")
    if arch not in ("x86_64", "amd64"):
        s.log("注意：执行机器是 " + arch + "，linux/amd64 镜像需要 binfmt 模拟")
    bind = s.executor.metrics_bind if s.remote else s.cfg.get("metrics_bind", "172.17.0.1")
    if s.found("ip") and bind not in s.out("ip -4 -o addr show 2>/dev/null"):
        s.log(f"注意：本机没有 {bind}（Docker 网桥），凭据 relay 无法绑定；请设置 metrics_bind")
    if s.dry_run:
        return ("planned" if changed else "ok"), "Docker（" + (arch or "?") + "）"
    if s.sh("docker info >/dev/null 2>&1").returncode != 0:
        if changed:
            return "done", "已配置；docker 组权限在新的登录会话生效"
        raise Failed("docker daemon 仍不可达")
    return ("done" if changed else "ok"), "Docker 可用（" + (arch or "?") + "）"


def step_docker(s: Setup):
    s.require_shell()
    if s.os_name() == "Darwin":
        if s.remote:
            raise Manual("SSH 执行机器只支持 Linux")
        return step_docker_macos(s)
    return step_docker_linux(s)


def step_openssl(s: Setup):
    s.require_shell()
    test = ('d=$(mktemp -d) && openssl req -x509 -newkey rsa:2048 -sha256 -days 1 -nodes -subj /CN=bench-setup '
            '-addext "subjectAltName=IP:127.0.0.1,DNS:127.0.0.1" -addext "basicConstraints=critical,CA:TRUE" '
            '-keyout "$d/key.pem" -out "$d/ca.pem" >/dev/null 2>&1; status=$?; rm -rf "$d"; exit $status')
    if s.found("openssl") and s.sh(test).returncode == 0:
        return "ok", s.out("openssl version")
    if s.os_name() == "Darwin" and s.found("brew"):
        s.run(["brew", "install", "openssl@3"], mutate=True, check=True)
    elif s.found("apt-get") and sudo_available(s):
        s.sh("sudo -n apt-get install -y openssl", mutate=True, check=True)
    else:
        raise Manual("需要 OpenSSL（凭据 relay 用它生成临时证书）",
                     "brew install openssl@3" if s.os_name() == "Darwin" else "sudo apt-get install -y openssl")
    return verified(s, None if s.dry_run else s.sh(test), "OpenSSL")


# ----------------------------------------------------------------- bundle

def sha256_file(path):
    digest = hashlib.sha256()
    with Path(path).open("rb") as source:
        for chunk in iter(lambda: source.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def fetch(url, destination=None, timeout=60):
    request = urllib.request.Request(url, headers={"User-Agent": "metacodes-bench-setup"})
    with urllib.request.urlopen(request, timeout=timeout) as response:
        if destination is None:
            return response.read()
        with Path(destination).open("wb") as output:
            shutil.copyfileobj(response, output)
    return None


def safe_extract(archive_path, destination):
    """Extract a release archive: regular files and directories only, all
    inside `destination` (Python 3.9 has no extraction filter)."""
    destination = Path(destination).resolve()
    with tarfile.open(archive_path, "r:gz") as archive:
        for member in archive.getmembers():
            parts = PurePosixPath(member.name).parts
            if PurePosixPath(member.name).is_absolute() or ".." in parts or not (member.isfile() or member.isdir()):
                raise Failed("发行包含不安全的条目：" + member.name)
            target = (destination / member.name).resolve()
            if destination != target and destination not in target.parents:
                raise Failed("发行包含不安全的条目：" + member.name)
            if member.isdir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with archive.extractfile(member) as source, target.open("wb") as output:
                shutil.copyfileobj(source, output)
            target.chmod(0o755 if member.mode & 0o111 else 0o644)


def unit_root(directory):
    directory = Path(directory)
    if (directory / "manifest.json").is_file():
        return directory
    for child in directory.iterdir():
        if (child / "manifest.json").is_file():
            return child
    raise Failed(str(directory) + " 中没有 manifest.json")


def release_base(s: Setup):
    return (s.options.get("release_base") or os.environ.get("METACODES_RELEASE_BASE") or RELEASE_BASE).rstrip("/")


def download_release(s: Setup, version, bundles, executable=None):
    """The verified Linux x86_64 release unit for `version`, unpacked."""
    selected = resolve_executable(executable)
    name = release_name(version)
    final = bundles / name
    if final.is_dir():
        try:
            check_bundle(final, selected)
            s.log("已下载过 " + str(final))
            return final, None
        except ValueError:
            pass
    base = release_base(s)
    s.note_action(f"GET {base}/download/{version}/metacodes-{version}-SHA256SUMS")
    s.note_action(f"GET {base}/download/{version}/{name}.tar.gz，用 SHA256SUMS 校验后解压到 {final}")
    if s.dry_run:
        return final, None
    return fetch_release(base, version, bundles, s.log, executable=selected)


def is_release_tag(version):
    return bool(isinstance(version, str) and (RELEASE.fullmatch(version) or AGENTCORE_RELEASE.fullmatch(version)))


def release_name(version):
    match = AGENTCORE_RELEASE.fullmatch(version or "")
    if match:
        return f"metask-agentcore-{match.group(1)}-{LINUX_TARGET}"
    return f"metacodes-{version}-{LINUX_TARGET}"


def fetch_release(base, version, bundles, log=lambda text: None, executable=None):
    selected = resolve_executable(executable)
    name = release_name(version)
    final = bundles / name
    sums_url = f"{base}/download/{version}/metacodes-{version}-SHA256SUMS"
    archive_url = f"{base}/download/{version}/{name}.tar.gz"
    bundles.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix=".download-", dir=str(bundles)))
    try:
        sums = fetch(sums_url).decode("utf-8")
        expected = next((line.split()[0] for line in sums.splitlines()
                         if len(line.split()) == 2 and line.split()[1] == name + ".tar.gz"), None)
        if not expected or not re.fullmatch(r"[0-9a-f]{64}", expected):
            raise Failed(f"{version} 的 SHA256SUMS 没有 {name}.tar.gz")
        archive = work / (name + ".tar.gz")
        fetch(archive_url, archive, timeout=600)
        actual = sha256_file(archive)
        if actual != expected:
            raise Failed(f"SHA-256 不匹配：{actual} != {expected}")
        log(f"SHA-256 校验通过：{actual}")
        safe_extract(archive, work / "unpacked")
        root = unit_root(work / "unpacked")
        manifest = check_bundle(root, selected)
        target = manifest.get("target") or {}
        if target.get("id") != LINUX_TARGET:
            raise Failed("发行包目标不是 " + LINUX_TARGET)
        shutil.rmtree(final, ignore_errors=True)
        root.replace(final)
        return final, actual
    finally:
        shutil.rmtree(work, ignore_errors=True)


_download_lock = threading.Lock()
_published_lock = threading.Lock()
_published = {"url": None, "at": 0.0, "versions": []}


def ensure_release(version, bundles, executable=None):
    selected = resolve_executable(executable)
    with _download_lock:
        final = bundles / release_name(version)
        try:
            check_bundle(final, selected)
            return final
        except ValueError:
            pass
        base = (os.environ.get("METACODES_RELEASE_BASE") or RELEASE_BASE).rstrip("/")
        return fetch_release(base, version, bundles, executable=selected)[0]


def version_key(version):
    version = (version or "").removeprefix("agentcore-").removeprefix("v")
    return tuple(int(part) for part in version.split(".")) if RELEASE.fullmatch(version) else ()


def is_bench_agentcore_release(version):
    return bool(isinstance(version, str) and AGENTCORE_RELEASE.fullmatch(version)
                and version_key(version) >= MIN_AGENTCORE_RELEASE)


def linux_release(release):
    tag = release["tag_name"]
    if release.get("draft") or release.get("prerelease") or not is_release_tag(tag):
        return False
    if AGENTCORE_RELEASE.fullmatch(tag) and not is_bench_agentcore_release(tag):
        return False
    return release_name(tag) + ".tar.gz" in {asset.get("name") for asset in release.get("assets") or []}


def published_releases() -> List[str]:
    url = os.environ.get("METACODES_RELEASES_API", RELEASES_API)
    if not url:
        return []
    with _published_lock:
        if _published["url"] == url and time.monotonic() - _published["at"] < RELEASES_TTL:
            return list(_published["versions"])
        try:
            versions = sorted({r["tag_name"] for r in json.loads(fetch(url, timeout=10)) if linux_release(r)},
                              key=lambda v: (version_key(v), bool(AGENTCORE_RELEASE.fullmatch(v))), reverse=True)
        except (OSError, ValueError, TypeError, KeyError, AttributeError):
            versions = _published["versions"] if _published["url"] == url else []
        _published.update(url=url, at=time.monotonic(), versions=versions)
        return list(versions)


def latest_agentcore_release() -> Optional[str]:
    return next((version for version in published_releases() if is_bench_agentcore_release(version)), None)


CHECKOUT_MARKER = "packages/runner/src/runner_main.zig"


def find_checkout(s: Setup):
    candidates = []
    if s.options.get("source"):
        candidates.append(Path(s.options["source"]))
    binary = (s.cfg.get("metacodes") or {}).get("binary")
    if binary:
        candidates += list(Path(binary).resolve().parents)
    for candidate in candidates:
        zon = candidate / "build.zig.zon"
        if zon.is_file() and (candidate / "build.zig").is_file() and (candidate / CHECKOUT_MARKER).is_file():
            return candidate.resolve()
    return None


def find_zig(s: Setup, checkout):
    text = (checkout / "build.zig.zon").read_text(encoding="utf-8")
    match = re.search(r'\.minimum_zig_version\s*=\s*"([^"]+)"', text)
    wanted = match.group(1) if match else ""
    candidates = [shutil.which("zig")] + sorted(str(p) for p in (Path.home() / ".cache/metacodes-toolchains").glob(f"zig-*-{wanted}/zig"))
    for candidate in candidates:
        if not candidate:
            continue
        try:
            version = subprocess.run([candidate, "version"], capture_output=True, text=True, timeout=30).stdout.strip()
        except OSError:
            continue
        if version == wanted:
            return candidate
    raise Manual(f"从源码构建 Linux 发行包需要 Zig {wanted}", f"zig {wanted} （见 build.zig.zon）")


def kernel_pins(prefix):
    pins = []
    for option, stem in (("formal-kernel-sha256", "metacodes-formal-kernel"),
                         ("project-kernel-sha256", "metacodes-project-kernel")):
        path = Path(prefix) / "libexec/metacodes" / stem
        if not path.is_file():
            raise Failed("基础发行包缺少 " + stem)
        pins.append(f"-D{option}={sha256_file(path)}")
    return pins


def latest_release(s: Setup):
    override = s.options.get("base_release")
    if override:
        return override
    agentcore = latest_agentcore_release()
    if agentcore:
        return agentcore
    s.log("GET " + RELEASE_API)
    try:
        tag = json.loads(fetch(RELEASE_API, timeout=30))["tag_name"]
    except (OSError, ValueError, KeyError) as exc:
        raise Failed("无法读取最新发行版本：" + str(exc)) from None
    if not is_release_tag(str(tag)):
        raise Failed("最新发行标签无效：" + str(tag))
    return tag


def build_overlay(s: Setup, checkout, bundles):
    """A development binary has no published asset. Cross-compile this
    checkout's headless runner for Linux on top of the newest verified release
    unit, whose Lean kernels (built natively in CI) the runner pins."""
    base_version = latest_release(s)
    base, _ = download_release(s, base_version, bundles, executable=DEFAULT_EXECUTABLE)
    # The checkout is on the workbench's machine, whatever the executor.
    try:
        done = s.run(["git", "-C", str(checkout), "rev-parse", "--short=12", "HEAD"], mutate=False)
        commit = (done.stdout or "").strip() if done.returncode == 0 else ""
    except Failed:
        commit = ""
    commit = commit if re.fullmatch(r"[0-9a-f]{7,40}", commit) else "worktree"
    final = bundles / f"metacodes-dev-{commit}-{LINUX_TARGET}"
    zig = find_zig(s, checkout)
    staging = bundles / (final.name + ".staging")
    s.note_action(f"复制基础发行包 {base} 到 {staging}")
    pins = ["-Dformal-kernel-sha256=<基础发行包 formal kernel 的 SHA-256>", "-Dproject-kernel-sha256=<…>"]
    if not s.dry_run:
        shutil.rmtree(staging, ignore_errors=True)
        shutil.copytree(base, staging)
        (staging / "bin" / "metacodes").unlink(missing_ok=True)
        pins = kernel_pins(staging)
    argv = [zig, "build", "runner", "-Drelease-layout=true", "-Doptimize=ReleaseSafe", "-Dtarget=" + CROSS_TARGET,
            "-Dlean-kernels=off"] + pins + ["--prefix", str(staging)]
    if s.dry_run:
        s.run(["sh", "-c", "cd " + shlex.quote(str(checkout)) + " && " + display(argv)], mutate=True)
        return final, {"kind": "checkout-overlay", "base_release": base_version, "commit": commit}
    s.step["commands"].append({"command": "cd " + str(checkout) + " && " + display(argv), "mutates": True, "executed": True})
    s.log("$ cd " + str(checkout) + " && " + display(argv))
    done = s.runner(argv, cwd=str(checkout), capture_output=True, text=True, timeout=3600, stdin=subprocess.DEVNULL)
    s.log(((done.stdout or "") + (done.stderr or ""))[-2000:])
    if done.returncode != 0:
        shutil.rmtree(staging, ignore_errors=True)
        raise Failed("交叉编译 Linux 发行包失败")
    check_bundle(staging, DEFAULT_EXECUTABLE)
    shutil.rmtree(final, ignore_errors=True)
    staging.replace(final)
    return final, {"kind": "checkout-overlay", "base_release": base_version, "commit": commit}


def step_bundle(s: Setup):
    selected = resolve_executable()
    current = s.cfg.get("bundle")
    if current:
        try:
            manifest = check_bundle(Path(current), selected)
            target = (manifest.get("target") or {}).get("id", "linux")
            return "ok", f"{current}（{target}）"
        except ValueError as exc:
            s.log("当前 bundle 不可用：" + str(exc))
    bundles = s.config_path.parent / "bundles"
    explicit = (s.options.get("bundle_version") or "").split("+")[0]
    local_version = ((s.cfg.get("metacodes") or {}).get("version") or "").split("+")[0]
    if explicit:
        version = explicit
    elif s.options.get("source"):
        version = ""
    elif local_version and not is_release_tag(local_version) and find_checkout(s) is not None:
        version = ""
    else:
        version = latest_agentcore_release() or local_version
    if is_release_tag(version):
        path, digest = download_release(s, version, bundles, executable=selected)
        source = {"kind": "release", "version": version, "target": LINUX_TARGET, "sha256": digest,
                  "url": f"{release_base(s)}/download/{version}/{release_name(version)}.tar.gz"}
    else:
        checkout = find_checkout(s)
        if checkout is None:
            raise Manual(f"当前 metacodes 版本 {version or '未知'} 没有对应的发行包，也找不到源码目录",
                         "metacodes-bench setup --bundle-version <agentcore-vX.Y.Z|X.Y.Z>   # 或 --source <checkout>，或 metacodes-bench --bundle <dir>")
        path, source = build_overlay(s, checkout, bundles)

    def change(cfg):
        cfg["bundle"] = str(path)
        cfg["bundle_source"] = {k: v for k, v in source.items() if v is not None}
    s.update_config("bundle = " + str(path), change)
    return ("planned" if s.dry_run else "done"), str(path)


def step_node(s: Setup):
    """Make the executor a Bench node: ship this bench package with its
    launcher and install it as <state_dir>/bin/metacodes-bench (and
    ~/.local/bin/metacodes-bench when that name is free), then ask the node
    to describe itself."""
    s.require_shell()
    node = s.executor.node
    if s.dry_run:
        s.note_action(f"tar | ssh {s.executor.destination} 解压到 {s.executor.remote('runtime', '<digest>')}")
        s.note_action(f"ln -sfn <bench 包>/metacodes-bench {node}；~/.local/bin/metacodes-bench 未被占用时也指向它")
        return "planned", "bench 包将按内容摘要复制，并安装为执行机器上的 Bench 节点"
    candidate = executors.ship_runtime(s.executor, log=s.log, runner=s.runner, popen=s.popen)
    # The candidate answers first, by its own path; the entry other runs and
    # copy-backs use is switched (atomically) only once it qualifies.
    done = s.run(executors.node_argv(s.executor, "info", "--json", "--peer", executors.workbench_name(),
                                     binary=candidate), mutate=False, timeout=300)
    try:
        info = json.loads((done.stdout or "").strip().splitlines()[-1])
    except (ValueError, IndexError):
        info = None
    problem = executors.node_problem(s.executor, {"node": info if isinstance(info, dict) else {}})
    if done.returncode != 0 or problem:
        raise Failed((problem or f"节点自检失败（退出码 {done.returncode}）") +
                     "。原有节点保持不变；请确认执行机器上有 Python 3.9+（executor 的 python）后重试")
    q = shlex.quote
    name = executors.NODE_COMMAND
    parent = q(str(PurePosixPath(node).parent))
    link = (f"set -e; mkdir -p {parent}; target=$(cd {q(str(PurePosixPath(candidate).parent))} && pwd)/{name}; "
            f"ln -sfn \"$target\" {q(node)}.tmp-$$; mv -f {q(node)}.tmp-$$ {q(node)}; "
            f"node=$(cd {parent} && pwd)/{name}; l=\"$HOME/.local/bin/{name}\"; "
            "if [ ! -e \"$l\" ] && [ ! -L \"$l\" ]; then mkdir -p \"$HOME/.local/bin\"; ln -s \"$node\" \"$l\"; fi; "
            "if [ \"$(readlink \"$l\" 2>/dev/null)\" = \"$node\" ]; then echo path=1; fi")
    linked = s.sh(link, mutate=True, check=True)
    where = f"~/.local/bin/{name}" if "path=1" in (linked.stdout or "") else node
    return "done", f"Bench {info['version']} 节点（{where}，{info['host']}），bench 包 {PurePosixPath(candidate).parent}"


UPGRADE_LABELS = {"unsupported": "由启动它的旧版驱动跑完", "refused": "这次没有换驱动",
                  "failed": "换驱动失败，原驱动继续运行"}


def step_runs(s: Setup):
    """Hand the runs going on at the executor to the node just installed
    (`bench node upgrade`): Harbor and model requests go on, and the
    workbench attaches to the new driver. A run whose driver predates hot
    upgrade, or one the handoff fails for, goes on with its own driver."""
    s.require_shell()
    runs = s.executor.remote("runs")
    if s.dry_run:
        s.note_action(f"metacodes-bench node upgrade {runs}：正在运行的评测换用新版本的驱动，不中断")
        return "planned", "正在运行的评测将换用新版本的驱动"
    done = s.run(executors.node_argv(s.executor, "upgrade", runs), mutate=True, timeout=600)
    outcomes = []
    for line in (done.stdout or "").splitlines():
        try:
            value = json.loads(line)
        except ValueError:
            continue
        if isinstance(value, dict) and isinstance(value.get("run"), str):
            outcomes.append(value)
    if done.returncode not in (0, 1) and not outcomes:
        raise Failed(f"节点没能处理正在运行的评测（退出码 {done.returncode}）")
    if not outcomes:
        return "ok", "没有正在运行的评测"
    upgraded = sum(1 for o in outcomes if o.get("result") == "upgraded")
    parts = [f"{upgraded} 个运行已换用新版本驱动"] if upgraded else []
    for outcome in outcomes:
        if outcome.get("result") != "upgraded":
            note = UPGRADE_LABELS.get(outcome.get("result"), str(outcome.get("result")))
            parts.append(f"{outcome['run']}：{note}" + (f"（{outcome['message']}）" if outcome.get("message") else ""))
    return ("done" if upgraded else "ok"), "；".join(parts)


# ----------------------------------------------------------------- network (ssh executors)

# What the network step probes from the executor, and the mirror it proposes
# for each when the answer is slow or missing (Chinese mainland defaults; a
# value already in the executor entry always wins). Tests point these at
# local servers.
NETWORK_TARGETS = {
    "pypi": "https://pypi.org/simple/pip/",
    "dockerhub": "https://registry-1.docker.io/v2/",
    "ghcr": "https://ghcr.io/v2/",
    "github": "https://github.com/",
}
NETWORK_TIMEOUT = 8
NETWORK_SLOW = 5.0
DEFAULT_PYPI_INDEX = "https://pypi.tuna.tsinghua.edu.cn/simple"
DEFAULT_DOCKER_MIRRORS = ["https://docker.m.daocloud.io", "https://dockerproxy.net"]
DEFAULT_GHCR_MIRROR = "ghcr.nju.edu.cn"
DAEMON_JSON = "/etc/docker/daemon.json"
DEFAULT_DOCKER_BIP = "172.17.0.1/16"
DEFAULT_DOCKER_ADDRESS_POOLS = (
    {"base": "172.18.0.0/15", "size": 24},
    {"base": "172.20.0.0/14", "size": 24},
    {"base": "172.24.0.0/13", "size": 24},
)
FALLBACK_DOCKER_ADDRESS_POOL = {"base": "10.200.0.0/15", "size": 24}
MIN_DOCKER_SUBNETS = 128
SYSCTL_CONF = "/etc/sysctl.d/99-metacodes-bench.conf"
HOST_SYSCTL_MINIMUMS = (
    ("fs.inotify.max_user_instances", 8192),
    ("fs.inotify.max_user_watches", 524288),
    ("vm.max_map_count", 262144),
    ("net.ipv4.neigh.default.gc_thresh1", 1024),
    ("net.ipv4.neigh.default.gc_thresh2", 4096),
    ("net.ipv4.neigh.default.gc_thresh3", 8192),
)
NETWORK_PROBE = r'''
import json, sys, time, urllib.error, urllib.request
targets, timeout = json.loads(sys.argv[1]), float(sys.argv[2])
result = {}
for key, url in targets.items():
    start = time.monotonic()
    try:
        urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "metacodes-bench-setup"}),
                               timeout=timeout).close()
        ok = True
    except urllib.error.HTTPError:
        ok = True  # the server answered (401 from a registry is expected)
    except Exception as exc:
        ok, error = False, type(exc).__name__
    result[key] = {"ok": ok, "seconds": round(time.monotonic() - start, 2)}
    if not ok:
        result[key]["error"] = error
print(json.dumps(result))
'''
NETWORK_LABELS = {"pypi": "pypi.org", "dockerhub": "registry-1.docker.io", "ghcr": "ghcr.io",
                  "github": "github.com"}


def network_state(s: Setup) -> Dict:
    command = " ".join(shlex.quote(part) for part in (s.executor.python, "-c", NETWORK_PROBE,
                                                       json.dumps(NETWORK_TARGETS), str(NETWORK_TIMEOUT)))
    text = s.out(command)
    try:
        value = json.loads(text.splitlines()[-1]) if text else None
    except ValueError:
        value = None
    if not isinstance(value, dict):
        raise Failed("无法在执行机器上检查网络（Python 探测失败）")
    return value


def step_network(s: Setup):
    """Probe the executor's reach to PyPI, Docker Hub, ghcr.io and GitHub
    (short timeouts) and propose mirrors / egress for what is slow or
    blocked. Values already in the executor's entry are never replaced."""
    s.require_shell()
    state = network_state(s)
    bad = {key for key, value in state.items()
           if not (isinstance(value, dict) and value.get("ok")) or (value.get("seconds") or 0) > NETWORK_SLOW}
    for key, value in sorted(state.items()):
        if isinstance(value, dict):
            s.log(f"{NETWORK_LABELS.get(key, key)}：" + (f"{value.get('seconds')} 秒" if value.get("ok")
                                                          else f"不可达（{value.get('error')}，{value.get('seconds')} 秒）"))
    entry = s.entry()
    proposals = []
    if "pypi" in bad and "pypi_index" not in entry:
        proposals.append(("pypi_index", DEFAULT_PYPI_INDEX, "安装 Harbor 用 PyPI 镜像"))
    if "dockerhub" in bad and "docker_mirrors" not in entry:
        proposals.append(("docker_mirrors", list(DEFAULT_DOCKER_MIRRORS), "Docker Hub 镜像加速"))
    if "ghcr" in bad and "ghcr_mirror" not in entry:
        proposals.append(("ghcr_mirror", DEFAULT_GHCR_MIRROR, "ghcr.io 镜像"))
    if bad & {"github", "pypi"} and "egress" not in entry:
        # Task verifiers download uv, Python and packages at test time.
        proposals.append(("egress", "workbench", "任务容器经工作台出网"))
    if not proposals:
        slow = "、".join(NETWORK_LABELS.get(k, k) for k in sorted(bad))
        return "ok", ("网络可达" if not bad else f"{slow} 较慢或不可达；executors 中已有对应配置，未做修改")
    accepted = []
    for key, value, why in proposals:
        try:
            s.set_executor_value(key, value)
        except ValueError as exc:
            s.log(f"跳过建议 {key}：{exc}")
            continue
        s.proposed[key] = value
        accepted.append((key, value, why))
    proposals = accepted
    if not proposals:
        return "ok", "网络建议均未通过配置校验，未做修改"
    detail = "；".join(f"{why}：{key} = {json.dumps(value, ensure_ascii=False)}" for key, value, why in proposals)
    blocked = "、".join(NETWORK_LABELS.get(k, k) for k in sorted(bad))
    return ("planned" if s.dry_run else "done"), f"{blocked} 较慢或不可达，" + ("建议" if s.dry_run else "已设置") + detail


def docker_pool_capacity(pools) -> int:
    if not isinstance(pools, list):
        return 0
    total = 0
    for item in pools:
        if not isinstance(item, dict):
            continue
        base, size = item.get("base"), item.get("size")
        if not isinstance(base, str) or type(size) is not int:
            continue
        try:
            network = ipaddress.ip_network(base, strict=False)
        except ValueError:
            continue
        if network.version == 4 and network.prefixlen <= size <= 30:
            total += 1 << (size - network.prefixlen)
    return total


def host_route_networks(route_text: str):
    networks = []
    for line in route_text.splitlines():
        parts = line.split()
        if not parts or parts[0] == "default":
            continue
        device = parts[parts.index("dev") + 1] if "dev" in parts and parts.index("dev") + 1 < len(parts) else ""
        if device == "docker0" or device.startswith("br-"):
            continue
        try:
            network = ipaddress.ip_network(parts[0], strict=False)
        except ValueError:
            continue
        if network.version == 4 and not network.is_link_local:
            networks.append(network)
    return networks


def resolve_docker_bip(s: Setup, current: Dict) -> str:
    existing = current.get("bip")
    if isinstance(existing, str) and existing.strip():
        return existing.strip()
    inspected = s.out(
        "docker network inspect bridge --format "
        + shlex.quote("{{(index .IPAM.Config 0).Gateway}} {{(index .IPAM.Config 0).Subnet}}")
        + " 2>/dev/null"
    )
    parts = inspected.split()
    if len(parts) == 2:
        try:
            gateway = ipaddress.ip_address(parts[0])
            subnet = ipaddress.ip_network(parts[1], strict=False)
            if gateway.version == 4 and subnet.version == 4:
                return f"{gateway}/{subnet.prefixlen}"
        except ValueError:
            pass
    bind = s.executor.metrics_bind if s.remote else s.cfg.get("metrics_bind", "172.17.0.1")
    if isinstance(bind, str):
        try:
            addr = ipaddress.ip_address(bind)
            if addr.version == 4 and not addr.is_loopback:
                return f"{addr}/16"
        except ValueError:
            pass
    return DEFAULT_DOCKER_BIP


def select_docker_address_pools(route_text: str, bip: str):
    occupied = host_route_networks(route_text)
    try:
        occupied.append(ipaddress.ip_interface(bip).network)
    except ValueError:
        pass
    selected = []
    for candidate in DEFAULT_DOCKER_ADDRESS_POOLS:
        net = ipaddress.ip_network(candidate["base"], strict=False)
        if not any(net.overlaps(used) for used in occupied):
            selected.append(dict(candidate))
    if docker_pool_capacity(selected) < MIN_DOCKER_SUBNETS:
        fallback = ipaddress.ip_network(FALLBACK_DOCKER_ADDRESS_POOL["base"], strict=False)
        if not any(fallback.overlaps(used) for used in occupied):
            selected.append(dict(FALLBACK_DOCKER_ADDRESS_POOL))
    return selected


def running_trial_containers(s: Setup):
    names = s.out("docker ps --format '{{.Names}}' 2>/dev/null").splitlines()
    return [name.strip() for name in names if "__env-" in name]


def step_docker_pools(s: Setup):
    s.require_shell()
    text = s.out("cat " + shlex.quote(DAEMON_JSON) + " 2>/dev/null")
    try:
        current = json.loads(text) if text else {}
    except ValueError:
        raise Failed(DAEMON_JSON + " 不是有效 JSON，请手动修复后重试") from None
    if not isinstance(current, dict):
        raise Failed(DAEMON_JSON + " 不是 JSON 对象，请手动修复后重试")
    existing_capacity = docker_pool_capacity(current.get("default-address-pools"))
    if existing_capacity >= MIN_DOCKER_SUBNETS:
        return "ok", f"已配置 {existing_capacity} 个子网"
    bip = resolve_docker_bip(s, current)
    route_text = s.out("ip -4 route show 2>/dev/null") if s.found("ip") else ""
    pools = select_docker_address_pools(route_text, bip)
    capacity = docker_pool_capacity(pools)
    if capacity < MIN_DOCKER_SUBNETS:
        raise Failed(f"找不到与宿主机路由不冲突的 Docker 子网地址池，请手动在 {DAEMON_JSON} 中配置 default-address-pools")
    merged = {**current, "bip": bip, "default-address-pools": pools}
    content = json.dumps(merged, indent=2) + "\n"
    parent = str(PurePosixPath(DAEMON_JSON).parent)
    temporary = DAEMON_JSON + ".metacodes-bench.tmp"
    manual = (
        f"sudo mkdir -p {shlex.quote(parent)} && "
        f"printf '%s\\n' {shlex.quote(content.strip())} | sudo tee {shlex.quote(DAEMON_JSON)} >/dev/null"
        " && sudo systemctl restart docker"
    )
    active = running_trial_containers(s)
    if active:
        raise Manual(
            f"当前有 {len(active)} 个运行中的评测容器，未自动重启 Docker；请在评测结束后运行下面的命令扩容子网地址池",
            manual,
        )
    if not sudo_available(s):
        raise Manual(f"写入 {DAEMON_JSON} 并重启 Docker 需要 root（无免密 sudo）；运行下面的命令扩容子网地址池", manual)
    write = f"mkdir -p {shlex.quote(parent)} && cat > {shlex.quote(temporary)} && mv {shlex.quote(temporary)} {shlex.quote(DAEMON_JSON)}"
    s.sh("sudo -n sh -c " + shlex.quote(write), mutate=True, input=content, check=True)
    s.sh("sudo -n systemctl restart docker", mutate=True, check=True)
    if s.dry_run:
        return "planned", f"将配置 {capacity} 个 Docker 子网（bip={bip}）并重启 Docker"
    after = s.out("cat " + shlex.quote(DAEMON_JSON) + " 2>/dev/null")
    try:
        written = docker_pool_capacity(json.loads(after).get("default-address-pools"))
    except (ValueError, AttributeError):
        written = 0
    if written < MIN_DOCKER_SUBNETS:
        raise Failed(DAEMON_JSON + " 写入后验证失败")
    if s.sh("docker info >/dev/null 2>&1").returncode != 0:
        raise Failed("重启 Docker 后 daemon 不可达")
    return "done", f"已配置 {written} 个 Docker 子网（bip={bip}）并重启 Docker"


def read_host_sysctls(s: Setup) -> Dict[str, int]:
    keys = " ".join(shlex.quote(key) for key, _ in HOST_SYSCTL_MINIMUMS)
    script = f'for k in {keys}; do printf "%s=%s\\n" "$k" "$(sysctl -n "$k" 2>/dev/null || true)"; done'
    values: Dict[str, int] = {}
    for line in s.out(script).splitlines():
        if "=" not in line:
            continue
        key, raw = line.split("=", 1)
        raw = raw.strip()
        if raw.isdigit():
            values[key.strip()] = int(raw)
    return values


def step_host_limits(s: Setup):
    s.require_shell()
    current = read_host_sysctls(s)
    if not current:
        raise Skip("当前环境不支持读取 Linux sysctl 参数")
    below = [(key, current[key], minimum) for key, minimum in HOST_SYSCTL_MINIMUMS
             if key in current and current[key] < minimum]
    if not below:
        return "ok", "内核参数已满足高并发要求"
    lines = [f"{key} = {max(current[key], minimum)}" for key, minimum in HOST_SYSCTL_MINIMUMS if key in current]
    content = "\n".join(lines) + "\n"
    parent = str(PurePosixPath(SYSCTL_CONF).parent)
    temporary = SYSCTL_CONF + ".tmp"
    manual = (
        f"sudo mkdir -p {shlex.quote(parent)} && "
        f"printf '%s\\n' {shlex.quote(content.strip())} | sudo tee {shlex.quote(SYSCTL_CONF)} >/dev/null"
        f" && sudo sysctl -p {shlex.quote(SYSCTL_CONF)}"
    )
    summary = "、".join(f"{key} {cur}→{target}" for key, cur, target in below)
    if not sudo_available(s):
        raise Manual(f"调高高并发内核参数需要 root（无免密 sudo）：{summary}", manual)
    write = f"mkdir -p {shlex.quote(parent)} && cat > {shlex.quote(temporary)} && mv {shlex.quote(temporary)} {shlex.quote(SYSCTL_CONF)}"
    s.sh("sudo -n sh -c " + shlex.quote(write), mutate=True, input=content, check=True)
    s.sh("sudo -n sysctl -p " + shlex.quote(SYSCTL_CONF), mutate=True, check=True)
    if s.dry_run:
        return "planned", "将调高：" + summary
    after = read_host_sysctls(s)
    remaining = [key for key, _, minimum in below if after.get(key, 0) < minimum]
    if remaining:
        raise Failed("sysctl 生效验证失败：" + "、".join(remaining))
    return "done", "已调高：" + summary


def step_docker_mirrors(s: Setup):
    """Add the executor's docker_mirrors to the daemon's registry-mirrors.
    Root only through passwordless sudo; the daemon is reloaded (SIGHUP:
    registry-mirrors is reloadable), never restarted, so running containers
    are untouched."""
    s.require_shell()
    mirrors = list(s.effective("docker_mirrors") or ())
    if not mirrors:
        raise Skip("未配置 docker_mirrors")
    text = s.out("cat " + shlex.quote(DAEMON_JSON) + " 2>/dev/null")
    try:
        current = json.loads(text) if text else {}
    except ValueError:
        raise Failed(DAEMON_JSON + " 不是有效 JSON，请手动修复后重试") from None
    if not isinstance(current, dict):
        raise Failed(DAEMON_JSON + " 不是 JSON 对象，请手动修复后重试")
    existing = current.get("registry-mirrors") or []
    if not isinstance(existing, list):
        raise Failed(DAEMON_JSON + " 的 registry-mirrors 不是列表，请手动修复后重试")
    merged = existing + [m for m in mirrors if m not in existing]
    if merged == existing:
        return "ok", "registry-mirrors 已包含 " + "、".join(mirrors)
    content = json.dumps({**current, "registry-mirrors": merged}, indent=2) + "\n"
    temporary = DAEMON_JSON + ".metacodes-bench.tmp"
    manual = (f"printf '%s\\n' {shlex.quote(content.strip())} | sudo tee {shlex.quote(DAEMON_JSON)} >/dev/null"
              " && sudo systemctl reload docker")
    if not sudo_available(s):
        raise Manual(f"写入 {DAEMON_JSON} 需要 root（无免密 sudo）；运行下面的命令后 reload（不重启）Docker", manual)
    write = f"cat > {shlex.quote(temporary)} && mv {shlex.quote(temporary)} {shlex.quote(DAEMON_JSON)}"
    s.sh("sudo -n sh -c " + shlex.quote(write), mutate=True, input=content, check=True)
    s.sh("sudo -n systemctl reload docker", mutate=True, check=True)
    if s.dry_run:
        return "planned", "将加入 registry-mirrors：" + "、".join(m for m in mirrors if m not in existing)
    after = s.out("cat " + shlex.quote(DAEMON_JSON) + " 2>/dev/null")
    try:
        written = json.loads(after).get("registry-mirrors") or []
    except (ValueError, AttributeError):
        written = []
    if not set(mirrors) <= set(written):
        raise Failed(DAEMON_JSON + " 写入后验证失败")
    return "done", "registry-mirrors：" + "、".join(merged) + "（已 reload，未重启 Docker）"


APT_CACHE_NAME = "metacodes-apt-cache"
APT_CACHE_LABEL = "metacodes.apt-mirror"
APT_CACHE_DOCKERFILE = """FROM debian:bookworm-slim
ARG MIRROR
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends apt-cacher-ng \\
 && rm -rf /var/lib/apt/lists/* \\
 && echo "$MIRROR/debian/" > /etc/apt-cacher-ng/backends_debian \\
 && echo "$MIRROR/ubuntu/" > /etc/apt-cacher-ng/backends_ubuntu \\
 && echo "ForeGround: 1" >> /etc/apt-cacher-ng/acng.conf
CMD ["/usr/sbin/apt-cacher-ng", "-c", "/etc/apt-cacher-ng"]
"""
def apt_cache_answers(s: Setup) -> bool:
    done = s.sh(executors.apt_cache_probe(s.executor, 20))
    return bool(done) and done.returncode == 0


def step_apt_cache(s: Setup):
    """The executor's shared apt cache (apt-cacher-ng on the Docker bridge's
    gateway), fetching Debian and Ubuntu packages from container_mirrors.apt.
    Runs' task containers reach it through the compose overlay."""
    s.require_shell()
    mirror = dict(s.executor.container_mirrors).get("apt")
    if not mirror:
        raise Skip("container_mirrors 未配置 apt")
    mirror = mirror.rstrip("/")
    running = s.out("docker inspect -f " + shlex.quote("{{index .Config.Labels \"" + APT_CACHE_LABEL + "\"}} "
                                                      "{{.State.Running}}") + " " + APT_CACHE_NAME + " 2>/dev/null")
    if running == mirror + " true" and apt_cache_answers(s):
        return "ok", f"apt 缓存在 {s.executor.apt_cache_url}，回源 {mirror}"
    s.sh(f"docker build -q -t {APT_CACHE_NAME} --build-arg MIRROR={shlex.quote(mirror)} -",
         mutate=True, input=APT_CACHE_DOCKERFILE, check=True)
    s.sh(f"docker rm -f {APT_CACHE_NAME} >/dev/null 2>&1; docker run -d --name {APT_CACHE_NAME} "
         f"--restart unless-stopped --label {APT_CACHE_LABEL}={shlex.quote(mirror)} "
         f"-p {s.executor.metrics_bind}:{executors.APT_CACHE_PORT}:3142 "
         f"-v {APT_CACHE_NAME}:/var/cache/apt-cacher-ng {APT_CACHE_NAME}", mutate=True, check=True)
    if s.dry_run:
        return "planned", f"将在 {s.executor.apt_cache_url} 启动 apt 缓存，回源 {mirror}"
    if not apt_cache_answers(s):
        raise Failed(f"apt 缓存已启动，但 {s.executor.apt_cache_url} 没有响应；查看 docker logs {APT_CACHE_NAME}")
    return "done", f"apt 缓存在 {s.executor.apt_cache_url}，回源 {mirror}"


DOWNLOAD_CACHE_NAME = "metacodes-download-cache"
DOWNLOAD_CACHE_LABEL = "metacodes.download-cache"
DOWNLOAD_CACHE_SCRIPT = Path(__file__).resolve().parents[1] / "download_cache.py"
DOWNLOAD_CACHE_HEREDOC = "METACODES_DOWNLOAD_CACHE_SCRIPT"
DOWNLOAD_CACHE_DOCKERFILE = """FROM debian:bookworm-slim
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends python3 ca-certificates \\
 && rm -rf /var/lib/apt/lists/*
COPY <<'{heredoc}' /opt/download_cache.py
{script}
{heredoc}
ENTRYPOINT ["python3", "-I", "/opt/download_cache.py", "--bind", "0.0.0.0", "--port", "{port}", "--dir", "/cache"]
"""


def download_cache_image(routes: Dict[str, str]):
    script = DOWNLOAD_CACHE_SCRIPT.read_text(encoding="utf-8")
    if DOWNLOAD_CACHE_HEREDOC in script:
        raise Failed("download_cache.py 含有 Dockerfile 的结束标记，无法构建缓存镜像")
    dockerfile = DOWNLOAD_CACHE_DOCKERFILE.format(heredoc=DOWNLOAD_CACHE_HEREDOC, script=script.rstrip("\n"),
                                                  port=executors.DOWNLOAD_CACHE_PORT)
    digest = hashlib.sha256((dockerfile + json.dumps(routes, sort_keys=True)).encode()).hexdigest()[:16]
    return dockerfile, digest


def download_cache_answers(s: Setup) -> bool:
    done = s.sh(executors.download_cache_probe(s.executor, 20))
    return bool(done) and done.returncode == 0


def step_download_cache(s: Setup):
    s.require_shell()
    if not s.executor.download_cache:
        raise Skip("未开启 download_cache")
    routes = s.executor.download_cache_routes()
    if not routes:
        raise Skip("container_mirrors 里没有可以缓存的镜像源（" + "、".join(executors.DOWNLOAD_CACHE_KINDS) + "）")
    dockerfile, digest = download_cache_image(routes)
    url = s.executor.download_cache_url
    covered = "、".join(f"{kind} → {upstream}" for kind, upstream in sorted(routes.items()))
    running = s.out("docker inspect -f " + shlex.quote("{{index .Config.Labels \"" + DOWNLOAD_CACHE_LABEL + "\"}} "
                                                      "{{.State.Running}}") + " " + DOWNLOAD_CACHE_NAME + " 2>/dev/null")
    if running == digest + " true" and download_cache_answers(s):
        return "ok", f"下载缓存在 {url}，回源 {covered}"
    s.sh(f"docker build -q -t {DOWNLOAD_CACHE_NAME} -", mutate=True, input=dockerfile, check=True)
    arguments = " ".join("--route " + shlex.quote(kind + "=" + upstream) for kind, upstream in sorted(routes.items()))
    s.sh(f"docker rm -f {DOWNLOAD_CACHE_NAME} >/dev/null 2>&1; docker run -d --name {DOWNLOAD_CACHE_NAME} "
         f"--restart unless-stopped --label {DOWNLOAD_CACHE_LABEL}={digest} "
         f"-p {s.executor.metrics_bind}:{executors.DOWNLOAD_CACHE_PORT}:{executors.DOWNLOAD_CACHE_PORT} "
         f"-v {DOWNLOAD_CACHE_NAME}:/cache {DOWNLOAD_CACHE_NAME} {arguments}", mutate=True, check=True)
    if s.dry_run:
        return "planned", f"将在 {url} 启动下载缓存，回源 {covered}"
    if not download_cache_answers(s):
        raise Failed(f"下载缓存已启动，但 {url} 没有响应；查看 docker logs {DOWNLOAD_CACHE_NAME}")
    return "done", f"下载缓存在 {url}，回源 {covered}"


GATEWAY_LABEL = "metacodes.gateway"
GATEWAY_SCRIPT = Path(__file__).resolve().parents[1] / "gateway.py"
GATEWAY_HEREDOC = "METACODES_GATEWAY_SCRIPT"
GATEWAY_STATE = "/var/spool/metacodes-gateway"
GATEWAY_SUBNETS = ("10.231.0.0/20", "10.232.0.0/20", "172.31.240.0/20", "192.168.240.0/20")
GATEWAY_DOCKERFILE = """FROM debian:bookworm-slim
ARG APT_MIRROR=
RUN if [ -n "$APT_MIRROR" ]; then sed -i "s|http://deb.debian.org|$APT_MIRROR|g" /etc/apt/sources.list.d/debian.sources; fi \\
 && apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends squid-openssl openssl python3 ca-certificates \\
 && rm -rf /var/lib/apt/lists/*
COPY <<'{heredoc}' /opt/metacodes-gateway.py
{script}
{heredoc}
ENTRYPOINT ["python3", "-I", "/opt/metacodes-gateway.py"]
"""
GATEWAY_CHECK = r'''
import json, socket, ssl, sys, urllib.request
proxy, stats, target = sys.argv[1], sys.argv[2], sys.argv[3]
result = {}
try:
    socket.create_connection(("1.1.1.1", 443), timeout=3).close()
    result["direct"] = "reachable"
except OSError as exc:
    result["direct"] = "blocked: " + str(exc)
try:
    bundle = urllib.request.build_opener(urllib.request.ProxyHandler({})).open(stats + "/bundle.pem", timeout=10).read()
    context = ssl.create_default_context(cadata=bundle.decode("ascii"))
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({"http": proxy, "https": proxy}),
                                         urllib.request.HTTPSHandler(context=context))
    with opener.open(target, timeout=30) as response:
        result["proxied"] = response.status
except Exception as exc:
    result["proxied"] = type(exc).__name__ + ": " + str(exc)
print(json.dumps(result))
'''


def gateway_image(domains: List[str], address: str, peers=()):
    script = GATEWAY_SCRIPT.read_text(encoding="utf-8")
    if GATEWAY_HEREDOC in script:
        raise Failed("gateway.py 含有 Dockerfile 的结束标记，无法构建网关镜像")
    dockerfile = GATEWAY_DOCKERFILE.format(heredoc=GATEWAY_HEREDOC, script=script.rstrip("\n"))
    digest = hashlib.sha256((dockerfile + json.dumps([domains, address, list(peers)])).encode()).hexdigest()[:16]
    return dockerfile, digest


def gateway_subnet(route_text: str, docker_subnets: str) -> Optional[str]:
    occupied = host_route_networks(route_text)
    for text in docker_subnets.split():
        try:
            occupied.append(ipaddress.ip_network(text, strict=False))
        except ValueError:
            continue
    for candidate in GATEWAY_SUBNETS:
        network = ipaddress.ip_network(candidate)
        if not any(network.overlaps(used) for used in occupied if used.version == 4):
            return candidate
    return None


GATEWAY_PEER_CHECK = r'''
import json, socket, ssl, sys
host, port, name, peers = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
context = ssl.create_default_context(cafile=peers + "/parent-ca.pem")
context.load_cert_chain(peers + "/client.pem", peers + "/client.key")
try:
    with socket.create_connection((host, port), timeout=30) as raw:
        with context.wrap_socket(raw, server_hostname=name) as tls:
            tls.sendall(b"HEAD /simple/pip/ HTTP/1.1\r\nHost: pypi.org\r\nConnection: close\r\n\r\n")
            line = tls.recv(256).decode("latin-1").split("\r\n")[0]
    print(json.dumps({"status": int(line.split()[1]) if line.startswith("HTTP/") else line or "closed"}))
except (ssl.SSLError, OSError, ValueError, IndexError) as exc:
    print(json.dumps({"status": type(exc).__name__ + ": " + str(exc)}))
'''
GATEWAY_SERVE_CHECK = r'''
import json, socket, ssl, sys
try:
    context = ssl.create_default_context(cafile="/var/spool/metacodes-gateway/ca/ca.pem")
    context.check_hostname = False
    with socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=10) as raw:
        with context.wrap_socket(raw, server_hostname="metacodes-gateway-peer") as tls:
            tls.sendall(b"HEAD /simple/pip/ HTTP/1.1\r\nHost: pypi.org\r\nConnection: close\r\n\r\n")
            answer = tls.recv(64)
    print(json.dumps({"anonymous": answer.decode("latin-1").split("\r\n")[0] or "closed"}))
except (ssl.SSLError, OSError) as exc:
    print(json.dumps({"anonymous": "refused: " + type(exc).__name__}))
'''


GATEWAY_FORWARD_CHECK = r'''
import json, socket, ssl, sys
port, name, token_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
state = "/var/spool/metacodes-gateway/"
token = open(state + token_path, encoding="ascii").read().strip()
outer = ssl.create_default_context(cafile=state + "ca/ca.pem")
outer.check_hostname = False
inner = ssl.create_default_context(cafile=state + "ca/ca.pem")


def first_line(text):
    line = text.split("\r\n")[0]
    return int(line.split()[1]) if line.startswith("HTTP/") else line or "closed"


def through(tls, host, request):
    incoming, outgoing = ssl.MemoryBIO(), ssl.MemoryBIO()
    origin = inner.wrap_bio(incoming, outgoing, server_hostname=host)

    def step(action):
        while True:
            try:
                result = action()
                tls.sendall(outgoing.read())
                return result
            except ssl.SSLWantReadError:
                tls.sendall(outgoing.read())
                data = tls.recv(65536)
                if not data:
                    raise ConnectionError("closed during the inner handshake")
                incoming.write(data)

    step(origin.do_handshake)
    step(lambda: origin.write(request.encode()))
    return step(lambda: origin.read(256))


def status(authorization, target, host, request):
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=30) as raw:
            with outer.wrap_socket(raw, server_hostname=name) as tls:
                tls.sendall(f"CONNECT {target} HTTP/1.1\r\nHost: {target}\r\n{authorization}\r\n".encode())
                head = tls.recv(4096).decode("latin-1")
                if not head.startswith("HTTP/1.1 200"):
                    return first_line(head)
                if host is None:
                    tls.sendall(request.encode())
                    return first_line(tls.recv(256).decode("latin-1"))
                return first_line(through(tls, host, request).decode("latin-1"))
    except (ssl.SSLError, OSError, ValueError, IndexError) as exc:
        return type(exc).__name__ + ": " + str(exc)


fetch = "HEAD /simple/pip/ HTTP/1.1\r\nHost: pypi.org\r\nConnection: close\r\n\r\n"
local = "GET /_stats HTTP/1.1\r\nHost: localhost:3144\r\nConnection: close\r\n\r\n"
authorized = "Proxy-Authorization: " + token + "\r\n"
print(json.dumps({"anonymous": status("", "1.1.1.1:443", "pypi.org", fetch),
                  "private": status(authorized, "1.1.1.1:80", None, local),
                  "fetched": status(authorized, "1.1.1.1:443", "pypi.org", fetch)}))
'''


def gateway_answers(s: Setup, attempts: int) -> Optional[Dict[str, str]]:
    done = s.sh(executors.gateway_probe(s.executor, attempts))
    return executors.gateway_route(done.stdout or "") if done and done.returncode == 0 else None


def ensure_gateway_network(s: Setup) -> str:
    name = executors.GATEWAY_NAME
    found = s.out(f"docker network inspect {name} -f " + shlex.quote("{{.Internal}} {{(index .IPAM.Config 0).Subnet}}")
                  + " 2>/dev/null").split()
    if found:
        if found[0] != "true":
            raise Failed(f"Docker 网络 {name} 已存在但不是 internal 网络；确认没有容器在用后运行 docker network rm {name} 再重试")
        return found[1] if len(found) > 1 else "?"
    routes = s.out("ip -4 route show 2>/dev/null") if s.found("ip") else ""
    subnets = s.out("docker network inspect $(docker network ls -q) -f "
                    + shlex.quote("{{range .IPAM.Config}}{{.Subnet}} {{end}}") + " 2>/dev/null")
    subnet = gateway_subnet(routes, subnets)
    if subnet is None:
        raise Failed("找不到与宿主机路由和现有 Docker 网络都不冲突的网段：" + "、".join(GATEWAY_SUBNETS))
    s.sh(f"docker network create --internal --subnet {subnet} {name}", mutate=True, check=True)
    return subnet


def peer_executor(s: Setup, peer: str, role: str):
    try:
        found = executors.find(s.cfg, peer)
    except ValueError:
        raise Failed(f"gateway.{role} 写的 {peer} 不在 executors 里") from None
    if not isinstance(found, SshExecutor) or not found.gateway:
        raise Failed(f"gateway.{role} 写的 {peer} 不是开启了缓存网关的 SSH 执行机器")
    if role == "parent" and not found.gateway_serve_port:
        raise Failed(f"上级网关 {peer} 没有设置 gateway.serve_port，不对其他网关提供服务")
    return found


def peer_output(s: Setup, executor, script: str) -> str:
    try:
        done = s.runner(shell_argv(executor, script), stdin=subprocess.DEVNULL, capture_output=True, text=True,
                        timeout=120)
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return (done.stdout or "") if done.returncode == 0 else ""


def peer_ca(s: Setup, executor) -> Optional[str]:
    text = peer_output(s, executor, f"docker exec {executors.GATEWAY_NAME} cat {GATEWAY_STATE}/ca/ca.pem")
    return text if "BEGIN CERTIFICATE" in text else None


def parent_domains(s: Setup, executor) -> Optional[str]:
    text = peer_output(s, executor, f"docker exec {executors.GATEWAY_NAME} cat /etc/squid/metacodes/cached-domains")
    domains = text.split()
    return "".join(d + "\n" for d in domains) if domains and all(gateway_script.DOMAIN.match(d) for d in domains) else None


def volume_file(s: Setup, path: str) -> str:
    name = executors.GATEWAY_NAME
    return s.out(f"docker run --rm -v {name}:{GATEWAY_STATE} --entrypoint cat {name} {GATEWAY_STATE}/{path} 2>/dev/null")


def gateway_peers(s: Setup) -> Dict:
    executor = s.executor
    spec = executors.gateway_spec(executor)
    plan = {"args": [], "ports": [], "files": {}, "digest": [spec], "notes": [], "skipped": []}
    if spec["cache_gb"]:
        plan["args"].append(f"--cache-mb {spec['cache_gb'] * 1024}")
    if spec["docker"]:
        plan["ports"].append(f"-p {spec['docker']}:{executors.GATEWAY_PORT}:{executors.GATEWAY_PORT}")
    reused = []
    local = spec["local_caches"]
    if local["download"]:
        plan["args"].append("--download-cache " + shlex.quote(local["download"]))
        plan["args"] += ["--download-host " + shlex.quote(host)
                         for host in local["download_hosts"]]
        reused.append("下载缓存")
    if local["apt"]:
        plan["args"].append("--apt-cache " + shlex.quote(local["apt"]))
        reused.append("apt 缓存")
    if reused:
        plan["notes"].append("复用本机的" + "、".join(reused) + "：未命中时先从它们取")
    if spec["serve_port"]:
        plan["args"].append(f"--serve-peers {spec['serve_port']}")
        plan["ports"].append(f"-p 0.0.0.0:{spec['serve_port']}:{gateway_script.PEER_PORT}")
        plan["notes"].append(f"对其他网关开放 {executor.gateway_serve_port} 端口（TLS + 客户端证书）")
    forward = spec["forward"]
    if forward:
        plan["args"] += ([f"--forward-port {forward['port']}"]
                         + ["--forward-name " + shlex.quote(n) for n in forward["names"]]
                         + ["--forward-allow " + shlex.quote(a) for a in forward["allow"]])
        plan["ports"].append(f"-p 0.0.0.0:{forward['port']}:{gateway_script.FORWARD_PORT}")
        plan["notes"].append(f"OpenSandbox 沙箱经 https://{executor.gateway_forward_names[0]}:{executor.gateway_forward_port} "
                             f"转发（令牌在网关的 {GATEWAY_STATE}/{gateway_script.FORWARD_TOKEN}）")
    if spec["parent"]:
        parent = peer_executor(s, spec["parent"], "parent")
        ca = peer_ca(s, parent)
        if ca is None:
            raise Failed(f"读不到上级网关 {parent.name} 的 CA；先运行 metacodes-bench setup --executor {parent.name}")
        target = f"{parent.host}:{parent.gateway_serve_port}"
        accepted = parent_domains(s, parent)
        if accepted is None:
            raise Failed(f"读不到上级网关 {parent.name} 缓存的域名；先运行 metacodes-bench setup --executor {parent.name}")
        plan["files"]["parent-domains"] = accepted
        if volume_file(s, "peers/parent-ca.pem") == ca.strip() and "BEGIN CERTIFICATE" in volume_file(s, "peers/client.pem"):
            plan["files"]["parent-ca.pem"] = ca
        elif s.note_action(f"向上级网关 {parent.name} 申请本机的客户端证书"):
            issued = peer_output(s, parent, f"docker exec {executors.GATEWAY_NAME} python3 -I /opt/metacodes-gateway.py "
                                            f"issue-client {shlex.quote(executor.name)}")
            cert, marker, key = issued.partition("-----BEGIN PRIVATE KEY-----")
            if "BEGIN CERTIFICATE" not in cert or not marker:
                raise Failed(f"上级网关 {parent.name} 没有签发客户端证书；先运行 metacodes-bench setup --executor {parent.name}")
            plan["files"].update({"parent-ca.pem": ca, "client.pem": cert, "client.key": marker + key})
        plan["args"].append("--parent " + shlex.quote(parent.name + "=" + target))
        plan["digest"].append(["parent", target, ca, accepted])
        plan["parent"] = target
        plan["notes"].append(f"未命中时先问上级 {parent.name}（{target}）")
    cas = []
    for sibling_name in executor.gateway_siblings:
        sibling = peer_executor(s, sibling_name, "siblings")
        ca = peer_ca(s, sibling)
        if ca is None:
            plan["skipped"].append(sibling.name)
            continue
        cas.append(ca)
        plan["args"].append("--sibling " + shlex.quote(sibling.name + "=" + sibling.host))
        plan["digest"].append(["sibling", sibling.host, ca])
    if cas:
        plan["files"]["sibling-cas.pem"] = "".join(ca.rstrip("\n") + "\n" for ca in cas)
        plan["ports"] += [f"-p 0.0.0.0:{gateway_script.SIBLING_PORT}:{gateway_script.SIBLING_PORT}",
                          f"-p 0.0.0.0:{gateway_script.HTCP_PORT}:{gateway_script.HTCP_PORT}/udp"]
        plan["notes"].append("局域网兄弟节点 " + "、".join(n for n in executor.gateway_siblings if n not in plan["skipped"]))
    if plan["skipped"]:
        plan["notes"].append("兄弟节点 " + "、".join(plan["skipped"]) + " 的网关还没启动，暂未加入；它们配置好后再对本机运行一次 setup")
    installed = {**spec, "siblings": [name for name in spec["siblings"] if name not in plan["skipped"]]}
    plan["args"].append("--spec-json " + shlex.quote(json.dumps(installed, sort_keys=True, separators=(",", ":"))))
    return plan


WRITE_PEER_FILES = r'''
import json, os, sys
files = json.load(sys.stdin)
os.makedirs("/var/spool/metacodes-gateway/peers", exist_ok=True)
for name, text in files.items():
    path = "/var/spool/metacodes-gateway/peers/" + name
    with open(path, "w", encoding="ascii") as handle:
        handle.write(text)
    os.chmod(path, 0o600 if name.endswith(".key") else 0o644)
'''


def step_gateway(s: Setup):
    s.require_shell()
    if not s.executor.gateway:
        raise Skip("未开启 gateway")
    name = executors.GATEWAY_NAME
    domains = s.executor.gateway_domains()
    subnet = ensure_gateway_network(s)
    try:
        address = str(ipaddress.ip_network(subnet)[2])
    except (ValueError, IndexError):
        raise Failed(f"Docker 网络 {name} 的网段 {subnet} 无法识别；确认没有容器在用后运行 docker network rm {name} 再重试") from None
    peers = gateway_peers(s)
    dockerfile, digest = gateway_image(domains, address, peers["digest"])
    url = s.executor.gateway_url
    running = s.out("docker inspect -f " + shlex.quote("{{index .Config.Labels \"" + GATEWAY_LABEL + "\"}} "
                                                      "{{.State.Running}} {{if index .NetworkSettings.Networks \""
                                                      + name + "\"}}attached{{end}}") + f" {name} 2>/dev/null")
    started = not (running == digest + " true attached" and gateway_answers(s, 3))
    if started:
        mirror = dict(s.executor.container_mirrors).get("apt", "")
        s.sh(f"docker build -q -t {name} --build-arg APT_MIRROR={shlex.quote(mirror.rstrip('/'))} -",
             mutate=True, input=dockerfile, check=True, timeout=3600)
        if peers["files"]:
            s.sh(f"docker run --rm -i -v {name}:{GATEWAY_STATE} --entrypoint python3 {name} -I -c "
                 + shlex.quote(WRITE_PEER_FILES), mutate=True, input=json.dumps(peers["files"]), check=True)
        extra = " ".join(["--address " + address] + peers["args"] + ["--cache " + shlex.quote(domain) for domain in domains])
        s.sh(f"docker rm -f {name} >/dev/null 2>&1; docker run -d --name {name} --restart unless-stopped "
             f"--label {GATEWAY_LABEL}={digest} "
             f"-p {s.executor.metrics_bind}:{executors.GATEWAY_STATS_PORT}:{executors.GATEWAY_STATS_PORT} "
             + "".join(port + " " for port in peers["ports"]) +
             f"-v {name}:{GATEWAY_STATE} {name} {extra} && docker network connect --ip {address} {name} {name}",
             mutate=True, check=True)
    if s.dry_run:
        return "planned", f"将在 Docker 网络 {name}（{subnet}，internal）上启动缓存网关，统计在 {url}"
    if gateway_answers(s, 20) is None:
        raise Failed(f"缓存网关已启动，但 {url} 没有响应；查看 docker logs {name}")
    proxy = f"http://{name}:{executors.GATEWAY_PORT}"
    stats = f"http://{name}:{executors.GATEWAY_STATS_PORT}"
    check = s.sh(f"docker run --rm --network {name} --entrypoint python3 {name} -I -c "
                 + " ".join(shlex.quote(part) for part in (GATEWAY_CHECK, proxy, stats, "https://pypi.org/simple/pip/")))
    try:
        result = json.loads((check.stdout or "").strip().splitlines()[-1])
    except (ValueError, IndexError, AttributeError):
        raise Failed("网关验证容器没有返回结果：" + ((check.stderr or "").strip()[-300:] if check else "")) from None
    if result.get("direct") == "reachable":
        raise Failed(f"Docker 网络 {name} 上的容器仍能直连外网")
    if result.get("proxied") != 200:
        raise Failed(f"经网关访问 https://pypi.org/simple/pip/ 失败：{result.get('proxied')}")
    check_peers(s, peers)
    cached = "、".join(domains) if domains else "内置域名"
    return "done" if started else "ok", (f"缓存网关在 {name}:{executors.GATEWAY_PORT}（网络 {subnet}，容器无法直连外网），"
                  f"统计在 {url}；镜像源 {cached} 也会解密缓存" + "".join("；" + note for note in peers["notes"]))


def gateway_json(s: Setup, script: str, *args: str) -> Dict:
    done = s.sh(f"docker exec {executors.GATEWAY_NAME} python3 -I -c "
                + " ".join(shlex.quote(part) for part in (script,) + args))
    try:
        return json.loads((done.stdout or "").strip().splitlines()[-1])
    except (ValueError, IndexError, AttributeError):
        return {}


def check_peers(s: Setup, peers: Dict) -> None:
    if s.executor.gateway_forward_port:
        result = gateway_json(s, GATEWAY_FORWARD_CHECK, str(gateway_script.FORWARD_PORT),
                              s.executor.gateway_forward_names[0], gateway_script.FORWARD_TOKEN)
        if result.get("anonymous") != 407:
            raise Failed(f"沙箱转发入口不带令牌也能建隧道（{result.get('anonymous')}）")
        if result.get("private") != 403:
            raise Failed(f"沙箱转发入口没有拒绝到本机和内网地址的请求（{result.get('private')}）")
        if result.get("fetched") != 200:
            raise Failed(f"经沙箱转发入口访问 https://pypi.org/simple/pip/ 失败：{result.get('fetched')}")
    if s.executor.gateway_serve_port:
        anonymous = gateway_json(s, GATEWAY_SERVE_CHECK, str(gateway_script.PEER_PORT)).get("anonymous", "")
        if not anonymous.startswith(("refused", "closed")):
            raise Failed(f"对其他网关开放的端口不带客户端证书也能访问（{anonymous}）")
    if peers.get("parent"):
        host, _, port = peers["parent"].rpartition(":")
        status = gateway_json(s, GATEWAY_PEER_CHECK, host, port, gateway_script.PEER_NAME,
                              GATEWAY_STATE + "/peers").get("status")
        if status != 200:
            raise Failed(f"连不上上级网关 {peers['parent']}（{status}）：确认上级的端口转发和防火墙放行了这个端口")


GATEWAY_HOST_CA = "/usr/local/share/ca-certificates/metacodes-bench-gateway.crt"
DOCKER_PROXIES_SINCE = 23


def docker_gateway_proxies(executor) -> Dict[str, str]:
    proxy = f"http://{executor.metrics_bind}:{executors.GATEWAY_PORT}"
    return {"http-proxy": proxy, "https-proxy": proxy, "no-proxy": "localhost,127.0.0.1,::1," + executor.metrics_bind}


def step_docker_gateway(s: Setup):
    s.require_shell()
    if not (s.executor.gateway and s.executor.gateway_docker):
        raise Skip("未开启 gateway.docker")
    route = None if s.dry_run else gateway_answers(s, 5)
    if route is None and not s.dry_run:
        raise Failed("缓存网关没有响应，Docker 守护进程不能改为经网关拉镜像；先完成「缓存网关」一步")
    text = s.out("cat " + shlex.quote(DAEMON_JSON) + " 2>/dev/null")
    try:
        current = json.loads(text) if text else {}
    except ValueError:
        raise Failed(DAEMON_JSON + " 不是有效 JSON，请手动修复后重试") from None
    if not isinstance(current, dict):
        raise Failed(DAEMON_JSON + " 不是 JSON 对象，请手动修复后重试")
    version = s.out("docker version --format " + shlex.quote("{{.Server.Version}}"))
    major = re.match(r"^(\d+)\.", version)
    if not s.dry_run and (major is None or int(major.group(1)) < DOCKER_PROXIES_SINCE):
        raise Failed(f"Docker Engine {version or '版本未知'} 不支持 daemon.json 的 proxies（需要 {DOCKER_PROXIES_SINCE}.0 及以上）；"
                     "先升级 Docker，再开启 gateway.docker")
    proxies = docker_gateway_proxies(s.executor)
    ca = (route or {}).get("ca", "")
    running = s.out("docker info --format " + shlex.quote("{{.HTTPProxy}} {{.HTTPSProxy}}"))
    installed = s.out("cat " + shlex.quote(GATEWAY_HOST_CA) + " 2>/dev/null")
    if current.get("proxies") == proxies and installed == ca.strip() and \
            running == f"{proxies['http-proxy']} {proxies['https-proxy']}":
        return "ok", f"Docker 守护进程经缓存网关 {proxies['https-proxy']} 拉镜像，并信任网关 CA"
    if not s.found("update-ca-certificates"):
        raise Failed("执行机器没有 update-ca-certificates，目前只支持 Debian/Ubuntu 系的执行机器")
    content = json.dumps({**current, "proxies": proxies}, indent=2) + "\n"
    q = shlex.quote
    write = (f"mkdir -p {q(str(PurePosixPath(GATEWAY_HOST_CA).parent))} && "
             f"printf '%s\\n' {q(ca.strip())} > {q(GATEWAY_HOST_CA)} && update-ca-certificates >/dev/null && "
             f"printf '%s\\n' {q(content.strip())} > {q(DAEMON_JSON)} && systemctl restart docker")
    manual = "sudo sh -c " + q(write)
    active = running_trial_containers(s)
    if active:
        raise Manual(f"当前有 {len(active)} 个运行中的评测容器，重启 Docker 会中断它们；请在评测结束后运行下面的命令", manual)
    if not sudo_available(s):
        raise Manual("写入网关 CA、" + DAEMON_JSON + " 并重启 Docker 需要 root（无免密 sudo）；运行下面的命令", manual)
    s.sh("sudo -n sh -c " + q(write), mutate=True, check=True)
    if s.dry_run:
        return "planned", f"将让 Docker 守护进程经 {proxies['https-proxy']} 拉镜像、信任网关 CA，并重启 Docker"
    if s.out("docker info --format " + q("{{.HTTPSProxy}}")) != proxies["https-proxy"]:
        raise Failed("重启 Docker 后 docker info 里的 HTTPS 代理不是缓存网关")
    if gateway_answers(s, 30) is None:
        raise Failed("重启 Docker 后缓存网关没有恢复；查看 docker logs " + executors.GATEWAY_NAME)
    return "done", f"Docker 守护进程改为经缓存网关 {proxies['https-proxy']} 拉镜像，已信任网关 CA 并重启 Docker"


def step_egress(s: Setup):
    """End to end: a container on a user-defined network reaches the egress
    proxy (workbench mode: forwarder -> ssh -R -> this machine's proxy)."""
    s.require_shell()
    mode = s.effective("egress")
    if mode == "direct":
        raise Skip("egress = direct：任务容器直接使用执行机器的网络")
    ports = [executors.tunnel_port()] if mode == "workbench" else []
    options = ({"mode": "workbench", "tunnel_port": ports[0],
                "bind": s.executor.metrics_bind, "external": EGRESS_EXTERNAL_PROBE}
               if mode == "workbench" else {"mode": "proxy", "url": mode["proxy"]})
    proxy = None
    try:
        reverse = None
        if mode == "workbench" and not s.dry_run:
            from bench.harbor.bench.egress import DEFAULT_ALLOW_NETWORKS, EgressProxy, allow_policy
            allow = s.executor.egress_allow if s.executor.egress_allow is not None else DEFAULT_ALLOW_NETWORKS
            proxy = EgressProxy(s.executor.egress_ports, log=s.log, allow=allow_policy(allow)).start()
        while True:
            if ports:
                options["tunnel_port"] = ports[-1]
                reverse = (ports[-1], proxy.port if proxy else 0)
            argv = executors.node_argv(s.executor, "egress-probe", json.dumps(options), reverse=reverse)
            done = s.run(argv, mutate=True, timeout=600)
            if not (done and ports and len(ports) < executors.TUNNEL_ATTEMPTS
                    and executors.forward_refused(done.returncode, done.stderr)):
                break
            ports.append(executors.tunnel_port(ports))
            s.log(executors.tunnel_retry_note(s.executor, ports[-2], ports[-1], len(ports)))
    finally:
        if proxy is not None:
            proxy.close()
    if s.dry_run:
        return "planned", ("将验证：自定义网络中的容器经 docker0 网关转发、ssh -R 访问工作台代理" if mode == "workbench"
                           else "将验证：自定义网络中的容器能连到站点代理 " + mode["proxy"])
    if ports and executors.forward_refused(done.returncode, done.stderr):
        raise Failed(executors.tunnel_unbound(s.executor, ports))
    lines = (done.stdout or "").strip().splitlines()
    try:
        result = json.loads(lines[-1]) if lines else {}
    except ValueError:
        result = {}
    if result.get("ok"):
        if mode == "workbench":
            return "ok", (f"容器经 {result.get('gateway')} 转发、ssh -R 到工作台代理可达，"
                          f"并经代理访问外网成功（{result.get('external') or '探测页'}）")
        return "ok", "容器可连到站点代理 " + mode["proxy"]
    error = result.get("error") or ("SSH 反向转发失败（ExitOnForwardFailure）" if done.returncode == 255
                                    else f"探测退出码 {done.returncode}")
    if mode == "workbench":
        raise Failed(f"容器无法经执行机器的 Docker 网关（{result.get('gateway') or '未知'}）连到工作台代理：{error}。"
                     "请检查执行机器防火墙是否允许 Docker 网段访问网关地址，或把 egress 改为 direct")
    raise Failed(f"容器连不上站点代理 {mode['proxy']}：{error}")


# A plain-HTTP page every Debian-based task image fetches during apt-get.
EGRESS_EXTERNAL_PROBE = "http://deb.debian.org/debian/dists/bookworm/Release.gpg"


def step_workbench_harbor(s: Setup):
    """Harbor on the workbench machine: registry suites for SSH executors
    are downloaded here (`harbor download`) and shipped."""
    found = executors.workbench_harbor(s.cfg)
    if found:
        return "ok", found + "（SSH 执行机器的注册表评测集在工作台下载后发送）"
    uv = shutil.which("uv", path=executors.search_path())
    command = ["uv", "tool", "install", "--force", "--python", HARBOR_PYTHON, "harbor==" + HARBOR_VERSION]
    if not uv:
        raise Manual("工作台本机缺少 Harbor：SSH 执行机器的注册表评测集在工作台下载后发送", display(command))
    s.run([uv] + command[1:], mutate=True, check=True)
    if s.dry_run:
        return "planned", f"将在工作台安装 Harbor {HARBOR_VERSION}"
    found = executors.workbench_harbor(s.cfg)
    if not found:
        raise Failed("工作台 Harbor 安装后仍找不到")

    def change(cfg):
        cfg["harbor"] = found
    s.update_config("harbor = " + found, change)
    return "done", found


def step_psycopg(s: Setup):
    store = s.cfg.get("store") or {}
    if not (isinstance(store, dict) and store.get("backend") == "postgres"):
        raise Skip("未配置 PostgreSQL 存储")
    check = [sys.executable, "-c", "import psycopg"]
    done = s.run(check, mutate=False)
    if done.returncode == 0:
        return "ok", "psycopg 已安装"
    s.run([sys.executable, "-m", "pip", "install", "--user", PSYCOPG], mutate=True, check=True, timeout=1800)
    return verified(s, None if s.dry_run else s.run(check, mutate=False), PSYCOPG)


def step_login(s: Setup):
    mode = s.cfg.get("auth_mode") or ("provider" if s.cfg.get("provider_config") else "metask")
    if mode != "metask":
        raise Skip("使用第三方 Provider，不需要 Metask 登录")
    from bench.harbor.bench.account import Account
    state = s.cfg.get("account_state_dir")
    try:
        Account(state).login()
        return "ok", "工作台机器已登录 Metask" + ("（远程执行使用本机解析的 Key）" if s.remote else "")
    except ValueError as exc:
        binary = (s.cfg.get("metacodes") or {}).get("binary") or "metacodes"
        command = [binary] + (["--state-dir", state] if state else []) + ["login", "--reauth"]
        raise Manual(str(exc) + "。需要本人登录：在终端运行下面的命令，或在页面点“登录”获取设备码",
                     display(command)) from None


def plan(s: Setup):
    steps = []
    if s.remote:
        steps += [("ssh", "SSH 访问", step_ssh), ("python", "Python 3.9+", step_python),
                  ("network", "网络与镜像", step_network)]
    steps += [("uv", "uv", step_uv), ("harbor", "Harbor " + HARBOR_VERSION + " + WorkBuddy-Bench", step_harbor),
              ("docker", "Docker" + ("" if s.remote else "（macOS: Colima）"), step_docker)]
    if s.remote:
        steps += [("docker_pools", "Docker 子网地址池", step_docker_pools),
                  ("host_limits", "高并发内核参数", step_host_limits),
                  ("docker_mirrors", "Docker 镜像加速", step_docker_mirrors),
                  ("apt_cache", "apt 缓存（任务容器）", step_apt_cache),
                  ("download_cache", "下载缓存（任务容器）", step_download_cache),
                  ("gateway", "缓存网关（任务容器）", step_gateway),
                  ("docker_gateway", "Docker 拉镜像经缓存网关", step_docker_gateway)]
    steps += [("openssl", "OpenSSL", step_openssl), ("bundle", "Linux 发行包", step_bundle)]
    if s.remote:
        steps += [("node", "Bench 节点", step_node),
                  ("runs", "正在运行的评测（换用新驱动）", step_runs),
                  ("egress", "容器出网（经工作台）", step_egress),
                  ("workbench_harbor", "工作台 Harbor（注册表评测集）", step_workbench_harbor)]
    steps += [("psycopg", "psycopg（PostgreSQL 存储）", step_psycopg), ("login", "Metask 登录", step_login)]
    return steps


def run_setup(config_path, executor=None, *, dry_run=False, on_change=None, options=None, **kwargs):
    if os.name == "nt":
        raise ValueError("bench setup 目前支持 macOS 和 Linux")
    setup = Setup(config_path, executor, dry_run=dry_run, on_change=on_change, options=options, **kwargs)
    return setup.execute(plan(setup))


def format_progress(progress):
    lines = [f"执行机器 {progress['executor']}（{progress['kind']}）" + ("：仅预演，未做任何修改" if progress["dry_run"] else "")]
    labels = {"ok": "已就绪", "done": "已完成", "planned": "将执行", "manual": "需要你操作", "failed": "失败",
              "skipped": "跳过", "running": "进行中"}
    for step in progress["steps"]:
        lines.append(f"[{labels.get(step['status'], step['status'])}] {step['title']}：{step['detail']}")
        for command in step["commands"]:
            if command["mutates"]:
                lines.append(("    将执行：" if not command["executed"] else "    已执行：") + command["command"])
        if step.get("command"):
            lines.append("    请运行：" + step["command"])
    lines.append("结果：" + {"ready": "执行环境已就绪", "planned": "预演完成", "needs_user": "还有需要你操作的步骤",
                           "failed": "有步骤失败，见上方日志"}.get(progress["status"], progress["status"]))
    return "\n".join(lines)


# ----------------------------------------------------------------- service side

class SetupManager:
    """Background setup runs launched from the page, one at a time. Each
    runs in its own process and records progress in a private file."""

    def __init__(self, config_path):
        self.config_path = Path(config_path)
        self.directory = self.config_path.parent / "setup"
        self.lock = threading.Lock()
        self.process = None

    def mutating(self):
        """Whether a setup that changes the machine (not a dry run) is
        running: a launch waits for it, as it waits for a launch."""
        value = self.latest()
        return isinstance(value, dict) and value.get("status") == "running" and not value.get("dry_run")

    def latest(self):
        files = sorted(self.directory.glob("*.json"), key=lambda p: p.stat().st_mtime) if self.directory.is_dir() else []
        value = data.read_json(files[-1]) if files else None
        alive = self.process is not None and self.process.poll() is None
        if isinstance(value, dict) and value.get("status") == "running" and not alive:
            import time
            # A setup process started by an earlier service, or one that died.
            if self.process is not None or time.time() - files[-1].stat().st_mtime > 1800:
                value = {**value, "status": "interrupted"}
        return value

    def start(self, request, runtime_env, cwd, busy=False):
        if not isinstance(request, dict) or set(request) - {"executor", "dry_run"}:
            raise ValueError("只接受 executor、dry_run")
        dry_run = request.get("dry_run", False)
        if not isinstance(dry_run, bool):
            raise ValueError("dry_run 必须是布尔值")
        cfg = data.read_json(self.config_path) or {}
        executor = executors.find(cfg, request.get("executor"))
        with self.lock:
            if self.process is not None and self.process.poll() is None:
                raise ValueError("一键配置正在进行")
            if busy and not dry_run:
                raise ValueError("有评测正在运行，配置可能重启 Docker；请等评测结束")
            self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
            ident = dt.datetime.now().strftime("%Y%m%d-%H%M%S-") + uuid.uuid4().hex[:6]
            progress = self.directory / (ident + ".json")
            from bench.harbor.bench.runner import atomic_json
            atomic_json(progress, {"schema_version": 1, "id": ident, "executor": executor.name, "kind": executor.kind,
                                   "dry_run": dry_run, "status": "running", "started_at": now(), "steps": []})
            argv = [sys.executable, "-m", "bench.harbor.bench.setup", "--config", str(self.config_path),
                    "--executor", executor.name, "--progress", str(progress)] + (["--dry-run"] if dry_run else [])
            with (self.directory / (ident + ".log")).open("wb") as log:
                self.process = subprocess.Popen(argv, cwd=cwd, env=runtime_env, stdin=subprocess.DEVNULL,
                                                stdout=log, stderr=log, start_new_session=True)
            threading.Thread(target=self.process.wait, daemon=True).start()
            return {"id": ident, "executor": executor.name, "dry_run": dry_run, "status": "running"}


class LoginManager:
    """`metacodes login --provider metask --no-browser --reauth` for the page: the
    device flow prints a verification URL and code, then waits for the user
    to approve it in their own browser. No password reaches the workbench."""

    REAUTH_SINCE = (0, 16, 0)
    LOG_TAIL_LINES = 20

    def __init__(self, config_path):
        self.config_path = Path(config_path)
        self.log_path = self.config_path.parent / "login.log"
        self.lock = threading.Lock()
        self.process = None

    def start(self, runtime_env):
        cfg = data.read_json(self.config_path) or {}
        binary = (cfg.get("metacodes") or {}).get("binary")
        if not binary or not Path(binary).is_file():
            raise ValueError("工作台不知道 metacodes 可执行文件位置，请在终端运行 metacodes login")
        version = (cfg.get("metacodes") or {}).get("version") or ""
        known = version_key(re.split(r"[-+]", version)[0])
        if known and known < self.REAUTH_SINCE:
            raise ValueError(f"工作台使用的 metacodes 是 {version}，页面登录需要 0.16.0 或更高版本："
                             "请把 metacodes 升级到 0.16.0 以上，再用 --metacodes 指向新版本后重新登录")
        state = cfg.get("account_state_dir")
        login = ["login", "--provider", "metask", "--no-browser", "--reauth"]
        argv = [binary] + (["--state-dir", state] if state else []) + login
        with self.lock:
            if self.process is not None and self.process.poll() is None:
                return self.status()
            fd = os.open(str(self.log_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            with os.fdopen(fd, "wb") as log:
                self.process = subprocess.Popen(argv, env=runtime_env, stdin=subprocess.DEVNULL, stdout=log,
                                                stderr=log, start_new_session=True)
            threading.Thread(target=self.process.wait, daemon=True).start()
        return self.status()

    def status(self):
        if self.process is None:
            # The log of a sign-in started by an earlier service instance is
            # stale: its device code expired and its outcome is unknown here.
            return {"running": False, "exit_code": None, "verification_uri": None,
                    "user_code": None, "signed_in": False, "log_tail": None}
        text = data.tail(self.log_path) if self.log_path.exists() else ""
        uri = re.findall(r"^METASK_VERIFICATION_URI=(https?://\S+)$", text, re.M)
        code = re.findall(r"^METASK_USER_CODE=([A-Za-z0-9-]{1,32})$", text, re.M)
        running = self.process is not None and self.process.poll() is None
        exit_code = None if self.process is None or running else self.process.returncode
        failed = exit_code is not None and exit_code != 0
        return {"running": running, "exit_code": exit_code, "verification_uri": uri[-1] if uri else None,
                "user_code": code[-1] if code else None,
                "signed_in": exit_code == 0,
                "log_tail": "\n".join(text.splitlines()[-self.LOG_TAIL_LINES:]) if failed else None}


def main(argv=None):
    try:
        options, rest = getopt.getopt(sys.argv[1:] if argv is None else argv, "",
                                      ["config=", "executor=", "dry-run", "progress=", "json"])
    except getopt.GetoptError as exc:
        print("bench setup: " + str(exc), file=sys.stderr)
        return 2
    options = dict(options)
    if rest or "--config" not in options:
        print("usage: setup.py --config <workbench.json> [--executor NAME] [--dry-run] [--progress FILE] [--json]",
              file=sys.stderr)
        return 2
    config, executor = Path(options["--config"]), options.get("--executor")
    progress_path = Path(options["--progress"]) if "--progress" in options else None
    dry_run, as_json = "--dry-run" in options, "--json" in options
    from bench.harbor.bench.runner import atomic_json

    def save(progress):
        if progress_path:
            atomic_json(progress_path, progress)
    try:
        progress = run_setup(config, executor, dry_run=dry_run, on_change=save)
    except ValueError as exc:
        print("bench setup: " + str(exc), file=sys.stderr)
        if progress_path:
            value = data.read_json(progress_path) or {}
            atomic_json(progress_path, {**value, "status": "failed", "error": str(exc), "finished_at": now()})
        return 1
    print(json.dumps(progress, ensure_ascii=False) if as_json else format_progress(progress))
    return 0 if progress["status"] in ("ready", "planned") else 1


if __name__ == "__main__":
    sys.exit(main())
