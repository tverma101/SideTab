#!/usr/bin/env python3
"""ss_forwarder.py — relay tunnel-side ports to the SideScreen server loopback.

Video:   bind-address:54326 -> 127.0.0.1:54321  (stream + in-band ping/pong)
Control: bind-address:54327 -> 127.0.0.1:54322  (out-of-band ping/pong channel)

Historical experiment, not the current SideTab connection path. Explicitly
choose an IPv4 address on the trusted local test interface; the relay does
not provide encryption or authentication. TCP_NODELAY on every socket: small control packets
(pongs) must never wait behind video segments.
"""
import argparse
import ipaddress
import socket
import threading


def bind_address(value):
    try:
        address = ipaddress.IPv4Address(value)
    except ipaddress.AddressValueError as error:
        raise argparse.ArgumentTypeError("expected a local IPv4 address") from error
    if address.is_unspecified or address.is_multicast or address.is_reserved or not address.is_private:
        raise argparse.ArgumentTypeError("choose a specific private or loopback IPv4 interface address")
    return str(address)


def relay_endpoints(address):
    return [
        ((address, 54326), ("127.0.0.1", 54321)),  # video
        ((address, 54327), ("127.0.0.1", 54322)),  # control
    ]


def pipe(src, dst):
    try:
        while True:
            d = src.recv(65536)
            if not d:
                break
            dst.sendall(d)
    except Exception:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except Exception:
            pass


def handle(c, target):
    try:
        c.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        t = socket.create_connection(target, timeout=5)
        t.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        t.settimeout(None)  # connect timeout must not linger: recv() would
                            # raise after 5s idle and half-close the relay
                            # (killed the idle control channel exactly at 5s)
    except Exception as e:
        print(f"fwd: target connect failed {target}: {e}", flush=True)
        c.close()
        return
    print(f"fwd: relay {c.getpeername()} -> {target}", flush=True)
    threading.Thread(target=pipe, args=(c, t), daemon=True).start()
    threading.Thread(target=pipe, args=(t, c), daemon=True).start()


def serve(listen, target):
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(listen)
    s.listen(8)
    print(f"ss_forwarder: listening {listen} -> {target}", flush=True)
    while True:
        c, a = s.accept()
        threading.Thread(target=handle, args=(c, target), daemon=True).start()


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--bind-address", required=True, type=bind_address,
                        help="IPv4 address of the trusted local test interface")
    args = parser.parse_args()

    for listen, target in relay_endpoints(args.bind_address):
        threading.Thread(target=serve, args=(listen, target), daemon=True).start()
    threading.Event().wait()


if __name__ == "__main__":
    main()
