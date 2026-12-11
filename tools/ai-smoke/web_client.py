"""A browserless client for the zaif web gateway (stdlib only).

The gateway speaks HTTP for the page, the assets and the JSON endpoints, and
RFC 6455 for the terminal. These helpers do just enough of both to drive it
from a test: an HTTP GET, a WebSocket handshake, masked text frames out and
unmasked frames in.
"""
import base64
import json
import os
import socket
import struct
import time
from http.client import HTTPConnection


def free_port():
    """A port nothing is listening on right now."""
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def wait_for(predicate, seconds=10.0, interval=0.05):
    """Poll until predicate() is true; False when it never is."""
    deadline = time.time() + seconds
    while time.time() < deadline:
        try:
            if predicate():
                return True
        except OSError:
            pass
        time.sleep(interval)
    return False


def http_get(port, path, timeout=5):
    """(status, body) of a GET, or (0, "") when the gateway is not there."""
    try:
        conn = HTTPConnection("127.0.0.1", port, timeout=timeout)
        conn.request("GET", path)
        resp = conn.getresponse()
        body = resp.read().decode("utf-8", "replace")
        status = resp.status
        conn.close()
        return status, body
    except OSError:
        return 0, ""


def token_for(cache_dir, session):
    """The token of a session, read from the file the gateway checks."""
    path = os.path.join(cache_dir, "web", "tokens", session + ".json")
    with open(path) as f:
        return json.load(f)["token"]


def _handshake(port, path):
    sock = socket.create_connection(("127.0.0.1", port), timeout=5)
    key = base64.b64encode(os.urandom(16)).decode()
    request = (
        "GET %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\nUpgrade: websocket\r\n"
        "Connection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n"
        % (path, port, key)
    )
    sock.sendall(request.encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = sock.recv(4096)
        if not chunk:
            sock.close()
            return None, b"", b""
        buf += chunk
    head, rest = buf.split(b"\r\n\r\n", 1)
    return sock, head.split(b"\r\n")[0].decode(), rest


def upgrade_status(port, path):
    """The status line of a WebSocket upgrade attempt, without connecting."""
    sock, status, _ = _handshake(port, path)
    if sock is not None:
        sock.close()
    return status


class WsClient:
    """One WebSocket connection: send JSON, read frames."""

    def __init__(self, port, path):
        sock, status, rest = _handshake(port, path)
        if sock is None:
            raise RuntimeError("the gateway closed the connection during the upgrade")
        if " 101" not in status:
            sock.close()
            raise RuntimeError("upgrade refused: %s" % status)
        self.sock = sock
        self.buf = rest

    def send(self, obj, opcode=0x1):
        payload = obj if isinstance(obj, bytes) else json.dumps(obj).encode()
        header = bytes([0x80 | opcode])
        n = len(payload)
        if n < 126:
            header += bytes([0x80 | n])
        elif n < 65536:
            header += bytes([0x80 | 126]) + struct.pack(">H", n)
        else:
            header += bytes([0x80 | 127]) + struct.pack(">Q", n)
        mask = os.urandom(4)
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        self.sock.sendall(header + mask + masked)

    def _take_frame(self):
        """Pop one buffered frame as (opcode, payload), or None if incomplete."""
        if len(self.buf) < 2:
            return None
        b0, b1 = self.buf[0], self.buf[1]
        masked = bool(b1 & 0x80)
        length = b1 & 0x7F
        offset = 2
        if length == 126:
            if len(self.buf) < 4:
                return None
            length = struct.unpack(">H", self.buf[2:4])[0]
            offset = 4
        elif length == 127:
            if len(self.buf) < 10:
                return None
            length = struct.unpack(">Q", self.buf[2:10])[0]
            offset = 10
        mask = b""
        if masked:
            if len(self.buf) < offset + 4:
                return None
            mask = self.buf[offset:offset + 4]
            offset += 4
        if len(self.buf) < offset + length:
            return None
        payload = self.buf[offset:offset + length]
        if masked:
            payload = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        self.buf = self.buf[offset + length:]
        return (b0 & 0x0F, payload)

    def frames(self, seconds):
        """Yield (opcode, payload) for frames arriving within "seconds"."""
        deadline = time.time() + seconds
        while True:
            frame = self._take_frame()
            if frame is not None:
                yield frame
                continue
            remaining = deadline - time.time()
            if remaining <= 0:
                return
            self.sock.settimeout(min(remaining, 0.25))
            try:
                chunk = self.sock.recv(65536)
            except socket.timeout:
                continue
            except OSError:
                return
            if not chunk:
                return
            self.buf += chunk

    def read_until(self, needle, seconds):
        """Text of every frame until one contains needle (or the time is up)."""
        want = needle.encode() if isinstance(needle, str) else needle
        out = b""
        for opcode, payload in self.frames(seconds):
            if opcode == 0x8:
                break
            out += payload
            if want in out:
                break
        return out.decode("utf-8", "replace")

    def read_text(self, seconds):
        """Text of every frame that arrives within "seconds"."""
        out = b""
        for opcode, payload in self.frames(seconds):
            if opcode == 0x8:
                break
            out += payload
        return out.decode("utf-8", "replace")

    def close(self):
        try:
            self.send(b"", opcode=0x8)
        except OSError:
            pass
        try:
            self.sock.close()
        except OSError:
            pass
