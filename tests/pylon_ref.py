#!/usr/bin/env python3
"""An independent client of the Pylon protocol v2, written from SPEC 9.7
alone on pyca/cryptography's primitives (X25519, ML-KEM-768, HKDF/HMAC-
SHA256, ChaCha20-Poly1305), to check that the protocol as specified is the
protocol pylond speaks.

    pylon_ref.py PYLOND RUNDIR HOME

starts `PYLOND serve` (as an SSH exec would: SSH_CONNECTION set, the
bootstrap on standard input and output, an SSH host key of its own named
with --host-key), runs the UDP handshake, asks for
the session list and opens a terminal, and prints "reference client: ok"
when every step worked. RUNDIR and HOME are fresh directories (RUNDIR
short: a Unix socket path has room for 107 bytes).
"""
import os, struct, time, socket, subprocess, hashlib, hmac as _hmac
from cryptography.hazmat.primitives.asymmetric import x25519
from cryptography.hazmat.primitives.asymmetric.mlkem import MLKEM768PrivateKey, MLKEM768PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305

MAGIC = b"PYLON2"
BOOT_HELLO_HEAD = 6 + 32 + 1184 + 32 + 2   # 1256, then the host key
BOOT_REPLY_LEN = 6 + 2 + 32 + 1088 + 16 # 1144
INIT_LEN = 4 + 4 + 32 + 1184 + 28 + 16 + 16   # 1284
RESP_LEN = 4 + 4 + 4 + 32 + 1088 + 16 + 16    # 1164
COOKIE_LEN = 52

# ---- byte helpers (exact match to core/proto.resid) ----
def le32(v): return bytes([v & 255, (v >> 8) & 255, (v >> 16) & 255, (v >> 24) & 255])
def le64(v): return le32(v & 0xFFFFFFFF) + le32((v >> 32) & 0x7FFFFFFF)  # 63-bit counters; pylond refuses bit 63
def rd32(b, i): return b[i] | (b[i+1] << 8) | (b[i+2] << 16) | (b[i+3] << 24)
def rd64(b, i): return rd32(b, i) | (rd32(b, i+4) << 32)
def u16(v): return bytes([(v >> 8) & 255, v & 255])
def u32_be(v): return struct.pack(">I", v & 0xFFFFFFFF)
def u64_be(v): return struct.pack(">Q", v & 0xFFFFFFFFFFFFFFFF)
def zero_nonce(): return b"\x00" * 12
def nonce_of(ctr): return b"\x00\x00\x00\x00" + le64(ctr)

# ---- crypto ----
def sha256(b): return hashlib.sha256(b).digest()
def hmac256(key, msg): return _hmac.new(key, msg, hashlib.sha256).digest()

def hkdf_extract(salt, ikm): return hmac256(salt, ikm)
def hkdf_expand(prk, info, length):
    out, t, i = b"", b"", 1
    while len(out) < length:
        t = hmac256(prk, t + info + bytes([i])); out += t; i += 1
    return out[:length]

def hkdf2(ck, ikm):
    """Noise HKDF(2): returns (ck', k)."""
    t = hmac256(ck, ikm)
    o1 = hmac256(t, b"\x01")
    o2 = hmac256(t, o1 + b"\x02")
    return o1, o2
def mix(ck, ikm): return hkdf2(ck, ikm)[0]

def dh(priv: x25519.X25519PrivateKey, pub_bytes: bytes) -> bytes:
    return priv.exchange(x25519.X25519PublicKey.from_public_bytes(pub_bytes))

def seal(key, nonce, pt, aad): return ChaCha20Poly1305(key).encrypt(nonce, pt, aad)
def opn(key, nonce, ct, aad):
    try: return ChaCha20Poly1305(key).decrypt(nonce, ct, aad)
    except Exception: return None

def h0(): return sha256(b"Pylon2_KKpsk_hybrid_X25519_MLKEM768_ChaChaPoly_SHA256")
def mac1_key(s_pub, psk): return sha256(b"pylon/2 mac1" + s_pub + psk)
def cookie_key(s_pub, psk): return sha256(b"pylon/2 cookie" + s_pub + psk)
def mac1_of(key, body): return hmac256(key, body)[:16]
def cookie_of(secret, src): return hmac256(secret, src)[:16]

def psk_of(kkem, h, hk, c_pub, s_pub, ek, ct, sid):
    prk = hkdf_extract(b"pylon/2 bootstrap", kkem)
    return hkdf_expand(prk, h + sha256(hk) + c_pub + s_pub + sha256(ek) + ct + sid, 32)

# ---- X25519 key container ----
class Static:
    def __init__(self):
        self.priv = x25519.X25519PrivateKey.generate()
        self.pub = self.priv.public_key().public_bytes_raw()

# ---- bootstrap (client) ----
class BootClient:
    """h: the SSH session's exchange hash; hk: the host key verified (a blob)."""
    def __init__(self, h, hk):
        self.c = Static()
        self.dk = MLKEM768PrivateKey.generate()
        self.ek = self.dk.public_key().public_bytes_raw()   # 1184
        self.h = h; self.hk = hk
    def hello(self):
        m = MAGIC + self.c.pub + self.ek + self.h + u16(len(self.hk)) + self.hk
        assert len(m) == BOOT_HELLO_HEAD + len(self.hk), len(m)
        return m
    def finish(self, reply):
        assert len(reply) == BOOT_REPLY_LEN and reply[:6] == MAGIC, "bad reply: %r" % reply[:80]
        port = reply[6] * 256 + reply[7]
        s_pub = reply[8:40]; ct = reply[40:1128]; sid = reply[1128:1144]
        kkem = self.dk.decapsulate(ct)
        return Boot(port, self.c.pub, s_pub, sid, psk_of(kkem, self.h, self.hk, self.c.pub, s_pub, self.ek, ct, sid), self)

class Boot:
    def __init__(self, port, c_pub, s_pub, sid, psk, bc):
        self.port=port; self.c_pub=c_pub; self.s_pub=s_pub; self.sid=sid; self.psk=psk; self.bc=bc

# ---- handshake (client/initiator) ----
class Pending:
    def __init__(self, pkt, ck, h, e, dk, ek, idx):
        self.pkt=pkt; self.ck=ck; self.h=h; self.e=e; self.dk=dk; self.ek=ek; self.idx=idx

def stamp(counter, wall_ns): return u64_be(counter) + u32_be((wall_ns // 1000000000) & 0xFFFFFFFF)

def hs_init(boot, counter=1, cookie=b"", idx=None, e=None, dk_ek=None, ts=None):
    now_ns = time.time_ns()
    e = e or Static()
    if dk_ek is None:
        dk = MLKEM768PrivateKey.generate(); ek = dk.public_key().public_bytes_raw()
    else:
        dk, ek = dk_ek
    if idx is None: idx = int.from_bytes(os.urandom(4), "big") & 0x7FFFFFFF
    c = boot.bc.c
    h1 = sha256(h0() + boot.s_pub + boot.c_pub)
    h2 = sha256(h1 + le32(idx) + e.pub + ek)
    ck0 = h0()
    ck1 = mix(ck0, dh(e.priv, boot.s_pub))
    ck2 = mix(ck1, dh(c.priv, boot.s_pub))
    cka, k = hkdf2(ck2, boot.psk)
    tsb = ts if ts is not None else stamp(counter, now_ns)
    enc = seal(k, zero_nonce(), tsb, h2)         # 28
    h3 = sha256(h2 + enc)
    body = b"\x01\x00\x00\x00" + le32(idx) + e.pub + ek + enc
    m1 = body + mac1_of(mac1_key(boot.s_pub, boot.psk), body)
    if len(cookie) == 16:
        m2 = hmac256(cookie, m1)[:16]
    else:
        m2 = b"\x00" * 16
    pkt = m1 + m2
    assert len(pkt) == INIT_LEN, len(pkt)
    return Pending(pkt, cka, h3, e, dk, ek, idx)

class Keys:
    def __init__(self, tx, rx, my_idx, their_idx):
        self.tx=tx; self.rx=rx; self.my_idx=my_idx; self.their_idx=their_idx; self.ok=True

def hs_finish(boot, pending, pkt):
    if len(pkt) != RESP_LEN or pkt[0] != 2 or rd32(pkt, 8) != pending.idx:
        return None
    idx_s = rd32(pkt, 4)
    e_s = pkt[12:44]; ct = pkt[44:1132]; conf = pkt[1132:1148]
    h4 = sha256(pending.h + pkt[4:12] + e_s + ct)
    d3 = dh(pending.e.priv, e_s)
    d4 = dh(boot.bc.c.priv, e_s)
    kk = pending.dk.decapsulate(ct)
    ck3 = mix(mix(mix(pending.ck, d3), d4), kk + sha256(ct))
    t2a, t2b = hkdf2(ck3, boot.psk)
    if opn(t2b, zero_nonce(), conf, h4) is None:
        return None
    tka, tkb = hkdf2(t2a, h4)
    return Keys(tka, tkb, pending.idx, idx_s)    # client: tx=tka(i->r), rx=tkb(r->i)

# ---- data packets ----
def data_seal(keys, ctr, payload):
    n = len(payload) + 2
    padded = ((n + 63) // 64) * 64
    pt = bytes([(len(payload) >> 8) & 255, len(payload) & 255]) + payload + b"\x00" * (padded - n)
    return b"\x04\x00\x00\x00" + le32(keys.their_idx) + le64(ctr) + seal(keys.tx, nonce_of(ctr), pt, b"")

def data_open(keys, pkt):
    if len(pkt) < 32 or pkt[0] != 4 or rd32(pkt, 4) != keys.my_idx:
        return None
    ctr = rd64(pkt, 8)
    pt = opn(keys.rx, nonce_of(ctr), pkt[16:], b"")
    if pt is None: return None
    if len(pt) < 64 or len(pt) % 64 != 0: return None
    n = pt[0] * 256 + pt[1]
    if n < 0 or n + 2 > len(pt): return None
    return ctr, pt[2:2+n]

# ---- cookie reply parsing (client) ----
def cookie_open(ckey, pending, pkt):
    if len(pkt) != COOKIE_LEN or pkt[0] != 3 or rd32(pkt, 4) != pending.idx:
        return None
    mac1 = pending.pkt[INIT_LEN-32:INIT_LEN-16]
    c = opn(ckey, pkt[8:20], pkt[20:52], mac1)
    return c if (c is not None and len(c) == 16) else None

# ---- frames ----
def f_ping(): return bytes([6])
def f_list(nonce): return bytes([11]) + u32_be(nonce)
def f_open(sid, host, port): hb=host.encode(); return bytes([1])+u32_be(sid)+u16(port)+bytes([len(hb)])+hb
def f_data(sid, off, b): return bytes([2])+u32_be(sid)+u64_be(off)+b
def f_ack(sid, off): return bytes([3])+u32_be(sid)+u64_be(off)
def f_fin(sid, off, code=-1): return bytes([4])+u32_be(sid)+u64_be(off)+(bytes([code&255]) if code>=0 else b"")
def f_rst(sid): return bytes([5])+u32_be(sid)
def f_shell(sid, rows, cols): return bytes([7])+u32_be(sid)+u16(rows)+u16(cols)
def f_resize(sid, rows, cols): return bytes([9])+u32_be(sid)+u16(rows)+u16(cols)


def _read_exact(f, n):
    buf = b""
    while len(buf) < n:
        chunk = f.read(n - len(buf))
        if not chunk:
            raise EOFError(f"eof after {len(buf)} of {n}")
        buf += chunk
    return buf


def main():
    import sys
    pylond, rundir, home = sys.argv[1:4]
    for d in (rundir, home):
        os.makedirs(d, mode=0o700, exist_ok=True)
        os.chmod(d, 0o700)
    env = {"HOME": home, "SHELL": "/bin/sh", "SSH_CONNECTION": "127.0.0.1 40000 127.0.0.1 22", "PATH": "/usr/bin:/bin", "TERM": "xterm-256color"}
    # An SSH host key for pylond to know as its host's, and the same key as
    # the one "verified" for an SSH session with a made-up exchange hash.
    from cryptography.hazmat.primitives.asymmetric import ed25519
    raw = ed25519.Ed25519PrivateKey.generate().public_key().public_bytes_raw()
    hk = struct.pack(">I", 11) + b"ssh-ed25519" + struct.pack(">I", 32) + raw
    import base64
    hkf = os.path.join(home, "host_key.pub")
    with open(hkf, "w") as f: f.write("ssh-ed25519 " + base64.b64encode(hk).decode() + " test\n")
    p = subprocess.Popen([pylond, "serve", "--run", rundir, "--build", "0" * 64, "--ephemeral", "--allow-unconfined", "--host-key", hkf],
                         stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, env=env)
    try:
        bc = BootClient(os.urandom(32), hk)
        p.stdin.write(bc.hello())
        p.stdin.flush()
        boot = bc.finish(_read_exact(p.stdout, BOOT_REPLY_LEN))
        print("bootstrap: port %d" % boot.port)
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.bind(("127.0.0.1", 0))
        s.settimeout(3)
        pend = hs_init(boot, counter=1)
        s.sendto(pend.pkt, ("127.0.0.1", boot.port))
        keys = hs_finish(boot, pend, s.recvfrom(4096)[0])
        print("handshake: %s" % ("ok" if keys else "FAILED"))
        ctr = 0
        got_list = got_shell = False
        for frame in (f_list(0xABCD), f_shell(1, 24, 80)):
            s.sendto(data_seal(keys, ctr, frame), ("127.0.0.1", boot.port))
            ctr += 1
        end = time.time() + 5
        while time.time() < end and not (got_list and got_shell):
            try:
                r = data_open(keys, s.recvfrom(65535)[0])
            except socket.timeout:
                break
            if r is None:
                continue
            f = r[1]
            got_list = got_list or (len(f) >= 5 and f[0] == 12 and f[1:5] == u32_be(0xABCD))
            got_shell = got_shell or (len(f) > 13 and f[0] == 2 and int.from_bytes(f[1:5], "big") == 1)
        print("sessions: %s, terminal output: %s" % (got_list, got_shell))
        if keys and got_list and got_shell:
            print("reference client: ok")
    finally:
        p.kill()


if __name__ == "__main__":
    main()
