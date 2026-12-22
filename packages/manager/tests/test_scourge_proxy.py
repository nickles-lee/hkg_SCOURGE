#!/usr/bin/env python3
# SPDX-FileCopyrightText: 2026 The SCOURGE Project contributors
# SPDX-License-Identifier: AGPL-3.0-only
"""Host and isolated-netns tests for scourge-proxy (WIP, not car evidence)."""

from __future__ import annotations

import http.client
import json
import os
from pathlib import Path
import selectors
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HELPER = Path(__file__).resolve()
PROXY_ENV_NAMES = [
    "http_proxy", "https_proxy", "all_proxy", "no_proxy",
    "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "NO_PROXY",
]


def run(command: list[str], **kwargs) -> subprocess.CompletedProcess:
    return subprocess.run(command, check=True, **kwargs)


def ip(*args: str) -> None:
    run(["ip", *args], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)


def nsenter(pid: int, *args: str) -> None:
    run(["nsenter", "-t", str(pid), "-n", *args], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)


def counters(interface: str) -> dict[str, int]:
    document = json.loads(subprocess.check_output([
        "ip", "-j", "-s", "link", "show", "dev", interface,
    ], text=True))
    stats = document[0]["stats64"]
    return {
        "rx_packets": int(stats["rx"]["packets"]),
        "tx_packets": int(stats["tx"]["packets"]),
        "rx_bytes": int(stats["rx"]["bytes"]),
        "tx_bytes": int(stats["tx"]["bytes"]),
    }


def free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def stop(process: subprocess.Popen | None) -> None:
    if process is None:
        return
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=5)
    for stream in [process.stdin, process.stdout, process.stderr]:
        if stream is not None:
            stream.close()


def parse_question(packet: bytes) -> tuple[int, int, str]:
    offset = 12
    labels: list[str] = []
    while True:
        length = packet[offset]
        offset += 1
        if length == 0:
            break
        labels.append(packet[offset:offset + length].decode("ascii"))
        offset += length
    qtype, _qclass = struct.unpack("!HH", packet[offset:offset + 4])
    return offset + 4, qtype, ".".join(labels)


def dns_server(host: str, modem_host: str, log_path: Path, ready_path: Path) -> None:
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind((host, 53))
    ready_path.write_text("ready")
    while True:
        packet, client = sock.recvfrom(4096)
        end, qtype, name = parse_question(packet)
        answer = b""
        answer_host = {"example.test": host, "modem.test": modem_host}.get(name)
        if qtype == 1 and answer_host is not None:
            answer = (
                b"\xc0\x0c"
                + struct.pack("!HHIH", 1, 1, 30, 4)
                + socket.inet_aton(answer_host)
            )
        header = (
            packet[:2]
            + b"\x81\x80"
            + b"\x00\x01"
            + (b"\x00\x01" if answer else b"\x00\x00")
            + b"\x00\x00\x00\x00"
        )
        sock.sendto(header + packet[12:end] + answer, client)
        with log_path.open("a") as log:
            log.write(json.dumps({"source": client[0], "type": qtype, "name": name}) + "\n")


def https_server(host: str, port: int, cert: Path, key: Path, log_path: Path, ready_path: Path) -> None:
    class Handler(BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            with log_path.open("a") as log:
                log.write(json.dumps({"source": self.client_address[0], "path": self.path}) + "\n")
            body = b"scourge-proxy-ok\n"
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, _format: str, *args) -> None:
            pass

    server = ThreadingHTTPServer((host, port), Handler)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    ready_path.write_text("ready")
    server.serve_forever()


def make_certificates(directory: Path) -> tuple[Path, Path, Path]:
    ca_key = directory / "ca.key"
    ca_cert = directory / "ca.pem"
    server_key = directory / "server.key"
    server_csr = directory / "server.csr"
    server_cert = directory / "server.pem"
    extensions = directory / "extensions.cnf"
    extensions.write_text("subjectAltName=DNS:example.test,DNS:modem.test\nextendedKeyUsage=serverAuth\n")
    quiet = {"stdout": subprocess.DEVNULL, "stderr": subprocess.DEVNULL}
    run([
        "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
        "-subj", "/CN=Scourge Proxy Test CA", "-keyout", str(ca_key), "-out", str(ca_cert),
        "-addext", "basicConstraints=critical,CA:TRUE",
    ], **quiet)
    run([
        "openssl", "req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=example.test",
        "-keyout", str(server_key), "-out", str(server_csr),
    ], **quiet)
    run([
        "openssl", "x509", "-req", "-in", str(server_csr), "-CA", str(ca_cert),
        "-CAkey", str(ca_key), "-CAcreateserial", "-out", str(server_cert),
        "-days", "1", "-sha256", "-extfile", str(extensions),
    ], **quiet)
    return ca_cert, server_cert, server_key


def wait_ready(path: Path, process: subprocess.Popen, errors: Path) -> None:
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if path.exists():
            return
        if process.poll() is not None:
            raise RuntimeError(f"server exited {process.returncode}: {errors.read_text()}")
        time.sleep(0.05)
    raise RuntimeError(f"server readiness timed out: {errors.read_text()}")


def start_netns_server(pid: int, arguments: list[str], errors: Path) -> subprocess.Popen:
    handle = errors.open("w")
    process = subprocess.Popen(
        ["nsenter", "-t", str(pid), "-n", "python3", str(HELPER), *arguments],
        stdout=handle,
        stderr=handle,
        text=True,
    )
    process._scourge_error_handle = handle
    return process


def curl_request(proxy_port: int, ca_cert: Path, socks: bool, hostname: str = "example.test") -> subprocess.CompletedProcess:
    command = [
        "curl", "--silent", "--show-error", "--fail", "--max-time", "10",
        "--cacert", str(ca_cert),
    ]
    if socks:
        command += ["--socks5-hostname", f"127.0.0.1:{proxy_port}"]
    else:
        command += ["--proxy", f"http://127.0.0.1:{proxy_port}"]
    command += ["--noproxy", "", f"https://{hostname}:18443/"]
    environment = os.environ.copy()
    for name in PROXY_ENV_NAMES:
        environment.pop(name, None)
    environment["HTTPS_PROXY"] = "http://127.0.0.1:1"
    environment["https_proxy"] = "http://127.0.0.1:1"
    return subprocess.run(command, capture_output=True, text=True, env=environment, timeout=15)


def status(port: int) -> dict:
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
    connection.request("GET", "/status")
    response = connection.getresponse()
    document = json.loads(response.read())
    connection.close()
    assert response.status == 200
    return document


def route_helper(binary: str) -> None:
    proxy: subprocess.Popen | None = None
    try:
        Path("/proc/sys/net/ipv6/conf/all/disable_ipv6").write_text("1\n")
        Path("/proc/sys/net/ipv6/conf/default/disable_ipv6").write_text("1\n")
        ip("link", "set", "lo", "up")
        for name, address in [("usb0", "198.51.100.1"), ("wlan0", "192.0.2.1")]:
            ip("link", "add", name, "type", "dummy")
            ip("addr", "add", f"{address}/24", "dev", name)
            ip("link", "set", name, "up")
        ip("route", "add", "default", "dev", "wlan0")

        check = subprocess.run([
            binary, "--check-config", "--dns-server", "198.51.100.2",
        ], capture_output=True, text=True, timeout=10)
        assert check.returncode == 0, check.stdout + check.stderr
        document = json.loads(check.stdout)
        assert document["configured_interfaces"] == ["usb0", "wlan0"]
        assert document["route_ready"] is True
        reports = {report["name"]: report for report in document["interfaces"]}
        assert reports["usb0"]["ready"] is True
        assert reports["usb0"]["default_route"] is False
        assert reports["wlan0"]["ready"] is True
        assert reports["wlan0"]["default_route"] is True

        proxy = subprocess.Popen([
            binary, "--dns-server", "198.51.100.2",
            "--listen", "127.0.0.1:0", "--status-listen", "127.0.0.1:0",
        ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        listening = json.loads(proxy.stdout.readline())
        assert listening["event"] == "listening"
        status_port = int(listening["status_addr"].rsplit(":", 1)[1])
        document = status(status_port)
        assert document["first_ready_interface"] == "usb0"
        assert document["route_preferred_interface"] == "wlan0"
        assert document["selected_interface"] == "wlan0"
        assert document["route_ready"] is True
        print(json.dumps({
            "configured_interfaces": ["usb0", "wlan0"],
            "first_ready_interface": document["first_ready_interface"],
            "route_preferred_interface": document["route_preferred_interface"],
            "selected_interface": document["selected_interface"],
            "route_ready": document["route_ready"],
        }))
    finally:
        stop(proxy)
        for name in ["usb0", "wlan0"]:
            subprocess.run(["ip", "link", "del", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def netns_helper(binary: str, interface: str) -> None:
    if interface == "usb0":
        parent_ip, server_ip = "198.51.100.1", "198.51.100.2"
        decoy, decoy_ip = "wlan0", "192.0.2.1"
        interfaces = "wlan0,usb0"
    elif interface == "wlan0":
        parent_ip, server_ip = "192.0.2.1", "192.0.2.2"
        decoy, decoy_ip = "usb0", "198.51.100.1"
        interfaces = "usb0,wlan0"
    else:
        raise ValueError(f"unsupported test interface {interface}")
    modem_ip, modem_parent_ip = "203.0.113.1", "203.0.113.2"

    processes: list[subprocess.Popen] = []
    proxy: subprocess.Popen | None = None
    child: subprocess.Popen | None = None
    with tempfile.TemporaryDirectory(prefix="scourge-proxy-netns-") as temporary:
        root = Path(temporary)
        try:
            # Keep background IPv6 discovery out of the modem-counter oracle.
            Path("/proc/sys/net/ipv6/conf/all/disable_ipv6").write_text("1\n")
            Path("/proc/sys/net/ipv6/conf/default/disable_ipv6").write_text("1\n")
            ip("link", "set", "lo", "up")
            child = subprocess.Popen(["unshare", "-n", "sleep", "60"])
            processes.append(child)
            nsenter(child.pid, "sysctl", "-w", "net.ipv6.conf.all.disable_ipv6=1")
            nsenter(child.pid, "sysctl", "-w", "net.ipv6.conf.default.disable_ipv6=1")

            ip("link", "add", interface, "type", "veth", "peer", "name", "scourge-peer")
            ip("link", "set", "scourge-peer", "netns", str(child.pid))
            ip("addr", "add", f"{parent_ip}/24", "dev", interface)
            ip("link", "set", interface, "up")
            nsenter(child.pid, "ip", "addr", "add", f"{server_ip}/24", "dev", "scourge-peer")
            nsenter(child.pid, "ip", "link", "set", "scourge-peer", "up")

            ip("link", "add", "rmnet_usb0", "type", "veth", "peer", "name", "rmnet-peer")
            ip("link", "set", "rmnet-peer", "netns", str(child.pid))
            ip("addr", "add", f"{modem_parent_ip}/24", "dev", "rmnet_usb0")
            ip("link", "set", "rmnet_usb0", "up")
            nsenter(child.pid, "ip", "addr", "add", f"{modem_ip}/24", "dev", "rmnet-peer")
            nsenter(child.pid, "ip", "link", "set", "rmnet-peer", "up")
            ip("route", "add", "default", "via", modem_ip, "dev", "rmnet_usb0")

            ip("link", "add", decoy, "type", "dummy")
            ip("addr", "add", f"{decoy_ip}/24", "dev", decoy)
            ip("link", "set", decoy, "up")
            nsenter(child.pid, "ip", "link", "set", "lo", "up")

            ca_cert, server_cert, server_key = make_certificates(root)
            dns_log = root / "dns.jsonl"
            https_log = root / "https.jsonl"
            modem_log = root / "modem-https.jsonl"
            dns_ready = root / "dns.ready"
            https_ready = root / "https.ready"
            modem_ready = root / "modem-https.ready"
            dns = start_netns_server(
                child.pid,
                ["--dns-server", server_ip, modem_ip, str(dns_log), str(dns_ready)],
                root / "dns.stderr",
            )
            processes.append(dns)
            https = start_netns_server(
                child.pid,
                ["--https-server", server_ip, "18443", str(server_cert), str(server_key), str(https_log), str(https_ready)],
                root / "https.stderr",
            )
            processes.append(https)
            modem_https = start_netns_server(
                child.pid,
                ["--https-server", modem_ip, "18443", str(server_cert), str(server_key), str(modem_log), str(modem_ready)],
                root / "modem-https.stderr",
            )
            processes.append(modem_https)
            wait_ready(dns_ready, dns, root / "dns.stderr")
            wait_ready(https_ready, https, root / "https.stderr")
            wait_ready(modem_ready, modem_https, root / "modem-https.stderr")

            check = subprocess.run([
                binary, "--check-config", "--interface", interfaces,
                "--dns-server", server_ip,
            ], capture_output=True, text=True, timeout=10)
            assert check.returncode == 0, check.stdout + check.stderr
            check_document = json.loads(check.stdout)
            assert check_document["ready"] is True
            reports = {report["name"]: report for report in check_document["interfaces"]}
            assert reports[interface]["bind_capable"] is True
            assert reports[interface]["lower_up"] is True

            proxy = subprocess.Popen([
                binary, "--interface", interfaces, "--dns-server", server_ip,
                "--listen", "127.0.0.1:0", "--status-listen", "127.0.0.1:0",
                "--connect-timeout-ms", "200", "--idle-timeout-secs", "5",
            ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            processes.append(proxy)
            selector = selectors.DefaultSelector()
            selector.register(proxy.stdout, selectors.EVENT_READ)
            if not selector.select(timeout=8):
                raise RuntimeError("proxy did not report its listeners")
            listening = json.loads(proxy.stdout.readline())
            proxy_port = int(listening["proxy_addr"].rsplit(":", 1)[1])
            status_port = int(listening["status_addr"].rsplit(":", 1)[1])

            direct_environment = os.environ.copy()
            for name in PROXY_ENV_NAMES:
                direct_environment.pop(name, None)
            direct_control = subprocess.run([
                "curl", "--silent", "--show-error", "--fail", "--max-time", "10",
                "--cacert", str(ca_cert), "--resolve", f"modem.test:18443:{modem_ip}",
                "--noproxy", "", "https://modem.test:18443/",
            ], capture_output=True, text=True, env=direct_environment, timeout=15)
            assert direct_control.returncode == 0, direct_control.stderr
            assert direct_control.stdout == "scourge-proxy-ok\n"
            assert counters("rmnet_usb0")["tx_packets"] > 0

            modem_before = counters("rmnet_usb0")
            connect_result = curl_request(proxy_port, ca_cert, socks=False)
            socks_result = curl_request(proxy_port, ca_cert, socks=True)
            assert connect_result.returncode == 0, connect_result.stderr
            assert socks_result.returncode == 0, socks_result.stderr
            assert connect_result.stdout == "scourge-proxy-ok\n"
            assert socks_result.stdout == "scourge-proxy-ok\n"

            negative_connect = curl_request(proxy_port, ca_cert, socks=False, hostname="modem.test")
            negative_socks = curl_request(proxy_port, ca_cert, socks=True, hostname="modem.test")
            assert negative_connect.returncode != 0
            assert negative_socks.returncode != 0
            assert "503" in negative_connect.stderr, negative_connect.stderr
            assert "cannot complete SOCKS5 connection" in negative_socks.stderr, negative_socks.stderr
            modem_after_negative = counters("rmnet_usb0")
            assert modem_after_negative == modem_before, (
                modem_before, modem_after_negative, negative_connect.stderr, negative_socks.stderr,
            )

            private_result = subprocess.run([
                "curl", "--silent", "--show-error", "--max-time", "5",
                "--proxy", f"http://127.0.0.1:{proxy_port}", "--noproxy", "",
                "https://127.0.0.1:18443/",
            ], capture_output=True, text=True, timeout=10)
            assert private_result.returncode != 0
            assert "403" in private_result.stderr, private_result.stderr

            running_status = status(status_port)
            assert running_status["ready"] is True
            assert running_status["selected_interface"] == interface, running_status
            assert running_status["last_successful_interface"] == interface

            ip("link", "set", interface, "down")
            ip("link", "set", decoy, "down")
            loss_result = curl_request(proxy_port, ca_cert, socks=False)
            assert loss_result.returncode != 0
            assert "503" in loss_result.stderr, loss_result.stderr
            down_status = status(status_port)
            assert down_status["ready"] is False
            modem_after = counters("rmnet_usb0")
            assert modem_before == modem_after, (modem_before, modem_after)

            dns_entries = [json.loads(line) for line in dns_log.read_text().splitlines()]
            https_entries = [json.loads(line) for line in https_log.read_text().splitlines()]
            modem_entries = [json.loads(line) for line in modem_log.read_text().splitlines()]
            assert len(dns_entries) >= 6, dns_entries
            assert len(https_entries) == 2, https_entries
            assert len(modem_entries) == 1, modem_entries
            assert all(entry["source"] == parent_ip for entry in dns_entries), dns_entries
            assert all(entry["source"] == parent_ip for entry in https_entries), https_entries
            assert modem_entries[0]["source"] == modem_parent_ip, modem_entries

            print(json.dumps({
                "interface": interface,
                "failover_from": decoy,
                "connect": connect_result.stdout.strip(),
                "socks5": socks_result.stdout.strip(),
                "dns_queries": len(dns_entries),
                "https_requests": len(https_entries),
                "source_ip": parent_ip,
                "modem_control": direct_control.stdout.strip(),
                "modem_only_connect_status": 503,
                "modem_only_socks_result": "refused",
                "modem_counters_unchanged": True,
                "private_destination_status": 403,
                "interface_loss_status": 503,
                "ready_after_loss": down_status["ready"],
            }))
        finally:
            stop(proxy)
            for process in reversed(processes):
                stop(process)
                handle = getattr(process, "_scourge_error_handle", None)
                if handle is not None:
                    handle.close()
            for name in [interface, decoy, "rmnet_usb0"]:
                subprocess.run(["ip", "link", "del", name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def start_missing_interface_proxy(binary: str) -> None:
    interface = "bnep97"
    if (Path("/sys/class/net") / interface).exists():
        raise unittest.SkipTest(f"{interface} unexpectedly exists on the host")
    check = subprocess.run([
        binary, "--check-config", "--interface", interface,
    ], capture_output=True, text=True, timeout=10)
    assert check.returncode == 3, check.stdout + check.stderr
    report = json.loads(check.stdout)["interfaces"][0]
    assert report["exists"] is False
    assert report["bind_capable"] is False
    assert report["ready"] is False
    proxy_port, status_port = free_port(), free_port()
    process = subprocess.Popen([
        binary, "--interface", interface,
        "--listen", f"127.0.0.1:{proxy_port}", "--status-listen", f"127.0.0.1:{status_port}",
        "--connect-timeout-ms", "200",
    ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        listening = json.loads(process.stdout.readline())
        assert listening["event"] == "listening"
        document = status(status_port)
        assert document["ready"] is False
        with socket.create_connection(("127.0.0.1", proxy_port), timeout=3) as sock:
            sock.sendall(b"CONNECT example.test:443 HTTP/1.1\r\nHost: example.test\r\n\r\n")
            response = b""
            while True:
                chunk = sock.recv(4096)
                if not chunk:
                    break
                response += chunk
        assert response.startswith(b"HTTP/1.1 503"), response
        assert b"egress_unavailable" in response
    finally:
        stop(process)


class ScourgeProxyTests(unittest.TestCase):
    binary = os.environ.get("SCOURGE_PROXY_BIN", "")

    def test_cli_rejects_cellular_and_non_loopback_listeners(self) -> None:
        self.assertTrue(self.binary)
        cellular = subprocess.run(
            [self.binary, "--check-config", "--interface", "rmnet_usb0"],
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(cellular.returncode, 2)
        self.assertIn("egress_interface_not_allowed", cellular.stderr)
        listener = subprocess.run(
            [self.binary, "--check-config", "--listen", "0.0.0.0:18080"],
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(listener.returncode, 2)
        self.assertIn("egress_listener_invalid", listener.stderr)
        default = subprocess.run(
            [self.binary, "--check-config"],
            capture_output=True, text=True, timeout=10,
        )
        document = json.loads(default.stdout)
        self.assertEqual(document["configured_interfaces"], ["usb0", "wlan0"])

    def test_missing_interface_fails_closed(self) -> None:
        self.assertTrue(self.binary)
        start_missing_interface_proxy(self.binary)

    def test_connection_limit_rejects_excess_clients(self) -> None:
        self.assertTrue(self.binary)
        interface = "bnep97"
        if (Path("/sys/class/net") / interface).exists():
            self.skipTest(f"{interface} unexpectedly exists on the host")
        proxy_port, status_port = free_port(), free_port()
        process = subprocess.Popen([
            self.binary, "--interface", interface,
            "--listen", f"127.0.0.1:{proxy_port}",
            "--status-listen", f"127.0.0.1:{status_port}",
            "--max-connections", "1",
        ], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        first = None
        try:
            listening = json.loads(process.stdout.readline())
            self.assertEqual(listening["event"], "listening")
            first = socket.create_connection(("127.0.0.1", proxy_port), timeout=3)
            deadline = time.monotonic() + 3
            while status(status_port)["connections"]["active"] != 1:
                self.assertLess(time.monotonic(), deadline, "first client was not tracked")
                time.sleep(0.01)
            with socket.create_connection(("127.0.0.1", proxy_port), timeout=3) as second:
                response = b""
                while True:
                    chunk = second.recv(4096)
                    if not chunk:
                        break
                    response += chunk
            self.assertTrue(response.startswith(b"HTTP/1.1 503"), response)
            self.assertIn(b"proxy connection limit reached", response)
            self.assertGreaterEqual(status(status_port)["connections"]["rejected"], 1)
        finally:
            if first is not None:
                first.close()
            stop(process)

    def test_default_interfaces_prefer_route_active_interface(self) -> None:
        self.assertTrue(self.binary)
        probe = subprocess.run(["unshare", "-rn", "true"], capture_output=True, timeout=10)
        if probe.returncode != 0:
            self.skipTest("unprivileged user/network namespaces are unavailable")
        result = subprocess.run([
            "unshare", "-rn", "python3", str(HELPER),
            "--route-helper", self.binary,
        ], capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        evidence = json.loads(result.stdout.strip().splitlines()[-1])
        self.assertEqual(evidence["configured_interfaces"], ["usb0", "wlan0"])
        self.assertEqual(evidence["first_ready_interface"], "usb0")
        self.assertEqual(evidence["route_preferred_interface"], "wlan0")
        self.assertEqual(evidence["selected_interface"], "wlan0")

    def test_real_https_dns_and_interface_loss_in_netns(self) -> None:
        self.assertTrue(self.binary)
        probe = subprocess.run(["unshare", "-rn", "true"], capture_output=True, timeout=10)
        if probe.returncode != 0:
            self.skipTest("unprivileged user/network namespaces are unavailable")
        for interface in ["usb0", "wlan0"]:
            with self.subTest(interface=interface):
                result = subprocess.run([
                    "unshare", "-rn", "python3", str(HELPER),
                    "--netns-helper", self.binary, interface,
                ], capture_output=True, text=True, timeout=90)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                evidence = json.loads(result.stdout.strip().splitlines()[-1])
                self.assertEqual(evidence["interface"], interface)
                self.assertTrue(evidence["modem_counters_unchanged"])
                self.assertEqual(evidence["https_requests"], 2)
                self.assertFalse(evidence["ready_after_loss"])


if __name__ == "__main__":
    if len(sys.argv) > 1 and sys.argv[1] == "--dns-server":
        dns_server(sys.argv[2], sys.argv[3], Path(sys.argv[4]), Path(sys.argv[5]))
    elif len(sys.argv) > 1 and sys.argv[1] == "--https-server":
        https_server(sys.argv[2], int(sys.argv[3]), Path(sys.argv[4]), Path(sys.argv[5]), Path(sys.argv[6]), Path(sys.argv[7]))
    elif len(sys.argv) > 1 and sys.argv[1] == "--netns-helper":
        netns_helper(sys.argv[2], sys.argv[3])
    elif len(sys.argv) > 1 and sys.argv[1] == "--route-helper":
        route_helper(sys.argv[2])
    else:
        unittest.main()
