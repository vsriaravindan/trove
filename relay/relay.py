#!/usr/bin/env python3
"""Trove relay — blind byte forwarder (reference implementation).

Zero-knowledge by construction: it never parses a frame, never holds a key, and
only ever moves opaque bytes between two sockets that belong to the same vault.

Design notes
------------
* The vault is identified by an opaque tag the client sends first (a short hash
  of the vault id). The relay groups peers by it. The tag reveals nothing usable
  without the vault key.
* A peer registers, then the relay pairs it with the next peer on the same tag
  and pipes bytes in both directions. Nothing is buffered beyond a bounded
  pre-pair window.
* TLS is terminated by the client handshake (X25519 + AEAD above the transport),
  so a relay operator sees ciphertext only. This is the property Trove's own
  docs/SECURITY.md asserts.
* Limits exist to keep a blind forwarder from being an amplifier: max concurrent
  pairs, max pair lifetime, bounded per-peer buffers, and a per-IP connection cap.

Run:  python3 relay.py --port 45872 --host 0.0.0.0
Env:  TROVE_RELAY_MAX_PAIRS, TROVE_RELAY_MAX_LIFETIME
"""

from __future__ import annotations

import argparse
import asyncio
import hashlib
import os
import signal
import struct
import sys
import time
from collections import defaultdict

# ── wire ─────────────────────────────────────────────────────────────────────
# Client opens a TCP connection and sends, before anything else:
#   [u8  magic 'T'][u8 proto 1][u16 tagLen][tag bytes]
# The relay replies with a single status byte and then goes transparent.
MAGIC = b"T"
PROTO = 1
MAX_TAG_LEN = 64
STATUS_WAITING = b"\x01"  # registered; waiting for a peer
STATUS_PAIRED = b"\x02"   # peer arrived; bytes now flow both ways
STATUS_REJECTED = b"\x00"  # bad tag / capacity

# After PAIRED both sides receive one role byte, so the two ends cannot both
# decide they are the client (which stalls the X25519 hello exchange). The relay
# is the only party that knows which peer arrived first, so it assigns:
ROLE_SERVER = b"\x00"  # the peer that was waiting — it accepts
ROLE_CLIENT = b"\x01"  # the peer that arrived second — it dials

DEFAULT_PORT = 45872
TAG_WINDOW_BYTES = 64 * 1024         # bounded pre-pair buffering
MAX_LIFETIME = 30 * 60               # seconds a pair may stay open
MAX_PAIRS_DEFAULT = 512
MAX_PER_IP = 16


class Stats:
    def __init__(self) -> None:
        self.pairs = 0
        self.bytes = 0
        self.rejected = 0
        self.active = 0
        self.started = time.time()

    def snapshot(self) -> dict:
        return {
            "uptime_s": int(time.time() - self.started),
            "pairs_total": self.pairs,
            "pairs_active": self.active,
            "bytes_relayed": self.bytes,
            "rejected": self.rejected,
        }


STATS = Stats()
_LOG_LOCK = asyncio.Lock() if sys.version_info >= (3, 10) else None


async def log(msg: str) -> None:
    # Never log tags or addresses beyond a coarse bucket: metadata minimisation.
    sys.stdout.write(f"[{time.strftime('%H:%M:%S')}] {msg}\n")
    sys.stdout.flush()


class Waiter:
    __slots__ = ("reader", "writer", "buffer", "peer_ip", "paired", "hold_done", "session_done")

    def __init__(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter, peer_ip: str):
        self.reader = reader
        self.writer = writer
        self.buffer = bytearray()
        self.peer_ip = peer_ip
        # Signalled when a peer arrives, so the holder stops reading.
        self.paired = asyncio.Event()
        # Set once the holder has fully released the reader.
        self.hold_done = asyncio.Event()
        # Set when the relayed session is over; the waiting handler must not
        # close its socket before then.
        self.session_done = asyncio.Event()


async def read_registration(reader: asyncio.StreamReader) -> bytes | None:
    """Read the fixed preamble. Returns the vault tag, or None if malformed."""
    try:
        head = await asyncio.wait_for(reader.readexactly(4), timeout=10)
    except (asyncio.IncompleteReadError, asyncio.TimeoutError):
        return None
    if head[0:1] != MAGIC or head[1] != PROTO:
        return None
    (tag_len,) = struct.unpack(">H", head[2:4])
    if tag_len == 0 or tag_len > MAX_TAG_LEN:
        return None
    try:
        tag = await asyncio.wait_for(reader.readexactly(tag_len), timeout=10)
    except (asyncio.IncompleteReadError, asyncio.TimeoutError):
        return None
    return tag


def ip_bucket(peer_ip: str) -> str:
    """Coarse bucket so the relay does not hold full addresses in state."""
    return hashlib.sha256(peer_ip.encode()).hexdigest()[:12]


class Relay:
    def __init__(self, max_pairs: int, max_lifetime: int) -> None:
        self.waiting: dict[bytes, Waiter] = {}
        self.max_pairs = max_pairs
        self.max_lifetime = max_lifetime
        self.per_ip: dict[str, int] = defaultdict(int)
        self._tasks: set[asyncio.Task] = set()

    async def handle(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        peer_ip = (writer.get_extra_info("peername") or ("?",))[0]
        bucket = ip_bucket(str(peer_ip))

        if self.per_ip[bucket] >= MAX_PER_IP:
            STATS.rejected += 1
            writer.write(STATUS_REJECTED)
            await writer.drain()
            writer.close()
            return

        tag = await read_registration(reader)
        if tag is None:
            STATS.rejected += 1
            try:
                writer.write(STATUS_REJECTED)
                await writer.drain()
            except Exception:
                pass
            writer.close()
            return

        self.per_ip[bucket] += 1
        try:
            await self._pair(tag, reader, writer, str(peer_ip))
        finally:
            self.per_ip[bucket] -= 1
            try:
                writer.close()
            except Exception:
                pass

    async def _pair(self, tag: bytes, reader, writer, peer_ip: str) -> None:
        existing = self.waiting.pop(tag, None)

        if existing is None:
            # First peer: register and wait for the other side.
            w = Waiter(reader, writer, peer_ip)
            if len(self.waiting) >= self.max_pairs:
                STATS.rejected += 1
                writer.write(STATUS_REJECTED)
                await writer.drain()
                return
            self.waiting[tag] = w
            try:
                writer.write(STATUS_WAITING)
                await writer.drain()
            except Exception:
                self.waiting.pop(tag, None)
                return
            # Hold the socket open until a peer arrives or the client leaves.
            try:
                await self._hold(w, tag)
                # If we paired, the session runs in the other handler; stay
                # registered (and do not close the socket) until it finishes.
                if w.paired.is_set():
                    try:
                        await asyncio.wait_for(w.session_done.wait(), timeout=self.max_lifetime)
                    except asyncio.TimeoutError:
                        pass
            finally:
                if self.waiting.get(tag) is w:
                    self.waiting.pop(tag, None)
            return

        # Second peer: pair them and go transparent.
        STATS.pairs += 1
        STATS.active += 1
        try:
            # Second peer arrived: it becomes the client.
            writer.write(STATUS_PAIRED + ROLE_CLIENT)
            await writer.drain()
            existing.paired.set()
            # First peer was already waiting: it becomes the server.
            existing.writer.write(STATUS_PAIRED + ROLE_SERVER)
            await existing.writer.drain()
        except Exception:
            STATS.active -= 1
            return

        # Wait for the holder to release the reader before we start reading it,
        # otherwise two coroutines compete for the same socket and bytes vanish.
        try:
            await asyncio.wait_for(existing.hold_done.wait(), timeout=10)
        except asyncio.TimeoutError:
            STATS.active -= 1
            return

        try:
            await self._pipe(existing, Waiter(reader, writer, peer_ip))
        finally:
            STATS.active -= 1
            existing.session_done.set()

    async def _hold(self, w: Waiter, tag: bytes) -> None:
        """Wait for a peer without touching the socket.

        Deliberately does NOT read: cancelling a pending StreamReader.read()
        leaves the stream in an unusable state, and any bytes a lone peer sends
        are already buffered by the OS. The pipe takes the reader over cleanly.
        """
        try:
            await asyncio.wait_for(w.paired.wait(), timeout=self.max_lifetime)
        except asyncio.TimeoutError:
            return
        finally:
            w.hold_done.set()

    async def _pipe(self, a: Waiter, b: Waiter) -> None:
        """Transparent bidirectional forwarding."""
        deadline = time.monotonic() + self.max_lifetime
        done = asyncio.Event()

        async def pump(src: Waiter, dst: Waiter, first: bytes, label: str) -> None:
            try:
                if first:
                    dst.writer.write(first)
                    await dst.writer.drain()
                    STATS.bytes += len(first)
                while not done.is_set():
                    remaining = deadline - time.monotonic()
                    if remaining <= 0:
                        return
                    chunk = await asyncio.wait_for(src.reader.read(65536), timeout=max(1, remaining))
                    if not chunk:
                        return
                    dst.writer.write(chunk)
                    await dst.writer.drain()
                    STATS.bytes += len(chunk)
            except asyncio.CancelledError:
                raise
            except Exception as exc:  # noqa: BLE001 - one side ending must not kill the other
                if os.environ.get("TROVE_RELAY_DEBUG"):
                    await log(f"pipe {label} ended: {type(exc).__name__}: {exc}")
                return
            finally:
                done.set()

        await asyncio.gather(
            pump(a, b, bytes(a.buffer), "a->b"),
            pump(b, a, bytes(b.buffer), "b->a"),
        )


async def stats_server(relay: Relay, port: int) -> None:
    """Minimal health endpoint. No vault data, ever."""

    async def handler(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            await asyncio.wait_for(reader.read(1024), timeout=2)
        except Exception:
            pass
        import json

        body = json.dumps(STATS.snapshot()).encode()
        writer.write(
            b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
            + f"Content-Length: {len(body)}\r\nConnection: close\r\n\r\n".encode()
            + body
        )
        await writer.drain()
        writer.close()

    server = await asyncio.start_server(handler, "127.0.0.1", port)
    async with server:
        await server.serve_forever()


async def main_async(args: argparse.Namespace) -> None:
    relay = Relay(max_pairs=args.max_pairs, max_lifetime=args.max_lifetime)
    server = await asyncio.start_server(relay.handle, args.host, args.port)
    addrs = ", ".join(str(s.getsockname()) for s in server.sockets or [])
    await log(f"trove relay listening on {addrs} (blind forwarder, no keys held)")

    stop = asyncio.Event()

    def _stop(*_a):
        stop.set()

    loop = asyncio.get_running_loop()
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            loop.add_signal_handler(sig, _stop)
        except NotImplementedError:
            pass

    if args.stats_port:
        asyncio.create_task(stats_server(relay, args.stats_port))

    async with server:
        await stop.wait()
    await log("trove relay shutting down")


def main() -> int:
    ap = argparse.ArgumentParser(description="Trove blind relay")
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=DEFAULT_PORT)
    ap.add_argument("--max-pairs", type=int, default=int(os.environ.get("TROVE_RELAY_MAX_PAIRS", MAX_PAIRS_DEFAULT)))
    ap.add_argument("--max-lifetime", type=int, default=int(os.environ.get("TROVE_RELAY_MAX_LIFETIME", MAX_LIFETIME)))
    ap.add_argument("--stats-port", type=int, default=0, help="optional localhost health port")
    args = ap.parse_args()
    try:
        asyncio.run(main_async(args))
    except KeyboardInterrupt:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
