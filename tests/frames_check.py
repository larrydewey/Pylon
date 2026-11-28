#!/usr/bin/env python3
"""Run `pylon --app ...` against a server, end its input once the shell is
ready, and report the frames on its standard output.

    frames_check.py PYLON [ARGS...]

Prints one line `frames: T,T,...` (the frame types in order, repeats of
the same type folded), `host-output: ...` (the type-1 payloads joined,
escaped), and `unframed` when the output does not parse as whole frames.
Frame 11 (a refusal the core reports) is printed as `refusal: ...`.
"""
import os
import select
import struct
import subprocess
import sys
import time


def main():
    p = subprocess.Popen([sys.argv[1], "--app"] + sys.argv[2:], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                         stderr=subprocess.PIPE)
    out = b""
    closed = False
    end = time.time() + 20
    while time.time() < end:
        r, _, _ = select.select([p.stdout], [], [], 0.2)
        if r:
            chunk = os.read(p.stdout.fileno(), 65536)
            if not chunk:
                break
            out += chunk
        # Ready (frame 4 seen somewhere): end the shell by closing input.
        if not closed and b"\x04\x00\x00\x00\x00" in out:
            p.stdin.close()
            closed = True
    p.kill() if p.poll() is None else None
    err = p.stderr.read().decode(errors="replace")
    types, host, refusals = [], b"", []
    i = 0
    while i + 5 <= len(out):
        t = out[i]
        n = struct.unpack(">I", out[i + 1:i + 5])[0]
        if i + 5 + n > len(out) or t == 0 or t > 16:
            break
        body = out[i + 5:i + 5 + n]
        if t == 1:
            host += body
        if t == 11:
            refusals.append(body.decode(errors="replace"))
        if not types or types[-1] != t:
            types.append(t)
        i += 5 + n
    print("frames: " + ",".join(str(t) for t in types))
    print("host-output: " + repr(host))
    if i != len(out):
        print("unframed")
    for r in refusals:
        print("refusal: " + r)
    print("stderr: " + err)


if __name__ == "__main__":
    main()
