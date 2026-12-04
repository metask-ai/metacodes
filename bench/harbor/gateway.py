from __future__ import annotations

import argparse
import asyncio
import base64
import datetime as dt
import hmac
import ipaddress
import json
import os
import re
import secrets
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import ssl
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Tuple
from urllib.parse import unquote, urlsplit

PROXY_PORT = 3128
STATS_PORT = 3144
LOG_PORT = 3130
HTTP_PORT = 80
TLS_PORT = 443
DNS_PORT = 53
PEER_PORT = 3129
SIBLING_PORT = 3131
HTCP_PORT = 4827
DOWNLOAD_PEER_PORT = 3145
FORWARD_PORT = 3133
FORWARD_BUMP_PORT = 3134
FORWARD_HTTP_PORT = 3135
FORWARD_TOKEN = "forward/authorization"
SANDBOX_POLICIES = "forward/sandbox-policies.json"
SANDBOX_ID = re.compile(r"[A-Za-z0-9_-]{1,128}\Z")
SANDBOX_HEADER = "X-Metacodes-Sandbox"
POLICIES_PATH = "/sandbox-policies/"
PRIVATE_RANGES = ("0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 "
                  "224.0.0.0/3 ::/128 ::1 fc00::/7 fe80::/10")
PEER_NAME = "metacodes-gateway-peer"
RECORD_LIMIT = 5 + 16 * 1024
CHUNK = 64 * 1024
STATS_PATH = "/_stats"
CA_PATH = "/ca.pem"
BUNDLE_PATH = "/bundle.pem"
SYSTEM_BUNDLE = Path("/etc/ssl/certs/ca-certificates.crt")
STATS_FILE = "stats.json"
STATS_INTERVAL = 5.0
DEFAULT_CACHE_MB = 100 * 1024
CERTGEN = "/usr/lib/squid/security_file_certgen"
COUNTERS = ("requests", "hits", "misses", "tunnels", "errors", "bytes_cached", "bytes_fetched",
            "from_siblings", "from_parent", "from_local_caches", "for_peers", "for_sandboxes")
APT_HOSTS = ("deb.debian.org", "security.debian.org", ".archive.ubuntu.com", "security.ubuntu.com", "ports.ubuntu.com")
ROUTES_TTL = 30.0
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
    ".astral.sh", "cloud.r-project.org", "nodejs.org", "downloads.claude.ai",
    "registry-1.docker.io", "production.cloudflare.docker.com", "production.cloudfront.docker.com",
    ".r2.cloudflarestorage.com",
    "ghcr.io", "pkg-containers.githubusercontent.com", ".quay.io", "registry.k8s.io", ".pkg.dev",
)
BLOB_HOSTS = re.compile(r"^(production\.cloud(flare|front)\.docker\.com"
                        r"|docker-images-prod\.6aa30f8b08e16409b46e0173d6de2f56\.r2\.cloudflarestorage\.com"
                        r"|pkg-containers\.githubusercontent\.com|cdn[0-9]*\.quay\.io)$")
BLOB_DIGEST = re.compile(r"sha256[:/](?:[0-9a-f]{2}/)?([0-9a-f]{64})(?:/|$)")
SIGNED_HOSTS = re.compile(r"^(release-assets\.githubusercontent\.com|objects\.githubusercontent\.com"
                          r"|cas-bridge\.xethub\.hf\.co|cdn-lfs[a-z0-9.-]*\.(hf\.co|huggingface\.co))$")
DOMAIN = re.compile(r"^\.?[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$")
SQUID_CONF = """\
http_port {port} ssl-bump generate-host-certificates=on dynamic_cert_mem_cache_size=64MB tls-cert={state}/ca/ca.pem tls-key={state}/ca/ca.key
sslcrtd_program {certgen} -s {state}/ssl_db -M 64MB
sslcrtd_children 16 startup=4 idle=2
tls_outgoing_options cafile={trust}
{resolver}\
http_port {http_port} accel vhost allow-direct
{listen}acl cached_host dstdomain "{conf_dir}/cached-domains"
acl step1 at_step SslBump1
ssl_bump bump step1 cached_host
ssl_bump peek step1
ssl_bump splice all
acl CONNECT method CONNECT
acl fetch method GET HEAD
acl localnet src 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 fc00::/7
{access}http_access allow localhost manager
http_access deny manager
http_access allow localnet
http_access allow localhost
http_access deny all
acl signed dstdom_regex {signed}
acl registry_blobs dstdom_regex {blobs}
store_id_program {python} -I {script} store-id
store_id_children 4 startup=1 idle=1 concurrency=0
store_id_access allow signed
store_id_access allow registry_blobs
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
refresh_pattern ^https://downloads\\.claude\\.ai/claude-code-releases/[0-9]+\\.[0-9]+\\.[0-9]+[^/]*/ 129600 100% 525600 override-expire override-lastmod ignore-reload ignore-no-store ignore-private
refresh_pattern -i \\.metacodes-store-id$ 129600 100% 525600 override-expire override-lastmod ignore-reload ignore-no-store ignore-private
refresh_pattern -i /(Packages|Sources|Release|InRelease|Translation-[^/]*)(\\.(gz|bz2|xz|lzma))?$ 0 0% 0 refresh-ims
refresh_pattern . 0 20% 4320
{links}logformat metacodes %ts %rm %>rd %Ss %>Hs %<st %Sh %>lp %<a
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
    if not parts.hostname:
        return None
    if BLOB_HOSTS.match(parts.hostname):
        digest = BLOB_DIGEST.search(parts.path)
        return f"https://registry-blobs/sha256/{digest.group(1)}.metacodes-store-id" if digest else None
    if not SIGNED_HOSTS.match(parts.hostname) or not parts.query:
        return None
    return f"{parts.scheme}://{parts.hostname}{parts.path}.metacodes-store-id"


class DownloadRoutes:
    def __init__(self, base: str, fetch=None, clock=time.monotonic):
        self.base = base.rstrip("/")
        self.fetch = fetch or self.read_stats
        self.clock = clock
        self.loaded_at: Optional[float] = None
        self.routes: List[Tuple[str, str, "re.Pattern[str]"]] = []

    def read_stats(self) -> Dict:
        with urllib.request.urlopen(self.base + STATS_PATH, timeout=3) as response:
            return json.loads(response.read(4 << 20))

    def current(self) -> List[Tuple[str, str, "re.Pattern[str]"]]:
        if self.loaded_at is None or self.clock() - self.loaded_at >= ROUTES_TTL:
            self.loaded_at = self.clock()
            try:
                served = self.fetch()["routes"]
                self.routes = [(row["upstream"].rstrip("/"), kind, re.compile(row["immutable"]))
                               for kind, row in sorted(served.items())
                               if isinstance(row, dict) and isinstance(row.get("upstream"), str)
                               and isinstance(row.get("immutable"), str)]
            except (OSError, ValueError, KeyError, TypeError, AttributeError, re.error):
                self.routes = []
        return self.routes

    def rewrite(self, url: str) -> Optional[str]:
        for upstream, kind, immutable in self.current():
            if url.startswith(upstream + "/"):
                rest = url[len(upstream) + 1:]
                if immutable.search(rest.partition("?")[0]):
                    return f"{self.base}/{kind}/{rest}"
        return None



def serve_store_id(lines: Iterable[str], out) -> None:
    for line in lines:
        fields = line.split()
        found = store_id(fields[0]) if fields else None
        out.write(f"OK store-id={found}\n" if found else "ERR\n")
        out.flush()


RELAYED_HEADERS = ("Content-Type", "Content-Length", "Last-Modified", "ETag", "Content-Range", "Accept-Ranges")
ASKED_HEADERS = ("Accept", "User-Agent", "Range")


class DownloadCacheHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "metacodes-gateway"

    def log_message(self, *_args):
        pass

    def do_GET(self):
        self.relay()

    def do_HEAD(self):
        self.relay()

    def relay(self) -> None:
        host = self.headers.get("Host") or ""
        asked = [self.path] if self.path.startswith(("http://", "https://")) else \
            [f"{scheme}://{host}{self.path}" for scheme in ("https", "http")]
        target = next(filter(None, map(self.server.routes.rewrite, asked)), None)
        if target is None:
            self.answer(503)
            return
        headers = {name: self.headers[name] for name in ASKED_HEADERS if self.headers.get(name)}
        request = urllib.request.Request(target, method=self.command, headers=headers)
        try:
            response = urllib.request.urlopen(request, timeout=60)
        except urllib.error.HTTPError as error:
            response = error
        except OSError:
            self.answer(503)
            return
        with response:
            self.send_response(response.status)
            for name in RELAYED_HEADERS:
                if response.headers.get(name):
                    self.send_header(name, response.headers[name])
            if not response.headers.get("Content-Length"):
                self.send_header("Connection", "close")
                self.close_connection = True
            self.end_headers()
            if self.command == "HEAD":
                return
            while True:
                chunk = response.read(CHUNK)
                if not chunk:
                    break
                self.wfile.write(chunk)

    def answer(self, status: int) -> None:
        self.send_response(status)
        self.send_header("Content-Length", "0")
        self.end_headers()


def serve_download_cache(state: Path, routes: DownloadRoutes, port: int) -> ThreadingHTTPServer:
    server = ThreadingHTTPServer(("127.0.0.1", port), DownloadCacheHandler)
    server.daemon_threads = True
    server.routes = routes
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(str(state / "peer-server/cert.pem"), str(state / "peer-server/key.pem"))
    server.socket = context.wrap_socket(server.socket, server_side=True)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    return server


def hello_size(data: bytes) -> Optional[int]:
    if len(data) < 5:
        return None
    if data[0] != 0x16:
        return 0
    return 5 + struct.unpack("!H", data[3:5])[0]


def hello_name(record: bytes) -> Optional[str]:
    try:
        if record[5] != 1:
            return None
        at = 9 + 2 + 32
        at += 1 + record[at]
        at += 2 + struct.unpack("!H", record[at:at + 2])[0]
        at += 1 + record[at]
        end = at + 2 + struct.unpack("!H", record[at:at + 2])[0]
        at += 2
        while at + 4 <= end:
            kind, size = struct.unpack("!HH", record[at:at + 4])
            body = record[at + 4:at + 4 + size]
            if kind == 0 and len(body) >= 5 and body[2] == 0:
                length = struct.unpack("!H", body[3:5])[0]
                name = body[5:5 + length].decode("ascii").lower()
                return name if len(name) == length and DOMAIN.match(name) else None
            at += 4 + size
    except (IndexError, struct.error, UnicodeDecodeError):
        return None
    return None


def dns_answer(query: bytes, address: bytes) -> Optional[bytes]:
    try:
        ident, flags, questions = struct.unpack("!HHH", query[:6])
        if flags & 0x8000 or questions != 1:
            return None
        end = 12
        while query[end]:
            end += query[end] + 1
        kind = struct.unpack("!H", query[end + 1:end + 3])[0]
        question = query[12:end + 5]
    except (IndexError, struct.error):
        return None
    answers = b"\xc0\x0c" + struct.pack("!HHIH", 1, 1, 60, 4) + address if kind == 1 else b""
    header = struct.pack("!HHHHHH", ident, 0x8180 | (flags & 0x0100), 1, 1 if answers else 0, 0, 0)
    return header + question + answers


def pipe(left: socket.socket, right: socket.socket) -> None:
    def one_way(source, target):
        try:
            while True:
                chunk = source.recv(CHUNK)
                if not chunk:
                    break
                target.sendall(chunk)
        except OSError:
            pass
        try:
            target.shutdown(socket.SHUT_WR)
        except OSError:
            pass

    other = threading.Thread(target=one_way, args=(right, left), daemon=True)
    other.start()
    one_way(left, right)
    other.join()
    left.close()
    right.close()


def tunnel(client: socket.socket, proxy_port: int) -> None:
    with client:
        client.settimeout(30)
        data = b""
        while True:
            size = hello_size(data)
            if size == 0 or (size is not None and len(data) >= size) or len(data) >= RECORD_LIMIT:
                break
            chunk = client.recv(RECORD_LIMIT - len(data))
            if not chunk:
                return
            data += chunk
        name = hello_name(data) if size else None
        if name is None:
            return
        upstream = socket.create_connection(("127.0.0.1", proxy_port), timeout=30)
        upstream.sendall(f"CONNECT {name}:{TLS_PORT} HTTP/1.1\r\nHost: {name}:{TLS_PORT}\r\n\r\n".encode())
        head = b""
        while b"\r\n\r\n" not in head and len(head) < CHUNK:
            chunk = upstream.recv(CHUNK)
            if not chunk:
                break
            head += chunk
        if head.split(b" ", 2)[1:2] != [b"200"]:
            upstream.close()
            return
        upstream.sendall(data + head.partition(b"\r\n\r\n")[2])
        client.settimeout(None)
        upstream.settimeout(None)
        pipe(client, upstream)


def serve_tls(port: int, proxy_port: int) -> None:
    listener = socket.create_server(("0.0.0.0", port), backlog=256)
    while True:
        conn, _ = listener.accept()
        threading.Thread(target=guarded_tunnel, args=(conn, proxy_port), daemon=True).start()


def guarded_tunnel(conn: socket.socket, proxy_port: int) -> None:
    try:
        tunnel(conn, proxy_port)
    except OSError:
        conn.close()


def serve_dns(port: int, address: str) -> None:
    packed = socket.inet_aton(address)
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("0.0.0.0", port))
    while True:
        query, peer = sock.recvfrom(4096)
        answer = dns_answer(query, packed)
        if answer is not None:
            sock.sendto(answer, peer)


def sandbox_policy(value: Dict) -> Dict:
    if not isinstance(value, dict) or value.get("mode") not in ("open", "deny", "allow"):
        raise ValueError("policy mode must be open, deny or allow")
    mode = value["mode"]
    if set(value) != ({"mode", "domains"} if mode == "allow" else {"mode"}):
        raise ValueError("only allow policies take domains")
    if mode != "allow":
        return {"mode": mode}
    domains = value["domains"]
    if not isinstance(domains, list) or len(domains) > 256:
        raise ValueError("domains must be a list of at most 256 names")
    normalized = []
    for name in domains:
        if not isinstance(name, str) or len(name) > 253 or not DOMAIN.fullmatch(name.lower()) \
                or is_address(name.lstrip(".")) or any(len(label) > 63 for label in name.lstrip(".").split(".")):
            raise ValueError("invalid policy domain")
        normalized.append(name.lower())
    return {"mode": mode, "domains": list(dict.fromkeys(normalized))}


class SandboxPolicies:
    def __init__(self, path: Path):
        self.path = path
        self.lock = threading.Lock()

    def initialize(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        try:
            with self.path.open("x", encoding="ascii") as out:
                out.write("{}\n")
            self.path.chmod(0o644)
        except FileExistsError:
            pass

    def load(self) -> Dict:
        data = json.loads(self.path.read_text(encoding="ascii"))
        if not isinstance(data, dict) or any(not SANDBOX_ID.fullmatch(key) for key in data):
            raise ValueError("invalid sandbox policy registry")
        return {key: sandbox_policy(value) for key, value in data.items()}

    def update(self, sandbox: str, value: Optional[Dict]) -> None:
        if not SANDBOX_ID.fullmatch(sandbox):
            raise ValueError("invalid sandbox id")
        policy = sandbox_policy(value) if value is not None else None
        with self.lock:
            data = self.load()
            if policy is None:
                data.pop(sandbox, None)
            else:
                data[sandbox] = policy
            handle, temporary = tempfile.mkstemp(dir=self.path.parent, prefix=".sandbox-policies-")
            try:
                with os.fdopen(handle, "w", encoding="ascii") as out:
                    json.dump(data, out, sort_keys=True)
                    out.write("\n")
                    out.flush()
                    os.fsync(out.fileno())
                os.chmod(temporary, 0o644)
                os.replace(temporary, self.path)
            finally:
                if os.path.exists(temporary):
                    os.unlink(temporary)

    def policy(self, identity: str) -> Dict:
        if identity != "client" and not (identity.startswith("sb:") and SANDBOX_ID.fullmatch(identity[3:])):
            raise ValueError("invalid sandbox identity")
        data = self.load()
        return data.get(identity[3:], {"mode": "open"}) if identity != "client" else {"mode": "open"}

    def accepts(self, identity: str) -> bool:
        try:
            return self.policy(identity)["mode"] != "deny"
        except (OSError, ValueError, TypeError, UnicodeError):
            return False

    def allows(self, identity: str, host: Optional[str] = None) -> bool:
        try:
            policy = self.policy(identity)
        except (OSError, ValueError, TypeError, UnicodeError):
            return False
        if policy["mode"] == "open":
            return True
        if policy["mode"] == "deny" or host is None:
            return False
        host = host.lower().rstrip(".")
        return any(host == name or name.startswith(".") and (host == name[1:] or host.endswith(name))
                   for name in policy["domains"])


def serve_sandbox_policies(policies: SandboxPolicies, lines: Iterable[str], out) -> None:
    for line in lines:
        fields = [unquote(value) for value in line.split()]
        allowed = len(fields) >= 2 and policies.allows(fields[0], fields[1])
        out.write("OK\n" if allowed else "ERR\n")
        out.flush()


def forward_reply(writer: asyncio.StreamWriter, status: str) -> None:
    writer.write(f"HTTP/1.1 {status}\r\nContent-Length: 0\r\nConnection: close\r\n".encode()
                 + (b'Proxy-Authenticate: Bearer\r\nProxy-Authenticate: Basic realm="metacodes-gateway"\r\n'
                    if status.startswith("407") else b"") + b"\r\n")


def forward_authorized(authorization: bytes, token: bytes) -> bool:
    if hmac.compare_digest(authorization, token):
        return True
    if not token.startswith(b"Bearer "):
        return False
    basic = b"Basic " + base64.b64encode(b"gateway:" + token[len(b"Bearer "):])
    return hmac.compare_digest(authorization, basic)


async def forward_target(reader: asyncio.StreamReader, writer: asyncio.StreamWriter, token: bytes,
                         policies: SandboxPolicies) -> Optional[Tuple[str, str]]:
    lines = (await reader.readuntil(b"\r\n\r\n")).decode("latin-1").split("\r\n")
    headers = {name.strip().lower(): value.strip() for name, _, value in (line.partition(":") for line in lines[1:])}
    if not forward_authorized(headers.get("proxy-authorization", "").encode("latin-1"), token):
        forward_reply(writer, "407 Proxy Authentication Required")
        return None
    names = [line.partition(":")[0].lower() for line in lines[1:] if line]
    if any(not re.fullmatch(r"[!#$%&'*+.^_`|~0-9A-Za-z-]+:[^\r\n]*", line) for line in lines[1:] if line) \
            or any(names.count(name) > 1 for name in ("proxy-authorization", "opensandbox-sandbox-id")):
        forward_reply(writer, "400 Bad Request")
        return None
    sandbox = headers.get("opensandbox-sandbox-id")
    if sandbox is not None and not SANDBOX_ID.fullmatch(sandbox):
        forward_reply(writer, "400 Bad Request")
        return None
    identity = "sb:" + sandbox if sandbox else "client"
    if not policies.accepts(identity):
        forward_reply(writer, "403 Forbidden")
        return None
    request = lines[0].split(" ")
    if len(request) != 3 or request[0] != "CONNECT" or not re.fullmatch(r"[^\s/]+:[0-9]{1,5}", request[1]):
        forward_reply(writer, "400 Bad Request")
        return None
    writer.write(b"HTTP/1.1 200 Connection established\r\n\r\n")
    return request[1], identity


async def forward_upstream(reader: asyncio.StreamReader, target: str, allowed: Iterable[str], identity: str,
                           policies: SandboxPolicies):
    host, _, port = target.rpartition(":")
    if target in allowed:
        return (await asyncio.open_connection(host.strip("[]"), int(port)), b"") if policies.allows(identity) else None
    first = await reader.read(CHUNK)
    if first[:1] != b"\x16":
        while b"\r\n\r\n" not in first:
            if not first or len(first) >= CHUNK:
                return None
            chunk = await reader.read(CHUNK - len(first))
            if not chunk:
                return None
            first += chunk
        head, _, body = first.partition(b"\r\n\r\n")
        lines = head.split(b"\r\n")
        if any(not re.fullmatch(rb"[!#$%&'*+.^_`|~0-9A-Za-z-]+:[^\r\n]*", line) for line in lines[1:]):
            return None
        lines = [lines[0]] + [line for line in lines[1:] if line.partition(b":")[0].lower() != SANDBOX_HEADER.lower().encode()]
        lines.append(f"{SANDBOX_HEADER}: {identity}".encode())
        return await asyncio.open_connection("127.0.0.1", FORWARD_HTTP_PORT), b"\r\n".join(lines) + b"\r\n\r\n" + body
    while True:
        size = hello_size(first)
        if size is None or len(first) >= min(size, RECORD_LIMIT):
            break
        chunk = await reader.read(RECORD_LIMIT - len(first))
        if not chunk:
            return None
        first += chunk
    name = hello_name(first)
    if name is None:
        return None
    upstream = await asyncio.open_connection("127.0.0.1", FORWARD_BUMP_PORT)
    upstream[1].write(f"CONNECT {name}:{port} HTTP/1.1\r\nHost: {name}:{port}\r\n{SANDBOX_HEADER}: {identity}\r\n\r\n".encode())
    if (await upstream[0].readuntil(b"\r\n\r\n")).split(b" ", 2)[1:2] != [b"200"]:
        upstream[1].close()
        return None
    return upstream, first


async def forward_copy(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    try:
        while True:
            chunk = await reader.read(CHUNK)
            if not chunk:
                break
            writer.write(chunk)
            await writer.drain()
        if writer.can_write_eof():
            writer.write_eof()
            return
    except OSError:
        pass
    writer.close()


async def forward_session(reader: asyncio.StreamReader, writer: asyncio.StreamWriter, token: bytes,
                          allowed: Iterable[str], policies: SandboxPolicies) -> None:
    upstream = None
    try:
        target = await asyncio.wait_for(forward_target(reader, writer, token, policies), 30)
        opened = target and await asyncio.wait_for(forward_upstream(reader, target[0], allowed, target[1], policies), 30)
        if opened:
            (upstream_reader, upstream), first = opened
            upstream.write(first)
            await asyncio.gather(forward_copy(reader, upstream), forward_copy(upstream_reader, writer))
    except (OSError, asyncio.TimeoutError, asyncio.IncompleteReadError, asyncio.LimitOverrunError, ValueError):
        pass
    finally:
        for stream in (upstream, writer):
            if stream is not None:
                stream.close()


def ensure_forward_server(state: Path, names: List[str]) -> Path:
    directory = state / "forward"
    directory.mkdir(parents=True, exist_ok=True)
    alt = ",".join(("IP:" if is_address(name) else "DNS:") + name for name in names)
    recorded = directory / "names"
    if not (directory / "cert.pem").is_file() or not recorded.is_file() or recorded.read_text(encoding="ascii") != alt:
        sign(state, names[0], "serverAuth", alt, directory)
        recorded.write_text(alt, encoding="ascii")
    token = state / FORWARD_TOKEN
    if not token.is_file():
        token.write_text("Bearer " + secrets.token_urlsafe(32) + "\n", encoding="ascii")
        token.chmod(0o600)
    return directory


def is_address(name: str) -> bool:
    try:
        ipaddress.ip_address(name)
    except ValueError:
        return False
    return True


async def create_forward_server(port: int, directory: Path, token: bytes, allowed: List[str]) -> asyncio.AbstractServer:
    context = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
    context.load_cert_chain(directory / "cert.pem", directory / "key.pem")
    policies = SandboxPolicies(directory / "sandbox-policies.json")
    policies.initialize()
    return await asyncio.start_server(lambda reader, writer: forward_session(reader, writer, token, allowed, policies),
                                      "0.0.0.0", port, ssl=context, ssl_handshake_timeout=30, backlog=256)


async def forward_server(port: int, directory: Path, token: bytes, allowed: List[str]) -> None:
    server = await create_forward_server(port, directory, token, allowed)
    async with server:
        await server.serve_forever()


def serve_forward(state: Path, names: List[str], allowed: List[str], port: int = FORWARD_PORT) -> None:
    directory = ensure_forward_server(state, names)
    token = (state / FORWARD_TOKEN).read_text(encoding="ascii").strip().encode("latin-1")
    threading.Thread(target=asyncio.run, args=(forward_server(port, directory, token, allowed),), daemon=True).start()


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


def source(hierarchy: str, server: str = "", local_hosts: Iterable[str] = ()) -> Optional[str]:
    if server in set(local_hosts):
        return "from_local_caches"
    if hierarchy.startswith("SIBLING"):
        return "from_siblings"
    if "PARENT" in hierarchy.partition("/")[0]:
        return "from_parent"
    return None


class Stats:
    def __init__(self, path: Path, peer_ports: Iterable[int] = (), local_hosts: Iterable[str] = (),
                 sandbox_ports: Iterable[int] = ()):
        self.path = path
        self.peer_ports = {str(port) for port in peer_ports}
        self.sandbox_ports = {str(port) for port in sandbox_ports}
        self.local_hosts = set(local_hosts)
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
        hierarchy, port, server = (fields[6:9] + ["", "", ""])[:3]
        kind = outcome(status.partition("/")[0], method)
        if kind is None:
            return
        sent = int(size) if size.isdigit() else 0
        origin = source(hierarchy, server, self.local_hosts) if kind == "misses" else None
        with self.lock:
            row = self.domains.setdefault(domain.lower(), {name: 0 for name in COUNTERS})
            row["requests"] += 1
            row[kind] += 1
            if origin:
                row[origin] += 1
            if port in self.peer_ports:
                row["for_peers"] += 1
            if port in self.sandbox_ports:
                row["for_sandboxes"] += 1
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

    def do_PUT(self):
        self.change_policy(False)

    def do_DELETE(self):
        self.change_policy(True)

    def change_policy(self, delete: bool) -> None:
        policies = getattr(self.server, "policies", None)
        if policies is None or not self.path.startswith(POLICIES_PATH):
            self.answer(404, "text/plain", b"not found\n")
            return
        try:
            token = (policies.path.parent / "authorization").read_text(encoding="ascii").strip()
            permitted = ipaddress.ip_address(self.client_address[0]).is_loopback \
                and len(self.headers.get_all("Authorization", [])) == 1 \
                and hmac.compare_digest(self.headers.get("Authorization", "").encode("latin-1"), token.encode("ascii"))
        except (OSError, UnicodeError, ValueError):
            permitted = False
        if not permitted:
            self.answer(403, "text/plain", b"forbidden\n")
            return
        sandbox = self.path[len(POLICIES_PATH):]
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not SANDBOX_ID.fullmatch(sandbox) or not 0 <= length <= 65536 or self.headers.get("Transfer-Encoding"):
                raise ValueError("invalid request")
            self.connection.settimeout(10)
            value = None if delete else sandbox_policy(json.loads(self.rfile.read(length)))
        except (OSError, ValueError, TypeError):
            self.answer(400, "text/plain", b"invalid sandbox policy\n")
            return
        try:
            policies.update(sandbox, value)
        except (OSError, ValueError, TypeError, UnicodeError):
            self.answer(503, "text/plain", b"policy registry unavailable\n")
            return
        self.answer(204, "application/json", b"")

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == STATS_PATH:
            body = json.dumps({**self.server.stats.snapshot(), "ca": self.server.ca, "proxy_port": self.server.proxy_port,
                               "address": self.server.address, "cached_domains": self.server.cached,
                               "peers": self.server.peers}).encode()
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


def sign(state: Path, name: str, usage: str, alt: Optional[str], directory: Path) -> None:
    config = directory / "openssl.cnf"
    config.write_text("[req]\ndistinguished_name = dn\n[dn]\n[ext]\nbasicConstraints = critical,CA:FALSE\n"
                      "subjectKeyIdentifier = hash\nauthorityKeyIdentifier = keyid,issuer\n"
                      f"extendedKeyUsage = {usage}\n" + (f"subjectAltName = {alt}\n" if alt else ""), encoding="ascii")
    key, request, cert = directory / "key.pem", directory / "request.pem", directory / "cert.pem"
    subprocess.run(["openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=" + name,
                    "-config", str(config), "-keyout", str(key), "-out", str(request)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    subprocess.run(["openssl", "x509", "-req", "-in", str(request), "-CA", str(state / "ca/ca.pem"),
                    "-CAkey", str(state / "ca/ca.key"), "-set_serial", str(int.from_bytes(os.urandom(8), "big")),
                    "-days", "3650", "-sha256", "-extfile", str(config), "-extensions", "ext", "-out", str(cert)],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    key.chmod(0o600)


def ensure_peer_server(state: Path) -> None:
    directory = state / "peer-server"
    if not (directory / "cert.pem").is_file():
        directory.mkdir(parents=True, exist_ok=True)
        sign(state, PEER_NAME, "serverAuth", "DNS:" + PEER_NAME, directory)


def issue_client(state: Path, name: str, out) -> None:
    if not re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$", name):
        raise SystemExit("invalid peer name " + name)
    ensure_ca(state)
    with tempfile.TemporaryDirectory() as temporary:
        directory = Path(temporary)
        sign(state, name, "clientAuth", None, directory)
        out.write((directory / "cert.pem").read_text(encoding="ascii") + (directory / "key.pem").read_text(encoding="ascii"))


def local_links(state: Path, download_hosts: Iterable[str], apt_cache: Optional[str]) -> str:
    links = ""
    download_hosts = list(download_hosts)
    if download_hosts:
        links += (f"acl download_hosts dstdomain {' '.join(download_hosts)}\n"
                  f"cache_peer 127.0.0.1 parent {DOWNLOAD_PEER_PORT} 0 no-query no-digest connect-timeout=2 "
                  f"name=download_cache tls tls-cafile={state.as_posix()}/ca/ca.pem tls-domain={PEER_NAME}\n"
                  "cache_peer_access download_cache allow fetch download_hosts\n"
                  "cache_peer_access download_cache deny all\nretry_on_error on\n")
    if apt_cache:
        host, _, port = apt_cache.rpartition(":")
        links += (f"acl apt_hosts dstdomain {' '.join(APT_HOSTS)}\n"
                  f"cache_peer {host} parent {port} 0 no-query no-digest connect-timeout=2 connect-fail-limit=2 "
                  "name=apt_cache\ncache_peer_access apt_cache allow fetch apt_hosts\ncache_peer_access apt_cache deny all\n")
    return links


def peer_sections(state: Path, serve_peers: Optional[int], parent: Optional[str], siblings: List[str],
                  local: str = "") -> Dict[str, str]:
    root = state.as_posix()
    listen = access = ""
    links = local
    if serve_peers:
        listen += (f"https_port {PEER_PORT} name=peers accel vhost allow-direct tls-cert={root}/peer-server/cert.pem "
                   f"tls-key={root}/peer-server/key.pem clientca={root}/ca/ca.pem\n")
        access += ("acl peer_port myportname peers\nhttp_access deny peer_port !fetch\n"
                   "http_access deny peer_port !cached_host\nhttp_access allow peer_port\n")
    if siblings:
        listen += (f"http_port {SIBLING_PORT} name=siblings ssl-bump generate-host-certificates=on "
                   f"dynamic_cert_mem_cache_size=64MB tls-cert={root}/ca/ca.pem tls-key={root}/ca/ca.key\n"
                   f"htcp_port {HTCP_PORT}\n")
        access += (f"acl siblings src {' '.join(siblings)}\nacl sibling_port myportname siblings\n"
                   "http_access allow sibling_port siblings\nhttp_access deny sibling_port\n"
                   "miss_access deny siblings\nmiss_access allow all\n"
                   "htcp_access allow siblings\nhtcp_access deny all\n")
        links += "".join(f"cache_peer {address} sibling {SIBLING_PORT} {HTCP_PORT} htcp no-digest connect-timeout=2 "
                         f"name=sibling{index}\ncache_peer_access sibling{index} allow fetch\n"
                         f"cache_peer_access sibling{index} deny all\n" for index, address in enumerate(siblings))
    if parent:
        host, _, port = parent.rpartition(":")
        access += f'acl parent_domains dstdomain "{root}/peers/parent-domains"\n'
        links += (f"cache_peer {host} parent {port} 0 no-query no-digest default connect-timeout=5 connect-fail-limit=2 name=parent tls "
                  f"tls-cafile={root}/peers/parent-ca.pem tls-cert={root}/peers/client.pem "
                  f"tls-key={root}/peers/client.key tls-domain={PEER_NAME}\n"
                  "cache_peer_access parent allow fetch parent_domains\ncache_peer_access parent deny all\n")
    if links:
        links += "minimum_direct_rtt 0\nminimum_direct_hops 0\n"
    return {"listen": listen, "access": access, "links": links}


def forward_sections(state: Path) -> Dict[str, str]:
    root = state.as_posix()
    return {"listen": (f"http_port 127.0.0.1:{FORWARD_BUMP_PORT} name=forward ssl-bump generate-host-certificates=on "
                       f"dynamic_cert_mem_cache_size=64MB tls-cert={root}/ca/ca.pem tls-key={root}/ca/ca.key\n"
                       f"http_port 127.0.0.1:{FORWARD_HTTP_PORT} name=forward_http accel vhost allow-direct\n"),
            "access": ("acl forward_in myportname forward forward_http\n"
                       "acl sandbox_bound note sandbox\n"
                       f'acl sandbox_bind annotate_client sandbox="%{{{SANDBOX_HEADER}}}>h"\n'
                       "http_access deny forward_in !sandbox_bound !sandbox_bind\n"
                       f"external_acl_type sandbox_policy ttl=0 negative_ttl=0 children-max=8 children-startup=2 "
                       f"%{{sandbox}}note %>rd {sys.executable} -I {Path(__file__).resolve().as_posix()} "
                       f"sandbox-policy {state.as_posix()}/{SANDBOX_POLICIES}\n"
                       "acl sandbox_allowed external sandbox_policy\n"
                       f"request_header_access {SANDBOX_HEADER} deny all\n"
                       f"acl private_dst dst {PRIVATE_RANGES}\n"
                       "acl address_host dstdom_regex -n -i ^[0-9.]+$ ^\\[?[0-9a-f.]*:[0-9a-f:.]*\\]?$\n"
                       "http_access deny forward_in manager\nhttp_access deny forward_in address_host\n"
                       "http_access deny forward_in private_dst\n"
                       "http_access allow forward_in sandbox_allowed\n"
                       "http_access deny forward_in\n")}


def squid_conf(state: Path, conf_dir: Path, cache_mb: int, port: int, log_port: int, http_port: int = HTTP_PORT,
               serve_peers: Optional[int] = None, parent: Optional[str] = None, siblings: Iterable[str] = (),
               download_hosts: Iterable[str] = (), apt_cache: Optional[str] = None, forward: bool = False,
               resolver: str = "") -> str:
    siblings = list(siblings)
    trust = (state / "peers/trust.pem").as_posix() if siblings else SYSTEM_BUNDLE.as_posix()
    peers = peer_sections(state, serve_peers, parent, siblings, local_links(state, download_hosts, apt_cache))
    if forward:
        sections = forward_sections(state)
        peers = {**peers, "listen": peers["listen"] + sections["listen"], "access": sections["access"] + peers["access"]}
    return SQUID_CONF.format(port=port, http_port=http_port, state=state.as_posix(), conf_dir=conf_dir.as_posix(),
                             certgen=CERTGEN, cache_mb=cache_mb, signed=SIGNED_HOSTS.pattern, blobs=BLOB_HOSTS.pattern,
                             python=sys.executable, resolver=resolver,
                             script=Path(__file__).resolve().as_posix(), log_port=log_port, trust=trust, **peers)


def peer_files(state: Path, parent: Optional[str], siblings: List[str]) -> None:
    peers = state / "peers"
    needed = (["parent-ca.pem", "client.pem", "client.key", "parent-domains"] if parent else []) + (["sibling-cas.pem"] if siblings else [])
    missing = [name for name in needed if not (peers / name).is_file()]
    if missing:
        raise SystemExit("missing " + ", ".join(str(peers / name) for name in missing) + " (written by bench setup)")
    if siblings:
        (peers / "trust.pem").write_text(SYSTEM_BUNDLE.read_text(encoding="ascii").rstrip("\n") + "\n"
                                         + (peers / "sibling-cas.pem").read_text(encoding="ascii"), encoding="ascii")


def peer(value: str) -> Tuple[str, str]:
    name, separator, address = value.partition("=")
    if not separator or not re.match(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$", name) or not address:
        raise argparse.ArgumentTypeError("expected NAME=ADDRESS, got " + value)
    return name, address


def forward_name(value: str) -> str:
    if not (is_address(value) or DOMAIN.match(value.lower())):
        raise argparse.ArgumentTypeError("expected an IP address or DNS name, got " + value)
    return value.lower()


def forward_allow(value: str) -> str:
    host, _, port = value.rpartition(":")
    if not (is_address(host.strip("[]")) and port.isdigit() and 1 <= int(port) <= 65535):
        raise argparse.ArgumentTypeError("expected IP:PORT, got " + value)
    return value


def resolve(addresses: Iterable[str]) -> List[str]:
    return [socket.gethostbyname(address) for address in addresses]


def system_resolver(path: Path = Path("/etc/resolv.conf")) -> str:
    try:
        lines = path.read_text(encoding="ascii").splitlines()
    except (OSError, UnicodeError):
        return ""
    servers = []
    for line in lines:
        fields = line.split()
        if len(fields) >= 2 and fields[0] == "nameserver" and is_address(fields[1]):
            servers.append(fields[1])
    return "dns_nameservers " + " ".join(dict.fromkeys(servers)) + "\n" if servers else ""


def prepare(state: Path, conf_dir: Path, domains: List[str], cache_mb: int, port: int, log_port: int,
            serve_peers: Optional[int] = None, parent: Optional[str] = None, siblings: Iterable[str] = (),
            download_hosts: Iterable[str] = (), apt_cache: Optional[str] = None, forward: bool = False) -> Path:
    download_hosts = list(download_hosts)
    siblings = list(siblings)
    peer_files(state, parent, siblings)
    if serve_peers or download_hosts:
        ensure_peer_server(state)
    conf_dir.mkdir(parents=True, exist_ok=True)
    (conf_dir / "cached-domains").write_text("".join(d + "\n" for d in domains), encoding="ascii")
    conf = conf_dir / "squid.conf"
    conf.write_text(squid_conf(state, conf_dir, cache_mb, port, log_port, serve_peers=serve_peers, parent=parent,
                               download_hosts=download_hosts, apt_cache=apt_cache, forward=forward,
                               siblings=siblings, resolver=system_resolver()), encoding="ascii")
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
    siblings = resolve(address for _, address in args.sibling or [])
    download_hosts = (args.download_host or []) if args.download_cache else []
    local_hosts = (["127.0.0.1"] if download_hosts else []) + ([args.apt_cache.rpartition(":")[0]] if args.apt_cache else [])
    stats = Stats(state / STATS_FILE, [PEER_PORT, SIBLING_PORT], resolve(local_hosts),
                  [FORWARD_BUMP_PORT, FORWARD_HTTP_PORT])
    LogReceiver(stats, args.log_port).start()
    server = ThreadingHTTPServer(("0.0.0.0", args.stats_port), StatsHandler)
    server.daemon_threads = True
    server.policies = SandboxPolicies(state / SANDBOX_POLICIES) if args.forward_port else None
    if server.policies is not None:
        server.policies.initialize()
    server.stats, server.ca, server.proxy_port, server.cached = stats, ca, args.port, domains
    server.address = args.address
    server.peers = {"spec": args.spec_json,
                    "serve_port": args.serve_peers, "parent": args.parent[0] if args.parent else None,
                    "siblings": [name for name, _ in args.sibling or []],
                    "parent_domains": (state / "peers/parent-domains").read_text(encoding="ascii").split()
                    if args.parent else None,
                    "local_caches": {"download": args.download_cache, "apt": args.apt_cache},
                    "forward": {"port": args.forward_port, "names": args.forward_name,
                                "allowed": args.forward_allow or []} if args.forward_port else None}
    server.bundle = SYSTEM_BUNDLE.read_text(encoding="ascii").rstrip("\n") + "\n" + ca
    threading.Thread(target=server.serve_forever, daemon=True).start()
    conf = prepare(state, Path(args.conf_dir), domains, args.cache_mb, args.port, args.log_port,
                   serve_peers=args.serve_peers, parent=args.parent[1] if args.parent else None, siblings=siblings,
                   download_hosts=download_hosts, apt_cache=args.apt_cache, forward=bool(args.forward_port))
    if download_hosts:
        serve_download_cache(state, DownloadRoutes(args.download_cache), DOWNLOAD_PEER_PORT)
    if args.forward_port:
        serve_forward(state, args.forward_name, args.forward_allow or [])
    squid = subprocess.Popen(["squid", "-N", "-f", str(conf)])
    if args.address:
        threading.Thread(target=serve_dns, args=(DNS_PORT, args.address), daemon=True).start()
        threading.Thread(target=serve_tls, args=(TLS_PORT, args.port), daemon=True).start()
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
    if argv[:1] == ["sandbox-policy"] and len(argv) == 2:
        serve_sandbox_policies(SandboxPolicies(Path(argv[1])), sys.stdin, sys.stdout)
        return 0
    if argv[:1] == ["store-id"]:
        serve_store_id(sys.stdin, sys.stdout)
        return 0
    if argv[:1] == ["issue-client"] and len(argv) in (2, 3):
        issue_client(Path(argv[2] if len(argv) == 3 else "/var/spool/metacodes-gateway"), argv[1], sys.stdout)
        return 0
    parser = argparse.ArgumentParser(prog="gateway")
    parser.add_argument("--state", default="/var/spool/metacodes-gateway")
    parser.add_argument("--conf-dir", default="/etc/squid/metacodes")
    parser.add_argument("--port", type=int, default=PROXY_PORT)
    parser.add_argument("--stats-port", type=int, default=STATS_PORT)
    parser.add_argument("--log-port", type=int, default=LOG_PORT)
    parser.add_argument("--cache-mb", type=int, default=DEFAULT_CACHE_MB)
    parser.add_argument("--spec-json", type=json.loads, help="executor configuration installed by bench setup")
    parser.add_argument("--address", help="this gateway's address on the task network: every name resolves to it")
    parser.add_argument("--serve-peers", type=int, metavar="HOST_PORT",
                        help=f"serve other gateways on {PEER_PORT}, published as HOST_PORT (TLS, client certificates)")
    parser.add_argument("--parent", type=peer, help="NAME=HOST:PORT of the gateway to ask before the origin")
    parser.add_argument("--sibling", type=peer, action="append",
                        help="NAME=HOST of a gateway on the same LAN whose cache is asked first (HTCP)")
    parser.add_argument("--download-cache", help="URL of the executor's download cache: mirror files it routes are fetched through it")
    parser.add_argument("--download-host", action="append", help="a mirror host the download cache routes")
    parser.add_argument("--apt-cache", help="HOST:PORT of the executor's apt cache, asked for Debian and Ubuntu archives")
    parser.add_argument("--forward-port", type=int, metavar="HOST_PORT",
                        help=f"accept authenticated CONNECT tunnels from OpenSandbox egress on {FORWARD_PORT}, "
                             "published as HOST_PORT (TLS)")
    parser.add_argument("--forward-name", type=forward_name, action="append",
                        help="an address or DNS name sandboxes reach the forward port by (certificate names)")
    parser.add_argument("--forward-allow", type=forward_allow, action="append",
                        help="IP:PORT tunnelled as is, without a hostname (for example the relay)")
    parser.add_argument("--cache", action="append", help="another domain to decrypt and cache (.example.com for subdomains)")
    args = parser.parse_args(argv)
    if args.forward_port and not args.forward_name:
        parser.error("--forward-port needs at least one --forward-name")
    return run(args)


if __name__ == "__main__":
    raise SystemExit(main())
