from __future__ import annotations

import io
import json
import socket
import struct
import threading
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from bench.harbor import command, gateway
from bench.harbor.bench import executors, monitor, monitor_probe, setup, task_files
from bench.harbor.bench.executors import SshExecutor
from bench.harbor.profiling import GATEWAY_CA, TRUST_BUNDLE
from scripts.eval.tests.posix_only import requires_posix_exec

CA = "-----BEGIN CERTIFICATE-----\nZ2F0ZXdheQ==\n-----END CERTIFICATE-----\n"
ROUTE = {"ca": CA, "bundle": "-----BEGIN CERTIFICATE-----\ncm9vdA==\n-----END CERTIFICATE-----\n" + CA,
         "host": "10.231.0.1", "address": "10.231.0.2"}


class GatewayScriptTest(unittest.TestCase):
    def test_signed_cdn_urls_share_one_cache_key_and_other_urls_keep_their_own(self):
        first = "https://release-assets.githubusercontent.com/github-production-release-asset/1/abc?sig=1&se=2"
        second = "https://release-assets.githubusercontent.com/github-production-release-asset/1/abc?sig=9&se=8"
        self.assertEqual(gateway.store_id(first), gateway.store_id(second))
        self.assertTrue(gateway.store_id(first).endswith("/abc.metacodes-store-id"))
        self.assertEqual(gateway.store_id("https://cas-bridge.xethub.hf.co/xet-bridge-us/r/9f?X-Amz-Signature=x"),
                         "https://cas-bridge.xethub.hf.co/xet-bridge-us/r/9f.metacodes-store-id")
        self.assertIsNone(gateway.store_id("https://files.pythonhosted.org/packages/a/b.whl?x=1"))
        self.assertIsNone(gateway.store_id("https://release-assets.githubusercontent.com/a/b"))
        out = io.StringIO()
        gateway.serve_store_id([first + " -\n", "https://pypi.org/simple/pip/\n", "\n"], out)
        self.assertEqual(out.getvalue().splitlines(),
                         ["OK store-id=" + gateway.store_id(first), "ERR", "ERR"])

    def test_access_log_lines_count_per_domain_and_survive_a_restart(self):
        with tempfile.TemporaryDirectory() as tmp:
            stats = gateway.Stats(Path(tmp) / gateway.STATS_FILE)
            for line in ("1.0 GET files.pythonhosted.org TCP_MISS/200 200 1000",
                         "1.1 GET files.pythonhosted.org TCP_HIT/200 200 1000",
                         "1.2 GET files.pythonhosted.org TCP_MEM_HIT/200 200 10",
                         "1.3 GET deb.debian.org TCP_REFRESH_UNMODIFIED/200 200 70",
                         "1.4 CONNECT files.pythonhosted.org NONE_NONE/200 200 0",
                         "1.5 CONNECT example.com TCP_TUNNEL/200 200 5000",
                         "1.6 GET Pypi.org TCP_DENIED/403 403 3",
                         "garbage"):
                stats.record(line)
            stats.save()
            again = gateway.Stats(Path(tmp) / gateway.STATS_FILE).snapshot()["domains"]
        self.assertEqual(again["files.pythonhosted.org"], {"requests": 3, "hits": 2, "misses": 1, "tunnels": 0,
                                                           "errors": 0, "bytes_cached": 1010, "bytes_fetched": 1000})
        self.assertEqual((again["deb.debian.org"]["hits"], again["example.com"]["tunnels"], again["pypi.org"]["errors"]),
                         (1, 1, 1))

    def test_squid_decrypts_only_the_cached_domains_and_routes_signed_hosts_through_store_id(self):
        domains = gateway.unique_domains(["Mirrors.Example.com", "cdn-lfs.hf.co", "pypi.org"])
        self.assertIn("mirrors.example.com", domains)
        self.assertEqual(domains.count("pypi.org"), 1)
        self.assertNotIn("cdn-lfs.hf.co", domains)
        with self.assertRaises(SystemExit):
            gateway.unique_domains(["bad domain"])
        conf = gateway.squid_conf(Path("/state"), Path("/conf"), 1024, 3128, 3130)
        for line in ("ssl_bump bump cached", "http_port 80 accel vhost allow-direct", "ssl_bump splice all", 'acl cached ssl::server_name "/conf/cached-domains"',
                     "cache_dir aufs /state/cache 1024 16 256", "store_id_access allow signed",
                     "access_log tcp://127.0.0.1:3130 logformat=metacodes on-error=drop buffer-size=64KB",
                     "http_access deny all"):
            self.assertIn(line, conf.splitlines())


def client_hello(name: str) -> bytes:
    server_name = name.encode()
    sni = struct.pack("!HBH", len(server_name) + 3, 0, len(server_name)) + server_name
    extensions = struct.pack("!HH", 0x000b, 2) + b"\x01\x00" + struct.pack("!HH", 0, len(sni)) + sni
    body = (b"\x03\x03" + b"\x00" * 32 + b"\x00" + struct.pack("!H", 2) + b"\x13\x01" + b"\x01\x00"
            + struct.pack("!H", len(extensions)) + extensions)
    handshake = b"\x01" + struct.pack("!I", len(body))[1:] + body
    return b"\x16\x03\x01" + struct.pack("!H", len(handshake)) + handshake


class SteeringTest(unittest.TestCase):
    def test_every_name_resolves_to_the_gateway_and_only_ipv4_addresses_are_answered(self):
        name = b"\x04pypi\x03org\x00"
        for kind, count in ((1, 1), (28, 0)):
            answer = gateway.dns_answer(struct.pack("!HHHHHH", 7, 0x0100, 1, 0, 0, 0) + name + struct.pack("!HH", kind, 1),
                                        socket.inet_aton("10.231.0.2"))
            ident, flags, _, answers = struct.unpack("!HHHH", answer[:8])
            self.assertEqual((ident, flags & 0x8000, flags & 0x000f, answers), (7, 0x8000, 0, count))
            self.assertEqual(answer.endswith(socket.inet_aton("10.231.0.2")), bool(count))
        self.assertIsNone(gateway.dns_answer(b"\x00", socket.inet_aton("10.231.0.2")))

    def test_a_tls_connection_without_a_proxy_reaches_squid_as_a_connect_for_its_server_name(self):
        hello = client_hello("files.pythonhosted.org")
        self.assertEqual((gateway.hello_size(hello), gateway.hello_name(hello)), (len(hello), "files.pythonhosted.org"))
        self.assertEqual((gateway.hello_size(b"GET / HTTP/1.1"), gateway.hello_name(hello[:20])), (0, None))
        squid = socket.create_server(("127.0.0.1", 0))
        seen = {}

        def answer():
            conn, _ = squid.accept()
            with conn:
                head = b""
                while b"\r\n\r\n" not in head:
                    head += conn.recv(4096)
                seen["head"] = head.split(b"\r\n")[0]
                conn.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
                received = b""
                while len(received) < len(hello) + 4:
                    received += conn.recv(4096)
                seen["bytes"] = received
                conn.sendall(b"pong")
        threading.Thread(target=answer, daemon=True).start()
        client, server = socket.socketpair()
        worker = threading.Thread(target=gateway.tunnel, args=(server, squid.getsockname()[1]), daemon=True)
        worker.start()
        client.sendall(hello[:10])
        client.sendall(hello[10:] + b"ping")
        self.assertEqual(client.recv(4), b"pong")
        client.close()
        worker.join(5)
        squid.close()
        self.assertEqual(seen["head"], b"CONNECT files.pythonhosted.org:443 HTTP/1.1")
        self.assertEqual(seen["bytes"], hello + b"ping")


class TaskNetworkingTest(unittest.TestCase):
    def references(self, toml="", compose=None):
        files = [("toml", toml)] + ([("compose", compose)] if compose is not None else [])
        return task_files.references(files)

    def test_tasks_that_choose_their_own_network_are_recognised(self):
        self.assertFalse(self.references('[environment]\nnetwork_mode = "public"\n').own_networking)
        self.assertTrue(self.references('[verifier.environment]\nnetwork_mode = "no-network"\n').own_networking)
        self.assertTrue(self.references("[environment]\nallow_internet = false\n").own_networking)
        self.assertFalse(self.references("[environment]\nallow_internet = true\n").own_networking)
        self.assertTrue(self.references(compose="services:\n  main:\n    network_mode: host\n").own_networking)
        self.assertTrue(self.references(compose="services:\n  db:\n    networks: [a]\n").own_networking)
        self.assertFalse(self.references(compose="services:\n  db:\n    image: postgres\n").own_networking)


class GatewayOverlayTest(unittest.TestCase):
    def test_the_overlay_cuts_direct_egress_and_trusts_the_gateway_from_container_start(self):
        base = {"services": {"main": {"environment": {"GOPROXY": "https://goproxy.cn,direct"}, "cap_add": ["X"]}}}
        overlay = executors.gateway_overlay(base, ROUTE, ["main", "db"])
        main = overlay["services"]["main"]
        env = main["environment"]
        self.assertEqual(overlay["networks"], {"default": {"internal": True},
                                               executors.GATEWAY_NAME: {"external": True}})
        self.assertEqual(main["networks"], ["default", executors.GATEWAY_NAME])
        self.assertEqual((env["HTTPS_PROXY"], env["http_proxy"], env["GOPROXY"], main["cap_add"]),
                         ("http://metacodes-gateway:3128", "http://metacodes-gateway:3128", "https://goproxy.cn,direct", ["X"]))
        self.assertEqual(env["NO_PROXY"].split(","), ["localhost", "127.0.0.1", "::1", "10.231.0.1", "main", "db"])
        self.assertEqual({env[name] for name in executors.GATEWAY_CA_ENV}, {TRUST_BUNDLE})
        configs = {item["target"]: overlay["configs"][item["source"]]["content"] for item in main["configs"]}
        self.assertEqual(configs, {GATEWAY_CA: CA, TRUST_BUNDLE: ROUTE["bundle"]})
        self.assertEqual(base["services"]["main"]["environment"], {"GOPROXY": "https://goproxy.cn,direct"})

    def test_a_probe_answer_is_used_only_when_complete(self):
        self.assertEqual(executors.gateway_route(json.dumps(ROUTE)), ROUTE)
        for broken in ({**ROUTE, "host": None}, {**ROUTE, "host": "gateway"}, {**ROUTE, "ca": ""},
                       {**ROUTE, "address": None},
                       {"ca": CA, "bundle": CA}):
            self.assertIsNone(executors.gateway_route(json.dumps(broken)), broken)
        self.assertIsNone(executors.gateway_route("not json"))

    def test_the_gateway_setting_is_validated_and_caches_the_mirror_hosts(self):
        base = {"name": "relay", "kind": "ssh", "host": "10.0.0.1"}
        relay = executors.parse({**base, "gateway": True, "container_mirrors": {
            "apt": "http://mirrors.aliyun.com", "pypi": "https://pypi.tuna.tsinghua.edu.cn/simple",
            "github": "https://gh-proxy.com/https://github.com", "go": "http://10.0.0.9:8080"}})
        self.assertEqual((relay.gateway, relay.gateway_url, relay.spec()["gateway"]),
                         (True, "http://172.17.0.1:3144", True))
        self.assertEqual(relay.gateway_domains(), ["gh-proxy.com", "pypi.tuna.tsinghua.edu.cn"])
        self.assertEqual(executors.parse(relay.spec()), relay)
        self.assertFalse(executors.parse(base).gateway)
        with self.assertRaisesRegex(ValueError, "gateway 必须是布尔值"):
            executors.parse({**base, "gateway": "yes"})
        with self.assertRaisesRegex(ValueError, "gateway 只能和 egress = direct 一起用"):
            executors.parse({**base, "gateway": True, "egress": "workbench"})


class GatewayRunTest(unittest.TestCase):
    def stage(self, dataset: Path, answer: str, code=0, **shape):
        relay = executors.parse({"name": "relay", "kind": "ssh", "host": "h", "gateway": True, "download_cache": True,
                                 "container_mirrors": {"apt": "http://mirrors.aliyun.com", "go": "https://goproxy.cn"}})
        spec = {"name": "r", "executor": relay.spec(), "runner": "harbor-local", "model": "metask/glm-5",
                "key_env": "METASK_API_KEY", "attempts": 1, "concurrency": 1, "tasks": ["t"],
                "dataset_args": ["-p", str(dataset)], "task_filters": ["web-1"], "local_dataset": str(dataset),
                "harness": {"name": "claude-code", "version": "2.1.187"}, **shape}
        probes, logged = [], []

        def runner(argv, **_kwargs):
            probes.append(argv[-1])
            return subprocess.CompletedProcess(argv, code if "metacodes-gateway" in argv[-1] else 1, answer, "")
        run = executors.RemoteRun(spec, runner=runner, log=logged.append)
        with patch.object(executors, "resolve_node", return_value="node"), \
                patch.object(executors, "ship_dataset", return_value="/remote/dataset"), \
                patch.object(executors, "registry_dataset", return_value=dataset):
            run.stage()
        return run, probes, logged

    def task(self, root: Path, name: str, toml="", compose=None) -> None:
        (root / name / "environment").mkdir(parents=True)
        (root / name / "task.toml").write_text(toml)
        if compose is not None:
            (root / name / "environment/docker-compose.yaml").write_text(compose)

    def test_a_run_puts_its_containers_behind_the_gateway_and_its_relay_on_the_gateway_network(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.task(root, "web-1", compose="services:\n  api:\n    image: x\n")
            self.task(root, "other", toml='[environment]\nnetwork_mode = "no-network"\n')
            run, probes, logged = self.stage(root, json.dumps(ROUTE))
        self.assertTrue(any("http://172.17.0.1:3144" in probe for probe in probes), probes)
        self.assertFalse(any("3142" in probe or "3143" in probe for probe in probes), probes)
        main = run.overlay["services"]["main"]
        self.assertEqual(main["environment"]["GOPROXY"], "https://goproxy.cn,direct")
        self.assertEqual(main["environment"]["NO_PROXY"], "localhost,127.0.0.1,::1,10.231.0.1,main,api")
        self.assertEqual(main["dns"], ["10.231.0.2"])
        self.assertEqual(run.overlay["networks"]["default"], {"internal": True})
        self.assertNotIn("metacodes_apt_cache", run.overlay["configs"])
        self.assertEqual(run.remote_spec(upstream="https://gw.example")["relay"]["bind"], "10.231.0.1")
        self.assertTrue(any("只能经 metacodes-gateway:3128 出网" in line for line in logged), logged)

    def test_only_the_tasks_the_launch_selects_decide_whether_the_gateway_is_used(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.task(root, "web-1")
            self.task(root, "restricted", toml='[environment]\nallow_internet = false\n')
            run, _, _ = self.stage(root, json.dumps(ROUTE))
            self.assertEqual(run.overlay["networks"]["default"], {"internal": True})
            registry, _, _ = self.stage(root, json.dumps(ROUTE), task_filters=None,
                                        registry_download={"ref": "r", "cache": tmp, "filters": ["web-1"]})
            self.assertEqual(registry.task_patterns(), ["web-1"])
            prefixed, _, _ = self.stage(root, json.dumps(ROUTE), task_filters=["terminal-bench/restricted"])
            self.assertNotIn("networks", prefixed.overlay or {})

    def test_a_run_keeps_direct_egress_when_a_task_owns_its_network_or_the_gateway_is_down(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self.task(root, "web-1", toml='[verifier.environment]\nnetwork_mode = "no-network"\n')
            run, probes, logged = self.stage(root, json.dumps(ROUTE))
        self.assertNotIn("networks", run.overlay or {})
        self.assertFalse(any("metacodes-gateway" in probe for probe in probes), probes)
        self.assertTrue(any("自己设置了网络" in line for line in logged), logged)
        self.assertEqual(run.remote_spec(upstream="https://gw.example")["relay"]["bind"], "172.17.0.1")
        with tempfile.TemporaryDirectory() as tmp:
            self.task(Path(tmp), "web-1")
            run, _, logged = self.stage(Path(tmp), "", code=1)
        self.assertNotIn("networks", run.overlay or {})
        self.assertTrue(any("缓存网关 http://172.17.0.1:3144 没有响应" in line for line in logged), logged)


@requires_posix_exec
class TrustTest(unittest.TestCase):
    def trust(self, root: Path, gateway_present: bool) -> str:
        system = root / "system.pem"
        system.write_text("SYSTEM\n")
        (root / "relay.pem").write_text("RELAY\n")
        if gateway_present:
            (root / "gateway.crt").write_text("GATEWAY\n")
        script = command.trust_relay_ca(str(root / "relay.pem"), str(root / "out/trust.pem"), bundles=(str(system),),
                                        present=(str(root / "gateway.crt"),))
        subprocess.run(["sh", "-c", script], check=True)
        self.assertEqual(system.read_text(), (root / "out/trust.pem").read_text())
        return system.read_text().split()

    def test_the_trust_step_adds_the_gateway_ca_only_when_the_container_has_it(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(self.trust(Path(tmp), True), ["SYSTEM", "RELAY", "GATEWAY"])
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(self.trust(Path(tmp), False), ["SYSTEM", "RELAY"])


class GatewayMonitorTest(unittest.TestCase):
    def test_stats_become_per_domain_hit_rates_over_cacheable_requests(self):
        stats = monitor_probe.gateway_stats({"started_at": "2026-11-30T00:00:00+00:00", "cached_domains": ["pypi.org"],
                                             "domains": {"pypi.org": {"requests": 5, "hits": 3, "misses": 1, "errors": 1},
                                                         "example.com": {"requests": 4, "tunnels": 4}, "bad": []}})
        self.assertEqual((stats["totals"]["requests"], stats["totals"]["tunnels"], sorted(stats["domains"])),
                         (9, 4, ["example.com", "pypi.org"]))
        self.assertIsNone(monitor_probe.gateway_stats({"domains": []}))
        relay = SshExecutor("relay", "10.0.0.1", gateway=True)
        views = monitor.cache_views(relay, {"gateway": {"answering": True, **stats}})["gateway"]
        self.assertEqual((views["configured"], views["domains"]["pypi.org"]["hit_rate"],
                          views["domains"]["example.com"]["hit_rate"], views["totals"]["hit_rate"]), (True, 0.75, None, 0.75))
        self.assertEqual(monitor.pending_setup(relay, {"caches": {"gateway": {"answering": False}}}),
                         {"gateway": "缓存网关没有启动"})
        mirrored = SshExecutor("relay", "10.0.0.1", gateway=True,
                               container_mirrors=(("npm", "https://registry.npmmirror.com"),))
        self.assertEqual(monitor.pending_setup(mirrored, {"caches": {"gateway": {"answering": True, **stats}}}),
                         {"gateway": "缓存网关还没有缓存 registry.npmmirror.com"})
        self.assertEqual(monitor.probe_options(relay, Path("/s"), Path("/j"), {})["gateway_port"], 3144)
        self.assertIsNone(monitor.probe_options(SshExecutor("relay", "10.0.0.1"), Path("/s"), Path("/j"), {})["gateway_port"])

    def test_the_binary_carries_the_scripts_setup_builds_its_caches_from(self):
        assets = Path(setup.__file__).resolve().parents[2] / "assets.zig"
        root = assets.parent.parent
        for script in (setup.GATEWAY_SCRIPT, setup.DOWNLOAD_CACHE_SCRIPT):
            embed = f'.path = "{script.relative_to(root).as_posix()}"'
            self.assertIn(embed, assets.read_text(encoding="utf-8"))

    def test_the_gateway_network_avoids_host_routes_and_existing_docker_networks(self):
        self.assertEqual(setup.gateway_subnet("default via 1.1.1.1 dev eth0\n10.231.4.0/24 dev eth1\n", "172.17.0.0/16"),
                         "10.232.0.0/20")
        self.assertEqual(setup.gateway_subnet("", "10.231.0.0/24 10.232.8.0/24 172.31.255.0/24"), "192.168.240.0/20")
        self.assertIsNone(setup.gateway_subnet("", " ".join(setup.GATEWAY_SUBNETS)))


if __name__ == "__main__":
    unittest.main()
