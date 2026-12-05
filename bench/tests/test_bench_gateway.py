from __future__ import annotations

import asyncio
import base64
import http.client
import io
import json
import re
import shutil
import socket
import struct
import threading
import subprocess
import tempfile
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import Mock, patch

from bench.harbor import command, gateway
from bench.harbor.bench import executors, monitor, monitor_probe, setup, task_files
from bench.harbor.bench.executors import SshExecutor
from bench.harbor.profiling import GATEWAY_CA, TRUST_BUNDLE
from bench.tests.posix_only import requires_posix_exec, requires_posix_mode_bits

CA = "-----BEGIN CERTIFICATE-----\nZ2F0ZXdheQ==\n-----END CERTIFICATE-----\n"
ROUTE = {"ca": CA, "bundle": "-----BEGIN CERTIFICATE-----\ncm9vdA==\n-----END CERTIFICATE-----\n" + CA,
         "host": "10.231.0.1", "address": "10.231.0.2"}


class GatewayScriptTest(unittest.TestCase):
    def test_image_layers_are_cached_by_digest_whichever_cdn_or_signature_served_them(self):
        digest = "ab" * 32
        key = f"https://registry-blobs/sha256/{digest}.metacodes-store-id"
        for url in (f"https://production.cloudfront.docker.com/registry-v2/docker/registry/v2/blobs/sha256/ab/{digest}/data"
                    "?Expires=1&Signature=x",
                    f"https://production.cloudflare.docker.com/registry-v2/docker/registry/v2/blobs/sha256/ab/{digest}/data?verify=1",
                    f"https://docker-images-prod.6aa30f8b08e16409b46e0173d6de2f56.r2.cloudflarestorage.com/registry-v2/docker/"
                    f"registry/v2/blobs/sha256/ab/{digest}/data?X-Amz-Signature=y",
                    f"https://pkg-containers.githubusercontent.com/ghcr1/blobs/sha256:{digest}?se=1&sig=2",
                    f"https://cdn01.quay.io/quayio-production-s3/sha256/ab/{digest}?signature=z"):
            self.assertEqual(gateway.store_id(url), key, url)
        for url in (f"https://registry-1.docker.io/v2/library/python/blobs/sha256:{digest}",
                    f"https://someone.attacker-account.r2.cloudflarestorage.com/bucket/sha256/ab/{digest}/data?X-Amz-Signature=y",
                    f"https://docker-images-prod.other.r2.cloudflarestorage.com/registry-v2/blobs/sha256/ab/{digest}/data",
                    "https://production.cloudfront.docker.com/registry-v2/docker/registry/v2/repositories/x",
                    f"https://pkg-containers.githubusercontent.com/ghcr1/blobs/sha256:{digest[:-2]}?sig=2"):
            self.assertIsNone(gateway.store_id(url), url)
        conf = gateway.squid_conf(Path("/s"), Path("/c"), 1024, 3128, 3130).splitlines()
        self.assertIn("store_id_access allow registry_blobs", conf)
        self.assertLess(conf.index("store_id_access allow registry_blobs"), conf.index("store_id_access deny all"))
        for domain in ("registry-1.docker.io", "production.cloudfront.docker.com", "ghcr.io",
                       "pkg-containers.githubusercontent.com"):
            self.assertIn(domain, gateway.unique_domains([]))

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
            for line in ("1.0 GET files.pythonhosted.org TCP_MISS/200 200 1000 HIER_DIRECT/1.2.3.4 3128",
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
                                                           "errors": 0, "bytes_cached": 1010, "bytes_fetched": 1000,
                                                           "from_siblings": 0, "from_parent": 0, "from_local_caches": 0,
                                                           "for_peers": 0, "for_sandboxes": 0})
        self.assertEqual((again["deb.debian.org"]["hits"], again["example.com"]["tunnels"], again["pypi.org"]["errors"]),
                         (1, 1, 1))

    def test_misses_are_split_by_the_peer_that_answered_and_peer_requests_are_counted(self):
        with tempfile.TemporaryDirectory() as tmp:
            stats = gateway.Stats(Path(tmp) / gateway.STATS_FILE, [gateway.PEER_PORT, gateway.SIBLING_PORT])
            for line in ("1 GET pypi.org TCP_MISS/200 200 10 SIBLING_HIT/192.168.1.12 3128",
                         "1 GET pypi.org TCP_MISS/200 200 10 FIRSTUP_PARENT/203.0.113.7 3128",
                         "1 GET pypi.org TCP_MISS/200 200 10 DEFAULT_PARENT/203.0.113.7 3128",
                         "1 GET pypi.org TCP_MISS/200 200 10 HIER_DIRECT/151.101.0.223 3128",
                         "1 GET pypi.org TCP_HIT/200 200 10 HIER_NONE/- 3131",
                         "1 GET pypi.org TCP_MEM_HIT/200 200 10 HIER_NONE/- 3129"):
                stats.record(line)
            row = stats.snapshot()["domains"]["pypi.org"]
        self.assertEqual({k: row[k] for k in ("hits", "misses", "from_siblings", "from_parent", "for_peers")},
                         {"hits": 2, "misses": 4, "from_siblings": 1, "from_parent": 2, "for_peers": 2})

    def test_only_immutable_mirror_files_are_routed_to_the_download_cache(self):
        served = {"routes": {"pypi": {"upstream": "https://pypi.tuna.tsinghua.edu.cn", "immutable": "^packages/"},
                             "github": {"upstream": "https://gh-proxy.com/https://github.com",
                                        "immutable": "^[^/]+/[^/]+/releases/download/[^/]+/[^/]+$"},
                             "old": {"upstream": "https://old.example"}}}
        calls, now = [], [0.0]

        def fetch():
            calls.append(1)
            if len(calls) == 3:
                raise OSError("down")
            return served
        routes = gateway.DownloadRoutes("http://172.17.0.1:3143/", fetch=fetch, clock=lambda: now[0])
        wheel = "https://pypi.tuna.tsinghua.edu.cn/packages/aa/bb/six-1.16.0-py2.py3-none-any.whl"
        cached = "http://172.17.0.1:3143/pypi/packages/aa/bb/six-1.16.0-py2.py3-none-any.whl"
        release = "https://gh-proxy.com/https://github.com/astral-sh/uv/releases/download/0.9.5/uv.tar.gz"
        self.assertEqual(routes.rewrite(wheel), cached)
        self.assertEqual(routes.rewrite(release), "http://172.17.0.1:3143/github/astral-sh/uv/releases/download/0.9.5/uv.tar.gz")
        for untouched in ("https://pypi.tuna.tsinghua.edu.cn/simple/six/", "https://old.example/packages/x",
                          "https://pypi.tuna.tsinghua.edu.cn.evil/packages/x", "https://gh-proxy.com/https://github.com/a/b"):
            self.assertIsNone(routes.rewrite(untouched), untouched)
        self.assertEqual(len(calls), 1)
        now[0] = gateway.ROUTES_TTL
        self.assertEqual(routes.rewrite(wheel), cached)
        now[0] = 2 * gateway.ROUTES_TTL
        self.assertIsNone(routes.rewrite(wheel))
        self.assertEqual(len(calls), 3)

    def test_the_download_cache_peer_relays_routed_files_and_declines_everything_else(self):
        seen = []

        class Cache(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *_args):
                pass

            def do_HEAD(self):
                self.do_GET()

            def do_GET(self):
                seen.append((self.path, self.headers.get("Range")))
                body = b"wheel-bytes" if self.command == "GET" else b""
                self.send_response(206 if self.headers.get("Range") else 200)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", "11")
                self.send_header("X-Private", "no")
                self.end_headers()
                self.wfile.write(body)
        cache = ThreadingHTTPServer(("127.0.0.1", 0), Cache)
        threading.Thread(target=cache.serve_forever, daemon=True).start()
        self.addCleanup(cache.server_close)
        self.addCleanup(cache.shutdown)
        base = f"http://127.0.0.1:{cache.server_address[1]}"
        peer = ThreadingHTTPServer(("127.0.0.1", 0), gateway.DownloadCacheHandler)
        peer.routes = gateway.DownloadRoutes(base, fetch=lambda: {"routes": {
            "pypi": {"upstream": "https://pypi.tuna.tsinghua.edu.cn", "immutable": "^packages/"},
            "npm": {"upstream": "http://npm.mirror.example", "immutable": r"^(?:@[^/]+/)?[^/]+/-/[^/]+\.tgz$"}}})
        threading.Thread(target=peer.serve_forever, daemon=True).start()
        self.addCleanup(peer.server_close)
        self.addCleanup(peer.shutdown)

        def ask(path, method="GET", host="pypi.tuna.tsinghua.edu.cn", **headers):
            connection = http.client.HTTPConnection("127.0.0.1", peer.server_address[1], timeout=10)
            connection.request(method, path, headers={"Host": host, **headers})
            response = connection.getresponse()
            result = (response.status, response.read(), response.getheader("Content-Type"), response.getheader("X-Private"))
            connection.close()
            return result
        self.assertEqual(ask("/packages/aa/six.whl"), (200, b"wheel-bytes", "application/octet-stream", None))
        self.assertEqual(ask("/packages/aa/six.whl", Range="bytes=0-3")[0], 206)
        self.assertEqual(ask("/packages/aa/six.whl", "HEAD")[:2], (200, b""))
        self.assertEqual(ask("/simple/six/")[0], 503)
        self.assertEqual(ask("/lodash/-/lodash-4.17.21.tgz", host="npm.mirror.example")[:2], (200, b"wheel-bytes"))
        self.assertEqual(ask("http://npm.mirror.example/lodash/-/lodash-4.17.21.tgz", host="npm.mirror.example")[0], 200)
        self.assertEqual(ask("/lodash", host="npm.mirror.example")[0], 503)
        self.assertEqual(ask("http://npm.mirror.example/lodash", host="npm.mirror.example")[0], 503)
        self.assertEqual(seen, [("/pypi/packages/aa/six.whl", None), ("/pypi/packages/aa/six.whl", "bytes=0-3"),
                                ("/pypi/packages/aa/six.whl", None), ("/npm/lodash/-/lodash-4.17.21.tgz", None),
                                ("/npm/lodash/-/lodash-4.17.21.tgz", None)])
        cache.shutdown()
        cache.server_close()
        self.assertEqual(ask("/packages/aa/six.whl")[0], 503)

    def test_existing_caches_are_reused_and_counted_as_local(self):
        conf = gateway.squid_conf(Path("/s"), Path("/c"), 1024, 3128, 3130, siblings=["192.168.1.12"],
                                  download_hosts=["pypi.tuna.tsinghua.edu.cn", "gh-proxy.com"], apt_cache="172.17.0.1:3142")
        lines = conf.splitlines()
        for line in ("acl download_hosts dstdomain pypi.tuna.tsinghua.edu.cn gh-proxy.com",
                     "cache_peer 127.0.0.1 parent 3145 0 no-query no-digest connect-timeout=2 name=download_cache tls "
                     "tls-cafile=/s/ca/ca.pem tls-domain=metacodes-gateway-peer",
                     "cache_peer_access download_cache allow fetch download_hosts", "retry_on_error on",
                     "cache_peer 172.17.0.1 parent 3142 0 no-query no-digest connect-timeout=2 connect-fail-limit=2 name=apt_cache",
                     "cache_peer_access apt_cache allow fetch apt_hosts", "minimum_direct_rtt 0"):
            self.assertIn(line, lines)
        self.assertLess(lines.index("cache_peer_access download_cache deny all"),
                        next(i for i, line in enumerate(lines) if line.startswith("cache_peer 192.168.1.12 ")))
        self.assert_acls_defined_before_use(conf)
        plain = gateway.squid_conf(Path("/s"), Path("/c"), 1024, 3128, 3130)
        self.assertNotIn("retry_on_error", plain)
        self.assertNotIn("minimum_direct_rtt", plain)
        with tempfile.TemporaryDirectory() as tmp:
            stats = gateway.Stats(Path(tmp) / gateway.STATS_FILE, local_hosts=["172.17.0.1"])
            stats.local_hosts.add("127.0.0.1")
            for line in ("1 GET pypi.tuna.tsinghua.edu.cn TCP_MISS/200 200 10 FIRSTUP_PARENT 3128 127.0.0.1",
                         "1 GET deb.debian.org TCP_MISS/200 200 10 FIRSTUP_PARENT 3128 172.17.0.1",
                         "1 GET deb.debian.org TCP_MISS/200 200 10 HIER_DIRECT 3128 151.101.0.1"):
                stats.record(line)
            rows = stats.snapshot()["domains"]
        self.assertEqual((rows["pypi.tuna.tsinghua.edu.cn"]["from_local_caches"], rows["deb.debian.org"]["from_local_caches"],
                          rows["deb.debian.org"]["from_parent"]), (1, 1, 0))

    def test_squid_decrypts_only_the_cached_domains_and_routes_signed_hosts_through_store_id(self):
        domains = gateway.unique_domains(["Mirrors.Example.com", "cdn-lfs.hf.co", "pypi.org"])
        self.assertIn("mirrors.example.com", domains)
        self.assertEqual(domains.count("pypi.org"), 1)
        self.assertNotIn("cdn-lfs.hf.co", domains)
        with self.assertRaises(SystemExit):
            gateway.unique_domains(["bad domain"])
        conf = gateway.squid_conf(Path("/state"), Path("/conf"), 1024, 3128, 3130)
        for line in ("ssl_bump bump step1 cached_host", "http_port 80 accel vhost allow-direct", "ssl_bump splice all",
                     'acl cached_host dstdomain "/conf/cached-domains"', "cache_dir aufs /state/cache 1024 16 256",
                     "store_id_access allow signed", "tls_outgoing_options cafile=/etc/ssl/certs/ca-certificates.crt",
                     "access_log tcp://127.0.0.1:3130 logformat=metacodes on-error=drop buffer-size=64KB",
                     "http_access deny all"):
            self.assertIn(line, conf.splitlines())
        self.assertNotIn("cache_peer", conf)
        self.assertNotIn("(?", next(line for line in conf.splitlines() if line.startswith("acl signed ")))
        self.assert_acls_defined_before_use(conf)

    def test_harness_installers_downloads_are_decrypted_and_versioned_releases_kept(self):
        self.assertIn("nodejs.org", gateway.unique_domains([]))
        self.assertIn("downloads.claude.ai", gateway.unique_domains([]))
        rules = [line.split()[-9] for line in gateway.squid_conf(Path("/s"), Path("/c"), 1024, 3128, 3130).splitlines()
                 if line.startswith("refresh_pattern") and "override-expire" in line]
        kept = [rule for rule in rules
                if re.search(rule, "https://downloads.claude.ai/claude-code-releases/2.1.334/linux-x64/claude")]
        self.assertEqual(1, len(kept))
        self.assertFalse(any(re.search(rule, "https://downloads.claude.ai/claude-code-releases/latest") for rule in rules))
        self.assertTrue(any(re.search(rule, "https://nodejs.org/dist/v22.12.0/node-v22.12.0-linux-x64.tar.xz", re.I)
                            for rule in rules))

    def assert_acls_defined_before_use(self, conf):
        defined = {"all", "localhost", "manager"}
        for line in conf.splitlines():
            words = line.split()
            if words[:1] == ["acl"]:
                defined.add(words[1])
            elif words[:1] and words[0].endswith("_access") or words[:1] == ["ssl_bump"]:
                for name in words[3 if words[0] in ("cache_peer_access", "request_header_access") else 2:]:
                    self.assertIn(name.lstrip("!"), defined, line)

    def test_peers_get_a_locked_down_serving_port_a_tls_parent_and_htcp_siblings(self):
        conf = gateway.squid_conf(Path("/s"), Path("/c"), 1024, 3128, 3130, serve_peers=3443,
                                  parent="203.0.113.7:3129", siblings=["192.168.1.12", "192.168.1.13"])
        lines = conf.splitlines()
        for line in ("https_port 3129 name=peers accel vhost allow-direct tls-cert=/s/peer-server/cert.pem "
                     "tls-key=/s/peer-server/key.pem clientca=/s/ca/ca.pem",
                     "acl fetch method GET HEAD", "http_access deny peer_port !fetch",
                     "http_access deny peer_port !cached_host",
                     'acl parent_domains dstdomain "/s/peers/parent-domains"',
                     "cache_peer_access parent allow fetch parent_domains", "cache_peer_access parent deny all",
                     "cache_peer_access sibling0 allow fetch", "cache_peer_access sibling0 deny all",
                     "http_port 3131 name=siblings ssl-bump generate-host-certificates=on dynamic_cert_mem_cache_size=64MB "
                     "tls-cert=/s/ca/ca.pem tls-key=/s/ca/ca.key",
                     "acl siblings src 192.168.1.12 192.168.1.13", "miss_access deny siblings", "htcp_access deny all",
                     "cache_peer 192.168.1.13 sibling 3131 4827 htcp no-digest connect-timeout=2 name=sibling1",
                     "cache_peer 203.0.113.7 parent 3129 0 no-query no-digest default connect-timeout=5 connect-fail-limit=2 "
                     "name=parent tls tls-cafile=/s/peers/parent-ca.pem tls-cert=/s/peers/client.pem "
                     "tls-key=/s/peers/client.key tls-domain=metacodes-gateway-peer",
                     "tls_outgoing_options cafile=/s/peers/trust.pem", "minimum_direct_rtt 0", "minimum_direct_hops 0"):
            self.assertIn(line, lines)
        self.assertLess(lines.index("http_access allow sibling_port siblings"), lines.index("http_access allow localnet"))
        self.assert_acls_defined_before_use(conf)

    def test_sandbox_tunnels_reach_squid_on_loopback_ports_that_refuse_addresses_and_private_ranges(self):
        conf = gateway.squid_conf(Path("/s"), Path("/c"), 1024, 3128, 3130, forward=True)
        lines = conf.splitlines()
        for line in ("http_port 127.0.0.1:3134 name=forward ssl-bump generate-host-certificates=on "
                     "dynamic_cert_mem_cache_size=64MB tls-cert=/s/ca/ca.pem tls-key=/s/ca/ca.key",
                     "http_port 127.0.0.1:3135 name=forward_http accel vhost allow-direct",
                     "acl private_dst dst " + gateway.PRIVATE_RANGES,
                     "http_access deny forward_in manager", "http_access deny forward_in address_host",
                     "http_access deny forward_in private_dst"):
            self.assertIn(line, lines)
        grant = lines.index("http_access allow forward_in sandbox_allowed")
        self.assertLess(lines.index("http_access deny forward_in private_dst"), grant)
        self.assertLess(lines.index("http_access deny forward_in manager"), grant)
        self.assertLess(grant, lines.index("http_access deny forward_in"))
        self.assertLess(lines.index("http_access deny forward_in"), lines.index("http_access allow localhost"))
        self.assert_acls_defined_before_use(conf)
        self.assertNotIn("forward_in", gateway.squid_conf(Path("/s"), Path("/c"), 1024, 3128, 3130))

    @unittest.skipUnless(shutil.which("openssl"), "needs the openssl command")
    def test_a_client_certificate_is_issued_by_the_gateway_ca_for_client_auth_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            out = io.StringIO()
            gateway.issue_client(state, "lan-b", out)
            cert, marker, key = out.getvalue().partition("-----BEGIN PRIVATE KEY-----")
            (state / "client.pem").write_text(cert)
            gateway.ensure_peer_server(state)

            def verify(path, purpose):
                return subprocess.run(["openssl", "verify", "-CAfile", str(state / "ca/ca.pem"), "-purpose", purpose,
                                       str(path)], capture_output=True, text=True).returncode
            self.assertTrue(marker and "END PRIVATE KEY" in key)
            self.assertEqual((verify(state / "client.pem", "sslclient"), verify(state / "client.pem", "sslserver")), (0, 2))
            self.assertEqual(verify(state / "peer-server/cert.pem", "sslserver"), 0)
            with self.assertRaises(SystemExit):
                gateway.issue_client(state, "../x", io.StringIO())

    def test_peers_are_named_on_the_command_line_and_reported_by_name(self):
        self.assertEqual(gateway.peer("relay-4090=203.0.113.7:3129"), ("relay-4090", "203.0.113.7:3129"))
        for bad in ("203.0.113.7:3129", "=x", "a b=x", "lan-c="):
            with self.subTest(value=bad), self.assertRaises(gateway.argparse.ArgumentTypeError):
                gateway.peer(bad)

    def test_gateway_reports_the_parent_domains_setup_installed(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp)
            (state / "peers").mkdir()
            (state / "peers/parent-domains").write_text("pypi.org\n.hf.co\n")
            bundle = state / "system.pem"
            bundle.write_text("ROOTS\n")
            args = SimpleNamespace(state=tmp, cache=[], sibling=[], parent=("relay", "host:3129"),
                                   log_port=3130, stats_port=3144, port=3128, address=None, serve_peers=None,
                                   conf_dir=tmp, cache_mb=1024, download_cache="http://127.0.0.1:3143", apt_cache=None,
                                   download_host=["pypi.tuna.tsinghua.edu.cn"], forward_port=None, forward_name=None,
                                   forward_allow=None, spec_json={"future_setting": ["value"]})
            server = Mock()
            with patch.object(gateway, "ensure_ca", return_value=CA), \
                    patch.object(gateway, "LogReceiver"), patch.object(gateway.threading, "Thread"), \
                    patch.object(gateway, "ThreadingHTTPServer", return_value=server), \
                    patch.object(gateway, "SYSTEM_BUNDLE", bundle), \
                    patch.object(gateway, "prepare", side_effect=RuntimeError("stop before squid")):
                with self.assertRaisesRegex(RuntimeError, "stop before squid"):
                    gateway.run(args)
            self.assertEqual(server.peers["parent_domains"], ["pypi.org", ".hf.co"])
            self.assertEqual(server.peers["parent"], "relay")
            self.assertEqual(server.peers["spec"], args.spec_json)
            self.assertEqual(server.peers["local_caches"], {"download": "http://127.0.0.1:3143", "apt": None})

    def test_a_peer_gateway_refuses_to_start_without_the_files_setup_writes(self):
        with tempfile.TemporaryDirectory() as tmp:
            state, bundle = Path(tmp), Path(tmp) / "system.pem"
            bundle.write_text("ROOTS\n")
            with self.assertRaisesRegex(SystemExit, "client.key"):
                gateway.peer_files(state, "203.0.113.7:3129", [])
            (state / "peers").mkdir()
            (state / "peers/sibling-cas.pem").write_text("SIBLING\n")
            with patch.object(gateway, "SYSTEM_BUNDLE", bundle):
                gateway.peer_files(state, None, ["192.168.1.12"])
            self.assertEqual((state / "peers/trust.pem").read_text(), "ROOTS\nSIBLING\n")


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


@unittest.skipUnless(shutil.which("openssl"), "needs the openssl command")
class ForwardTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.state = Path(tmp.name)
        gateway.ensure_ca(self.state)
        self.seen = {}
        self.squid = {kind: self.listener(kind) for kind in ("bump", "http", "direct")}
        self.direct = "127.0.0.1:%d" % self.squid["direct"]
        patcher = patch.multiple(gateway, FORWARD_BUMP_PORT=self.squid["bump"], FORWARD_HTTP_PORT=self.squid["http"])
        patcher.start()
        self.addCleanup(patcher.stop)
        directory = gateway.ensure_forward_server(self.state, ["127.0.0.1", "gateway.example.com"])
        self.token = (self.state / gateway.FORWARD_TOKEN).read_text().strip()
        self.context = gateway.ssl.create_default_context(cafile=str(self.state / "ca/ca.pem"))
        self.loop = asyncio.new_event_loop()
        self.worker = threading.Thread(target=self.loop.run_forever, daemon=True)
        self.worker.start()
        self.server = None
        self.addCleanup(self.close_forward_server)
        self.server = asyncio.run_coroutine_threadsafe(
            gateway.create_forward_server(0, directory, self.token.encode(), [self.direct]), self.loop).result(10)
        self.port = self.server.sockets[0].getsockname()[1]

    def close_forward_server(self):
        async def close():
            if self.server is not None:
                self.server.close()
                await self.server.wait_closed()
            pending = asyncio.all_tasks() - {asyncio.current_task()}
            for task in pending:
                task.cancel()
            await asyncio.gather(*pending, return_exceptions=True)

        try:
            asyncio.run_coroutine_threadsafe(close(), self.loop).result(10)
        finally:
            self.loop.call_soon_threadsafe(self.loop.stop)
            self.worker.join(10)
            self.loop.close()

    def listener(self, kind):
        server = socket.create_server(("127.0.0.1", 0))
        self.addCleanup(server.close)

        def answer():
            while True:
                try:
                    conn, _ = server.accept()
                except OSError:
                    return
                with conn:
                    data = conn.recv(65536)
                    if kind != "direct" and b"\r\nX-Metacodes-Sandbox: sb:sb-1\r\n" not in data:
                        continue
                    if kind == "direct" and data != b"opaque":
                        continue
                    if kind == "bump":
                        self.seen[kind] = data.split(b"\r\n")[0]
                        self.seen["bump_headers"] = data
                        conn.sendall(b"HTTP/1.1 200 Connection established\r\n\r\n")
                        data = conn.recv(65536)
                    self.seen.setdefault(kind + "_bytes", data)
                    conn.sendall(b"pong")
        threading.Thread(target=answer, daemon=True).start()
        return server.getsockname()[1]

    def tunnel(self, target, authorization=True, name="127.0.0.1"):
        raw = socket.create_connection(("127.0.0.1", self.port), timeout=10)
        tls = self.context.wrap_socket(raw, server_hostname=name)
        self.addCleanup(tls.close)
        value = self.token if authorization is True else authorization
        header = f"Proxy-Authorization: {value}\r\n" if value else ""
        tls.sendall(f"CONNECT {target} HTTP/1.1\r\nHost: {target}\r\nOpenSandbox-Sandbox-Id: sb-1\r\n{header}\r\n".encode())
        return tls, tls.recv(4096).split(b"\r\n")[0]

    def test_the_token_and_certificate_are_made_once_for_the_names_sandboxes_dial(self):
        token = self.state / gateway.FORWARD_TOKEN
        self.assertRegex(self.token, r"^Bearer [A-Za-z0-9_-]{43}$")
        self.tunnel(self.direct, name="gateway.example.com")
        certificate = (self.state / "forward/cert.pem").read_bytes()
        gateway.ensure_forward_server(self.state, ["127.0.0.1", "gateway.example.com"])
        self.assertEqual(((self.state / "forward/cert.pem").read_bytes(), token.read_text().strip()), (certificate, self.token))
        gateway.ensure_forward_server(self.state, ["198.51.100.4"])
        self.assertNotEqual((self.state / "forward/cert.pem").read_bytes(), certificate)
        self.assertEqual(token.read_text().strip(), self.token)

    @requires_posix_mode_bits
    def test_only_the_owner_can_read_the_token(self):
        self.assertEqual(oct((self.state / gateway.FORWARD_TOKEN).stat().st_mode & 0o777), "0o600")

    def test_tunnels_without_the_token_are_refused(self):
        _, status = self.tunnel("203.0.113.5:443", authorization=False)
        self.assertEqual(status, b"HTTP/1.1 407 Proxy Authentication Required")
        raw = socket.create_connection(("127.0.0.1", self.port), timeout=10)
        with self.context.wrap_socket(raw, server_hostname="127.0.0.1") as tls:
            tls.sendall(f"CONNECT 203.0.113.5:443 HTTP/1.1\r\nProxy-Authorization: {self.token}x\r\n\r\n".encode())
            self.assertEqual(tls.recv(4096).split(b"\r\n")[0], b"HTTP/1.1 407 Proxy Authentication Required")

    def test_tls_goes_to_squid_by_server_name_and_never_to_the_connect_address(self):
        hello = client_hello("files.pythonhosted.org")
        tls, status = self.tunnel("203.0.113.5:8443")
        self.assertEqual(status, b"HTTP/1.1 200 Connection established")
        tls.sendall(hello)
        self.assertEqual(tls.recv(4), b"pong")
        self.assertEqual(self.seen["bump"], b"CONNECT files.pythonhosted.org:8443 HTTP/1.1")
        self.assertEqual(self.seen["bump_bytes"], hello)
        self.assertIn(b"\r\nX-Metacodes-Sandbox: sb:sb-1\r\n", self.seen["bump_headers"])
        self.assertNotIn(self.token.encode(), self.seen["bump_headers"])

    def test_standard_proxy_basic_authentication_uses_the_same_token_and_routing(self):
        password = self.token.removeprefix("Bearer ")
        basic = "Basic " + base64.b64encode(f"gateway:{password}".encode()).decode()
        hello = client_hello("files.pythonhosted.org")
        tls, status = self.tunnel("203.0.113.5:443", authorization=basic)
        self.assertEqual(status, b"HTTP/1.1 200 Connection established")
        tls.sendall(hello)
        self.assertEqual(tls.recv(4), b"pong")
        self.assertEqual(self.seen["bump"], b"CONNECT files.pythonhosted.org:443 HTTP/1.1")
        self.assertEqual(self.seen["bump_bytes"], hello)

    def test_basic_authentication_refuses_wrong_credentials_and_malformed_values(self):
        password = self.token.removeprefix("Bearer ")
        credentials = [f"gateway:{password}x", f"other:{password}", f"gateway:{self.token}", "gateway:", password]
        headers = ["Basic " + base64.b64encode(value.encode()).decode() for value in credentials]
        for authorization in headers + ["Basic", "Basic !!!", "Basic ", "Bearer "]:
            with self.subTest(authorization=authorization):
                _, status = self.tunnel("203.0.113.5:443", authorization=authorization)
                self.assertEqual(status, b"HTTP/1.1 407 Proxy Authentication Required")
        self.assertEqual(self.seen, {})

    def test_plain_http_goes_to_squid_by_host_and_unnamed_tls_is_dropped(self):
        tls, _ = self.tunnel("203.0.113.5:80")
        tls.sendall(b"GET / HTTP/1.1\r\nHost: example.com\r\n\r\n")
        self.assertEqual(tls.recv(4), b"pong")
        self.assertEqual(self.seen["http_bytes"], b"GET / HTTP/1.1\r\nHost: example.com\r\nX-Metacodes-Sandbox: sb:sb-1\r\n\r\n")
        tls, _ = self.tunnel("203.0.113.5:443")
        tls.sendall(client_hello("no_name.example"))
        self.assertEqual(tls.recv(4), b"")
        self.assertNotIn("bump", self.seen)

    def test_an_allowed_address_is_tunnelled_as_is(self):
        tls, status = self.tunnel(self.direct)
        self.assertEqual(status, b"HTTP/1.1 200 Connection established")
        tls.sendall(b"opaque")
        self.assertEqual(tls.recv(4), b"pong")
        self.assertEqual(self.seen["direct_bytes"], b"opaque")

    def test_denied_sandbox_cannot_open_even_an_explicitly_allowed_address(self):
        policies = gateway.SandboxPolicies(self.state / gateway.SANDBOX_POLICIES)
        policies.update("sb-1", {"mode": "deny"})
        _, status = self.tunnel(self.direct)
        self.assertEqual(status, b"HTTP/1.1 403 Forbidden")
        self.assertEqual(self.seen, {})

    def test_fragmented_http_cannot_supply_the_trusted_sandbox_header(self):
        tls, _ = self.tunnel("203.0.113.5:80")
        tls.sendall(b"GET / HTTP/1.1\r\nHost: example.com\r\nX-Metacodes-")
        tls.sendall(b"Sandbox: client\r\n\r\n")
        self.assertEqual(tls.recv(4), b"pong")
        self.assertEqual(self.seen["http_bytes"], b"GET / HTTP/1.1\r\nHost: example.com\r\nX-Metacodes-Sandbox: sb:sb-1\r\n\r\n")


class SandboxPolicyTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.path = Path(temporary.name) / gateway.SANDBOX_POLICIES
        self.policies = gateway.SandboxPolicies(self.path)
        self.policies.initialize()

    def test_policy_changes_survive_restart_and_apply_to_each_host(self):
        self.policies.update("closed", {"mode": "deny"})
        self.policies.update("limited", {"mode": "allow", "domains": ["PYPI.ORG", ".pythonhosted.org"]})
        policies = gateway.SandboxPolicies(self.path)
        out = io.StringIO()
        gateway.serve_sandbox_policies(policies, [
            "sb%3Aclosed pypi.org -\n", "sb%3Alimited pypi.org -\n",
            "sb:limited files.pythonhosted.org -\n", "sb:limited pythonhosted.org -\n",
            "sb:limited evilpythonhosted.org -\n", "sb:limited pypi.org.evil.org -\n",
            "sb:unregistered example.com -\n", "client example.com -\n", "- example.com -\n"], out)
        self.assertEqual(out.getvalue().splitlines(), ["ERR", "OK", "OK", "OK", "ERR", "ERR", "OK", "OK", "ERR"])
        self.assertTrue(policies.accepts("sb:limited"))
        self.assertFalse(policies.allows("sb:limited"))
        policies.update("limited", None)
        self.assertTrue(policies.allows("sb:limited", "example.com"))

    def test_missing_or_corrupt_registry_fails_closed_without_resetting_it(self):
        for value in ('{"closed":{"mode":"deny"}', '[]', '{"s":{"mode":"future"}}'):
            self.path.write_text(value)
            self.policies.initialize()
            self.assertEqual(self.path.read_text(), value)
            for identity in ("client", "sb:closed", "sb:new"):
                self.assertFalse(self.policies.accepts(identity))
                self.assertFalse(self.policies.allows(identity, "example.com"))
        self.path.unlink()
        self.assertFalse(self.policies.allows("client", "example.com"))

    def test_invalid_policies_do_not_replace_the_existing_registry(self):
        self.policies.update("s", {"mode": "deny"})
        before = self.path.read_bytes()
        for value in ({"mode": "allow", "domains": ["127.0.0.1"]}, {"mode": "allow", "domains": ["*"]},
                      {"mode": "allow", "domains": ["good.example\nhttp_access allow all"]},
                      {"mode": "open", "domains": []}, {"mode": "allow", "domains": "pypi.org"}):
            with self.subTest(value=value), self.assertRaises(ValueError):
                self.policies.update("s", value)
            self.assertEqual(self.path.read_bytes(), before)

    def test_only_authenticated_loopback_requests_can_change_policies(self):
        (self.path.parent / "authorization").write_text("Bearer test-administration-token\n")
        server = ThreadingHTTPServer(("127.0.0.1", 0), gateway.StatsHandler)
        server.policies = self.policies
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        for token, status in ((None, 403), ("Bearer wrong", 403), ("Basic wrong", 403), ("Bearer test-administration-token", 204)):
            with self.subTest(token=token):
                client = http.client.HTTPConnection(*server.server_address, timeout=5)
                client.request("PUT", gateway.POLICIES_PATH + "s", '{"mode":"deny"}',
                               {"Authorization": token} if token else {})
                response = client.getresponse()
                self.assertEqual(response.status, status)
                response.read()
                client.close()
        self.assertFalse(self.policies.allows("sb:s", "example.com"))
        client = http.client.HTTPConnection(*server.server_address, timeout=5)
        client.request("DELETE", gateway.POLICIES_PATH + "s", headers={"Authorization": "Bearer test-administration-token"})
        self.assertEqual(client.getresponse().status, 204)
        client.close()
        self.assertTrue(self.policies.allows("sb:s", "example.com"))

    def test_squid_uses_the_system_resolver_instead_of_an_injected_gateway_resolver(self):
        resolver = self.path.parent / "resolv.conf"
        resolver.write_text("nameserver 127.0.0.11\nnameserver ::1\nnameserver invalid\nnameserver 127.0.0.11\n")
        directive = gateway.system_resolver(resolver)
        self.assertEqual(directive, "dns_nameservers 127.0.0.11 ::1\n")
        conf = gateway.squid_conf(Path("/s"), Path("/c"), 1024, 3128, 3130, resolver=directive)
        self.assertIn(directive, conf)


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

    def test_docker_pulls_and_the_cache_size_are_opt_in_gateway_settings(self):
        base = {"name": "relay", "kind": "ssh", "host": "10.0.0.1"}
        relay = executors.parse({**base, "gateway": {"docker": True, "cache_gb": 400}})
        self.assertEqual((relay.gateway, relay.gateway_docker, relay.gateway_cache_gb), (True, True, 400))
        self.assertEqual(relay.spec()["gateway"], {"docker": True, "cache_gb": 400})
        self.assertEqual(executors.parse(relay.spec()), relay)
        self.assertFalse(executors.parse({**base, "gateway": True}).gateway_docker)
        for broken, message in (({"docker": "yes"}, "gateway.docker"), ({"cache_gb": 0}, "gateway.cache_gb"),
                                ({"cache_gb": 1.5}, "gateway.cache_gb")):
            with self.subTest(gateway=broken), self.assertRaisesRegex(ValueError, message):
                executors.parse({**base, "gateway": broken})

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
        with self.assertRaisesRegex(ValueError, "gateway 只能是布尔值"):
            executors.parse({**base, "gateway": "yes"})

    def test_a_gateway_can_serve_peers_and_name_its_parent_and_siblings(self):
        base = {"name": "lan-b", "kind": "ssh", "host": "192.168.1.11"}
        peers = {"parent": "relay-4090", "siblings": ["lan-c", "lan-d"]}
        child = executors.parse({**base, "gateway": peers})
        self.assertEqual((child.gateway, child.gateway_parent, child.gateway_siblings, child.gateway_serve_port),
                         (True, "relay-4090", ("lan-c", "lan-d"), None))
        self.assertEqual(child.spec()["gateway"], peers)
        self.assertEqual(executors.parse(child.spec()), child)
        origin = executors.parse({**base, "gateway": {"serve_port": 3129}})
        self.assertEqual((origin.gateway_serve_port, origin.spec()["gateway"]), (3129, {"serve_port": 3129}))
        for broken, message in (({"serve_port": 0}, "serve_port"), ({"parent": "lan-b"}, "parent"),
                                ({"siblings": ["lan-c", "lan-c"]}, "siblings"), ({"siblings": ["lan-b"]}, "siblings"),
                                ({"parent": "a", "siblings": ["a"]}, "siblings"), ({"peers": []}, "只能是布尔值"), ({}, "只能是布尔值")):
            with self.subTest(gateway=broken), self.assertRaisesRegex(ValueError, message):
                executors.parse({**base, "gateway": broken})
        forward = {"port": 10711, "names": ["58.211.6.133", "gw.example.com"], "allow": ["10.0.0.9:3443"]}
        served = executors.parse({**base, "gateway": {"forward": forward}})
        self.assertEqual((served.gateway_forward_port, served.gateway_forward_names, served.gateway_forward_allow),
                         (10711, ("58.211.6.133", "gw.example.com"), ("10.0.0.9:3443",)))
        self.assertEqual(executors.parse(served.spec()), served)
        for broken in ({"port": 10711}, {"port": 10711, "names": []}, {"port": 0, "names": ["gw.example.com"]},
                       {"port": 10711, "names": ["a b"]}, {"port": 10711, "names": ["gw.example.com"], "allow": ["gw:1"]},
                       {"port": 10711, "names": ["gw.example.com"], "token": "x"}):
            with self.subTest(forward=broken), self.assertRaisesRegex(ValueError, "gateway.forward"):
                executors.parse({**base, "gateway": {"forward": broken}})
        with self.assertRaisesRegex(ValueError, "gateway.forward"):
            executors.parse({**base, "gateway": {"serve_port": 3129, "forward": {"port": 3129, "names": ["gw.example.com"]}}})
        with self.assertRaisesRegex(ValueError, "gateway 只能和 egress = direct 一起用"):
            executors.parse({**base, "gateway": True, "egress": "workbench"})


class GatewayConsistencyTest(unittest.TestCase):
    def topology(self):
        return {"executors": [{"name": name, "kind": "ssh", "host": name, "gateway": peers}
                              for name, peers in (("relay-4090", {"serve_port": 3129}),
                                                  ("lan-b", {"parent": "relay-4090", "siblings": ["lan-c", "lan-d"]}),
                                                  ("lan-c", {"parent": "relay-4090", "siblings": ["lan-b", "lan-d"]}),
                                                  ("lan-d", {"parent": "relay-4090", "siblings": ["lan-b", "lan-c"]}))]}

    def test_parent_cycles_are_rejected_and_shared_parents_and_siblings_are_allowed(self):
        self.assertEqual(len(executors.configured(self.topology())[0]), 4)
        for names in (("a", "b"), ("a", "b", "c")):
            cfg = {"executors": [{"name": name, "kind": "ssh", "host": name,
                                  "gateway": {"parent": names[(i + 1) % len(names)]}}
                                 for i, name in enumerate(names)]}
            with self.subTest(names=names), self.assertRaisesRegex(ValueError, " → ".join((*names, names[0]))):
                executors.configured(cfg)

    def test_parent_domain_drift_reaches_monitor_settings_and_invalidates_cached_snapshots(self):
        cfg = self.topology()
        cfg["executors"][0]["container_mirrors"] = {"pypi": "https://old.example/simple"}
        parent, child, *_ = executors.configured(cfg)[0]
        installed = gateway.unique_domains(parent.gateway_domains())
        peers = {"spec": executors.gateway_spec(child), "parent_domains": installed}
        probed = {"caches": {"gateway": {"answering": True, **monitor_probe.gateway_stats({
            "domains": {}, "cached_domains": gateway.unique_domains(child.gateway_domains()), "peers": peers})}}}
        measured = monitor.Monitor()
        with patch.object(monitor, "run_probe", return_value=(probed, None)) as probe:
            self.assertEqual(measured.snapshot(cfg, child.name, Path("/s"), Path("/j"))["mirrors"]["pending"], [])
            cfg["executors"][0]["container_mirrors"]["pypi"] = "https://new.example/simple"
            changed = measured.snapshot(cfg, child.name, Path("/s"), Path("/j"))
            self.assertEqual(probe.call_count, 2)
        self.assertEqual(changed["mirrors"]["pending"], [{"step": "gateway", "title": "缓存网关",
                         "reason": "上级 relay-4090 的域名已变，需要重新配置"}])
        gateway_row = next(row for row in changed["mirrors"]["settings"] if row["setting"] == "gateway")
        self.assertEqual(gateway_row["pending"], changed["mirrors"]["pending"][0]["reason"])

    def test_missing_invalid_and_matching_parent_domains_do_not_report_drift(self):
        parent, child, *_ = executors.configured(self.topology())[0]
        configured = {e.name: e for e in (parent, child)}
        expected = gateway.unique_domains(parent.gateway_domains())
        for domains in (None, "pypi.org", {}, [3], list(reversed(expected)) + expected):
            with self.subTest(domains=domains):
                peers = {"spec": executors.gateway_spec(child)}
                if domains is not None:
                    peers["parent_domains"] = domains
                stats = monitor_probe.gateway_stats({"domains": {}, "peers": peers})
                self.assertEqual(monitor.pending_setup(child, {"caches": {"gateway": {
                    "answering": True, **stats}}}, configured), {})
        stats = monitor_probe.gateway_stats({"domains": {}, "peers": {"parent_domains": []}})
        self.assertEqual(stats["peers"]["parent_domains"], [])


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


KEY = "-----BEGIN PRIVATE KEY-----\nc2VjcmV0\n-----END PRIVATE KEY-----\n"
CA_OF = {"203.0.113.7": "-----BEGIN CERTIFICATE-----\nQQ==\n-----END CERTIFICATE-----\n",
         "192.168.1.12": "-----BEGIN CERTIFICATE-----\nQw==\n-----END CERTIFICATE-----\n"}


class GatewayPeerSetupTest(unittest.TestCase):
    def test_every_spec_key_reaches_the_digest_gateway_echo_probe_and_pending_setup(self):
        s = self.setup_for(True)
        spec = executors.gateway_spec(s.executor)
        spec["future_setting"] = {"value": [1, "new"]}
        with patch.object(executors, "gateway_spec", return_value=spec):
            plan = setup.gateway_peers(s)
            self.assertIn(spec, plan["digest"])
            server = Mock()
            with tempfile.TemporaryDirectory() as tmp:
                bundle = Path(tmp) / "system.pem"
                bundle.write_text("ROOTS\n")
                with patch.object(gateway, "ensure_ca", return_value=CA), \
                        patch.object(gateway, "LogReceiver"), patch.object(gateway.threading, "Thread"), \
                        patch.object(gateway, "ThreadingHTTPServer", return_value=server), \
                        patch.object(gateway, "SYSTEM_BUNDLE", bundle), \
                        patch.object(gateway, "prepare", side_effect=RuntimeError("stop before squid")):
                    with self.assertRaisesRegex(RuntimeError, "stop before squid"):
                        gateway.main(["--state", tmp] + setup.shlex.split(" ".join(plan["args"])))
            echoed = server.peers["spec"]
            self.assertEqual(echoed, spec)
            stats = monitor_probe.gateway_stats({"domains": {}, "peers": server.peers})
            stats["answering"] = True
            probed = {"caches": {"gateway": stats}}
            self.assertNotIn("gateway", monitor.pending_setup(s.executor, probed))
            for key in spec:
                with self.subTest(key=key):
                    stats["peers"]["spec"] = {k: v for k, v in echoed.items() if k != key}
                    self.assertIn(key, monitor.pending_setup(s.executor, probed)["gateway"])
            for old in (None, [], "bad"):
                stats["peers"]["spec"] = old
                self.assertIn("gateway", monitor.pending_setup(s.executor, probed))

    def test_changing_only_forward_names_allow_or_cache_capacity_requires_setup(self):
        base = {"name": "relay", "kind": "ssh", "host": "203.0.113.7"}
        forward = {"port": 10711, "names": ["old.example.com"], "allow": ["10.0.0.9:3443"]}
        executor = executors.parse({**base, "gateway": {"forward": forward, "cache_gb": 400}})
        stats = {"answering": True, "peers": {"spec": executors.gateway_spec(executor)}}
        probed = {"caches": {"gateway": stats}}
        self.assertNotIn("gateway", monitor.pending_setup(executor, probed))
        for changed in ({"forward": {**forward, "names": ["new.example.com"]}, "cache_gb": 400},
                        {"forward": {**forward, "allow": ["10.0.0.10:3443"]}, "cache_gb": 400},
                        {"forward": forward, "cache_gb": 401},
                        {"forward": {**forward, "port": 10712}, "cache_gb": 400}):
            with self.subTest(changed=changed):
                wanted = executors.parse({**base, "gateway": changed})
                self.assertIn("gateway", monitor.pending_setup(wanted, probed))

    def setup_for(self, gateway_of_b, running=("203.0.113.7", "192.168.1.12"), parent_domains="pypi.org\n.hf.co\n"):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        config = Path(tmp.name) / "workbench.json"

        def entry(name, host, gateway):
            return {"name": name, "kind": "ssh", "host": host, "gateway": gateway}
        config.write_text(json.dumps({"executors": [
            entry("relay-4090", "203.0.113.7", {"serve_port": 3129}), entry("lan-b", "192.168.1.11", gateway_of_b),
            entry("lan-c", "192.168.1.12", {"siblings": ["lan-b"]}), entry("lan-d", "192.168.1.13", True)]}))
        self.calls = []

        def runner(argv, **_kwargs):
            command = " ".join(argv)
            host = next((h for h in ("203.0.113.7", "192.168.1.12", "192.168.1.13", "192.168.1.11") if h in command), "")
            self.calls.append((host, argv[-1]))
            if "cached-domains" in command and host == "203.0.113.7" and host in running:
                return subprocess.CompletedProcess(argv, 0, parent_domains, "")
            if "issue-client lan-b" in command and host == "203.0.113.7":
                return subprocess.CompletedProcess(argv, 0, CA + KEY, "")
            if "ca/ca.pem" in command and "--entrypoint" not in command and host in running:
                return subprocess.CompletedProcess(argv, 0, CA_OF[host], "")
            return subprocess.CompletedProcess(argv, 1, "", "")
        s = setup.Setup(config, "lan-b", runner=runner)
        s.step = {"log": [], "commands": []}
        return s

    def test_a_child_gets_a_client_certificate_from_its_parent_and_the_ca_of_each_running_sibling(self):
        s = self.setup_for({"parent": "relay-4090", "siblings": ["lan-c", "lan-d"]})
        plan = setup.gateway_peers(s)
        self.assertEqual(plan["args"][:-1], ["--parent relay-4090=203.0.113.7:3129", "--sibling lan-c=192.168.1.12"])
        self.assertEqual(json.loads(setup.shlex.split(plan["args"][-1])[1])["siblings"], ["lan-c"])
        self.assertEqual(plan["files"], {"parent-ca.pem": CA_OF["203.0.113.7"], "client.pem": CA, "client.key": KEY,
                                         "parent-domains": "pypi.org\n.hf.co\n", "sibling-cas.pem": CA_OF["192.168.1.12"]})
        self.assertEqual(plan["ports"], ["-p 0.0.0.0:3131:3131", "-p 0.0.0.0:4827:4827/udp"])
        self.assertEqual(plan["skipped"], ["lan-d"])
        self.assertTrue(any("lan-d" in note and "setup" in note for note in plan["notes"]), plan["notes"])
        recorded = json.dumps(s.step, ensure_ascii=False)
        self.assertNotIn("c2VjcmV0", recorded)
        self.assertIn("申请本机的客户端证书", recorded)
        self.assertEqual(setup.gateway_peers(s)["digest"], plan["digest"])

    def test_setup_hands_the_gateway_the_caches_already_on_the_executor(self):
        s = self.setup_for(True)
        s.executor = executors.parse({"name": "relay-4090", "kind": "ssh", "host": "203.0.113.7", "gateway": True,
                                      "download_cache": True, "container_mirrors": {
                                          "apt": "http://mirrors.aliyun.com", "pypi": "https://pypi.tuna.tsinghua.edu.cn/simple"}})
        plan = setup.gateway_peers(s)
        self.assertEqual(plan["args"][:-1], ["--download-cache http://172.17.0.1:3143", "--download-host pypi.tuna.tsinghua.edu.cn",
                                        "--apt-cache 172.17.0.1:3142"])
        self.assertIn(executors.gateway_spec(s.executor), plan["digest"])
        s.executor = executors.parse({"name": "relay-4090", "kind": "ssh", "host": "203.0.113.7", "gateway": True,
                                      "container_mirrors": {"hf": "https://hf-mirror.com"}})
        self.assertEqual(setup.gateway_peers(s)["args"][:-1], [])

    def test_an_origin_opens_its_serving_port_and_a_bad_parent_is_named(self):
        s = self.setup_for(True)
        s.executor = executors.parse({"name": "relay-4090", "kind": "ssh", "host": "203.0.113.7",
                                      "gateway": {"serve_port": 3443}})
        plan = setup.gateway_peers(s)
        self.assertEqual((plan["args"][:-1], plan["ports"], plan["files"]), (["--serve-peers 3443"], ["-p 0.0.0.0:3443:3129"], {}))
        for parent, message in (("lan-d", "没有设置 gateway.serve_port"), ("nowhere", "不在 executors 里")):
            with self.subTest(parent=parent), self.assertRaisesRegex(setup.Failed, message):
                setup.gateway_peers(self.setup_for({"parent": parent}))
        with self.assertRaisesRegex(setup.Failed, "读不到上级网关 relay-4090 的 CA"):
            setup.gateway_peers(self.setup_for({"parent": "relay-4090"}, running=()))
        for listed in ("", "pypi.org\nnot a domain\n"):
            with self.subTest(listed=listed), self.assertRaisesRegex(setup.Failed, "读不到上级网关 relay-4090 缓存的域名"):
                setup.gateway_peers(self.setup_for({"parent": "relay-4090"}, parent_domains=listed))

    def test_the_sandbox_forward_port_is_published_with_its_names_and_checked_without_the_token(self):
        s = self.setup_for(True)
        s.executor = executors.parse({"name": "relay-4090", "kind": "ssh", "host": "203.0.113.7", "gateway": {
            "forward": {"port": 10711, "names": ["58.211.6.133"], "allow": ["10.0.0.9:3443"]}}})
        plan = setup.gateway_peers(s)
        self.assertEqual((plan["args"][:-1], plan["ports"]),
                         (["--forward-port 10711", "--forward-name 58.211.6.133", "--forward-allow 10.0.0.9:3443"],
                          ["-p 0.0.0.0:10711:3133"]))
        self.assertIn("https://58.211.6.133:10711", " ".join(plan["notes"]))
        answers = iter([{"anonymous": 200, "private": 403, "fetched": 200},
                        {"anonymous": 407, "private": 200, "fetched": 200},
                        {"anonymous": 407, "private": 403, "fetched": 200}])
        stats = {"answering": True, "cached_domains": list(gateway.CACHED_DOMAINS), "peers": {}}
        self.assertEqual(monitor.pending_setup(s.executor, {"caches": {"gateway": stats}}).get("gateway"),
                         "缓存网关没有回显配置，请重新配置")
        stats["peers"] = monitor_probe.gateway_stats({"domains": {}, "peers": {"forward": {"port": 10711}}})["peers"]
        self.assertIn("gateway", monitor.pending_setup(s.executor, {"caches": {"gateway": stats}}))
        stats["peers"]["spec"] = executors.gateway_spec(s.executor)
        self.assertIsNone(monitor.pending_setup(s.executor, {"caches": {"gateway": stats}}).get("gateway"))
        with patch.object(setup, "gateway_json", side_effect=lambda *_args: next(answers)):
            for message in ("不带令牌", "内网"):
                with self.subTest(message=message), self.assertRaisesRegex(setup.Failed, message):
                    setup.check_peers(s, plan)
            setup.check_peers(s, plan)

    def test_the_monitor_names_a_gateway_that_does_not_reuse_the_configured_caches_yet(self):
        relay = executors.parse({"name": "relay-4090", "kind": "ssh", "host": "203.0.113.7", "gateway": True,
                                 "download_cache": True, "container_mirrors": {
                                     "apt": "http://mirrors.aliyun.com", "pypi": "https://pypi.tuna.tsinghua.edu.cn/simple"}})
        running = {"answering": True, "cached_domains": relay.gateway_domains() + list(gateway.CACHED_DOMAINS),
                   "peers": {"spec": executors.gateway_spec(relay)}}
        self.assertIsNone(monitor.pending_setup(relay, {"caches": {"gateway": running}}).get("gateway"))
        running["peers"]["spec"]["local_caches"] = {}
        self.assertEqual(monitor.pending_setup(relay, {"caches": {"gateway": running}}).get("gateway"),
                         "缓存网关的 local_caches 还不是当前配置")
        stats = monitor_probe.gateway_stats({"domains": {}, "peers": {"local_caches": {"download": "x", "apt": 3, "y": "z"}}})
        self.assertEqual(stats["peers"]["local_caches"], {"download": "x"})

    def test_the_monitor_names_a_peer_setup_that_is_behind_and_the_switch_keeps_the_peers(self):
        child = executors.parse({"name": "lan-b", "kind": "ssh", "host": "192.168.1.11",
                                 "gateway": {"parent": "relay-4090", "siblings": ["lan-c"]}})
        stats = {"answering": True, "cached_domains": [], "peers": {"spec": executors.gateway_spec(child)}}
        self.assertEqual(monitor.pending_setup(child, {"caches": {"gateway": stats}}), {})
        for running in ({"parent": "relay-old"}, {"siblings": ["lan-d"]}, {"siblings": []}, {"serve_port": 3129}):
            with self.subTest(running=running):
                behind = {**stats, "peers": {"spec": {**stats["peers"]["spec"], **running}}}
                self.assertEqual(monitor.pending_setup(child, {"caches": {"gateway": behind}}),
                                 {"gateway": "缓存网关的 " + next(iter(running)) + " 还不是当前配置"})
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "workbench.json"
            config.write_text(json.dumps({"executors": [child.spec()]}))
            monitor.save_mirrors(config, {"executor": "lan-b", "settings": {"gateway": True}})
            self.assertEqual(json.loads(config.read_text())["executors"][0]["gateway"],
                             {"parent": "relay-4090", "siblings": ["lan-c"]})
            monitor.save_mirrors(config, {"executor": "lan-b", "settings": {"gateway": False}})
            self.assertNotIn("gateway", json.loads(config.read_text())["executors"][0])


class DockerGatewaySetupTest(unittest.TestCase):
    def setup_for(self, trials="", sudo=True, configured=False, engine="29.1.3"):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        config = Path(tmp.name) / "workbench.json"
        config.write_text(json.dumps({"executors": [{"name": "relay-4090", "kind": "ssh", "host": "203.0.113.7",
                                                      "gateway": {"docker": True}}]}))
        proxies = {"http-proxy": "http://172.17.0.1:3128", "https-proxy": "http://172.17.0.1:3128",
                   "no-proxy": "localhost,127.0.0.1,::1,172.17.0.1"}
        state = {"daemon": {"bip": "172.17.0.1/16", **({"proxies": proxies} if configured else {})},
                 "ca": CA.strip() if configured else "", "proxy": "http://172.17.0.1:3128" if configured else ""}
        self.executed = []

        def runner(argv, **_kwargs):
            command = argv[-1]
            out = ""
            if "metacodes-gateway 5" in command or "metacodes-gateway 30" in command:
                out = json.dumps(ROUTE)
            elif "cat /etc/docker/daemon.json" in command:
                out = json.dumps(state["daemon"])
            elif "cat /usr/local/share/ca-certificates/metacodes-bench-gateway.crt" in command:
                out = state["ca"]
            elif "{{.HTTPProxy}} {{.HTTPSProxy}}" in command:
                out = f"{state['proxy']} {state['proxy']}".strip()
            elif "{{.HTTPSProxy}}" in command:
                out = state["proxy"]
            elif "{{.Server.Version}}" in command:
                out = engine
            elif "command -v update-ca-certificates" in command:
                out = "/usr/sbin/update-ca-certificates"
            elif "docker ps" in command:
                out = trials
            elif "sudo -n true" in command:
                return subprocess.CompletedProcess(argv, 0 if sudo else 1, "", "")
            elif "sudo -n sh -c" in command:
                self.executed.append(command)
                state.update(daemon={**state["daemon"], "proxies": proxies}, ca=CA.strip(), proxy="http://172.17.0.1:3128")
            return subprocess.CompletedProcess(argv, 0, out + "\n", "")
        s = setup.Setup(config, "relay-4090", runner=runner)
        s.step = {"log": [], "commands": []}
        return s

    def test_the_daemon_is_pointed_at_the_gateway_with_its_ca_and_restarted_once(self):
        s = self.setup_for()
        status, detail = setup.step_docker_gateway(s)
        self.assertEqual(status, "done", detail)
        self.assertEqual(len(self.executed), 1)
        for part in ("update-ca-certificates", "systemctl restart docker", "/etc/docker/daemon.json",
                     "/usr/local/share/ca-certificates/metacodes-bench-gateway.crt", '"https-proxy": "http://172.17.0.1:3128"',
                     '"bip": "172.17.0.1/16"', "BEGIN CERTIFICATE"):
            self.assertIn(part, self.executed[0])
        self.assertEqual(setup.step_docker_gateway(s)[0], "ok")
        self.assertEqual(len(self.executed), 1)

    def test_running_trials_or_no_sudo_leave_the_root_command_to_the_user(self):
        with self.assertRaisesRegex(setup.Manual, "2 个运行中的评测容器") as busy:
            setup.step_docker_gateway(self.setup_for(trials="a__env-1\nb__env-2"))
        with self.assertRaisesRegex(setup.Manual, "需要 root") as rootless:
            setup.step_docker_gateway(self.setup_for(sudo=False))
        for caught in (busy, rootless):
            self.assertTrue(caught.exception.command.startswith("sudo sh -c "))
            self.assertIn("systemctl restart docker", caught.exception.command)
        self.assertEqual(self.executed, [])
        self.assertEqual(setup.step_docker_gateway(self.setup_for(configured=True))[0], "ok")
        for engine in ("20.10.24", ""):
            with self.subTest(engine=engine), self.assertRaisesRegex(setup.Failed, "需要 23.0 及以上"):
                setup.step_docker_gateway(self.setup_for(engine=engine))
        self.assertEqual(self.executed, [])
        plain = self.setup_for()
        plain.executor = executors.parse({"name": "relay-4090", "kind": "ssh", "host": "203.0.113.7", "gateway": True})
        with self.assertRaises(setup.Skip):
            setup.step_docker_gateway(plain)

    def test_the_gateway_publishes_its_proxy_to_the_host_and_takes_the_cache_size(self):
        s = self.setup_for()
        s.executor = executors.parse({"name": "relay-4090", "kind": "ssh", "host": "203.0.113.7",
                                      "gateway": {"docker": True, "cache_gb": 400}})
        plan = setup.gateway_peers(s)
        self.assertIn("--cache-mb 409600", plan["args"])
        self.assertIn("-p 172.17.0.1:3128:3128", plan["ports"])
        stats = {"answering": True, "cached_domains": list(gateway.CACHED_DOMAINS), "peers": {}}
        probed = {"docker": {"https_proxy": ""}, "caches": {"gateway": stats}}
        self.assertEqual(monitor.pending_setup(s.executor, probed).get("docker_gateway"),
                         "Docker 守护进程还没有经缓存网关拉镜像")
        probed["docker"]["https_proxy"] = "http://172.17.0.1:3128"
        self.assertIsNone(monitor.pending_setup(s.executor, probed).get("docker_gateway"))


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

    def test_a_node_runtime_carries_the_scripts_setup_builds_its_caches_from(self):
        root, names = executors.runtime_files()
        for script in (setup.GATEWAY_SCRIPT, setup.DOWNLOAD_CACHE_SCRIPT):
            self.assertIn(script.relative_to(root).as_posix(), names)

    def test_the_gateway_network_avoids_host_routes_and_existing_docker_networks(self):
        self.assertEqual(setup.gateway_subnet("default via 1.1.1.1 dev eth0\n10.231.4.0/24 dev eth1\n", "172.17.0.0/16"),
                         "10.232.0.0/20")
        self.assertEqual(setup.gateway_subnet("", "10.231.0.0/24 10.232.8.0/24 172.31.255.0/24"), "192.168.240.0/20")
        self.assertIsNone(setup.gateway_subnet("", " ".join(setup.GATEWAY_SUBNETS)))


if __name__ == "__main__":
    unittest.main()
