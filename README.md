# Trove

**Your notes, photos, links and files — in one place, on every device you own, with no server and no account.**

Trove is a private messaging-style vault for a single person (you). It looks and behaves like a chat app — one list of collections, a thread of messages, a composer — but there is nobody on the other end. Every message you "send" is a note to yourself, and it appears on your other devices directly, device to device.

Three apps, one codebase:

| Platform | Artifact |
|---|---|
| **Linux** | `trove-linux-x64.tar.gz`, `trove-linux-x86_64.AppImage`, or `packaging/install-linux.sh` (no root) |
| **Windows** | `trove-windows-x64.zip` and `Trove-Setup-x.y.z.exe` |
| **Android** | one universal `trove-universal-*.apk` (arm64 + armv7 + x86_64) |

![Trove on the desktop](docs/screenshots/02-desktop-capture.png)

<p align="center">
  <img src="docs/screenshots/01-welcome.png" width="49%" alt="Welcome screen" />
  <img src="docs/screenshots/03-mobile-chat.png" width="36%" alt="Chat thread" />
</p>

---

## Why it exists

WhatsApp takes seconds to open because it is a *multi-user, always-online* client: it opens a socket, fetches your chat list, runs a sync loop, and only then shows something. Trove has one user, no contacts and no real-time obligation, so it can be **local-first**:

* the app reads only from a local SQLite database and local files — opening it involves **no network call at all**;
* sync happens in the background, device to device, and nothing blocks the UI;
* if every other device is off, the app still opens instantly and works completely.

That is the whole trick. There is no cloud service to be slow, and none to pay for.

---

## Install

### Linux

```bash
# from a checkout after `flutter build linux --release`
./packaging/install-linux.sh          # installs into ~/.local, no root needed
```

That puts the GUI at `~/.local/bin/trove-gui`, the CLI at `~/.local/bin/trove`, adds a desktop entry and icons, and writes a Hyprland snippet with two keybindings.

Add the snippet to your Hyprland config once:

```
source = ~/.config/hypr/trove.conf
```

Then: `Super+Shift+V` opens Trove, `Super+Shift+T` opens quick capture.

Or use the portable builds: the `.tar.gz`/AppImage run from anywhere (`./trove`).

### Windows

Unzip `trove-windows-x64.zip` anywhere and run `trove.exe`, or install with `Trove-Setup-*.exe`. The build is unsigned, so SmartScreen will warn once; that is expected without a paid code-signing certificate.

### Android

Copy the universal APK to the phone and open it (allow "install unknown apps" for your file manager). The APK contains all three ABIs, so it installs on anything from a cheap armv7 phone to a modern arm64 device or an x86_64 tablet.

---

## First run: one device creates, the rest join

1. Open Trove on the device you want to be the source of truth.
2. **Create my vault** → give the device a name (`Sri's laptop`, `My phone`).
3. On the next device: **Join an existing vault**, then either
   * scan the QR code shown on the first device (*Settings → Paired devices → Pair*), or
   * copy the pairing code and paste it in.

Pairing transfers the 32-byte vault key. Everything after that is authenticated with that key; no password, no account.

> The pairing code **is** your vault. Anyone who scans it can read everything. It expires 15 minutes after it is generated, and it is only displayed when you explicitly tap *Reveal pairing code*.

---

## Making devices find each other

Trove connects devices directly. There are two supported paths.

### 1. Same Wi-Fi (nothing to configure)

Devices on the same network discover each other with encrypted UDP beacons and connect over TCP (port `45872`). Works on home Wi-Fi and on a phone hotspot. Some networks (hotel Wi-Fi, "client isolation" enabled) block peer-to-peer traffic — use Tailscale there.

### 2. Different networks: Tailscale (free, recommended)

Tailscale gives each device a stable private IP and DNS name, and its own encrypted WireGuard tunnel, so no ports are opened to the internet.

1. Install Tailscale on the laptop and the phone, sign both into the same tailnet.
2. On each device run `tailscale ip -4` (or look in the Tailscale app).
3. In Trove: **Settings → Paired devices → Add device address**, and add the *other* device's Tailscale name or IP with the port, one per line:

```
sris-laptop.tailnet-abc12.ts.net:45872
100.101.102.103:45872
```

4. Keep Tailscale running on both devices.

Full walkthrough, including MagicDNS and Android battery notes: [docs/TAILSCALE.md](docs/TAILSCALE.md).

---

## What you can do

**Capture**
* Text, with Markdown-ish formatting preserved exactly as typed
* Photos, videos, any file — drag & drop on desktop, share-sheet on Android
* Voice notes (recorded on Android, playable everywhere)
* Links become rich cards (title, description, site) fetched directly by your device
* Desktop quick capture: a global keybinding opens a small strip, type, Enter, done
* Android share target: share from any app straight into Trove

**Organise**
* Collections with an emoji and colour (the "chats" of this app)
* Tags inside a message, stars, pins (pinned messages appear in a strip at the top)
* Full-text search across every message, with type filters and instant results

**Read**
* WhatsApp-style bubbles, day dividers, image viewer with zoom, file cards
* Long-press / right-click any message: copy, edit, star, pin, save as, move, delete

**Stay safe**
* End-to-end encrypted transfers (X25519 handshake + ChaCha20-Poly1305)
* Attachments encrypted at rest with a key derived from the vault key
* Vault key in the OS keychain (Linux Secret Service, Android Keystore)
* Nothing leaves your devices unless a device you paired asks for it

**Keep it**
* Export a full backup (database + encrypted files) as a single zip
* Clean up unreferenced attachment bytes from settings
* Device list with last-sync times; forget a device at any time

---

## Command line

The CLI shares the vault with the GUI and does not need the app to be running.

```bash
trove init --name "Sri's laptop"        # create a vault from the terminal
trove add "remember the dentist"        # append a note
printf 'piped text' | trove add         # append from stdin (clipboard, scripts)
trove add --file photo.jpg notes.pdf    # attach files
trove add --to "Receipts" "₹180 thali"  # target a collection by name
trove list                              # collections + recent items
trove search goggles                    # full-text search
trove device                            # this device, peers, item count
trove capture                           # open quick capture in the running window
trove show                              # focus the running window (or launch it)
```

Example Hyprland bindings:

```
bind = SUPER SHIFT, T, exec, trove capture
bind = SUPER SHIFT, V, exec, trove show
bind = SUPER, N, exec, trove capture
```

The GUI notices CLI writes within a second (it watches the database file), so a capture from a keybinding appears in an already-open window.

---

## Building from source

```bash
flutter pub get
flutter test test/unit test/integration     # correctness (sync, crypto, database)
flutter test test/visual --update-goldens   # regenerate layout screenshots
flutter build linux --release               # Linux
flutter build windows --release             # Windows (must run on Windows)
dart build cli                              # the `trove` CLI
flutter build apk --release --target-platform android-arm,android-arm64,android-x64
```

`tools/make-keystore.sh` creates the Android signing key. **Back up `android/trove-release.jks` and `android/key.properties`**: without them you cannot update an installed app, only uninstall and reinstall.

GitHub Actions builds all three platforms — see `.github/workflows/build.yml`. Tagging `v1.2.3` publishes the artifacts as a release.

---

## Where things live

| What | Path |
|---|---|
| Vault (database + files) | `~/.local/share/trove/vault` (Linux), `%LOCALAPPDATA%\Trove\vault` (Windows), app-private dir (Android) |
| Settings | `trove/settings.json` next to it |
| Vault key | GNOME keyring / Android Keystore (falls back to a `0600` file where no keychain exists) |
| Ports | TCP `45872` (sync), UDP `45871` (LAN discovery) |

Override the location with `TROVE_HOME=/some/path` (useful for a portable install or a second vault).

---

## Limitations worth knowing

* **Sync needs both devices to be online at the same moment.** There is no store-and-forward relay. The phone keeps a foreground service while background sync is enabled, which makes "both online" the normal case; a laptop that was asleep converges the next time it wakes while the phone is online too.
* **Windows and Linux builds are unsigned**, so both will show an "unknown publisher" style warning until you sign them.
* **No in-app video playback on desktop** — videos open in the system player. Android plays them in-app.
* **Full-disk encryption is your at-rest defence for message text.** Attachment bytes are always sealed; the SQLite database holds text in plaintext so search can work. See [docs/SECURITY.md](docs/SECURITY.md).
* Android may kill the background sync service on aggressive battery-saving ROMs; exclude Trove from battery optimisation if sync feels stale.

## Documentation

* [AGENTS.md](AGENTS.md) — **for AI agents and new maintainers**: what the project is, a map of every file, the invariants that must not be broken, and the traps already paid for (start here before changing sync, storage or boot)
* [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) — how the sync protocol, clocks and storage fit together
* [docs/SECURITY.md](docs/SECURITY.md) — threat model, what is and is not encrypted
* [docs/TAILSCALE.md](docs/TAILSCALE.md) — connecting devices that are not on the same network
