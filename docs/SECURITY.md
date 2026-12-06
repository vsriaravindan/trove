# Security

Trove has one user and no server. The security model is correspondingly small: **the vault key is the only secret**, and any device holding it is trusted.

## What is protected, and how

| Asset | Protection |
|---|---|
| Vault key (32 bytes) | Linux Secret Service / Android Keystore; `0600` file only as a fallback |
| Attachment bytes at rest | ChaCha20-Poly1305, key derived from vault key + content fingerprint |
| Data in transit | X25519 handshake, then ChaCha20-Poly1305 per direction |
| Peer authentication | HMAC over the handshake transcript, keyed by HKDF(vault key) |
| LAN discovery beacons | AEAD sealed with a key derived from the vault key |

## Threat model

**Defended against**

* Someone on the same Wi-Fi network sniffing traffic: every frame is encrypted, and the handshake is authenticated with the vault key, so a passive attacker learns only that two IPs are talking.
* An active man in the middle without the vault key: the AUTH/AUTH_OK exchange cannot be completed, and the session keys never match. A relay that merely forwards bytes gains nothing — it sees ciphertext only.
* A peer impersonating another: devices authenticate with the vault key, so any device with the key is (by design) indistinguishable from any other.
* Unauthenticated blob injection: blob chunks are AEAD sealed with a key bound to the content fingerprint, and replayed/reordered chunks are rejected by nonce checking.
* A stolen vault directory *without* the key: attachment bytes are useless ciphertext.
* Replay of a transport frame: the session cipher's nonce is a counter, checked against the nonce on the wire.

**Not defended against**

* **A compromised device that holds the vault key.** It can read everything and join the vault. Revocation is not implemented — see below.
* **An attacker with your unlocked session.** The app relies on OS-level user isolation.
* **Plaintext message text at rest.** `items.body` lives in SQLite in plaintext so full-text search works. Use full-disk encryption (LUKS, BitLocker, Android FBE) — which is the correct place for this anyway. This is the same trade-off WhatsApp makes.
* **Screenshots of the pairing QR.** Treat the code as the vault password; it expires after 15 minutes and is only shown on demand.
* **Traffic analysis / metadata.** An observer can see that two devices exchange bytes, and roughly how much and when. Content is opaque.

## Pairing

The pairing payload is `TROVE1:<base64url(json)>` containing the vault id, vault key, device name, port and a list of candidate addresses, plus an expiry timestamp. It is transported by QR code or clipboard — out of band, by a human.

After pairing, the key is never sent again. Devices authenticate each other with it.

## Vault key storage by platform

| Platform | Mechanism | Notes |
|---|---|---|
| Linux | `secret-tool` (Secret Service) | Requires a running keyring agent. Verified with a real store/lookup round trip, not `--version`. |
| Linux fallback | `<support>/secrets/trove.identity.v1.secret`, `0600` | Used when no keyring is reachable (headless, minimal WM). Same-user processes can read it. |
| Android | AES-256-GCM key in Android Keystore, wrapping the identity blob in SharedPreferences | Key material never leaves the TEE/StrongBox-backed keystore. |
| Windows | DPAPI via platform channel; falls back to a file | The file fallback is a known gap, documented rather than hidden. |

Resolution rule: **whichever store already holds the identity wins.** Only when none does is the OS keychain preferred. This prevents the "keyring came back and opened a second empty vault" failure mode.

## Secrets in the codebase

There are none. The GitHub Actions workflow takes the Android signing key from repository secrets; without them the CI still builds a debug-signed release APK. `android/key.properties` and `*.jks` are gitignored.

## Revocation

There is no "kick this device out" button that actually revokes cryptographic access, and pretending otherwise would be worse than saying so: any device that has ever held the vault key can decrypt anything it can obtain.

The only real revocation is **creating a new vault** (new key) and pairing the devices you still trust. `Settings → Paired devices → Forget` removes a peer locally so it is no longer dialled or answered, but it does not un-learn what that device already has.

## Reporting

This is a personal app; there is no bug bounty. If you find a flaw, treat it as a good reason to rotate the vault key by starting a new vault.
