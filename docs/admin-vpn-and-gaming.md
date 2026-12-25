# Admin VPN (Hub-Peer vs `wg-easy`) & Game Server Forwarding

## 1. Direct Hub-Peer Admin VPN (Recommended - Zero Double-Encapsulation)

If you want to SSH into your homelab or reach your home LAN (`192.168.1.0/24`) from your phone or laptop while away from home, you do **not** need to run a second WireGuard server inside your homelab!

Running `wg-easy` behind Backbone VPN wraps WireGuard *inside* WireGuard (double encryption, higher latency, smaller inner MTU `1280`). Instead, Backbone VPN lets your devices connect **directly to the VPS WireGuard hub**:

```text
Phone / Laptop (10.13.13.10)
    |  (Single WireGuard hop to VPS:51700)
    v
VPS Hub (10.13.13.1) ---> Homelab (10.13.13.2) ---> Home LAN (192.168.1.0/24)
```

### Add a Device in 1 Command

```bash
./setup.sh peer add phone
./setup.sh peer show phone   # Displays config + QR code if qrencode is installed
./setup.sh export            # Re-package bundles with the updated VPS peer & Homelab firewall
```

What `./setup.sh peer add` automates for you:
1. Allocates the next free IP in your tunnel subnet (`10.13.13.10/32`, `.11/32`, ...).
2. Generates a unique WireGuard keypair + post-quantum `PresharedKey` (`chmod 600`).
3. Appends the `[Peer]` block to `vps/wireguard/wg_confs/wg0.conf`.
4. Writes a ready-to-import client config to `peers/<name>.conf` (`chmod 600`).
5. Automatically permits that peer's IP in `homelab/apply-firewall.sh` (`DOCKER-USER`) and adds LAN routing in `homelab/wireguard/wg-hooks.sh`.

---

## 2. Optional: `wg-easy` Pass-Through (If You Prefer a Web UI for Friends/Gamers)

If you already run `wg-easy` on your homelab (for example, to hand out game-server VPN profiles to friends via a web UI):

1. Keep this rule in `ports.conf`:
   ```conf
   51820 udp   wg-easy               51820   off    # wg-easy WireGuard VPN
   ```
2. Run `./setup.sh sync` and deploy updated firewall/hook scripts.
3. **Important MTU setting:** Because `wg-easy` runs WireGuard inside Backbone VPN's WireGuard tunnel, set `WG_MTU=1280` (or `1340` when Backbone MTU is `1420`) inside `wg-easy` so inner packets never fragment or stall.

---

## 3. Forwarding Game Servers (Docker, Pterodactyl, or a Separate LAN PC)

You can forward any TCP, UDP, or dual-protocol game server through Backbone VPN in `ports.conf`:

```conf
# Minecraft Java on a separate gaming PC on your LAN
25565 tcp   192.168.1.50          25565   off    # Minecraft Java

# Minecraft Bedrock on a separate gaming PC on your LAN
19132 udp   192.168.1.50          19132   off    # Minecraft Bedrock

# Valheim container on the homelab host (TCP + UDP)
2456  both  valheim               2456    off    # Valheim Server
2457  both  valheim               2457    off    # Valheim Query

# Pterodactyl Wings SFTP + game port on the homelab host
2022  tcp   local                 2022    off    # Pterodactyl SFTP
```

After editing `ports.conf`:

```bash
./setup.sh sync
./setup.sh export
```

* **In `kernel` mode:**
  * Rules pointing to `local` or a Docker container name published on the homelab host forward straight to Docker with **native Real Client IPs** (so game server bans/whitelists see real player IPs!).
  * Rules pointing to a **separate LAN IP** (like `192.168.1.50`) automatically generate homelab `BACKBONE_HL_DNAT` + `MASQUERADE` rules in `homelab/wireguard/wg-hooks.sh` so the LAN PC doesn't need any static route changes!
* **Cloud Provider Firewall Reminder:** Don't forget to open the game's public port in your cloud provider's Security Group / VCN Security List (Oracle Cloud, AWS, Hetzner, DigitalOcean) in addition to running `sudo bash vps/apply-firewall.sh`.
