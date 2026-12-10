"""`metacodes-bench`, the command installed with the bench package.

The terminal presentation of the Bench runtime: it parses arguments, asks a
local `Workbench` or a running service (`Client`) and prints the answer.
Running trials belongs to `bench.harbor.bench`, the page to `viewer`.

Python 3.9+ suffices to open/read the workbench. Harbor and Docker are needed
only on the machine executing trials. No metacodes checkout is required.
"""
from __future__ import annotations

import argparse
import http.client
import ipaddress
import json
import os
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import uuid
import webbrowser
from pathlib import Path

from bench.harbor import suites
from bench.harbor.bench.client import Client
from bench.harbor.bench.runner import ACTIVE, RunManager, atomic_json, configured_provider_ids, runtime_env, settings
from bench.harbor.bench import executors
from bench.harbor.bench.workbench import open_local
from bench.harbor.store import config as store_config


def read_env(path):
    """Load this install's .env below the existing process environment."""
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return
    for line in lines:
        line = line.strip().removeprefix("export ")
        name, sep, value = line.partition("=")
        if not sep or not name.strip().isidentifier() or not name.strip().isupper():
            continue
        try:
            parts = shlex.split(value, comments=True)
        except ValueError:
            continue
        if len(parts) == 1:
            os.environ.setdefault(name.strip(), parts[0])


def local_client(saved):
    """A client for the service in this machine's receipt. A receipt with a
    `token` belongs to a service from before the login was dropped."""
    return Client(saved["url"], saved.get("listen_url"), legacy_token=saved.get("token") or "")


def same_service(saved, jobs_dir, store):
    return bool(saved.get("url")) and saved.get("jobs_dir") == str(jobs_dir) and saved.get("store") == store.describe()


def receipt_client(saved, config):
    """A client for the receipt's service while that service still serves
    this workbench; None when nothing listens there any more or another
    workbench has taken the port. A service that answers without telling
    whose it is raises: the receipt stays, nothing is stopped or started."""
    if not saved.get("url"):
        return None
    client = local_client(saved)
    try:
        catalog = client.request("api/workbench")
        if catalog.get("service") != "metacodes-bench":
            return None
        owner = catalog.get("config_path")
        if owner is None and client.legacy_token:
            # A service from before the login was dropped names no config,
            # but only the receipt that started it holds its capability.
            return client if catalog.get("can_run") is True else None
        if owner is None:  # a service from before the catalog named its workbench
            owner = client.request("api/store").get("config_path")
    except OSError as exc:
        if isinstance(getattr(exc, "reason", exc), ConnectionRefusedError):
            return None
        raise ValueError(unconfirmed(saved, exc)) from None
    except (ValueError, AttributeError) as exc:
        raise ValueError(unconfirmed(saved, exc)) from None
    return client if owner == str(Path(config).resolve()) else None


def unconfirmed(saved, error):
    return ("无法确认 " + saved["url"] + " 上的工作台是否属于本状态目录（" + str(error) + "），"
            "已保留回执，没有停止或启动服务；请稍后重试")


def named_host(url):
    host = urllib.parse.urlsplit(url).hostname or ""
    try:
        ipaddress.ip_address(host)
        return False
    except ValueError:
        return host != "localhost"


def running_service(root, config, jobs_dir, store):
    """The service this install started for `jobs_dir` and `store`, if it still serves this workbench."""
    # Check the directory and build the client from the same record: another
    # startup may publish a different directory's service between two reads.
    saved = settings(root / "service.json")
    return receipt_client(saved, config) if same_service(saved, jobs_dir, store) else None


def previous_entry(saved):
    """The bind, port and public URL the receipt's service listens on. The
    bind is None when the receipt cannot tell 127.0.0.1 from 0.0.0.0."""
    listen_url = saved.get("listen_url") or saved["url"]
    listen = urllib.parse.urlsplit(listen_url)
    bind = saved.get("bind") or (None if listen.hostname == "127.0.0.1" else listen.hostname)
    # A service started with only `--bind <host name>` gave that name as
    # its page; the replacement keeps it as the public URL.
    public_url = saved["url"] if saved["url"] != listen_url or named_host(saved["url"]) else None
    return bind, listen.port, public_url


def service_entry(args, saved):
    if not saved:
        return args.bind or "127.0.0.1", args.port or 0, args.public_url
    bind, port, public_url = previous_entry(saved)
    bind = args.bind or bind
    if bind is None:
        raise ValueError("正在运行的工作台 " + saved["url"] + " 由旧版启动，无法确定它监听 127.0.0.1 还是 0.0.0.0，"
                         "因此没有替换它。请按原来的启动参数重新运行，例如 metacodes-bench --bind 0.0.0.0")
    return (bind, port if args.port is None else args.port,
            public_url if args.public_url is None else args.public_url)


def stop_service(client):
    """Stop a service and wait (briefly) until it no longer answers."""
    try:
        client.request("api/stop", {})
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            client.request("api/workbench")
            time.sleep(0.1)
    except (OSError, ValueError, http.client.HTTPException):
        pass


def ensure_service(args, root, config, jobs_dir, store):
    ready = root / "service.json"
    saved = settings(ready)
    temporary = root / "tmp"
    client = receipt_client(saved, config) if saved.get("jobs_dir") == str(jobs_dir) else None
    reusable = same_service(saved, jobs_dir, store) and saved.get("tmpdir") == str(temporary)
    runtime = executors.local_runtime(root / "runtime")
    same_build = args.action != "open" or saved.get("runtime") == str(runtime)
    if client and reusable and same_build and not client.legacy_token:
        return client
    # A running service whose store changed (or that predates it), that
    # still requires its login link, or that `metacodes-bench` of another
    # build finds, is replaced on the same entry. Its workers keep running;
    # the new service picks them up.
    bind, port, public_url = service_entry(args, saved if client else {})
    if client:
        if client.legacy_token:
            print("bench: 停止需要授权链接的旧版工作台，改用免登录版本", file=sys.stderr)
        stop_service(client)
    # The CLI reserves a separate ready file per startup. A crashed or slow
    # old process cannot publish into the current startup's handshake.
    handshake = root / ("ready-" + uuid.uuid4().hex + ".json")
    command = [sys.executable, "-m", "bench.harbor.viewer.server", "--jobs-dir", str(jobs_dir),
               "--config", str(config), "--bind", bind, "--port", str(port),
               "--ready-file", str(handshake)]
    if public_url:
        command += ["--public-url", public_url]
    temporary.mkdir(mode=0o700, exist_ok=True)
    env = {**runtime_env(), "TMPDIR": str(temporary), "PYTHONPATH": str(runtime)}
    with (root / "service.log").open("ab") as log:
        process = subprocess.Popen(command, env=env, cwd=str(runtime),
                                   stdin=subprocess.DEVNULL, stdout=log, stderr=log, start_new_session=True)
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        value = settings(handshake)
        if value.get("url"):
            # Do not return a URL until its HTTP service answers.
            client = Client(value["url"], value.get("listen_url"))
            try:
                client.request("api/workbench")
                atomic_json(ready, {**value, "tmpdir": str(temporary), "runtime": str(runtime)})
                ready.chmod(0o600)
                handshake.unlink(missing_ok=True)
                threading.Thread(target=process.wait, daemon=True).start()
                return client
            except (OSError, ValueError):
                pass
        if process.poll() is not None:
            raise ValueError("工作台启动失败，请查看 " + str(root / "service.log"))
        time.sleep(0.1)
    process.terminate()
    raise ValueError("工作台未在 15 秒内就绪，请查看 " + str(root / "service.log"))


def print_suites(value):
    by_category = {}
    for suite in value.get("suites", []):
        by_category.setdefault(suite["category"], []).append(suite)
    last_scope = None
    for category in value.get("categories", []):
        rows = by_category.get(category["id"], [])
        if not rows:
            continue
        scope_name = category.get("scope_name")
        if scope_name and scope_name != last_scope:
            if last_scope is not None:
                print()
            print(f"[{scope_name}]")
            last_scope = scope_name
        print(category["name"] + "：")
        for suite in rows:
            count = "?" if suite.get("task_count") is None else str(suite["task_count"])
            state = "可运行" if suite["ready"] else "待配置"
            tags = [t for t in (suite.get("role"), "Utility+ASR" if "asr" in (suite.get("metrics") or ()) else None) if t]
            suffix = f" [{' · '.join(tags)}]" if tags else ""
            print(f"  {suite['id']:<26} {suite['name']}（{count} 题，{state}）{suffix}")
            shown = set(value.get("global_reasons", value.get("reasons", [])) + value.get("harbor_reasons", []))
            for executor in value.get("executors", []):
                shown.update(executor["reasons"])
            for reason in suite.get("suite_reasons", suite["reasons"]):
                if reason not in shown:
                    shown.add(reason)
                    print("      " + reason)
            for name, combo in (suite.get("executors") or {}).items():
                for reason in combo["reasons"]:
                    if reason not in shown:
                        print(f"      [{name}] " + reason)


def prepare_suite(args, root, config, cfg):
    from bench.harbor.bench import datasets
    return datasets.prepare_suite(args.suite, root, config_path=config, cfg=cfg)


def pull_images(args, root, cfg):
    from bench.harbor.bench import images
    value = images.prepull(cfg, root, args.suite, args.task, args.executor, check_only=args.dry_run,
                           log=lambda text: print(text, file=sys.stderr, flush=True))
    if args.json:
        print(json.dumps(value, ensure_ascii=False))
    else:
        labels = {"present": "已就绪", "pulled": "已拉取", "built": "已构建", "missing": "未准备", "failed": "失败"}
        for row in value["images"]:
            action = "拉取" if row["kind"] == "pull" else "构建"
            print(f"  {labels[row['status']]}  {action} {row['image']}（{len(row['tasks'])} 道任务）"
                  + (f"：{row['error']}" if row.get("error") else ""))
        summary = "，".join(f"{labels[k]} {n}" for k, n in value["counts"].items())
        print(f"{value['suite']} @ {value['executor']}：{len(value['images'])} 个镜像" + (f"（{summary}）" if summary else "")
              + f"，任务就绪 {value['tasks']['ready']}/{value['tasks']['total']}")
    return 1 if value["counts"].get("failed") else 0


def monitor_command(args, root, cfg, jobs_dir, client):
    from urllib.parse import quote
    from bench.harbor.bench import monitor
    if client:
        value = client.request("api/monitor" + ("?executor=" + quote(args.executor) if args.executor else ""))
    else:
        value = monitor.snapshot(cfg, args.executor, jobs_dir, state_root=root)
    print(json.dumps(value, ensure_ascii=False) if args.json else monitor.render(value))
    return 1 if value.get("error") else 0


PROVIDER_COMMANDS = ["add", "list", "remove", "probe"]


def read_key(args):
    """The API key from `--key-env` or stdin; never from argv (visible in
    the process list)."""
    if args.key_env:
        key = os.environ.get(args.key_env)
        if not key:
            raise ValueError("环境变量 " + args.key_env + " 为空")
        return key
    if sys.stdin.isatty():
        import getpass
        return getpass.getpass("API Key（输入不显示" + ("，留空沿用已保存的" if args.replace else "") + "）：")
    return sys.stdin.readline().strip()


def probe_line(result):
    if result.get("results"):
        return "\n".join(part["protocol"] + " " + probe_line({"provider": result["provider"], **part})
                         for part in result["results"])
    head = ("探测通过" if result["ok"] else "探测失败") + f"：{result['provider']}/{result['model']}（{result['latency_ms']} ms）"
    detail = "发送 " + result["expected"] + "，回复 " + repr(result["reply"]) if "reply" in result else ""
    return "\n".join(x for x in (head, "  " + detail if detail else "", "  " + result["error"] if result.get("error") else "") if x)


def provider_command(args, root):
    from bench.harbor.bench.providers import Providers
    providers = Providers(root)
    if args.db_command == "list":
        value = providers.listing()
        if not args.json:
            for entry in value["providers"]:
                print(f"{entry['id']}  {entry['name']}  {entry['base_url']}  {','.join(entry['protocols'])}  Key {entry['key_hint']}")
                for model in entry["models"]:
                    probe = model["probe"]
                    state = "未探测" if not probe else ("探测通过" if probe["ok"] else "探测失败") + " " + probe["at"]
                    print(f"  {model['id']}  {state}")
            if not value["providers"]:
                print("还没有导入 Provider：metacodes-bench provider add --id <标识> --base-url <地址> --key-env <变量名>")
    elif not args.id:
        raise ValueError("bench provider " + args.db_command + " 需要 --id")
    elif args.db_command == "remove":
        value = providers.remove(args.id)
        if not args.json:
            print("已删除 Provider " + args.id)
    elif args.db_command == "probe":
        model = args.model.split("/", 1)[1] if args.model and args.model.startswith(args.id + "/") else args.model
        value = providers.probe(args.id, model)
        if not args.json:
            print(probe_line(value))
        if args.json:
            print(json.dumps(value, ensure_ascii=False))
        return 0 if value["ok"] else 1
    else:
        request = {"id": args.id, "base_url": args.base_url, "models": args.provider_model}
        if args.protocol:
            request["protocols"] = args.protocol
        for field, value in (("name", args.name), ("auth", args.auth_header)):
            if value:
                request[field] = value
        if args.replace:
            request["replace"] = True
        key = read_key(args)  # empty with --replace keeps the saved key
        if key:
            request["api_key"] = key
        value = providers.add(request, reserved=configured_provider_ids(settings(root / "workbench.json")))
        if not args.json:
            print(f"已导入 Provider {value['id']}：{len(value['models'])} 个模型")
            for model in value["models"]:
                print("  " + model["id"])
        if args.probe and value["models"]:
            value["probe"] = providers.probe(value["id"], value["models"][0]["name"])
            if not args.json:
                print(probe_line(value["probe"]))
    if args.json:
        print(json.dumps(value, ensure_ascii=False))
    return 0


def render_stop(_value):
    print("Bench 工作台已停止；评测 worker 继续运行。")


def render_info(value, url):
    print("Bench 工作台：" + (url or "运行 metacodes-bench 启动"))
    print("执行环境：" + ("已就绪" if value.get("ready") else "待配置"))
    for reason in value.get("global_reasons", value.get("reasons", [])) + value.get("harbor_reasons", []):
        print("  " + reason)
    for executor in value.get("executors", []):
        print("执行机器：" + executor["label"] + ("（默认）" if executor.get("default") else "") + "：" +
              ("已就绪" if executor["ready"] else "待配置"))
        for reason in executor["reasons"]:
            print("    " + reason)
    for model in value.get("models", []):
        print("模型：" + model["id"])
    print_suites(value)


def render_list(value):
    for job in value["jobs"]:
        summary = job["summary"]
        print(f"{job['name']}  {job.get('model') or ''}  通过 {summary['counts']['pass']}/{summary['valid']}  无效 {summary['counts']['invalid']}")
    if not value["jobs"]:
        print("暂无评测，运行 metacodes-bench 打开工作台。")


def render_run(record):
    print("评测 " + record["name"] + "：" + record["status"])
    print("Bench 工作台：" + record["url"])


def render_open(value):
    print("Bench 工作台：" + value["url"])


def show(value, as_json, render, *extra):
    if as_json:
        print(json.dumps(value, ensure_ascii=False))
    else:
        render(value, *extra)


def build_command(args, root, cfg):
    from bench.harbor.bench import builds, executors
    executor = executors.find(cfg, args.executor)
    stop = threading.Event()
    previous = signal.signal(signal.SIGINT, lambda *_: stop.set())
    try:
        unit, info = builds.build_on(executor, args.ref, root, cfg.get("source_repo"), cancelled=stop.is_set)
    finally:
        signal.signal(signal.SIGINT, previous)
    value = {"bundle": unit.name, "path": str(unit), "ref": info["ref"], "commit": info["commit"],
             "version": info["version"]}
    print(json.dumps(value, ensure_ascii=False) if args.json else
          f"{value['bundle']}：{args.ref} @ {value['commit'][:12]}（{value['version']}），已可在批次中选择")
    return 0


def default_state_dir():
    configured = os.environ.get("METACODES_HOME")
    return Path(configured) if configured else Path.home() / ".metacodes"


def metacodes_identity(binary):
    try:
        done = subprocess.run([binary, "--version", "--json"], stdin=subprocess.DEVNULL, capture_output=True,
                              text=True, timeout=30)
        version = json.loads(done.stdout).get("version") if done.returncode == 0 else None
    except (OSError, subprocess.SubprocessError, ValueError, AttributeError):
        version = None
    return {"binary": str(Path(binary).resolve()), "version": version if isinstance(version, str) else ""}


def node_command(argv):
    common = argparse.ArgumentParser(add_help=False)
    common.add_argument("--state-dir", type=Path, default=None)
    known, rest = common.parse_known_args(argv)
    if rest[:1] != ["node"]:
        return None
    from bench import VERSION
    from bench.harbor.bench import node
    return node.main(rest[1:], (known.state_dir or default_state_dir()).expanduser().resolve(), VERSION)


EXPLAIN_TIMEOUT_S = 900
EXPLAIN_DENIED_TOOLS = (
    "Bash,BashOutput,KillShell,Monitor,Write,Edit,ApplyPatch,NotebookEdit,ExecuteCode,WebFetch,WebSearch,"
    "KgRemember,CronCreate,PushNotification,EnterWorktree,TaskCreate,TaskUpdate,Agent,Task,TaskBatch"
)


def explain_trace(binary, model, prompt):
    command = [binary, "-", "--json", "--permission", "dontAsk", "--disallowedTools", EXPLAIN_DENIED_TOOLS]
    command += ["--model", model] if model else []
    with tempfile.TemporaryDirectory(prefix="metacodes-bench-explain-") as workdir:
        try:
            done = subprocess.run(command, input=prompt, capture_output=True, text=True, encoding="utf-8",
                                  errors="replace", cwd=workdir, timeout=EXPLAIN_TIMEOUT_S)
        except subprocess.TimeoutExpired as exc:
            raise ValueError(f"metacodes 分析超过 {EXPLAIN_TIMEOUT_S} 秒") from exc
    results = []
    for line in done.stdout.splitlines():
        try:
            event = json.loads(line)
        except ValueError:
            continue
        if isinstance(event, dict) and event.get("type") == "result":
            results.append(event)
    text = results[-1].get("text") if results else None
    if done.returncode != 0 or not isinstance(text, str) or not text.strip():
        raise ValueError(f"metacodes 分析失败（退出码 {done.returncode}）：{done.stderr.strip()[-500:]}")
    return text.strip()


def trace_command(args, client, store, jobs_dir, binary=None):
    from bench.harbor.bench import trace_cards
    if client:
        def job_view(name):
            return client.request("api/job?name=" + urllib.parse.quote(name))

        def trial_view(job, trial):
            return client.request("api/trial?job=" + urllib.parse.quote(job) + "&trial=" + urllib.parse.quote(trial))

        value = trace_cards.collect(job_view, trial_view, args.job, args.task, args.trial)
    else:
        local = open_local(store, jobs_dir)
        try:
            value = trace_cards.collect(local.job, local.trial, args.job, args.task, args.trial)
        finally:
            local.close()
    if args.explain is not None:
        value["explanation"] = explain_trace(binary, args.explain, trace_cards.explain_prompt(value["cards"]))
        print(json.dumps(value, ensure_ascii=False) if args.json else value["explanation"])
        return 0
    print(json.dumps(value, ensure_ascii=False) if args.json else trace_cards.render(value), end="" if not args.json else "\n")
    return 0


def entry():
    return main()


def main(argv=None):
    code = node_command(sys.argv[1:] if argv is None else argv)
    if code is not None:
        return code
    parser = argparse.ArgumentParser(prog="metacodes-bench", description="查看评测、打开工作台，在页面选择任务和模型运行 Bench。")
    parser.add_argument("action", nargs="?", default="open",
                        choices=["open", "info", "list", "run", "stop", "prepare", "pull", "setup", "db", "sync", "provider",
                                 "build", "monitor", "share", "trace", "score-primary", "import-primary"])
    parser.add_argument("db_command", nargs="?", choices=["status", "import", "migrate"] + PROVIDER_COMMANDS,
                        help="bench db 的子命令（status、import、migrate）或 bench provider 的子命令（add、list、remove、probe）")
    parser.add_argument("--state-dir", type=Path, help="metacodes 状态目录（默认 $METACODES_HOME，否则 ~/.metacodes）；工作台数据在其下的 bench/")
    parser.add_argument("--metacodes", help="本机的 metacodes 可执行文件，用于页面登录和选择对应版本的 Linux 发行包；记入 workbench.json，之后不必再传")
    parser.add_argument("--url", default=os.environ.get("METACODES_BENCH_URL"), help="连接已有工作台（例如 devbox）")
    parser.add_argument("--jobs-dir", type=Path)
    parser.add_argument("--results", type=Path, help="score-primary 或 import-primary：同一智能体变体的逐次判分 JSON")
    parser.add_argument("--bundle", type=Path, help="用于评测的 Linux 发行包目录")
    parser.add_argument("--provider-config", type=Path, help="第三方 provider 的 config.json")
    parser.add_argument("--auth", choices=["metask", "provider"], help="默认使用当前 Metask 登录；provider 使用独立网关")
    parser.add_argument("--account-state-dir", type=Path, help="已登录 metacodes 的状态目录（默认当前安装）")
    parser.add_argument("--model", help="provider/model")
    parser.add_argument("--key-env", help="API Key 的环境变量名；不传 Key 本身")
    parser.add_argument("--peer-env", type=Path, help="share：为这一台 SSH 节点生成的私有模型代理凭据文件")
    parser.add_argument("--harbor", help="Harbor 可执行文件")
    parser.add_argument("--bind", help="监听地址（默认 127.0.0.1；替换运行中的工作台时沿用它的）")
    parser.add_argument("--port", type=int, help="服务端口（默认自动选择；替换运行中的工作台时沿用它的）")
    parser.add_argument("--public-url", help="输出的工作台地址（用于 devbox 网络访问）")
    parser.add_argument("--no-open", action="store_true", help="仅输出链接，不打开浏览器")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--suite", help="评测集 id（bench info 列出；默认 " + suites.DEFAULT_SUITE + "）")
    parser.add_argument("--task", action="append", default=[], help="运行的任务名，可重复；省略时运行该评测集的推荐样例；trace：只看这些任务")
    parser.add_argument("--job", action="append", default=[], help="trace：作业名，可重复")
    parser.add_argument("--trial", action="append", default=[], help="trace：只看这些 trial，可重复")
    parser.add_argument("--explain", nargs="?", const="", metavar="MODEL",
                        help="trace：把卡片交给本机 metacodes 分析（不调用工具），可指定模型")
    parser.add_argument("--dataset", action="append", default=[], metavar="SUITE=DIR",
                        help="已生成的本地 Harbor 数据集目录（harbor-local 评测集）")
    parser.add_argument("--attempts", type=int, default=1)
    parser.add_argument("--concurrency", type=int, default=1)
    parser.add_argument("--features", help="run：高级功能，逗号分隔；空字符串表示不开；省略时开启页面默认勾选的门控")
    parser.add_argument("--wait", action="store_true", help="等待评测结束后返回结果和工作台链接")
    parser.add_argument("--store-sqlite", help="评测数据库使用该 SQLite 文件")
    parser.add_argument("--store-postgres", metavar="DSN", help="评测数据库使用 PostgreSQL（DSN 不含密码）")
    parser.add_argument("--store-password-env", metavar="NAME", help="PostgreSQL 密码所在的环境变量名")
    parser.add_argument("--to", metavar="TARGET", help="bench db migrate 的目标：SQLite 路径或 postgresql:// DSN")
    parser.add_argument("--password-env", metavar="NAME", help="迁移目标 PostgreSQL 密码所在的环境变量名")
    parser.add_argument("--switch", action="store_true", help="迁移校验后切换工作台到目标数据库")
    parser.add_argument("--verify", action="store_true", help="bench db import 按内容重新校验每个文件")
    parser.add_argument("--executor", help="执行机器名称（workbench.json 的 executors）")
    parser.add_argument("--run", metavar="NAME", help="sync：把这次 SSH 执行机器运行的结果同步回本机")
    parser.add_argument("--dry-run", action="store_true", help="setup：只检查并列出将执行的命令；pull：只检查哪些镜像还没拉取或构建")
    parser.add_argument("--bundle-version", help="setup：下载这个发行版本的 Linux 包（agentcore-vX.Y.Z 或 X.Y.Z）")
    parser.add_argument("--ref", help="build：在执行机器（--executor，默认是默认执行机器）的 Docker 中编译这个 git 版本"
                                      "（提交、分支或 tag）的 Linux 包，供批次选择")
    parser.add_argument("--source", type=Path, help="setup：开发版从这个源码目录交叉编译 Linux 包")
    parser.add_argument("--id", help="provider：Provider 标识（小写字母、数字、-、_），模型以 <标识>/<模型> 出现")
    parser.add_argument("--name", help="provider add：显示名称")
    parser.add_argument("--base-url", help="provider add：http(s)://主机 或 http(s)://主机/v1")
    parser.add_argument("--protocol", action="append", choices=["openai_chat", "openai_responses", "anthropic_messages"],
                        help="provider add：支持的接口协议，可重复；首个为默认协议（默认 openai_chat）")
    parser.add_argument("--auth-header", choices=["bearer", "x-api-key"],
                        help="provider add：Key 放在哪个请求头（默认 Anthropic 用 x-api-key，其余 bearer）")
    parser.add_argument("--provider-model", action="append", default=[], metavar="MODEL",
                        help="provider add：模型名，可重复；省略时读取该地址的 /models")
    parser.add_argument("--replace", action="store_true", help="provider add：覆盖同名 Provider（不填 Key 时沿用已保存的）")
    parser.add_argument("--probe", action="store_true", help="provider add：导入后立即探测第一个模型")
    args = parser.parse_args(argv)
    if args.action == "db" and args.db_command not in ("status", "import", "migrate"):
        parser.error("bench db 需要子命令 status、import 或 migrate")
    if args.action == "provider" and args.db_command not in PROVIDER_COMMANDS:
        parser.error("bench provider 需要子命令 add、list、remove 或 probe")
    if args.action not in ("db", "provider") and args.db_command is not None:
        parser.error("多余的参数 " + args.db_command)
    if args.store_sqlite and args.store_postgres:
        parser.error("--store-sqlite 与 --store-postgres 只能选一个")
    if args.store_password_env and not args.store_postgres:
        parser.error("--store-password-env 需要 --store-postgres")
    if (args.action in ("score-primary", "import-primary")) != (args.results is not None):
        parser.error("score-primary 或 import-primary 与 --results FILE 需一起使用")
    try:
        if args.action == "score-primary":
            from bench.harbor.bench.primary_scores import read_report
            print(json.dumps(read_report(args.results), ensure_ascii=False, indent=2))
            return 0
        state = (args.state_dir or default_state_dir()).expanduser().resolve()
        read_env(state / ".env")
        root = state / "bench"
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        if os.name != "nt":
            root.chmod(0o700)
        if args.action == "import-primary":
            from bench.harbor.bench import primary_scores
            if args.url:
                raise ValueError("请在工作台所在机器导入本地成绩，并清除 --url 或 METACODES_BENCH_URL")
            if os.environ.get("METACODES_BENCH_PRIMARY_RESULTS"):
                raise ValueError("工作台使用 METACODES_BENCH_PRIMARY_RESULTS 指定的文件，请直接更新该文件或取消配置")
            result = primary_scores.read_report(args.results)
            target = root / primary_scores.RESULTS_DIR / primary_scores.result_filename(result["variant"])
            atomic_json(target, result)
            print(json.dumps(result, ensure_ascii=False, indent=2))
            return 0
        config = root / "workbench.json"
        cfg = settings(config)
        if args.action == "share":
            from bench.harbor.bench.share import share
            return share(cfg, args.executor, args.peer_env, args.port, args.account_state_dir or
                         cfg.get("account_state_dir") or state)
        if args.store_sqlite:
            store_config.check_sqlite_path(args.store_sqlite)  # before a path collapses `://`
            cfg["store"] = store_config.SqliteConfig(Path(args.store_sqlite).expanduser().resolve()).to_json()
        elif args.store_postgres:
            cfg["store"] = store_config.PostgresConfig(args.store_postgres, args.store_password_env).to_json()
        store = store_config.for_workbench(cfg, config)
        if args.action == "db":
            from bench.harbor.store import commands
            if args.store_sqlite or args.store_postgres:
                atomic_json(config, cfg)
            jobs_dirs = [args.jobs_dir.expanduser().resolve()] if args.jobs_dir else [
                Path(cfg.get("jobs_dir") or root / "jobs").resolve()]
            return commands.run(args.db_command, active=store, jobs_dirs=jobs_dirs, target=args.to,
                                password_env=args.password_env, switch=args.switch, verify=args.verify,
                                as_json=args.json, config_path=config, settings=cfg, save=atomic_json)
        if args.action == "provider":
            # Local to this machine's workbench state, like setup; a running
            # service sees the change on its next catalog read.
            return provider_command(args, root)
        previous_bundle = Path(cfg["bundle"]).expanduser().resolve() if cfg.get("bundle") else None
        for name in ("bundle", "provider_config", "jobs_dir", "account_state_dir"):
            value = getattr(args, name)
            if value is not None:
                cfg[name] = str(value.expanduser().resolve())
        if args.bundle is not None and Path(cfg["bundle"]) != previous_bundle:
            cfg.pop("bundle_source", None)
        for name in ("model", "key_env", "harbor"):
            value = getattr(args, name)
            if value is not None:
                cfg[name] = value
        cfg.setdefault("account_state_dir", str(state))
        for item in args.dataset:
            suite_id, sep, directory = item.partition("=")
            if not sep or not directory or suites.get(suite_id).runner != suites.HARBOR_LOCAL:
                parser.error("--dataset 需要 SUITE=DIR，SUITE 为 harbor-local 评测集")
            cfg.setdefault("datasets", {})[suite_id] = str(Path(directory).expanduser().resolve())
        if args.metacodes:
            cfg["metacodes"] = metacodes_identity(args.metacodes)
        if args.auth:
            cfg["auth_mode"] = args.auth
        elif args.provider_config:
            cfg["auth_mode"] = "provider"
        jobs_dir = Path(cfg.get("jobs_dir") or root / "jobs").resolve()
        cfg["jobs_dir"] = str(jobs_dir)
        atomic_json(config, cfg)
        client = Client(args.url) if args.url else None
        if args.action == "build":
            if args.url or args.ref is None:
                parser.error("bench build 需要 --ref，并在工作台机器上运行")
            return build_command(args, root, cfg)
        if args.action == "prepare":
            if args.url or not args.suite:
                parser.error("bench prepare 需要 --suite，并在执行机器本地运行")
            value = prepare_suite(args, root, config, cfg)
            print(json.dumps(value, ensure_ascii=False) if args.json else
                  f"{value['suite']}：{value['task_count']} 道任务 → {value['dataset']}")
            return 0
        if args.action == "pull":
            if args.url or not args.suite:
                parser.error("bench pull 需要 --suite，并在工作台机器上运行")
            return pull_images(args, root, cfg)
        if args.action == "monitor":
            return monitor_command(args, root, cfg, jobs_dir, client)
        if args.action == "sync":
            if not args.run:
                parser.error("bench sync 需要 --run NAME")
            from bench.harbor.bench import executors
            value = executors.sync_run(jobs_dir, args.run, store_config=store, log=lambda text: print(text, file=sys.stderr, flush=True))
            target = "历史作业镜像" if "local_dir" in value else "作业汇总"
            message = "历史作业已保存在本机数据库" if value.get("archived") else f"已从 {value['executor']} 同步{target}"
            print(json.dumps(value, ensure_ascii=False) if args.json else f"{value['name']}：{message}")
            return 0
        if args.action == "stop":
            client = client or receipt_client(settings(root / "service.json"), config)
            value = client.request("api/stop", {}) if client else {"stopped": True, "message": "工作台未启动"}
            show(value, args.json, render_stop)
            return 0
        if args.action == "setup":
            from bench.harbor.bench import setup

            def report(progress, seen=set()):
                if args.json:
                    return
                for step in progress["steps"]:
                    key = (step["id"], step["status"])
                    if step["status"] != "running" and key not in seen:
                        seen.add(key)
                        print(f"  {step['title']}: {step['status']} {step['detail']}", file=sys.stderr, flush=True)
            options = {"bundle_version": args.bundle_version,
                       "source": str(args.source.expanduser().resolve()) if args.source else None}
            progress = setup.run_setup(config, args.executor, dry_run=args.dry_run, on_change=report, options=options)
            print(json.dumps(progress, ensure_ascii=False) if args.json else setup.format_progress(progress))
            return 0 if progress["status"] in ("ready", "planned") else 1
        if args.action == "trace":
            if not args.job:
                parser.error("bench trace 需要 --job，可重复")
            if args.explain is not None and not (args.task or args.trial):
                parser.error("bench trace --explain 需要 --task 或 --trial")
            binary = args.metacodes or (cfg.get("metacodes") or {}).get("binary") or shutil.which("metacodes")
            if args.explain is not None and not binary:
                parser.error("bench trace --explain 需要本机的 metacodes（--metacodes 或 PATH）")
            return trace_command(args, client or running_service(root, config, jobs_dir, store), store, jobs_dir, binary)
        if args.action in ("info", "list"):
            client = client or running_service(root, config, jobs_dir, store)
            if args.action == "info":
                value = client.request("api/workbench") if client else RunManager(jobs_dir, config).catalog()
                show(value, args.json, render_info, client.url if client else None)
            elif client:
                show(client.request("api/jobs"), args.json, render_list)
            else:
                # Without a service, the runtime answers from this machine's store.
                local = open_local(store, jobs_dir)
                try:
                    show({"jobs": local.overview()}, args.json, render_list)
                finally:
                    local.close()
            return 0
        client = client or ensure_service(args, root, config, jobs_dir, store)
        if args.action == "run":
            workbench = client.request("api/workbench")
            suite_id = args.suite or workbench.get("default_suite") or suites.DEFAULT_SUITE
            tasks = args.task
            if not tasks:
                tasks = client.request("api/suite?id=" + urllib.parse.quote(suite_id)).get("default_tasks")
                if not tasks:
                    parser.error("bench run 需要 --task（该评测集没有推荐样例），可重复选择几道题")
            model = args.model or workbench.get("default_model")
            payload = {"model": model, "tasks": tasks, "attempts": args.attempts, "concurrency": args.concurrency}
            if args.suite:
                payload["suite"] = args.suite
            if args.executor:
                payload["executor"] = args.executor
            if args.features is not None:
                payload["features"] = [name.strip() for name in args.features.split(",") if name.strip()]
            record = client.request("api/runs", payload)
            if args.wait:
                while record["status"] in ACTIVE:
                    time.sleep(1)
                    record = client.request("api/run?name=" + record["name"])
            show({**record, "url": client.url + "#/run/" + record["name"]}, args.json, render_run)
            return 1 if record["status"] in ("failed", "interrupted", "cancelled") else 0
        show({"url": client.open_url(), "service": "metacodes-bench"}, args.json, render_open)
        if not args.no_open and not args.json:
            webbrowser.open(client.open_url())
        return 0
    except (ValueError, OSError) as exc:
        print("bench: " + str(exc), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
