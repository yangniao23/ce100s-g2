#!/usr/bin/env python3
"""Count one ARP exchange at each layer of the CE100S dual uplink."""

import argparse
import selectors
import socket
import struct
import subprocess
import time


def arp_kind(frame: bytes, local_ip: bytes, peer_ip: bytes) -> str | None:
    if len(frame) < 42 or frame[12:14] != b"\x08\x06":
        return None
    operation = struct.unpack("!H", frame[20:22])[0]
    sender_ip = frame[28:32]
    target_ip = frame[38:42]
    if operation == 1 and sender_ip == local_ip and target_ip == peer_ip:
        return "request"
    if operation == 2 and sender_ip == peer_ip and target_ip == local_ip:
        return "reply"
    return None


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--local", default="192.168.100.1")
    parser.add_argument("--peer", default="192.168.100.100")
    parser.add_argument("--count", type=int, default=5)
    parser.add_argument(
        "interfaces", nargs="*", default=["br0", "bond0", "enp7s0f0", "enp7s0f1"]
    )
    args = parser.parse_args()

    selector = selectors.DefaultSelector()
    sockets: list[socket.socket] = []
    counts = {name: {"request": 0, "reply": 0} for name in args.interfaces}
    local_ip = socket.inet_aton(args.local)
    peer_ip = socket.inet_aton(args.peer)

    try:
        for name in args.interfaces:
            packet_socket = socket.socket(
                socket.AF_PACKET, socket.SOCK_RAW, socket.htons(0x0003)
            )
            packet_socket.bind((name, 0))
            packet_socket.setblocking(False)
            selector.register(packet_socket, selectors.EVENT_READ, name)
            sockets.append(packet_socket)

        completed = subprocess.run(
            [
                "arping",
                "-b",
                "-I",
                "br0",
                "-c",
                str(args.count),
                "-w",
                str(args.count + 2),
                args.peer,
            ],
            check=False,
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
        deadline = time.monotonic() + 1.0
        while time.monotonic() < deadline:
            for key, _ in selector.select(timeout=0.1):
                while True:
                    try:
                        frame = key.fileobj.recv(65535)
                    except BlockingIOError:
                        break
                    kind = arp_kind(frame, local_ip, peer_ip)
                    if kind:
                        counts[key.data][kind] += 1

        print(completed.stdout, end="")
        for name in args.interfaces:
            print(
                f"capture interface={name} "
                f"request={counts[name]['request']} reply={counts[name]['reply']}"
            )
        return completed.returncode
    finally:
        selector.close()
        for packet_socket in sockets:
            packet_socket.close()


if __name__ == "__main__":
    raise SystemExit(main())
