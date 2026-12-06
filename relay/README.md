# Trove relay

A **blind** byte forwarder that lets two paired Trove devices sync across
different networks. It never holds a key and never parses a frame, so a relay
operator sees ciphertext only — the property `docs/SECURITY.md` already asserts.

## Why it exists

Devices on the same Wi-Fi find each other with encrypted UDP beacons
(`lib/src/sync/discovery.dart`). That dies at the router. Behind two different
NATs there is nothing to dial, so a public meeting point is required. This is
that meeting point, and it is deliberately the dumbest possible one.

## What it does not do

- It does **not** store messages. Both devices must be online at the same time;
  this is a forwarder, not a mailbox. Store-and-forward is a separate project
  (it changes schema and the threat model).
- It does **not** authenticate you. The vault key is the only secret; the relay
  only groups peers by an opaque tag.
- It does **not** know your content, your collection names, or your device names.

## Run it

```bash
python3 relay.py --port 45872 --stats-port 8099
```

| Flag | Default | Meaning |
| --- | --- | --- |
| `--host` | `0.0.0.0` | Bind address |
| `--port` | `45872` | Relay port (matches Trove's sync port) |
| `--max-pairs` | 512 | Concurrent waiting peers |
| `--max-lifetime` | 1800 | Max seconds a pair may stay open |
| `--stats-port` | off | Localhost-only JSON health endpoint |

Environment overrides: `TROVE_RELAY_MAX_PAIRS`, `TROVE_RELAY_MAX_LIFETIME`.

## Wire protocol

Client opens TCP and sends, before anything else:

```
[u8 'T'][u8 proto=1][u16 tagLen BE][tag bytes]
```

The relay replies with one status byte, then goes transparent:

| Byte | Meaning |
| --- | --- |
| `0x00` | rejected (bad tag, malformed preamble, or at capacity) |
| `0x01` | registered, waiting for a peer |
| `0x02` | paired — bytes now flow both ways unmodified |

The tag is `crypto.publicTag` — the first 4 bytes of the vault id as hex. It
groups peers without revealing the vault, and without it a stranger cannot join
your session.

## Test

```bash
python3 test_relay.py     # 8 checks: pairing, transparency, isolation, capacity, reject
```

## Deploy notes

- **TLS**: put the relay behind TLS in production and set `relayTls: true` in the
  app. Payload confidentiality does not depend on it — the X25519 handshake and
  ChaCha20-Poly1305 sit above this layer — but TLS keeps metadata off the wire.
- **Capacity**: each pair costs two sockets and negligible CPU. A $5 VPS handles
  hundreds of pairs; the bound is bandwidth, not connections.
- **The relay is a server.** If it is down, cross-network sync is down. Same-network
  sync keeps working, because discovery and direct dial do not use it.
