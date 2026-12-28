#!/usr/bin/env python3
"""Local loopback HTTP proxy that forwards to an upstream HTTP or SOCKS5 proxy.

Upstream credentials are read from a file and never accepted on argv, so they
do not appear in process listings or shell history. The listener binds to
loopback only.
"""

from __future__ import annotations

import argparse
import base64
import os
import select
import socket
import struct
import sys
import threading
from typing import Optional, Tuple
from urllib.parse import unquote, urlparse


BUF = 65536
CONNECT_TIMEOUT = 20


class Upstream:
    def __init__(self, scheme: str, host: str, port: int, username: str, password: str):
        self.scheme = scheme
        self.host = host
        self.port = port
        self.username = username
        self.password = password

    @property
    def has_auth(self) -> bool:
        return bool(self.username or self.password)

    def basic_token(self) -> str:
        raw = f"{self.username}:{self.password}".encode("utf-8")
        return base64.b64encode(raw).decode("ascii")


def parse_upstream_url(url: str) -> Upstream:
    parsed = urlparse(url.strip())
    scheme = (parsed.scheme or "").lower()
    if scheme in ("socks5h", "socks"):
        scheme = "socks5"
    if scheme not in ("http", "https", "socks5"):
        raise ValueError(f"unsupported upstream scheme: {scheme or '<empty>'}")
    if not parsed.hostname:
        raise ValueError("upstream URL is missing a host")
    port = parsed.port
    if port is None:
        port = 443 if scheme == "https" else 1080 if scheme == "socks5" else 80
    username = unquote(parsed.username) if parsed.username else ""
    password = unquote(parsed.password) if parsed.password else ""
    return Upstream(scheme, parsed.hostname, port, username, password)


def load_upstream_file(path: str) -> Upstream:
    with open(path, "r", encoding="utf-8") as fh:
        for raw in fh:
            line = raw.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("UPSTREAM="):
                line = line.split("=", 1)[1].strip().strip("'\"")
            return parse_upstream_url(line)
    raise ValueError(f"no upstream URL found in {path}")


def recv_until(sock: socket.socket, marker: bytes, limit: int = 65536) -> bytes:
    data = b""
    while marker not in data:
        chunk = sock.recv(4096)
        if not chunk:
            break
        data += chunk
        if len(data) > limit:
            raise OSError("request headers too large")
    return data


def relay(a: socket.socket, b: socket.socket) -> None:
    sockets = [a, b]
    try:
        while True:
            readable, _, exceptional = select.select(sockets, [], sockets, 300)
            if exceptional or not readable:
                break
            for src in readable:
                dst = b if src is a else a
                chunk = src.recv(BUF)
                if not chunk:
                    return
                dst.sendall(chunk)
    except OSError:
        return
    finally:
        for s in (a, b):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                s.close()
            except OSError:
                pass


def socks5_connect(up: Upstream, dest_host: str, dest_port: int) -> socket.socket:
    sock = socket.create_connection((up.host, up.port), timeout=CONNECT_TIMEOUT)
    sock.settimeout(CONNECT_TIMEOUT)
    if up.has_auth:
        sock.sendall(b"\x05\x01\x02")
    else:
        sock.sendall(b"\x05\x01\x00")
    resp = sock.recv(2)
    if len(resp) != 2 or resp[0] != 5:
        sock.close()
        raise OSError("invalid SOCKS5 greeting")
    if resp[1] == 2:
        user = up.username.encode("utf-8")
        passwd = up.password.encode("utf-8")
        if len(user) > 255 or len(passwd) > 255:
            sock.close()
            raise OSError("SOCKS5 credentials too long")
        sock.sendall(b"\x01" + bytes([len(user)]) + user + bytes([len(passwd)]) + passwd)
        auth = sock.recv(2)
        if len(auth) != 2 or auth[1] != 0:
            sock.close()
            raise OSError("SOCKS5 authentication failed")
    elif resp[1] != 0:
        sock.close()
        raise OSError("SOCKS5 server rejected authentication method")

    host_bytes = dest_host.encode("idna")
    if len(host_bytes) > 255:
        sock.close()
        raise OSError("destination host too long")
    req = b"\x05\x01\x00\x03" + bytes([len(host_bytes)]) + host_bytes + struct.pack("!H", dest_port)
    sock.sendall(req)
    hdr = sock.recv(4)
    if len(hdr) != 4 or hdr[0] != 5 or hdr[1] != 0:
        sock.close()
        raise OSError("SOCKS5 connect failed")
    atyp = hdr[3]
    if atyp == 1:
        sock.recv(4 + 2)
    elif atyp == 4:
        sock.recv(16 + 2)
    elif atyp == 3:
        ln = sock.recv(1)
        if not ln:
            sock.close()
            raise OSError("SOCKS5 truncated bind address")
        sock.recv(ln[0] + 2)
    else:
        sock.close()
        raise OSError("SOCKS5 unknown address type")
    sock.settimeout(None)
    return sock


def http_upstream_connect(up: Upstream, dest_host: str, dest_port: int) -> socket.socket:
    sock = socket.create_connection((up.host, up.port), timeout=CONNECT_TIMEOUT)
    sock.settimeout(CONNECT_TIMEOUT)
    headers = [
        f"CONNECT {dest_host}:{dest_port} HTTP/1.1",
        f"Host: {dest_host}:{dest_port}",
        "Proxy-Connection: keep-alive",
    ]
    if up.has_auth:
        headers.append(f"Proxy-Authorization: Basic {up.basic_token()}")
    sock.sendall(("\r\n".join(headers) + "\r\n\r\n").encode("ascii"))
    data = recv_until(sock, b"\r\n\r\n")
    status_line = data.split(b"\r\n", 1)[0].decode("latin1", "replace")
    if " 200 " not in f" {status_line} ":
        sock.close()
        raise OSError(f"upstream CONNECT failed: {status_line}")
    sock.settimeout(None)
    return sock


def open_tunnel(up: Upstream, dest_host: str, dest_port: int) -> socket.socket:
    if up.scheme == "socks5":
        return socks5_connect(up, dest_host, dest_port)
    return http_upstream_connect(up, dest_host, dest_port)


def split_host_port(value: str, default_port: int) -> Tuple[str, int]:
    value = value.strip()
    if value.startswith("["):
        host, _, rest = value[1:].partition("]")
        if rest.startswith(":"):
            return host, int(rest[1:])
        return host, default_port
    if value.count(":") == 1:
        host, port_s = value.split(":")
        return host, int(port_s)
    return value, default_port


def parse_request(header_blob: bytes) -> Tuple[str, str, str, bytes]:
    head, _, rest = header_blob.partition(b"\r\n\r\n")
    lines = head.decode("latin1").split("\r\n")
    if not lines or not lines[0]:
        raise OSError("empty request")
    parts = lines[0].split(" ")
    if len(parts) < 2:
        raise OSError("malformed request line")
    method, target = parts[0].upper(), parts[1]
    version = parts[2] if len(parts) > 2 else "HTTP/1.1"
    return method, target, version, rest


def host_from_headers(header_blob: bytes) -> Optional[str]:
    head = header_blob.split(b"\r\n\r\n", 1)[0].decode("latin1")
    for line in head.split("\r\n")[1:]:
        if line.lower().startswith("host:"):
            return line.split(":", 1)[1].strip()
    return None


def handle_client(client: socket.socket, up: Upstream) -> None:
    remote = None
    try:
        client.settimeout(CONNECT_TIMEOUT)
        blob = recv_until(client, b"\r\n\r\n")
        if not blob:
            client.close()
            return
        method, target, _version, leftover = parse_request(blob)
        if method == "CONNECT":
            dest_host, dest_port = split_host_port(target, 443)
            remote = open_tunnel(up, dest_host, dest_port)
            client.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
            if leftover:
                remote.sendall(leftover)
            client.settimeout(None)
            relay(client, remote)
            return

        # Plain HTTP: either absolute-form or origin-form.
        if target.startswith("http://") or target.startswith("https://"):
            parsed = urlparse(target)
            dest_host = parsed.hostname or ""
            dest_port = parsed.port or (443 if parsed.scheme == "https" else 80)
            path = parsed.path or "/"
            if parsed.query:
                path += "?" + parsed.query
        else:
            host_header = host_from_headers(blob)
            if not host_header:
                raise OSError("missing Host header")
            dest_host, dest_port = split_host_port(host_header, 80)
            path = target

        if up.scheme == "socks5":
            remote = socks5_connect(up, dest_host, dest_port)
            # Rebuild origin-form request for the destination.
            head, _, _ = blob.partition(b"\r\n\r\n")
            lines = head.decode("latin1").split("\r\n")
            lines[0] = f"{method} {path} HTTP/1.1"
            rebuilt = ("\r\n".join(lines) + "\r\n\r\n").encode("latin1") + leftover
            remote.sendall(rebuilt)
        else:
            remote = socket.create_connection((up.host, up.port), timeout=CONNECT_TIMEOUT)
            remote.settimeout(None)
            # Forward absolute-form request to the upstream HTTP proxy.
            head, _, _ = blob.partition(b"\r\n\r\n")
            lines = head.decode("latin1").split("\r\n")
            abs_url = target if target.startswith("http://") else f"http://{dest_host}:{dest_port}{path}"
            lines[0] = f"{method} {abs_url} HTTP/1.1"
            filtered = [lines[0]]
            for line in lines[1:]:
                if line.lower().startswith("proxy-authorization:"):
                    continue
                filtered.append(line)
            if up.has_auth:
                filtered.append(f"Proxy-Authorization: Basic {up.basic_token()}")
            rebuilt = ("\r\n".join(filtered) + "\r\n\r\n").encode("latin1") + leftover
            remote.sendall(rebuilt)

        client.settimeout(None)
        relay(client, remote)
    except Exception:
        try:
            client.sendall(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n")
        except OSError:
            pass
        try:
            client.close()
        except OSError:
            pass
        if remote is not None:
            try:
                remote.close()
            except OSError:
                pass


def serve(listen_host: str, listen_port: int, up: Upstream) -> None:
    if listen_host not in ("127.0.0.1", "::1", "localhost"):
        raise SystemExit("refusing to bind outside loopback")
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind((listen_host if listen_host != "localhost" else "127.0.0.1", listen_port))
    server.listen(128)
    sys.stderr.write(f"loopback proxy listening on {listen_host}:{listen_port}\n")
    sys.stderr.flush()
    while True:
        client, _addr = server.accept()
        thread = threading.Thread(target=handle_client, args=(client, up), daemon=True)
        thread.start()


def write_pid(path: str) -> None:
    directory = os.path.dirname(path)
    if directory:
        os.makedirs(directory, exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(str(os.getpid()))
    os.chmod(path, 0o600)


def main() -> int:
    parser = argparse.ArgumentParser(description="claude-share loopback proxy")
    parser.add_argument("--listen", default="127.0.0.1:17890")
    parser.add_argument("--upstream-file", required=True)
    parser.add_argument("--pid-file", default="")
    args = parser.parse_args()

    host, port = split_host_port(args.listen, 17890)
    up = load_upstream_file(args.upstream_file)
    if args.pid_file:
        write_pid(args.pid_file)
    serve(host, port, up)
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except KeyboardInterrupt:
        raise SystemExit(0)
