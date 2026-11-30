from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import signal
import socket
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Dict, Iterable, List, Optional
from urllib.parse import urlsplit

PROXY_PORT = 3128
STATS_PORT = 3144
LOG_PORT = 3130
STATS_PATH = "/_stats"
CA_PATH = "/ca.pem"
BUNDLE_PATH = "/bundle.pem"
SYSTEM_BUNDLE = Path("/etc/ssl/certs/ca-certificates.crt")
STATS_FILE = "stats.json"
STATS_INTERVAL = 5.0
DEFAULT_CACHE_MB = 100 * 1024
CERTGEN = "/usr/lib/squid/security_file_certgen"
COUNTERS = ("requests", "hits", "misses", "tunnels", "errors", "bytes_cached", "bytes_fetched")
HIT_CODES = ("TCP_REFRESH_UNMODIFIED",)
CACHED_DOMAINS = (
    "pypi.org", "files.pythonhosted.org",
    "github.com", "codeload.github.com", "raw.githubusercontent.com",
    "objects.githubusercontent.com", "release-assets.githubusercontent.com",
    "huggingface.co", ".hf.co",
    "registry.npmjs.org", "registry.yarnpkg.com",
    "proxy.golang.org", "sum.golang.org", "dl.google.com",
    "repo.anaconda.com", "conda.anaconda.org",
    "static.rust-lang.org", "index.crates.io", "static.crates.io",
    "astral.sh",
)
SIGNED_HOSTS = re.compile(r"^(?:release-assets\.githubusercontent\.com|objects\.githubusercontent\.com"
                          r"|cas-bridge\.xethub\.hf\.co|cdn-lfs[a-z0-9.-]*\.(?:hf\.co|huggingface\.co))$")
DOMAIN = re.compile(r"^\.?[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$")
SQUID_CONF = """\
http_port {port} ssl-bump generate-host-certificates=on dynamic_cert_mem_cache_size=64MB tls-cert={state}/ca/ca.pem tls-key={state}/ca/ca.key
sslcrtd_program {certgen} -s {state}/ssl_db -M 64MB
sslcrtd_children 16 startup=4 idle=2
tls_outgoing_options cafile=/etc/ssl/certs/ca-certificates.crt
acl step1 at_step SslBump1
acl cached ssl::server_name "{conf_dir}/cached-domains"
ssl_bump peek step1
ssl_bump bump cached
ssl_bump splice all
acl localnet src 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 fc00::/7
http_access allow localhost manager
http_access deny manager
http_access allow localnet
http_access allow localhost
http_access deny all
acl signed dstdom_regex {signed}
store_id_program {python} -I {script} store-id
store_id_children 4 startup=1 idle=1 concurrency=0
store_id_access allow signed
store_id_access deny all
cache_dir aufs {state}/cache {cache_mb} 16 256
cache_mem 512 MB
maximum_object_size 32 GB
maximum_object_size_in_memory 1 MB
cache_replacement_policy heap LFUDA
collapsed_forwarding on
refresh_pattern -i ^https?://[^/]+/[^?]*\\.(whl|tar\\.gz|tgz|tar\\.bz2|tar\\.xz|zip|conda|deb|udeb|rpm|crate|jar|gem)$ 129600 100% 525600 override-expire override-lastmod ignore-reload ignore-no-store ignore-private
refresh_pattern -i ^https?://[^/]+/.*/@v/[^/]+\\.(info|mod|zip)$ 129600 100% 525600 override-expire override-lastmod ignore-reload ignore-no-store ignore-private
refresh_pattern -i ^https?://[^/]+/.*/by-hash/ 129600 100% 525600 override-expire override-lastmod ignore-reload ignore-no-store ignore-private
refresh_pattern -i \\.metacodes-store-id$ 129600 100% 525600 override-expire override-lastmod ignore-reload ignore-no-store ignore-private
refresh_pattern -i /(Packages|Sources|Release|InRelease|Translation-[^/]*)(\\.(gz|bz2|xz|lzma))?$ 0 0% 0 refresh-ims
refresh_pattern . 0 20% 4320
logformat metacodes %ts %rm %>rd %Ss %>Hs %<st
access_log tcp://127.0.0.1:{log_port} logformat=metacodes on-error=drop buffer-size=64KB
cache_log stdio:/dev/stderr
cache_store_log none
pinger_enable off
via off
forwarded_for delete
httpd_suppress_version_string on
visible_hostname metacodes-gateway
shutdown_lifetime 3 seconds
coredump_dir {state}
pid_filename {state}/squid.pid
"""


def now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).replace(microsecond=0).isoformat()


def store_id(url: str) -> Optional[str]:
    parts = urlsplit(url)
    if not parts.hostname or not SIGNED_HOSTS.match(parts.hostname) or not parts.query:
        return None
    return f"{parts.scheme}://{parts.hostname}{parts.path}.metacodes-store-id"


def serve_store_id(lines: Iterable[str], out) -> None:
    for line in lines:
        fields = line.split()
        found = store_id(fields[0]) if fields else None
        out.write(f"OK store-id={found}\n" if found else "ERR\n")
        out.flush()


def outcome(code: str, method: str) -> Optional[str]:
    if method == "CONNECT" and not code.startswith("TCP_TUNNEL"):
        return None
    if code.startswith("TCP_TUNNEL"):
        return "tunnels"
    if code.startswith(("TCP_DENIED", "NONE")):
        return "errors"
    if "HIT" in code or code in HIT_CODES:
        return "hits"
    return "misses"


class Stats:
    def __init__(self, path: Path):
        self.path = path
        self.lock = threading.Lock()
        self.started_at = now_iso()
        self.dirty = False
        self.domains = self.load()

    def load(self) -> Dict[str, Dict[str, int]]:
        try:
            saved = json.loads(self.path.read_text(encoding="utf-8"))["domains"]
        except (OSError, ValueError, KeyError, TypeError):
            return {}
        if not isinstance(saved, dict):
            return {}
        return {str(domain): {name: int(row.get(name) or 0) for name in COUNTERS}
                for domain, row in saved.items() if isinstance(row, dict)}

    def record(self, line: str) -> None:
        fields = line.split()
        if len(fields) < 6:
            return
        _stamp, method, domain, status, _code, size = fields[:6]
        kind = outcome(status.partition("/")[0], method)
        if kind is None:
            return
        sent = int(size) if size.isdigit() else 0
        with self.lock:
            row = self.domains.setdefault(domain.lower(), {name: 0 for name in COUNTERS})
            row["requests"] += 1
            row[kind] += 1
            if kind == "hits":
                row["bytes_cached"] += sent
            elif kind == "misses":
                row["bytes_fetched"] += sent
            self.dirty = True

    def snapshot(self) -> Dict:
        with self.lock:
            return {"schema_version": 1, "started_at": self.started_at,
                    "domains": {domain: dict(row) for domain, row in sorted(self.domains.items())}}

    def save(self) -> None:
        with self.lock:
            if not self.dirty:
                return
            self.dirty = False
        staging = self.path.with_suffix(".tmp")
        staging.write_text(json.dumps(self.snapshot()), encoding="utf-8")
        os.replace(staging, self.path)


class LogReceiver(threading.Thread):
    def __init__(self, stats: Stats, port: int):
        super().__init__(daemon=True)
        self.stats = stats
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        self.sock.bind(("127.0.0.1", port))
        self.sock.listen(4)

    def run(self) -> None:
        while True:
            conn, _ = self.sock.accept()
            threading.Thread(target=self.read, args=(conn,), daemon=True).start()

    def read(self, conn: socket.socket) -> None:
        with conn, conn.makefile("r", encoding="utf-8", errors="replace") as lines:
            for line in lines:
                self.stats.record(line)


class StatsHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "metacodes-gateway"

    def log_message(self, *_args):
        pass

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == STATS_PATH:
            body = json.dumps({**self.server.stats.snapshot(), "ca": self.server.ca, "proxy_port": self.server.proxy_port,
                               "cached_domains": self.server.cached}).encode()
            self.answer(200, "application/json", body)
        elif path == CA_PATH:
            self.answer(200, "application/x-pem-file", self.server.ca.encode())
        elif path == BUNDLE_PATH:
            self.answer(200, "application/x-pem-file", self.server.bundle.encode())
        else:
            self.answer(404, "text/plain; charset=utf-8", b"not found\n")

    def answer(self, status: int, content_type: str, body: bytes) -> None:
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def ensure_ca(state: Path) -> str:
    directory = state / "ca"
    cert, key = directory / "ca.pem", directory / "ca.key"
    if not (cert.is_file() and key.is_file()):
        directory.mkdir(parents=True, exist_ok=True)
        config = directory / "openssl.cnf"
        config.write_text("[req]\ndistinguished_name = dn\nx509_extensions = ca\n[dn]\n[ca]\n"
                          "basicConstraints = critical,CA:TRUE\nkeyUsage = critical,keyCertSign,cRLSign\n"
                          "subjectKeyIdentifier = hash\n", encoding="ascii")
        subprocess.run(["openssl", "req", "-x509", "-config", str(config), "-newkey", "rsa:2048", "-sha256",
                        "-days", "3650", "-nodes", "-subj", "/CN=metacodes-bench-gateway",
                        "-keyout", str(key), "-out", str(cert)],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        key.chmod(0o600)
    return cert.read_text(encoding="ascii")


def squid_conf(state: Path, conf_dir: Path, cache_mb: int, port: int, log_port: int) -> str:
    return SQUID_CONF.format(port=port, state=state.as_posix(), conf_dir=conf_dir.as_posix(), certgen=CERTGEN,
                             cache_mb=cache_mb, signed=SIGNED_HOSTS.pattern, python=sys.executable,
                             script=Path(__file__).resolve().as_posix(), log_port=log_port)


def prepare(state: Path, conf_dir: Path, domains: List[str], cache_mb: int, port: int, log_port: int) -> Path:
    conf_dir.mkdir(parents=True, exist_ok=True)
    (conf_dir / "cached-domains").write_text("".join(d + "\n" for d in domains), encoding="ascii")
    conf = conf_dir / "squid.conf"
    conf.write_text(squid_conf(state, conf_dir, cache_mb, port, log_port), encoding="ascii")
    database = state / "ssl_db"
    if not database.is_dir():
        subprocess.run([CERTGEN, "-c", "-s", str(database), "-M", "64MB"], check=True, stdout=subprocess.DEVNULL)
    (state / "cache").mkdir(exist_ok=True)
    subprocess.run(["chown", "-R", "proxy:proxy", str(database), str(state / "cache")], check=True)
    subprocess.run(["squid", "-N", "-z", "-f", str(conf)], check=True)
    return conf


def unique_domains(extra: Iterable[str]) -> List[str]:
    chosen = list(CACHED_DOMAINS) + [d.lower() for d in extra]
    for domain in chosen:
        if not DOMAIN.match(domain):
            raise SystemExit("invalid --cache domain " + domain)
    covered = [d for d in dict.fromkeys(chosen)]
    wildcards = {d for d in covered if d.startswith(".")}
    return [d for d in covered if d.startswith(".") or not any(d.endswith(w) or "." + d == w for w in wildcards)]


def run(args) -> int:
    state = Path(args.state)
    state.mkdir(parents=True, exist_ok=True)
    domains = unique_domains(args.cache or [])
    ca = ensure_ca(state)
    stats = Stats(state / STATS_FILE)
    LogReceiver(stats, args.log_port).start()
    server = ThreadingHTTPServer(("0.0.0.0", args.stats_port), StatsHandler)
    server.daemon_threads = True
    server.stats, server.ca, server.proxy_port, server.cached = stats, ca, args.port, domains
    server.bundle = SYSTEM_BUNDLE.read_text(encoding="ascii").rstrip("\n") + "\n" + ca
    threading.Thread(target=server.serve_forever, daemon=True).start()
    conf = prepare(state, Path(args.conf_dir), domains, args.cache_mb, args.port, args.log_port)
    squid = subprocess.Popen(["squid", "-N", "-f", str(conf)])
    for number in (signal.SIGTERM, signal.SIGINT):
        signal.signal(number, lambda *_args: squid.send_signal(signal.SIGTERM))
    stopped = threading.Event()

    def persist():
        while not stopped.wait(STATS_INTERVAL):
            try:
                stats.save()
            except OSError:
                pass

    threading.Thread(target=persist, daemon=True).start()
    code = squid.wait()
    stopped.set()
    stats.save()
    return code


def main(argv=None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if argv[:1] == ["store-id"]:
        serve_store_id(sys.stdin, sys.stdout)
        return 0
    parser = argparse.ArgumentParser(prog="gateway")
    parser.add_argument("--state", default="/var/spool/metacodes-gateway")
    parser.add_argument("--conf-dir", default="/etc/squid/metacodes")
    parser.add_argument("--port", type=int, default=PROXY_PORT)
    parser.add_argument("--stats-port", type=int, default=STATS_PORT)
    parser.add_argument("--log-port", type=int, default=LOG_PORT)
    parser.add_argument("--cache-mb", type=int, default=DEFAULT_CACHE_MB)
    parser.add_argument("--cache", action="append", help="another domain to decrypt and cache (.example.com for subdomains)")
    return run(parser.parse_args(argv))


if __name__ == "__main__":
    raise SystemExit(main())
