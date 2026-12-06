# Architecture

Trove is one Flutter codebase producing three apps, with a Flutter-free Dart core so the same logic powers the GUI, the `trove` CLI and the headless tests.

```
lib/
├── main.dart                 entry point + desktop single-instance handoff
├── src/
│   ├── app.dart              MaterialApp, theme wiring, window setup
│   ├── app_controller.dart   owns the vault for the app's lifetime
│   ├── core/                 pure Dart, no Flutter imports
│   │   ├── crypto.dart       AEAD, HKDF, fingerprints, sealed blob format
│   │   ├── hlc.dart          hybrid logical clock
│   │   ├── db.dart           SQLite schema, migrations, DAO, FTS5 search
│   │   ├── blobs.dart        content-addressed encrypted attachment store
│   │   ├── engine.dart       facade: add/edit/delete/collections/backup
│   │   ├── pairing.dart      QR / copy-paste pairing payloads
│   │   ├── secrets.dart      key storage (keyring, keystore, 0600 file)
│   │   ├── media.dart        thumbnails, MIME sniffing, formatting
│   │   ├── paths.dart        XDG / Windows / Android locations
│   │   └── app_settings.dart per-device preferences
│   ├── sync/                 also pure Dart
│   │   ├── protocol.dart     frame types, wire constants
│   │   ├── channel.dart      handshake + encrypted frame channel
│   │   ├── session.dart      delta push/pull, blob transfer, live updates
│   │   ├── manager.dart      listening, dialling, dedupe, retries
│   │   └── discovery.dart    encrypted UDP beacons for same-LAN
│   ├── platform/             native.dart (channel), native.dart, desktop_ipc.dart
│   ├── features/             screens (onboarding, collections, chat, search, settings, pairing, viewer, shell)
│   └── ui/                   theme, shared widgets, thumbnail cache
└── bin/trove.dart            CLI
```

---

## Storage

One SQLite database per device, plus a content-addressed blob directory.

```sql
meta(key, value)                      -- vault id, last hlc, device name
devices(id, name, platform, ...)      -- every device that ever joined
collections(id, name, emoji, color, sort_key, hlc, archived, deleted)
items(id, collection_id, author_device, kind, body, meta, reply_to,
      created_at, edited_at, pinned, starred, deleted, hlc)
attachments(id, item_id, hash, name, mime, size, width, height, duration_ms, status)
peers(device_id, name, cursor_in, cursor_out, last_sync_at, last_address, manual_addresses)
items_fts(id UNINDEXED, text)         -- FTS5, falls back to LIKE if unavailable
```

Design decisions that matter:

* **`items.hlc` is the only version field.** Whole-row last-writer-wins. No field-level merge, no vector clocks. For one human writing notes, partial merges buy nothing and cost bug surface area; whole-row LWW is trivially provable.
* **Deletes are tombstones** with a fresh HLC and with `body`, `meta` and attachments cleared. The row survives so a peer that was offline still learns about the deletion, but the tombstone carries no private content, and the bytes become garbage-collectable.
* **Attachments are keyed by content fingerprint**, so the same photo in three collections costs one copy of the bytes locally and one transfer over the wire.
* **Items are ordered by `(created_at, id)`** for keyset pagination, which stays stable while new messages arrive; `hlc` is the sync ordering.
* **SQLite in WAL mode with `synchronous = FULL`.** A personal vault is small; losing the last note because the laptop lost power is a bad trade for microseconds.

### Blob format

```
TROVEBLOB1                       magic
[u32 length][ciphertext+tag]     chunk 0   (512 KiB plaintext, AEAD sealed)
[u32 length][ciphertext+tag]     chunk 1
...
TROVEEND1[u32 chunk count]       footer
```

Each chunk is sealed with ChaCha20-Poly1305 using a key derived from the vault key *and the content fingerprint*, and a deterministic nonce equal to the chunk index. Because the key is unique per content, `(key, nonce)` never repeats for different plaintext, so convergent encryption stays safe while preserving deduplication.

The reader verifies the nonce it expects against the nonce on the wire, so a tampered, reordered or replayed chunk is rejected before decryption. The footer's chunk count catches truncation.

---

## Conflict-free-ish synchronisation

Trove does not need consensus; it needs convergence: any two devices that sync end up identical.

### Clocks

Every mutation gets a **hybrid logical clock** `(wallMillis, counter, nodeId)`, encoded as a 30-character sortable string:

```
000001752513920000-00000-a1b2c3d4
```

* `now()` uses wall time if it moved forward, otherwise increments the counter — so a device whose clock jumps backwards still produces increasing timestamps.
* `observe(remote)` folds a received timestamp in, so every later local write sorts *after* everything the device has seen. This is what makes the delta rule below transitive.
* Remote timestamps more than an hour in the future are clamped, so one device with a broken clock cannot poison ordering forever.

### Delta sync

Per peer, each device stores two watermarks:

* `cursor_in` — the highest HLC received from that peer,
* `cursor_out` — the highest HLC sent to that peer.

On connect both sides send a `STATE` frame carrying their cursors. Each side then pushes `SELECT * FROM items WHERE hlc > :peer_knows_about_me ORDER BY hlc LIMIT 200` in batches until exhausted. Applying a batch is idempotent: an incoming row is written only if its HLC is greater than the local row's HLC.

Two subtle points that took a test to get right:

1. **Both watermarks advance on receive.** After applying a batch up to cursor *X*, everything ≤ *X* exists on both sides, so the local `cursor_out` may move to *X* as well. Without this, each device re-sent the other's rows back on every reconnect (harmless, but a pointless round trip per row, and it made the two sides ping-pong).
2. **Cursors only advance after the batch is committed**, and the merge is idempotent, so a crash mid-sync simply re-sends from the last committed cursor (at-least-once delivery).

### Attachments

Attachment bytes are requested, not piggy-backed:

1. The receiver notices `attachments.status = 'missing'` for rows it has just applied, and sends `WANT_BLOBS {hashes}`.
2. The sender replies `BLOB_START {hash, size}`, then `BLOB_CHUNK` frames, then `BLOB_END`.
3. The receiver writes chunks to a temp file, verifies the byte count, and renames it into the content-addressed path atomically.

Blob chunks are the one place a frame is sent **unsealed by the session key**: the payload is already AEAD-sealed by the attachment cipher, whose key is bound to that exact fingerprint, so a second encryption pass would only burn CPU on multi-gigabyte videos. The channel verifies that raw frames can only ever carry blob chunks.

Missing blobs are re-requested at the start of every session, so a transfer interrupted by a phone dying heals itself later.

### Discovery and connection management

* **LAN**: encrypted UDP beacons every 5 s on port `45871`, sealed with a key derived from the vault key, so unrelated vaults cannot read or forge them and device names are not broadcast in the clear.
* **Remote**: manually configured `host:port` entries (Tailscale names, static IPs), tried on a 12 s cycle with exponential backoff per peer.
* Both sides dial each other. Duplicate connections are resolved deterministically: **the device with the smaller id keeps its outbound connection**, so both ends discard the same socket.
* A session stays open after the initial sync; local writes are pushed immediately, which is what makes the other device update while you watch.
* Every socket write is wrapped: a peer disappearing mid-write becomes `ConnectionClosed`, never an unhandled exception.

### Deletion of a collection

Deleting a collection tombstones every item inside it, then tombstones the collection. Because tombstones are ordinary rows with HLCs, the deletion propagates exactly like any other change, including to devices that were offline at the time.

---

## Platform integration

| Need | Linux | Windows | Android |
|---|---|---|---|
| Key storage | Secret Service (`secret-tool`) → `0600` file fallback | DPAPI via channel → file fallback | Android Keystore (AES-GCM wrapped SharedPreferences) |
| Single instance / "open" | unix socket in `$XDG_RUNTIME_DIR` | loopback TCP | n/a (`singleTask`) |
| Quick capture | `trove capture` → IPC → small window | same | share sheet |
| Background sync | process stays alive after window hides | same | foreground `dataSync` service |
| LAN discovery | plain UDP | plain UDP | UDP + `WifiManager.MulticastLock` |
| Voice notes | not recorded (drop an audio file) | same | `MediaRecorder`, 44.1 kHz AAC |
| Opening files | `xdg-open` | `start` | `FileProvider` + `ACTION_VIEW` |

The key-store resolution is deliberately identity-aware: a store that already holds the vault key wins, otherwise the OS keychain is preferred. Otherwise a machine whose keyring starts working later would silently open a second, empty vault.

---

## Testing

* `test/unit/core_test.dart` — HLC ordering and clamping, AEAD round trips and tamper detection, blob sealing, fingerprints, MIME sniffing, formatting, image probing.
* `test/integration/sync_convergence_test.dart` — two real vaults, real SQLite files, real TCP over loopback. Covers: deterministic default collection, two-way text, attachment transfer with byte-exact decryption, edits/stars/pins/deletes, offline queue and reconnect, simultaneous conflicting edits converging on one winner, no echo storms, collection deletion cascading.
* `test/visual/screens_golden_test.dart` — golden images of the real screens (layout regression only; test fonts differ from the bundled one).
