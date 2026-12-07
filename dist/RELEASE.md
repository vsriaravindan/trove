# Trove 1.0.3 — any-network sync over a blind relay

Built from `a91293b`. The point of this release: **two devices that cannot reach each other directly
still sync**, through a relay that only ever sees ciphertext.

## Download

| File | Size | For |
| --- | --- | --- |
| `trove-universal-1.0.3.apk` | 89 MB | any Android phone — use this if you are unsure |
| `trove-arm64-1.0.3.apk` | 36 MB | modern phones (most devices from ~2017 on) |
| `trove-armv7-1.0.3.apk` | 33 MB | older / low-end phones |
| `trove-x86_64-1.0.3.apk` | 38 MB | emulators and x86 tablets |

`SHA256SUMS.txt` covers every file: `sha256sum -c SHA256SUMS.txt`.

These are **unsigned release builds** — Android will warn once. Enable "install unknown apps" for
your file manager, then open the APK.

> Upgrading from 1.0.2? Install straight over it. This build is `versionName 1.0.3`,
> `versionCode 4` (per-ABI: 1004 / 2004 / 4004), so it upgrades in place and keeps your vault.

## What's new

- **Blind relay** (`relay/relay.py`) — a forwarder that pairs two peers and moves bytes without
  holding keys, parsing frames, or terminating the handshake. Run it anywhere both devices can reach.
- **Relay in the pairing payload** — the QR/copy code now carries the relay route, so a phone that
  joins can dial the relay immediately.
- **Relay as fallback, never default** — dial order is discovery → last known address → manual peers →
  relay. On the same Wi-Fi you still get a direct connection.
- **Old pairing codes still parse.** A v1 payload with no relay field is accepted unchanged.
- **Settings → Sync → Relay address** — accepts `host`, `host:port`, or a pasted URL. Empty means
  LAN/Tailscale only.

## Run the relay

```bash
python3 relay/relay.py --port 45872 --stats-port 8099
```

Then set that address in **Settings → Sync → Relay address** on both devices. Stats:

```bash
curl http://127.0.0.1:8099/stats
# {"uptime_s": 6, "pairs_total": 0, "pairs_active": 0, "bytes_relayed": 0, "rejected": 0}
```

## Verified in this build

- **42/42** unit + integration tests (`flutter test test/unit test/integration`), including relay
  convergence: two real vaults converging through the real Python relay with LAN discovery and direct
  addresses switched off.
- **9/9** relay protocol tests (`python3 relay/test_relay.py`).
- `flutter analyze lib` — 46 info-level notes, identical to baseline; **no errors, no warnings**.
- Artifact identity checked with `aapt2 dump badging`: `versionName 1.0.3`, `versionCode 4`, minSdk 24,
  targetSdk 36. Each per-ABI split contains exactly one ABI and no others.
- Relay code confirmed present in the compiled `libapp.so` (`relayEndpoint`, `relayTls`,
  `Relay address`, `TROVE1`).
- Relay server started standalone and answered `/stats`.

## What still does not work

- **Store-and-forward.** Both devices must be online at the same time. A note written while the peer is
  off arrives when the peer next wakes while this device is also online. This is a schema change, not a
  transport one.
- **No Linux or Windows artifact in this release.** Earlier releases shipped them; this one is Android
  only, rebuilt for the relay. Build desktop from source with `flutter build linux`. Windows needs a
  Windows host with MSVC — the code is platform-neutral (`dart:io` only), but I have not built it there
  and will not claim it.
- **The relay is not hosted for you.** This release gives you the server, not a public endpoint. A relay
  you control is the only kind that keeps the promise that nobody else can read your vault.

## Note on the artifacts

The `dist/` folder from the previous session held APKs labelled 1.0.3 that were actually built before
the version bump — `aapt2` reported `versionName 1.0.1`, so installing them over 1.0.2 would have
failed as a downgrade. They were rebuilt from `a91293b` for this release and re-verified.
