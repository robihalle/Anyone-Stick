"""Exercise USB, uplink and local proxy/DNS fixture sockets in private Linux netns."""
import contextlib
import os
from pathlib import Path
import shutil
import socket
import socketserver
import subprocess
import sys
import threading
import unittest


HERE = Path(__file__).resolve()
ROOT = HERE.parents[1]
PI = "192.168.7.1"
WAN = "198.18.0.2"  # Reserved for benchmarking, inside the private uplink only.


def exchange(protocol, address, port, payload=b"query"):
    kind = socket.SOCK_STREAM if protocol == "tcp" else socket.SOCK_DGRAM
    with socket.socket(socket.AF_INET, kind) as client:
        client.settimeout(2.0 if address == PI and port == 53 else 0.8)
        if protocol == "dhcp":
            client.setsockopt(socket.SOL_SOCKET, socket.SO_BROADCAST, 1)
            client.bind(("", 68))
        if kind == socket.SOCK_STREAM:
            client.connect((address, port))
            client.sendall(payload + b"\n")
            return client.recv(128).strip()
        client.sendto(payload, (address, port))
        return client.recvfrom(128)[0]


def serve(role):
    def reply(server, payload):
        if server.local_dns and payload != b"local":
            try:
                # Model a caching DNS forwarder with a conventional upstream.
                return exchange(server.protocol, WAN, 53, payload)
            except OSError:
                return b"dns-unavailable"
        return server.label

    class TCP(socketserver.StreamRequestHandler):
        def handle(self):
            for line in self.rfile:
                self.wfile.write(reply(self.server, line.strip()) + b"\n")

    class UDP(socketserver.BaseRequestHandler):
        def handle(self):
            data, channel = self.request
            channel.sendto(reply(self.server, data), self.client_address)

    if role == "gateway":
        endpoints = [
            ("tcp", PI, 22, b"ssh"), ("tcp", PI, 80, b"portal"), ("udp", "", 67, b"dhcp"),
            ("tcp", PI, 53, b"local"), ("udp", PI, 53, b"local"),
            ("tcp", "127.0.0.1", 9040, b"anon-proxy"),
            ("udp", "127.0.0.1", 9053, b"anon-dns"),
        ]
    else:
        endpoints = [
            ("tcp", WAN, 80, b"wan-http"), ("tcp", WAN, 8443, b"wan-tcp"),
            ("tcp", WAN, 53, b"wan-dns"), ("udp", WAN, 53, b"wan-dns"),
            ("udp", WAN, 443, b"wan-udp"),
        ]
    for proto, bind, port, label in endpoints:
        cls = socketserver.ThreadingTCPServer if proto == "tcp" else socketserver.ThreadingUDPServer
        server = cls((bind, port), TCP if proto == "tcp" else UDP)
        server.daemon_threads = True
        server.protocol = proto
        server.label = label
        server.local_dns = bind == PI and port == 53
        threading.Thread(target=server.serve_forever, daemon=True).start()
    print("ready", flush=True)
    threading.Event().wait()


def persistent_client():
    with socket.create_connection((WAN, 8443), timeout=1) as client:
        print("ready", flush=True)
        for _ in sys.stdin:
            try:
                client.sendall(b"check\n")
                result = client.recv(128).strip()
            except OSError:
                result = b"blocked"
            print(result.decode(), flush=True)


def isolated_flow():
    def command(*args):
        return subprocess.run(args, cwd=ROOT, text=True, capture_output=True, check=True).stdout.strip()

    def apply(mode, kill="off"):
        command("bash", "-c", 'source ./anyone_routing.sh; routing_rules "$1" "$2" | nft -f -',
                "routing", mode, kill)

    with contextlib.ExitStack() as children:
        def spawn(*args):
            proc = subprocess.Popen(args, cwd=ROOT, text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
            def stop():
                proc.kill()
                proc.wait(timeout=3)
                proc.stdin.close()
                proc.stdout.close()
            children.callback(stop)
            if proc.stdout.readline().strip() != "ready":
                raise RuntimeError(f"Fixture failed to start: {args}")
            return proc

        def terminal():
            process = spawn("unshare", "--net", "sh", "-c", "echo ready; exec sleep 180")
            return ("nsenter", "--target", str(process.pid), "--net", "--")

        client, uplink = terminal(), terminal()
        command("ip", "link", "set", "lo", "up")
        for peer, device, router_side, address, gateway in [
            (client, "usb0", PI, "192.168.7.2", PI),
            (uplink, "wlan0", "198.18.0.1", WAN, "198.18.0.1"),
        ]:
            command("ip", "link", "add", device, "type", "veth", "peer", "name", "peer0")
            command("ip", "link", "set", "peer0", "netns", peer[2])
            command("ip", "addr", "add", router_side + "/24", "dev", device)
            command("ip", "link", "set", device, "up")
            command(*peer, "ip", "addr", "add", address + "/24", "dev", "peer0")
            command(*peer, "ip", "link", "set", "peer0", "up")
            command(*peer, "ip", "route", "add", "default", "via", gateway)
        command("sysctl", "-qw", "net.ipv4.ip_forward=1", "net.ipv4.conf.usb0.route_localnet=1")
        runner = (sys.executable, str(HERE))
        spawn(*runner, "serve", "gateway")
        spawn(*uplink, *runner, "serve", "uplink")

        def probe(expected, protocol, destination, port, payload="query", peer=client):
            actual = command(*peer, *runner, "probe", protocol, destination, str(port), payload)
            assert actual == expected, (protocol, destination, port, expected, actual)

        def connected_socket():
            return spawn(*client, *runner, "persistent")

        def existing(proc, expected):
            proc.stdin.write("check\n")
            proc.stdin.flush()
            observed = proc.stdout.readline().strip()
            assert observed == expected, (expected, observed)

        apply("normal")
        probe("wan-http", "tcp", WAN, 80)
        probe("wan-udp", "udp", WAN, 443)
        probe("wan-dns", "udp", PI, 53)
        normal_session = connected_socket()
        existing(normal_session, "wan-tcp")
        apply("normal", "on")
        existing(normal_session, "blocked")
        probe("blocked", "udp", WAN, 443)
        probe("ssh", "tcp", PI, 22)
        probe("portal", "tcp", PI, 80)
        probe("dhcp", "dhcp", "255.255.255.255", 67)

        apply("normal")
        second_session = connected_socket()
        existing(second_session, "wan-tcp")
        apply("blocked")
        existing(second_session, "blocked")
        probe("blocked", "tcp", WAN, 80)
        probe("dns-unavailable", "udp", PI, 53)

        apply("privacy")
        probe("anon-proxy", "tcp", WAN, 80)
        probe("blocked", "udp", WAN, 443)
        probe("anon-dns", "udp", PI, 53)
        probe("anon-dns", "udp", WAN, 53)
        probe("anon-proxy", "tcp", WAN, 53)
        probe("dns-unavailable", "tcp", PI, 53)
        probe("local", "tcp", PI, 53, "local")
        probe("ssh", "tcp", PI, 22)
        probe("portal", "tcp", PI, 80)
        probe("dhcp", "dhcp", "255.255.255.255", 67)
        probe("blocked", "tcp", PI, 80, peer=uplink)
        apply("privacy", "on")
        probe("blocked", "tcp", WAN, 80)
        probe("dns-unavailable", "udp", PI, 53)
        probe("ssh", "tcp", PI, 22)
        probe("portal", "tcp", PI, 80)


@unittest.skipUnless(sys.platform == "linux" and all(shutil.which(x) for x in ("nft", "ip", "unshare", "nsenter")),
                     "requires Linux networking tools")
class PacketFlowTests(unittest.TestCase):
    def test_packet_flow_in_private_namespaces(self):
        if os.geteuid() != 0 or subprocess.run(["unshare", "--net", "true"], capture_output=True).returncode:
            self.skipTest("requires isolated network namespace privileges")
        # No network interfaces from the calling namespace are inherited.
        subprocess.run(["unshare", "--net", sys.executable, str(HERE), "isolated"], check=True, timeout=100)


if __name__ == "__main__":
    action = sys.argv[1]
    if action == "serve":
        serve(sys.argv[2])
    elif action == "probe":
        try:
            print(exchange(sys.argv[2], sys.argv[3], int(sys.argv[4]), sys.argv[5].encode()).decode())
        except OSError:
            print("blocked")
    elif action == "persistent":
        persistent_client()
    elif action == "isolated":
        isolated_flow()
