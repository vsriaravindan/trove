# Trove 1.0.3 — any-network sync

Built from `dd2aed2` on the fork. Verified in this build:

- 42/42 unit + integration tests (including relay convergence)
- 9/9 relay protocol tests
- Linux binary launches (headless: expected GTK no-display warning only)

## Artifacts

| File | Size | For |
|---|---|---|
| `trove-universal-1.0.3.apk` | 93 MB | any Android phone (arm64 + armv7 + x86_64) |
| `trove-arm64-1.0.3.apk` | 37 MB | modern phones |
| `trove-armv7-1.0.3.apk` | 34 MB | older phones |
| `trove-x86_64-1.0.3.apk` | 40 MB | tablets / emulators |
| `trove-linux-x64-1.0.3.tar.gz` | 13 MB | Linux desktop, run `./trove` |

APKs are unsigned release builds — Android will warn once. Install with
"allow unknown apps" for your file manager.

## The relay

Ship `relay/` anywhere reachable and set the address in
**Settings → Sync → Relay address** as `host:port`. Leave it empty for LAN-only.

```bash
python3 relay.py --port 45872 --stats-port 8099
```

Syftet: two devices on different networks pair by QR once, then sync through
the relay whenever both are online. The relay never holds a key and never parses
a frame, so it sees ciphertext only.

## What still does not work

- **Store-and-forward.** Both devices must be online at the same time. A note
  written while the peer is off arrives when the peer next wakes while this
  device is also online. This is a schema change, not a transport one.
- **Windows build.** Not produced here: cross-compiling Flutter Windows needs a
  Windows host with MSVC. The code is platform-neutral (pure `dart:io`), so it
  should build there, but I have not verified it and will not claim it.
