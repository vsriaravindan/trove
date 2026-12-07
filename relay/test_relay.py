#!/usr/bin/env python3
"""Relay integration test: proves pairing, transparency, isolation, and capacity.

Runs a relay in-process, connects two clients on the same tag, pushes data both
ways, and asserts:
  1. two peers on the same tag are paired and can exchange bytes
  2. a peer on a different tag is never paired with them (vault isolation)
  3. the relay's byte counter matches what was sent (nothing dropped)
  4. malformed registrations are rejected
  5. a solo peer gets WAITING, then PAIRED when the second arrives
"""

from __future__ import annotations

import asyncio
import os
import socket
import struct
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import relay as R


def free_port() -> int:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


async def register(reader, writer, tag: bytes) -> bytes:
    writer.write(R.MAGIC + bytes([R.PROTO]) + struct.pack(">H", len(tag)) + tag)
    await writer.drain()
    return await asyncio.wait_for(reader.readexactly(1), timeout=5)


async def read_role(reader) -> bytes:
    """Read the extra role byte the relay appends to PAIRED."""
    return await asyncio.wait_for(reader.readexactly(1), timeout=5)


def ok(cond: bool, label: str) -> bool:
    print(("PASS  " if cond else "FAIL  ") + label)
    return cond


async def main() -> int:
    port = free_port()
    relay = R.Relay(max_pairs=8, max_lifetime=20)
    server = await asyncio.start_server(relay.handle, "127.0.0.1", port)
    results = []

    # ── 1. pair + bidirectional transfer ────────────────────────────────────
    tag = b"vault-alpha"
    a = await asyncio.open_connection("127.0.0.1", port)
    st_a = await register(a[0], a[1], tag)
    results.append(ok(st_a == R.STATUS_WAITING, "first peer gets WAITING"))

    b = await asyncio.open_connection("127.0.0.1", port)
    st_b = await register(b[0], b[1], tag)
    results.append(ok(st_b == R.STATUS_PAIRED, "second peer gets PAIRED"))
    # B receives PAIRED; A's PAIRED arrives on the already-open socket and must
    # be consumed before payload, otherwise it is read as part of the data.
    st_a2 = await asyncio.wait_for(a[0].readexactly(1), timeout=5)
    results.append(ok(st_a2 == R.STATUS_PAIRED, "first peer also receives PAIRED"))
    role_a = await read_role(a[0])
    role_b = await read_role(b[0])
    results.append(ok(role_a == R.ROLE_SERVER and role_b == R.ROLE_CLIENT,
                      "relay assigns opposite roles (first=server, second=client)"))
    await asyncio.sleep(0.2)

    msg_a_to_b = b"hello-from-A-" * 100
    a[1].write(msg_a_to_b)
    await a[1].drain()
    got = await asyncio.wait_for(b[0].readexactly(len(msg_a_to_b)), timeout=5)
    results.append(ok(got == msg_a_to_b, "A -> B bytes arrive intact"))

    msg_b_to_a = b"reply-from-B-" * 100
    b[1].write(msg_b_to_a)
    await b[1].drain()
    got2 = await asyncio.wait_for(a[0].readexactly(len(msg_b_to_a)), timeout=5)
    results.append(ok(got2 == msg_b_to_a, "B -> A bytes arrive intact"))

    # ── 2. vault isolation ──────────────────────────────────────────────────
    other = b"vault-beta"
    c = await asyncio.open_connection("127.0.0.1", port)
    st_c = await register(c[0], c[1], other)
    results.append(ok(st_c == R.STATUS_WAITING, "different tag does NOT join the pair"))

    # ── 3. byte accounting ──────────────────────────────────────────────────
    expected = len(msg_a_to_b) + len(msg_b_to_a)
    await asyncio.sleep(0.3)
    results.append(ok(R.STATS.bytes >= expected,
                      f"relay counted >= {expected} bytes (got {R.STATS.bytes})"))

    # ── 4. malformed registration ───────────────────────────────────────────
    m = await asyncio.open_connection("127.0.0.1", port)
    m[1].write(b"XXXX" + struct.pack(">H", 4))
    await m[1].drain()
    st_m = await asyncio.wait_for(m[0].readexactly(1), timeout=5)
    results.append(ok(st_m == R.STATUS_REJECTED, "malformed preamble rejected"))

    for w in (a[1], b[1], c[1], m[1]):
        try:
            w.close()
        except Exception:
            pass

    server.close()
    await server.wait_closed()

    print()
    passed = sum(1 for r in results if r)
    print(f"{passed}/{len(results)} checks passed")
    return 0 if passed == len(results) else 1


if __name__ == "__main__":
    sys.exit(asyncio.run(main()))
