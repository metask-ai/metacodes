#!/usr/bin/env python3
import base64
import os
import selectors
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import traceback

try:
    import ssl
except ImportError:
    ssl = None

ENDINGS = ("close_notify", "cut_record")
BUFFER_LIMIT = 256 * 1024
HANDSHAKE_SECONDS = 15
CUT_RECORD = b"\x17\x03\x03\x00\x40" + b"\x00" * 16
PEER_CONFIG = (
    "[req]\n"
    "distinguished_name=dn\n"
    "x509_extensions=peer\n"
    "prompt=no\n"
    "[dn]\n"
    "CN=metacodes-test-tls-front\n"
    "[peer]\n"
    "basicConstraints=critical,CA:TRUE\n"
    "subjectAltName=DNS:127.0.0.1,DNS:localhost,DNS:api.example.test,IP:127.0.0.1\n"
)


def say(line):
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


def identity(directory, openssl_name):
    openssl = shutil.which(openssl_name)
    if openssl is None:
        return None
    config = os.path.join(directory, "peer.cnf")
    key = os.path.join(directory, "key.pem")
    cert = os.path.join(directory, "cert.pem")
    with open(config, "w") as stream:
        stream.write(PEER_CONFIG)
    argv = [openssl, "req", "-x509", "-config", config, "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "2",
            "-keyout", key, "-out", cert]
    done = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    if done.returncode != 0:
        raise RuntimeError("openssl req exited %d: %s" % (done.returncode, done.stderr.decode(errors="replace").strip()))
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    with open(cert) as stream:
        der = ssl.PEM_cert_to_DER_cert(stream.read())
    return context, base64.urlsafe_b64encode(der).rstrip(b"=").decode("ascii")


def reset(sock):
    try:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    except OSError:
        pass
    sock.close()


class Relay:
    def __init__(self, client, backend_port, context, ending):
        self.client = client
        self.backend_port = backend_port
        self.ending = ending
        self.incoming = ssl.MemoryBIO()
        self.outgoing = ssl.MemoryBIO()
        self.tls = context.wrap_bio(self.incoming, self.outgoing, server_side=True)
        self.backend = None
        self.to_client = bytearray()
        self.to_backend = bytearray()
        self.client_done = False
        self.backend_done = False

    def run(self):
        try:
            if not self.handshake():
                self.client.close()
                return
            self.backend = socket.create_connection(("127.0.0.1", self.backend_port))
        except OSError:
            reset(self.client)
            return
        try:
            self.client.setblocking(False)
            self.backend.setblocking(False)
            self.decrypt()
            outcome = self.pump()
        except Exception:
            traceback.print_exc()
            reset(self.client)
            reset(self.backend)
            return
        self.finish(outcome)

    def handshake(self):
        self.client.settimeout(HANDSHAKE_SECONDS)
        while True:
            try:
                self.tls.do_handshake()
                self.client.sendall(self.outgoing.read())
                return True
            except ssl.SSLWantReadError:
                self.client.sendall(self.outgoing.read())
                data = self.client.recv(65536)
                if not data:
                    return False
                self.incoming.write(data)

    def decrypt(self):
        while True:
            try:
                plain = self.tls.read(65536)
            except ssl.SSLWantReadError:
                break
            except ssl.SSLZeroReturnError:
                self.client_done = True
                break
            if not plain:
                self.client_done = True
                break
            self.to_backend += plain
        self.to_client += self.outgoing.read()

    def encrypt(self, data):
        view = memoryview(data)
        while view:
            written = self.tls.write(view)
            view = view[written:]
        self.to_client += self.outgoing.read()

    def pump(self):
        selector = selectors.DefaultSelector()
        try:
            while True:
                if self.backend_done and not self.to_client:
                    return "backend_ended"
                if self.client_done and not self.to_backend:
                    return "client_ended"
                client_events = 0
                if not self.client_done and len(self.to_backend) < BUFFER_LIMIT:
                    client_events |= selectors.EVENT_READ
                if self.to_client:
                    client_events |= selectors.EVENT_WRITE
                backend_events = 0
                if not self.backend_done and len(self.to_client) < BUFFER_LIMIT:
                    backend_events |= selectors.EVENT_READ
                if self.to_backend:
                    backend_events |= selectors.EVENT_WRITE
                for sock, events in ((self.client, client_events), (self.backend, backend_events)):
                    try:
                        selector.unregister(sock)
                    except KeyError:
                        pass
                    if events:
                        selector.register(sock, events)
                for key, mask in selector.select():
                    if key.fileobj is self.client:
                        failed = self.serve_client(mask)
                        if failed:
                            return "client_failed"
                    else:
                        failed = self.serve_backend(mask)
                        if failed:
                            return "backend_failed"
        finally:
            selector.close()

    def serve_client(self, mask):
        try:
            if mask & selectors.EVENT_WRITE:
                sent = self.client.send(self.to_client)
                del self.to_client[:sent]
            if mask & selectors.EVENT_READ:
                data = self.client.recv(65536)
                if not data:
                    self.client_done = True
                    return False
                self.incoming.write(data)
                self.decrypt()
        except (BlockingIOError, InterruptedError):
            return False
        except ssl.SSLError:
            return True
        except OSError:
            return True
        return False

    def serve_backend(self, mask):
        try:
            if mask & selectors.EVENT_WRITE:
                sent = self.backend.send(self.to_backend)
                del self.to_backend[:sent]
            if mask & selectors.EVENT_READ:
                data = self.backend.recv(65536)
                if not data:
                    self.backend_done = True
                    return False
                self.encrypt(data)
        except (BlockingIOError, InterruptedError):
            return False
        except OSError:
            return True
        return False

    def flush_client(self):
        self.client.setblocking(True)
        self.client.settimeout(HANDSHAKE_SECONDS)
        try:
            self.client.sendall(self.to_client)
        except OSError:
            pass

    def finish(self, outcome):
        if outcome == "backend_failed":
            self.flush_client()
            reset(self.client)
            self.backend.close()
            return
        if outcome == "client_failed":
            reset(self.backend)
            self.client.close()
            return
        if outcome == "client_ended":
            self.backend.close()
            self.client.close()
            return
        self.backend.close()
        self.flush_client()
        try:
            if self.ending == "close_notify":
                try:
                    self.tls.unwrap()
                except ssl.SSLError:
                    pass
                self.client.sendall(self.outgoing.read())
            else:
                self.client.sendall(CUT_RECORD)
        except OSError:
            pass
        self.client.close()


def serve(listener, backend_port, context, ending):
    while True:
        try:
            client, _ = listener.accept()
        except OSError:
            return
        threading.Thread(target=Relay(client, backend_port, context, ending).run, daemon=True).start()


def main():
    if len(sys.argv) != 4 or sys.argv[2] not in ENDINGS:
        say("FAIL usage: tls_front.py <backend port> <%s> <openssl>" % "|".join(ENDINGS))
        return 2
    backend_port = int(sys.argv[1])
    ending = sys.argv[2]
    openssl_name = sys.argv[3]
    if ssl is None:
        say("SKIP python3 has no ssl module")
        return 0
    with tempfile.TemporaryDirectory() as directory:
        try:
            made = identity(directory, openssl_name)
        except Exception as error:
            say("FAIL certificate: %s" % error)
            return 1
    if made is None:
        say("SKIP %s is not on PATH" % openssl_name)
        return 0
    context, certificate = made
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.bind(("127.0.0.1", 0))
    listener.listen(64)
    threading.Thread(target=serve, args=(listener, backend_port, context, ending), daemon=True).start()
    say("READY %d %s" % (listener.getsockname()[1], certificate))
    sys.stdin.buffer.read()
    os._exit(0)


if __name__ == "__main__":
    sys.exit(main())
