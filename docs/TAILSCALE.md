# Connecting devices that are not on the same network

Trove finds devices automatically on the same Wi-Fi. When they are apart — phone on mobile data, laptop at home — you need a private path between them. [Tailscale](https://tailscale.com) is the easiest: free for personal use, no port forwarding, no server of yours.

There is no Trove relay and no Trove account. Tailscale is only the wire.

---

## 1. Install Tailscale on each device

**Linux (Arch / Omarchy)**

```bash
sudo pacman -S --needed tailscale           # or: yay -S tailscale
sudo systemctl enable --now tailscaled
sudo tailscale up
```

**Android**

Install *Tailscale* from the Play Store, sign in, and enable the VPN when prompted. Keep the persistent notification — Android uses it to keep the tunnel alive.

Sign both into the **same tailnet** (same login account).

---

## 2. Get each device's address

```bash
tailscale ip -4          # e.g. 100.101.102.103
tailscale status         # shows DNS names, e.g. sris-laptop.tailnet-abc12.ts.net
```

On Android the IP is shown in the Tailscale app.

MagicDNS (on by default) means you can use the name instead of the IP. Names survive IP changes, so prefer them.

---

## 3. Tell Trove about the other device

Trove cannot guess a Tailscale name, so add it once per device.

1. Open Trove → **Settings → Paired devices → Add device address**.
2. Add the *other* device, one entry per line, with the sync port:

```
sris-laptop.tailnet-abc12.ts.net:45872
100.101.102.103:45872
```

3. Save. Trove dials these addresses on a 12-second cycle and also when you open the app.

Repeat on the other device with this device's name.

Both devices must be **paired** (same vault key) first — `Settings → Pair a device`. The address list is only how they reach each other; it grants no access.

---

## 4. Verify

* Settings → Paired devices: the other device should show **Connected** with an address and a recent sync time.
* Add a note; it should appear on the other device within a second or two.
* From the terminal: `trove device` lists peers and their last sync time.

---

## Troubleshooting

**Still "Offline"**

* Is Tailscale actually up on both? `tailscale status` should list the peer as `active`.
* Android: check the VPN key icon is present. Battery optimisation can kill it — exclude Tailscale from optimisation.
* Is the peer name correct? `tailscale status` prints the exact `*.ts.net` name; a typo silently fails.
* Port mismatch: the default is `45872`. If a device was configured with a different port (Settings → Sync → Listening port), use that number in the address.

**Works on Wi-Fi at home, not on mobile data**

That is expected: LAN discovery only works on the same network. Add the Tailscale address and it will connect from anywhere.

**Connects, then drops**

* Laptop suspending: sync resumes when it wakes, as long as both are online.
* Android doze: with "Keep syncing in the background" enabled, Trove runs a foreground service; without it, sync happens while the app is open.

**Corporate / hotel Wi-Fi**

Many such networks block peer-to-peer traffic entirely. Tailscale works because it is a normal outbound connection to your own tailnet.

---

## Why not just use a VPS or a relay?

Because it is a second thing to run, pay for and secure, and because it would then hold a copy of everything you write (even if encrypted). Tailscale already provides NAT traversal, encrypted transport and stable addressing for free. If you later decide you want store-and-forward, the sync protocol is transport-agnostic — a small relay speaking the same frames would slot in without changing the app.

---

## Alternative: same Wi-Fi only

If you never need sync away from home, do nothing: LAN discovery is on by default and requires no configuration. Turn off "Find devices on this Wi-Fi" to disable the beacons.
