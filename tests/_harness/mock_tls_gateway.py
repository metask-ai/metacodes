#!/usr/bin/env python3
import base64
import hashlib
import json
import os
import ssl
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer

ANTHROPIC_STREAM = (
    'data: {"type":"message_start","message":{"id":"msg_1","role":"assistant","model":"x","usage":{"input_tokens":0,"output_tokens":0}}}\n\n'
    'data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}\n\n'
    'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"ok"}}\n\n'
    'data: {"type":"content_block_stop","index":0}\n\n'
    'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":0}}\n\n'
    'data: {"type":"message_stop"}\n\n'
).encode()

OPENAI_STREAM = (
    'data: {"choices":[{"delta":{"role":"assistant","content":"ok"}}]}\n\n'
    'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\n'
    "data: [DONE]\n\n"
).encode()

TOKEN_EXPIRED = b'{"error":{"code":"token_expired","message":"token expired","type":"token_expired"}}'
NOT_JSON = b'{"error":{"code":"invalid_request","message":"request body is not JSON with a model","type":"invalid_request"}}'


def identity(directory):
    config = os.path.join(directory, "openssl.cnf")
    key = os.path.join(directory, "key.pem")
    cert = os.path.join(directory, "cert.pem")
    with open(config, "w") as stream:
        stream.write("[req]\ndistinguished_name=dn\nx509_extensions=peer\n[dn]\n[peer]\n"
                     "basicConstraints=critical,CA:TRUE\nsubjectAltName=DNS:127.0.0.1,IP:127.0.0.1\n")
    subprocess.run(["openssl", "req", "-x509", "-config", config, "-newkey", "rsa:2048", "-sha256", "-days", "2",
                    "-nodes", "-subj", "/CN=metacodes-test-gateway", "-keyout", key, "-out", cert],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    with open(cert) as stream:
        der = ssl.PEM_cert_to_DER_cert(stream.read())
    return context, base64.urlsafe_b64encode(der).rstrip(b"=").decode("ascii")


class Gateway(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    refused_paths = set()

    def log_message(self, *args):
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        try:
            parsed = json.loads(body)
            valid = isinstance(parsed, dict) and bool(parsed.get("model"))
        except ValueError:
            valid = False
        credential = self.headers.get("x-api-key") or self.headers.get("Authorization", "").removeprefix("Bearer ")
        print("REQUEST", self.path, len(body), hashlib.sha256(body).hexdigest(),
              "json" if valid else "not-json", credential[:15] or "-", flush=True)
        if self.path not in Gateway.refused_paths:
            Gateway.refused_paths.add(self.path)
            return self.reply(401, "application/json", TOKEN_EXPIRED)
        if not valid:
            return self.reply(400, "application/json", NOT_JSON)
        stream = OPENAI_STREAM if self.path.endswith("/chat/completions") else ANTHROPIC_STREAM
        self.reply(200, "text/event-stream", stream)

    def reply(self, status, content_type, body):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def main():
    with tempfile.TemporaryDirectory() as directory:
        context, certificate = identity(directory)
        server = HTTPServer(("127.0.0.1", 0), Gateway)
        server.socket = context.wrap_socket(server.socket, server_side=True)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        print(server.server_address[1], certificate, flush=True)
        sys.stdin.read()


if __name__ == "__main__":
    main()
