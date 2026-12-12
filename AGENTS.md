# AGENTS.md — working on Trove

This file is for an AI agent (or a new maintainer) picking this repository up cold.
It explains what the project is, how the code is laid out, which invariants must not
be broken, and which traps have already cost someone a day.

For the human-facing pitch see [README.md](README.md). For deeper design notes see
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) and [docs/SECURITY.md](docs/SECURITY.md).

---

## 1. What this is

Trove is a **single-user, local-first** notebook: text, photos, video, files, voice
notes and links, organised into collections, with **direct device-to-device sync**.
Linux, Windows and Android are built from one Flutter codebase.

Deliberate design constraints — do not "improve" these without a decision:

| Constraint | Reason |
|---|---|
| **One user, no accounts** | There is nobody to share with. No auth system, no user table. |
| **No server, no cloud** | The vault lives on the user's devices. There is no backend to operate, pay for or trust. |
| **Reads never touch the network** | The whole point is that opening the app is instant. A local SQLite read is the entire hot path. |
| **Sync is device→device; a *blind* relay only bridges NATs** | Same-network sync uses encrypted UDP beacons + direct dial and never touches the relay. Across networks the relay forwards bytes it cannot read (`relay/`). Still no store-and-forward: **both devices must be online at once.** |
| **Message text is plaintext at rest** | Sync is encrypted; storage relies on full-disk encryption. See docs/SECURITY.md — do not claim otherwise. |

Platforms are not equal: **Windows cannot be cross-compiled from Linux**, and Android
needs a real SDK+NDK. Both are produced by GitHub Actions (`.github/workflows/build.yml`).

---

## 2. Invariants — break these and data is lost or devices silently stop syncing

1. **Ordering is HLC, merge is whole-row LWW.** Every row carries an `hlc` string.
   Conflicts resolve by comparing HLC, never by wall clock. `lib/src/core/hlc.dart`
   encodes `(wallMs, counter, node)` into a 30-char sortable string — string order *is*
   time order. Remote clocks are clamped to ±1h (`observeRemote`) so a phone with a
   wrong timezone cannot win forever.
2. **Deletes are tombstones.** A deleted item keeps its row, with `deleted = 1` and
   body/meta/attachments stripped. Removing the row would let an offline device
   resurrect it. Never `DELETE FROM items` for a user-initiated delete.
3. **The vault identity is scoped by vault path.** The key is
   `trove.identity.v1.<8 hex of sha256(vaultRoot)>` via `identityStorageKey()`.
   A shared key silently lets a second vault (or a test vault under `TROVE_HOME`)
   adopt the real vault's identity. Anywhere that reads/writes an identity must use
   the same key the engine will use.
4. **Watermarks move on receive.** `cursor_in` / `cursor_out` per peer both advance
   when a batch arrives, and the sender advances `cursor_out` to what it just sent.
   Without this, every reconnect re-sends the peer's own rows (the "echo storm").
5. **Attachment bytes are content-addressed and encrypted with a derived key.**
   Blob key = HKDF(vaultKey, salt = vaultId, info = `trove/blob/v1/<fingerprint>`).
   The fingerprint is therefore the dedup key *and* part of the secret. Do not store
   attachments under a random name; do not store them unencrypted.
6. **Duplicate connections are resolved deterministically.** Both devices dial each
   other. The device with the **smaller id keeps its outbound connection**. Without a
   shared rule the two sides disagree and both sockets die.
7. **The pairing payload contains the vault key.** Treat it as a password: short
   lifetime (15 min), generated only on request, never logged.

---

## 3. Layout

```
lib/main.dart                  entry point; single-instance guard via DesktopIpc
lib/src/app.dart               TroveApp, TroveScope (InheritedNotifier), window sizing,
                               IPC command handling, QuickCaptureDialog on 'capture'
lib/src/app_controller.dart    TroveController: boot(), createVault(), joinVault(),
                               _openExisting(), _attach(), _startSync(), boot.log writing
lib/src/core/                  platform-agnostic domain layer
  crypto.dart                  X25519, HKDF, ChaCha20-Poly1305, fingerprints,
                               blob seal/open, sealFileToBlob
  hlc.dart                     hybrid logical clock (see invariant 1)
  ids.dart                     uuidv7, uuidFromDigest, base32 helpers
  models.dart                  TroveItem, Collection, Attachment, DeviceInfo, PeerRecord…
  db.dart                      schema + migrations + DAO + FTS5 + cursors   (~1000 lines)
  blobs.dart                   BlobStore: content-addressed encrypted files,
                               installRawBlob, temp files for incoming blobs
  engine.dart                  VaultEngine — the facade the UI talks to (~740 lines)
  secrets.dart                 SecretStore: SecretToolStore / FileSecretStore,
                               resolveSecretStore(), loadOrCreateIdentity()
  pairing.dart                 PairingPayload encode/decode + LAN address enumeration
  paths.dart                   TrovePaths.resolve(); TROVE_HOME override
  app_settings.dart            settings.json (device name, manual peers, listen port)
  media.dart                   image probing/thumbnails, byte formatting
  link_preview.dart            OpenGraph fetch + cached preview metadata
  notifier.dart                TroveNotifier<T> used by the UI
lib/src/sync/                  network layer
  protocol.dart                frame types, ports, LocalHello/RemoteHello, limits
  channel.dart                 SecureChannel: handshake + sealed framed transport
  session.dart                 SyncSession: STATE exchange, batching, blob transfer
  manager.dart                 SyncManager: listener, dialer, dedupe, backoff, status,
                               chooses direct dial vs relay per peer
  discovery.dart               encrypted UDP beacons on 45871, subnet broadcasts
  relay_client.dart            RelayClient: preamble + pairing handshake with the
                               blind relay, returns a transparent socket
lib/src/features/              screens; each ~150-750 lines
  onboarding/  collections/  chat/  viewer/  search/  settings/  pairing/  capture/
  shell.dart                   adaptive shell: 2-pane ≥860px, one pane below; PopScope
lib/src/ui/                    theme, shared widgets, thumbnail cache
lib/src/platform/              native.dart (MethodChannel app.trove/native),
                               desktop_ipc.dart (single instance + show/capture/sync)
bin/trove.dart                 CLI: init, add, capture, show, sync, list, search, device
android/app/src/main/kotlin/   MainActivity.kt (share intake, voice), SyncService.kt (FGS)
test/unit/                     crypto, HLC, db, media, settings, relay pairing/tags
test/integration/              two real engines over loopback TCP — the important tests;
                               relay_client_test (preamble/status) and
                               relay_convergence_test (two devices through the relay)
test/visual/                   golden layout tests (Ahem font: layout only, not type)
relay/                         standalone blind relay (Python, stdlib only)
  relay.py                     pairs two clients by vault tag, then copies bytes
  test_relay.py                8 checks: pairing, transparency, isolation, capacity
tool/seed_demo.dart            dev helper to fill a demo vault
packaging/                     .desktop, Inno Setup .iss, install-linux.sh
.github/workflows/build.yml    test → linux → windows → android → release on tag
```

---

## 4. Data model

SQLite (WAL, `synchronous=FULL`) at `<vaultRoot>/vault.db`.

Tables: `meta`, `devices`, `collections`, `items`, `attachments`, `peers`, plus
`items_fts` (FTS5, with a LIKE fallback when FTS5 is unavailable).

Every syncable row carries: `id` (uuidv7), `hlc`, `deleted`, and `created_at`/`updated_at`.
`items` holds `collection_id`, `kind` (text/photo/video/audio/file/link), `body`,
`meta` (JSON), `pinned`, `starred`, `tags`, `hlc`.

`peers` stores per-peer `cursor_in`, `cursor_out`, `last_sync_at`, `last_address`,
`manual_addresses`. Addresses are `host:port`, or `[v6]:port` for IPv6.

The **default collection** ("Notes to Self") is derived, not created randomly:
`VaultEngine.defaultCollectionId(vaultId)` = `uuidFromDigest(...)`, so two devices
joining the same vault agree on it without coordinating.

---

## 5. Sync protocol (short version; details in docs/ARCHITECTURE.md)

Transport is **raw TCP**, no TLS. Ports: **45872 sync**, **45871 discovery** (UDP).

Handshake: X25519 ephemeral exchange, HMAC over the transcript keyed by the vault key,
then per-direction ChaCha20-Poly1305 with counter nonces. Frames:
`[u8 flags][u32 len][body]`; bit0 of flags = sealed. Only `blobChunk` may be raw
(its payload is already AEAD-sealed).

Frame types: `hello 1`, `helloAck 2`, `auth 3`, `authOk 4`, `state 10`,
`syncRequest 11`, `syncBatch 12`, `syncDone 13`, `wantBlobs 20`, `haveBlobs 21`,
`blobStart 22`, `blobChunk 23`, `blobEnd 24`, `blobError 25`.

Flow: both sides send STATE (device info, cursors, counts) → each asks for rows newer
than its `cursor_in` → batches of 200 (`syncBatchItems`) → missing blobs requested by
fingerprint → session stays open so later local edits push immediately.

Discovery: UDP beacons sealed with a key derived from the vault key, so beacons leak
neither device name nor existence to non-members. Beacons go to `255.255.255.255`
**and** every interface's `/24` broadcast (a laptop on Wi-Fi + USB tether is on two
networks at once; the limited broadcast only leaves through one).

### Blind relay (cross-network only)

`relay/relay.py` is a dumb forwarder: it pairs two TCP clients that sent the same
tag, then copies bytes in both directions and parses nothing. It holds no key, so it
sees ciphertext only — the X25519 + ChaCha20-Poly1305 session sits *above* it.

Preamble, sent before anything else:
`[u8 'T'][u8 proto=1][u16 tagLen BE][tag]`, where tag = `crypto.publicTag`
(first 4 bytes of the vault id as hex). One status byte comes back:
`0x00` rejected *(bad tag / at capacity)*, `0x01` registered-waiting, `0x02` paired
*(now transparent)*. First client to arrive is the "server" role, so the existing
handshake still decides who is who.

Relay settings live in `settings.json`: `relayEndpoint`, `relayPort` (default 45872),
`relayTls`, `relayEnabled`. Empty endpoint = relay off, LAN/Tailscale only.
The app works fine with the relay down; only cross-network peers are affected.

---

## 6. Platform specifics worth knowing before you touch them

- **Secrets.** Linux: `secret-tool` (real store/lookup probe, not `--version`) with a
  `0600` file fallback. Android: Keystore-backed AES-GCM via the method channel.
  Tests inject `MemorySecretStore`.
- **Android build.** `android/app/build.gradle.kts` reads `android/key.properties`
  (gitignored) and falls back to the debug signing config. **Do not add `abiFilters`** —
  they conflict with `--split-per-abi` ("ndk abiFilters cannot be present when splits
  are enabled"). ABI choice belongs to `--target-platform` / `--split-per-abi`.
- **Single instance / IPC.** `desktop_ipc.dart` holds a loopback TCP listener; the CLI
  forwards `show` / `capture` / `sync` to the running window instead of starting a
  second one. The server acts on the first complete JSON message with a short settle
  timer and `destroy()`s the socket — waiting for a graceful close hung the CLI.
- **Mobile navigation.** On phones the chat is a *pane of the shell*, not a Navigator
  route. Android's back gesture therefore needs an explicit `PopScope`; otherwise it
  pops to the root and exits the app.
- **Flutter version.** The project targets Flutter **3.50.x** / Dart 3.14, where
  Material comes from **`package:material_ui/material_ui.dart`** (the canonical
  import). `package:flutter/material.dart` is deprecated after 3.47.
- **The relay is a server, and that trade-off is real.** It is an availability
  dependency for cross-network sync only. Keep TLS in front of it in production
  (`relayTls: true`) for metadata hygiene, not for payload secrecy. Default tag
  grouping means the relay learns *that* two devices synced, never what.
- **sqlite3** uses Dart **native assets / build hooks** (`sqlite3` 3.9+, FTS5 enabled).
  `sqlite3_flutter_libs` is EOL and must not come back. Because of build hooks,
  `dart compile exe` is unsupported — use `dart build cli`.

---

## 7. Build, test, run

Toolchain on the original machine lives in `~/dev`; source it first:

```bash
source ~/dev/toolchain/env.sh    # JAVA_HOME, ANDROID_HOME, PUB_CACHE, GRADLE_USER_HOME, PATH
```

```bash
flutter pub get
flutter analyze --no-fatal-infos            # 50+ info-level lints are expected; 0 warnings/errors
flutter test test/unit test/integration      # unit + integration (incl. relay) — must stay green
flutter build linux --release                # app bundle
dart build cli                               # CLI bundle (build/cli/linux_x64/bundle/bin/trove)
bash packaging/install-linux.sh              # install to ~/.local (GUI + CLI + .desktop)
```

Android (needs SDK + NDK; slow first time):

```bash
flutter build apk --release --target-platform android-arm,android-arm64,android-x64  # universal
flutter build apk --release --split-per-abi                                          # per-ABI
```

CI is the supported path for Windows and for release artifacts:

```bash
gh workflow run build.yml          # or just push to main
git tag -a v1.0.3 -m "…" && git push origin v1.0.3   # additionally publishes a Release
```

Relay (Python 3, stdlib only — no dependencies):

```bash
python3 relay/test_relay.py                                  # 8 relay checks
python3 relay/relay.py --port 45872 --stats-port 8099         # run it locally
python3 relay/relay.py --port 45872 --max-pairs 512 --max-lifetime 1800
```

The Android job publishes `SHA256SUMS-android.txt`; a release carries the checksum file
too, because truncated downloads over slow links fail with "package appears to be invalid".

---

## 8. Traps that already cost time (read before debugging)

- **Swallowed exceptions hide real bugs.** `boot()` failures are appended to
  `<support>/boot.log`; keep that habit. The classic symptom of a silent fallback was
  "an existing vault always showed the welcome screen".
- **Never read state through a getter immediately after assigning it.** The original
  boot bug did `state.value = AppState(engine: engine, …)` where `engine` was a getter
  reading the *old* state. Use the freshly constructed object.
- **Tests can be green while the app is broken.** Creating a vault from the UI worked
  even when opening an existing one failed. When touching boot, identity, or paths,
  run the app, not just tests.
- **A sealed frame's nonce is transmitted, and `aeadOpen` must verify it.** An early bug
  sliced the nonce into the ciphertext.
- **Blob readers must detect truncation.** The format is `TROVEBLOB1` + `[u32 len][AEAD
  chunk]`* (512 KiB chunks) + a `TROVEEND1` footer carrying a u32 chunk count. A footer
  peek once compared 4 bytes against the 9-char magic and reported "implausible chunk
  length" — always compare against `blobFooterMagic.substring(0, 4)`.
- **`pgrep -f`/`pkill -f` match your own shell.** Use `pgrep -x <comm>`, or the bracket
  trick, or look the PID up by port (`ss -tlnp`).
- **GitHub Actions kills the whole workflow file** if a step-level `if` references the
  `secrets` context. Promote the secret to job-level `env` and test `env.X != ''`.
- **`flutter analyze` exits 1 on info lints**, so CI passes `--no-fatal-infos`.
- **A Gradle build killed mid-flight leaves `android/.gradle/noVersion/buildLogic.lock`**
  and the next build fails with "Timeout waiting to lock build logic queue".

---

## 9. Current state and known gaps

Shipped: **v1.0.3** — Linux, Windows, universal + per-ABI APKs, plus the blind relay.
CI builds all three platforms on every push and publishes a Release on a `v*` tag.

Known limitations, in rough priority order:

1. **Store-and-forward does not exist.** The relay forwards live traffic only, so both
   devices must still be online at the same time. Adding a mailbox changes the schema
   and the threat model — treat it as a separate project, not a tweak.
2. **The relay is a single point of failure for cross-network sync.** If it is down,
   same-network sync still works (discovery + direct dial do not use it), but mobile
   data ↔ home Wi-Fi does not.
3. **IPv6 is not wired up yet.** The listener binds `InternetAddress.anyIPv4` only, the
   pairing payload enumerates IPv4 only, and `_Candidate.parse` splits on the last `:`
   which breaks `[v6]:port`. IPv6 has no NAT, so wiring it could remove the relay
   dependency for many networks — the most promising remaining win.
4. **No device revocation.** Deleting a peer row stops the UI from showing it, but the
   peer still holds the vault key.
5. **Desktop has no in-app video playback** (opens the file in the system player).
6. **Builds are unsigned.** APKs use the debug key; Windows/Linux are unsigned.
7. **Golden tests render Ahem blocks**, so they verify layout only, never typography.

Roadmap sketch for the remaining any-network work (not implemented): dual-stack
listener, advertise IPv6 in the pairing payload, bracketed-endpoint parsing, exchange
fresh endpoints over any live session, and a simultaneous-open (hole-punch) attempt
before falling back to the relay.

---

## 10. Conventions

- Dart, 2-space indent, `const` where possible. Lints live in `analysis_options.yaml`.
- Comments explain **why**, not what; the existing code keeps a short "why" above
  non-obvious decisions. Match that tone.
- Any behaviour that can fail silently (boot, sync, secrets) must leave a diagnostic
  trail somewhere a user can find it.
- When you change the wire protocol, bump `Protocol.version` and keep old peers working
  where cheap (unknown JSON keys are ignored; missing fields default to 0/null).
- Commit messages: one line of intent, then a short paragraph of *why* — several commits
  in this repo document bugs that would otherwise be reintroduced.
- Before committing: `flutter analyze --no-fatal-infos` clean of warnings, and
  `flutter test test/unit test/integration` green.
