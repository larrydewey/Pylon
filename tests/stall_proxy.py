#!/usr/bin/env python3
"""A TCP proxy that forwards both ways for a while, then stops forwarding
anything while keeping both connections open: a link that went dead
without either end being told (a NAT that forgot it, a network that
changed under a sleeping laptop).

    stall_proxy.py LISTEN_PORT TARGET_PORT STALL_AFTER_SECONDS
"""
import asyncio
import sys
import time

LPORT, DPORT, STALL = int(sys.argv[1]), int(sys.argv[2]), float(sys.argv[3])


async def pump(r, w, until):
    while True:
        b = await r.read(65536)
        if not b:
            return
        if time.monotonic() < until:
            w.write(b)
            await w.drain()


async def conn(cr, cw):
    sr, sw = await asyncio.open_connection('127.0.0.1', DPORT)
    until = time.monotonic() + STALL
    await asyncio.gather(pump(cr, sw, until), pump(sr, cw, until), return_exceptions=True)
    await asyncio.sleep(3600)


async def main():
    s = await asyncio.start_server(conn, '127.0.0.1', LPORT)
    async with s:
        await s.serve_forever()

asyncio.run(main())
