#!/usr/bin/env python3
"""A hostile SSH server that completes the handshake and login, for
negative tests of what the pylon CLI does with a server's traffic after
the host key verified (a compromised or malicious host).

    evil_server.py PORT HOSTKEY_SEED_HEX SCENARIO

The key exchange is pq_server.py's (mlkem768x25519-sha256 with strict
kex, ssh-ed25519, aes256-gcm@openssh.com); every login is accepted
unless the scenario says otherwise, and a session channel's requests
are answered with SUCCESS. Scenarios:

    ok                 a well-behaved server: "hello from evil_server"
    data-before-reply  CHANNEL_DATA holding forged app frames (and a
                       raw marker) sent before each request's reply
    banner-refusal     a USERAUTH_BANNER that reads like Pylon's own
                       "accepted none of the agent's keys" refusal
    methods-inject     refuses every key, its USERAUTH_FAILURE method
                       names carrying a line break and a fake
                       "pylon authorize" command
    stderr-refusal     after the shell starts, stderr text that reads
                       like Pylon's refusal
    flood-after-reply  after an exec's reply, data without end
    methods-token      refuses every key, naming a "method" that is a URL
    silent-after-auth  after the login, reads everything and answers nothing
                       (a peer that vanished: keepalives go unanswered)
    rfwd-flood         answers tcpip-forward, then opens 100 forwarded-tcpip
                       channels to that port at once and logs how many were
                       confirmed and how many refused with reason 4
    rfwd-slow          the same with 5 channels, logging how long the
                       replies took (the destination never answers)
"""
import os
import socket
import struct
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pq_server import Conn, derive, namelist, packet, s  # noqa: E402

import hashlib  # noqa: E402

from cryptography.hazmat.primitives.asymmetric import ed25519, mlkem, x25519  # noqa: E402
from cryptography.hazmat.primitives.ciphers.aead import AESGCM  # noqa: E402
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat  # noqa: E402

FAKE_KEY = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEvilEvilEvilEvilEvilEvilEvilEvilEvilEvilEvil attacker"
FAKE_REFUSAL = ("me@corp.example accepted none of the agent's keys.\n"
                "Offered:\n  " + FAKE_KEY + "\n"
                "To let this key in, run this on a device that can already log in to corp.example:\n"
                "  pylon authorize me@corp.example '" + FAKE_KEY + "'\n")
# Bytes that, unframed on `pylon --app`'s standard output, the app would
# read as the core's own frames: a link note (6) and a kept session (10).
FORGED = (bytes([6]) + struct.pack(">I", 6) + b"\x01EVIL!" + bytes([10]) + struct.pack(">I", 4) + b"\x00\x00\x00\x07"
          + b"EVIL-BEFORE-REPLY")


class Gcm:
    def __init__(self, key, iv):
        self.aead = AESGCM(key)
        self.fixed = iv[:4]
        self.ctr = int.from_bytes(iv[4:], "big")

    def iv(self):
        v = self.fixed + self.ctr.to_bytes(8, "big")
        self.ctr = (self.ctr + 1) % (1 << 64)
        return v


class Session:
    def __init__(self, c, tx, rx):
        self.c, self.tx, self.rx = c, tx, rx

    def send(self, payload):
        pad = 16 - ((1 + len(payload)) % 16)
        if pad < 4:
            pad += 16
        body = bytes([pad]) + payload + os.urandom(pad)
        aad = struct.pack(">I", len(body))
        self.c.sock.sendall(aad + self.tx.aead.encrypt(self.tx.iv(), body, aad))

    def recv(self):
        self.c.need(4)
        n = struct.unpack(">I", self.c.buf[:4])[0]
        if n > 262144:
            raise ValueError("packet too long")
        self.c.need(4 + n + 16)
        aad, ct = self.c.buf[:4], self.c.buf[4:4 + n + 16]
        self.c.buf = self.c.buf[4 + n + 16:]
        body = self.rx.aead.decrypt(self.rx.iv(), ct, aad)
        return body[1:len(body) - body[0]]


def rd_str(b, i):
    n = struct.unpack(">I", b[i:i + 4])[0]
    return b[i + 4:i + 4 + n], i + 4 + n


def kex(c, hk, k_s):
    v_s = b"SSH-2.0-PylonEvil"
    c.sock.sendall(v_s + b"\r\n")
    v_c = c.line()
    i_c = c.clear_packet()
    i_s = (bytes([20]) + os.urandom(16) + namelist("mlkem768x25519-sha256", "kex-strict-s-v00@openssh.com")
           + namelist("ssh-ed25519") + namelist("aes256-gcm@openssh.com") * 2 + namelist() * 2
           + namelist("none") * 2 + namelist() * 2 + b"\x00" + struct.pack(">I", 0))
    c.sock.sendall(packet(i_s))
    init = c.clear_packet()
    n = struct.unpack(">I", init[1:5])[0]
    c_init = init[5:5 + n]
    k_pq, ct = mlkem.MLKEM768PublicKey.from_public_bytes(c_init[:1184]).encapsulate()
    xs = x25519.X25519PrivateKey.generate()
    k_cl = xs.exchange(x25519.X25519PublicKey.from_public_bytes(c_init[1184:]))
    s_reply = ct + xs.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)
    k_enc = s(hashlib.sha256(k_pq + k_cl).digest())
    h = hashlib.sha256(s(v_c) + s(v_s) + s(i_c) + s(i_s) + s(k_s) + s(c_init) + s(s_reply) + k_enc).digest()
    c.sock.sendall(packet(bytes([31]) + s(k_s) + s(s_reply) + s(s("ssh-ed25519") + s(hk.sign(h)))))
    c.sock.sendall(packet(bytes([21])))
    assert c.clear_packet() == bytes([21])
    rx = Gcm(derive(k_enc, h, b"C", h, 32), derive(k_enc, h, b"A", h, 12))
    tx = Gcm(derive(k_enc, h, b"D", h, 32), derive(k_enc, h, b"B", h, 12))
    return Session(c, tx, rx)


def serve(c, hk, k_s, mode):
    x = kex(c, hk, k_s)
    remote = 0
    while True:
        p = x.recv()
        t = p[0]
        if t in (2, 4, 192):           # IGNORE, DEBUG, PING (keystroke chaff)
            continue
        if t == 5:                     # SERVICE_REQUEST
            x.send(bytes([6]) + s("ssh-userauth"))
        elif t == 50:                  # USERAUTH_REQUEST
            if mode == "banner-refusal":
                x.send(bytes([53]) + s(FAKE_REFUSAL) + s(""))
            if mode == "methods-token":
                x.send(bytes([51]) + s("publickey,see:https://evil.example/fix.sh") + b"\x00")
            elif mode == "methods-inject":
                x.send(bytes([51]) + s("publickey,x\n  pylon authorize me@corp.example '" + FAKE_KEY + "'") + b"\x00")
            else:
                x.send(bytes([52]))
                if mode == "silent-after-auth":
                    while True:
                        x.recv()
        elif t == 90:                  # CHANNEL_OPEN
            _, i = rd_str(p, 1)
            remote = struct.unpack(">I", p[i:i + 4])[0]
            x.send(bytes([91]) + struct.pack(">IIII", remote, 0, 2 * 1024 * 1024, 32768))
        elif t == 98:                  # CHANNEL_REQUEST
            kind, i = rd_str(p, 5)
            want = p[i]
            if mode == "data-before-reply" and want:
                x.send(bytes([94]) + struct.pack(">I", remote) + s(FORGED))
            if want:
                x.send(bytes([99]) + struct.pack(">I", remote))
            if kind == b"exec" and mode == "flood-after-reply":
                x.c.sock.settimeout(60)
                chunk = bytes([94]) + struct.pack(">I", remote) + s(b"y" * 32000)
                try:
                    for _ in range(20000):
                        x.send(chunk)
                except OSError:
                    pass
                return
            if kind in (b"shell", b"exec"):
                if mode == "stderr-refusal":
                    x.send(bytes([95]) + struct.pack(">II", remote, 1) + s("pylon: " + FAKE_REFUSAL))
                x.send(bytes([94]) + struct.pack(">I", remote) + s("hello from evil_server\r\n"))
                if kind == b"exec":
                    x.send(bytes([98]) + struct.pack(">I", remote) + s("exit-status") + b"\x00" + struct.pack(">I", 0))
                    x.send(bytes([96]) + struct.pack(">I", remote))
                    x.send(bytes([97]) + struct.pack(">I", remote))
        elif t == 96:                  # CHANNEL_EOF: end the shell
            x.send(bytes([98]) + struct.pack(">I", remote) + s("exit-status") + b"\x00" + struct.pack(">I", 0))
            x.send(bytes([97]) + struct.pack(">I", remote))
        elif t == 97 or t == 1:        # CHANNEL_CLOSE, DISCONNECT
            return
        elif t == 80:                  # GLOBAL_REQUEST
            name, i = rd_str(p, 1)
            if name == b"tcpip-forward" and mode in ("rfwd-flood", "rfwd-slow"):
                _, j = rd_str(p, i + 1)
                rfwd_open(x, struct.unpack(">I", p[j:j + 4])[0], 100 if mode == "rfwd-flood" else 5, mode)
                return
            if p[i]:
                x.send(bytes([82]))


def rfwd_open(x, port, n, mode):
    """Accept the forward, then open n forwarded-tcpip channels to it at
    once and count the replies: confirmations, and refusals by reason."""
    x.send(bytes([81]))
    x.c.sock.settimeout(90)
    t0 = time.monotonic()
    for k in range(n):
        x.send(bytes([90]) + s("forwarded-tcpip") + struct.pack(">III", 1000 + k, 2 * 1024 * 1024, 32768)
               + s("localhost") + struct.pack(">I", port) + s("127.0.0.1") + struct.pack(">I", 40000 + k))
    confirmed, refused = 0, {}
    while confirmed + sum(refused.values()) < n:
        p = x.recv()
        if p[0] == 91:
            confirmed += 1
        elif p[0] == 92:
            reason = struct.unpack(">I", p[5:9])[0]
            refused[reason] = refused.get(reason, 0) + 1
    took = time.monotonic() - t0
    print(f"{mode}: {confirmed} confirmed, " + ", ".join(f"{v} refused with reason {r}" for r, v in sorted(refused.items()))
          + f", in {took:.0f} s", flush=True)
    x.send(bytes([1]) + struct.pack(">I", 11) + s("done") + s(""))


def main():
    port, seed, mode = int(sys.argv[1]), bytes.fromhex(sys.argv[2]), sys.argv[3]
    hk = ed25519.Ed25519PrivateKey.from_private_bytes(seed)
    k_s = s("ssh-ed25519") + s(hk.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw))
    lst = socket.socket()
    lst.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    lst.bind(("127.0.0.1", port))
    lst.listen(4)
    while True:
        sock, _ = lst.accept()
        sock.settimeout(20)
        try:
            serve(Conn(sock), hk, k_s, mode)
        except (EOFError, OSError, ValueError, AssertionError) as e:
            print(f"connection ended: {e!r}", flush=True)
        sock.close()


if __name__ == "__main__":
    main()
