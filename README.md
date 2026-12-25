# Backbone VPN

Connect a Cloud VPS to your homelab over WireGuard without opening a single port on your home router.

Backbone VPN is a self-hosted, GPLv3-licensed ingress tunnel built for homelabbers behind NAT or CGNAT. It masks your home public IP, preserves **native Real Client IPs** for both TCP and UDP, auto-generates strict **VPS UFW** and **Homelab `DOCKER-USER`** firewall rules, tunes kernel **TCP BBR + `TCPMSS` clamping**, and includes a built-in **Hub-Peer Admin VPN manager** so you can reach your homelab securely from anywhere.

---

## Who Is This For (and Who Is It Not For)?

**Backbone VPN is a great fit if you want:**
* **Full ownership with zero vendor lock-in:** No Cloudflare Tunnel 100 MB upload caps, no video-streaming ToS limits (Jellyfin/Plex), and no third-party relay decrypting your HTTPS traffic.
* **True TCP + UDP ingress behind CGNAT:** Host web reverse proxies (Nginx Proxy Manager, Caddy, Traefik), Matrix/WebRTC, WireGuard (`wg-easy`), and TCP/UDP game servers (Minecraft, Valheim, Pterodactyl) without router port-forwarding.
* **End-to-end TLS at home + Real Client IPs:** Your VPS never holds SSL private keys, while your homelab CrowdSec and reverse proxy still see real external visitor IPs natively.

**Look elsewhere if you want:**
* **Zero VPS cost / zero Linux firewall administration:** Use **Cloudflare Tunnels** (for standard HTTP/HTTPS web apps) or **Tailscale Funnel**.
* **A full web dashboard with built-in SSO & resource UI:** Check out **Pangolin** (which pairs WireGuard + Traefik with a web management UI).
* **Private-only access (no public services):** Just use **Tailscale** or direct WireGuard without public ingress forwarding.

---

## Choose Your Forwarding Engine

During `./setup.sh init`, choose the engine that matches your host:

| Feature | **`kernel` Mode (Recommended / Default)** | **`stream` Mode (Portable / Container-Only)** |
| :--- | :--- | :--- |
| **How it forwards** | Pure Linux kernel WireGuard + `iptables` DNAT + Homelab `CONNMARK` Policy-Based Routing (`table 100`) | Bridge-mode WireGuard + Nginx Layer-4 `stream` containers on both ends |
| **Performance / CPU** | **Highest** (zero userspace proxy hops) | Good (2 userspace Nginx L4 proxy hops) |
| **Real Client IPs** | **Native for BOTH TCP and UDP** out of the box (works with standard Nginx Proxy Manager, CrowdSec, Jellyfin, Immich, Nextcloud, Matrix, game servers) | **Limited:** TCP-only via optional PROXY Protocol (requires NPMplus, Traefik, or Caddy - standard NPM does *not* support it without template edits). **Cannot preserve real IPs on UDP.** |
| **TCP MSS Clamping (`MTU 9000 -> 1420`)** | **Built-in automatically** (prevents Oracle Cloud / PPPoE HTTPS stalls) | Not managed automatically |
| **Host Requirements** | Standard Linux host (Ubuntu, Debian, Proxmox VM, Raspberry Pi) with `network_mode: host` (or native systemd `wg-quick@wg0`) | Any Docker host, including locked-down NAS boxes (Synology, TrueNAS) |

> **Important note on `stream` mode & Real IPs:** If preserving real visitor IPs for CrowdSec, access logs, or UDP services matters to you, choose **`kernel` mode**. In `stream` mode, UDP never preserves client IPs and TCP requires a PROXY-protocol-capable reverse proxy.

---

## Key Features

* **Zero Home Router Port-Forwarding:** Homelab connects outbound with `PersistentKeepalive = 25` - works behind NAT and CGNAT.
* **End-to-End TLS Stays at Home:** Your VPS never holds SSL private keys or decrypts HTTPS payloads.
* **Strict Split-Tunneling:** Only forwarded ingress traffic uses `wg0` (`Table = off` + `CONNMARK` `table 100`). Homelab updates, backups, and downloads continue going straight out your home ISP.
* **Native Real Client IPs (No `MASQUERADE`):** Homelab CrowdSec, Fail2Ban, reverse proxy access logs, and game servers see real visitor IPs natively in `kernel` mode.
* **Auto-Generated Firewalls:** `./setup.sh sync` generates `vps/apply-firewall.sh` (rate-limited SSH + exact UFW routes) and `homelab/apply-firewall.sh` (strict `DOCKER-USER` allowlist on `wg0` so Docker never bypasses UFW).
* **Modular Codebase (`setup.sh` + `lib/`):** Cleanly separated modules (`lib/common.sh`, `lib/generators.sh`, `lib/init.sh`, `lib/ports.sh`, `lib/peers.sh`, `lib/ops.sh`) with full ShellCheck and automated CI coverage.
* **Post-Quantum Tunnel Hardening:** Generates WireGuard keypairs + `PresharedKey` (`wg genpsk`) and locks all secrets and deployment bundles to `chmod 600`.
* **Built-In TCP BBR & Routing Tuner:** Includes `scripts/apply-tuning.sh` (`fq`, `bbr`, 16 MiB socket buffers, `rp_filter=2`).
* **Direct Hub-Peer Admin VPN (`./setup.sh peer`):** Add phones/laptops directly to the VPS WireGuard hub with optional QR codes - zero WireGuard-inside-WireGuard overhead.
* **Single-File Port Manager (`ports.conf`):** Define TCP, UDP, or `both` forwards to local Docker apps or separate LAN PCs in one file.
* **Self-Contained Deploy Bundles & Diagnostics:** Export `chmod 600` tarballs via `./setup.sh export` and verify handshakes, `rp_filter`, PBR tables, iptables chains, and pings via `./setup.sh status`.

---

## Architecture (`kernel` Mode - Default)

```text
[Public Internet / Cloudflare]
              |
              |  App Ports (e.g. 80/tcp, 443/tcp, 51820/udp, 25565/tcp)
              v
+-------------------------------------------------------------------+
| Cloud VPS (vps/docker-compose.kernel.yml, network_mode: host)     |
|   1. Cloud Security List + CrowdSec (INPUT & FORWARD)             |
|   2. UFW (vps/apply-firewall.sh: limit 22/tcp + exact wg0 routes) |
|   3. wg-hooks.sh: BACKBONE_DNAT (NO MASQUERADE) + TCPMSS clamping |
|   4. vps-backbone-wg (WireGuard 10.13.13.1, UDP 51700, MTU 1420)  |
+---------------------------------+---------------------------------+
                                  |
             WireGuard UDP Tunnel (10.13.13.0/24, BBR + fq)
            (Real External Client Source IP Preserved Intact)
                                  |
+---------------------------------v---------------------------------+
| Homelab (homelab/docker-compose.kernel.yml, network_mode: host)   |
|   5. homelab-backbone-wg (10.13.13.2, Table=off, AllowedIPs=0/0)  |
|   6. wg-hooks.sh: CONNMARK 0x100 + table 100 PBR (symm. replies)  |
|   7. DOCKER-USER (homelab/apply-firewall.sh: strict wg0 allowlist)|
|   8. Homelab CrowdSec + Reverse Proxy (NPM / Caddy / Traefik)     |
+--------------------+--------------------+-------------------------+
                     |                    |
                     v                    v
        [Docker Apps / NPM / Apps]   [Separate LAN PC / Games]
          (Real Client IPs!)          (e.g. 192.168.1.50)
```

---

## IPv6 Status

* **Tunnel transport (`wg0`) is currently IPv4-only** (`10.13.13.0/24` + IPv4 `DNAT`/`CONNMARK`).
* **Mobile / IPv6-only clients:** For Cloudflare Orange-Cloud domains, Cloudflare automatically accepts client IPv6 connections at its edge and proxies them over IPv4 to your VPS. For DNS-only domains, publish only an `A` record (no `AAAA` record) so dual-stack clients connect cleanly over IPv4.
* Native dual-stack IPv6 (`ip6tables` + ULA/GUA tunnel addressing) is planned for a future release.

---

## Prerequisites

* A Linux VPS with a public IPv4 address (or DDNS hostname), Docker, and Docker Compose v2 (or native `wireguard-tools` - see [docs/troubleshooting-and-recovery.md](docs/troubleshooting-and-recovery.md))
* A Linux homelab running Docker and Docker Compose v2
* `wireguard-tools` (`wg`) **or** Docker installed on the machine where you run `./setup.sh`

---

## Quick Start

### 1. Clone and initialize

```bash
git clone https://github.com/Acbace25/Backbone-Vpn.git
cd Backbone-Vpn
chmod +x setup.sh scripts/apply-tuning.sh
./setup.sh init
```

`./setup.sh init` prompts for your engine (`kernel` or `stream`), VPS IP/hostname, WireGuard port (`51700`), MTU (`1420` for fiber/cable or `1380` for PPPoE), and homelab LAN subnet, then generates all keys (`chmod 600`), `.env` files, `ports.conf`, hook/stream configs, and firewall scripts.

### 2. Configure forwarded ports (and optional Admin VPN devices)

```bash
./setup.sh ports            # Interactive port manager (or edit ports.conf + ./setup.sh sync)
./setup.sh peer add phone   # Optional: add direct Hub-Peer admin VPN device
```

Example `ports.conf`:

```conf
# PUBLIC_PORT  PROTO  TARGET_HOST           TARGET_PORT  PROXY_PROTO  # Comment
80    tcp   nginx-proxy-manager   80      auto   # HTTP to Reverse Proxy
443   tcp   nginx-proxy-manager   443     auto   # HTTPS to Reverse Proxy
51820 udp   wg-easy               51820   off    # wg-easy WireGuard VPN
25565 tcp   192.168.1.50          25565   off    # Minecraft Java on LAN PC
2456  both  valheim               2456    off    # Valheim container (TCP + UDP)
```

### 3. Export self-contained deployment bundles

```bash
./setup.sh export
```

This creates `chmod 600` bundles in `dist/`:
* `dist/backbone-vps.tar.gz`
* `dist/backbone-homelab.tar.gz`

### 4. Deploy on your VPS

1. Open `51700/udp` and your forwarded ports in your cloud provider's firewall / VCN Security List.
2. Copy, extract, tune, apply UFW, and start:
   ```bash
   mkdir -p ~/backbone-vpn
   tar -xzf ~/backbone-vps.tar.gz -C ~/backbone-vpn
   cd ~/backbone-vpn
   sudo bash scripts/apply-tuning.sh
   bash vps/apply-firewall.sh --dry-run   # Review rules first
   sudo bash vps/apply-firewall.sh
   cd vps && docker compose up -d
   ```

### 5. Deploy on your Homelab

```bash
mkdir -p ~/backbone-vpn
tar -xzf ~/backbone-homelab.tar.gz -C ~/backbone-vpn
cd ~/backbone-vpn
sudo bash scripts/apply-tuning.sh
bash homelab/apply-firewall.sh --dry-run   # Review DOCKER-USER block first
sudo bash homelab/apply-firewall.sh
cd homelab && docker compose up -d
```

*(Note: `COMPOSE_FILE` is set automatically in `vps/.env` and `homelab/.env`, so `docker compose up -d` launches the exact engine you chose.)*

### 6. Verify everything

```bash
./setup.sh status
```

Checks `0600` key permissions, BBR / `rp_filter=2`, container health, `wg show` handshake freshness, cross-tunnel ping (`10.13.13.1` <-> `10.13.13.2`), active `BACKBONE_DNAT` / `BACKBONE_CONNMARK` / `table 100` PBR rules (kernel mode), or `nginx -t` (stream mode).

---

## Production Guides

Battle-tested guides based on real-world homelab deployments:

* **[Dual-Layer CrowdSec & Firewall Hardening](docs/crowdsec-and-firewall.md)** - Stopping Docker from bypassing UFW, CrowdSec on both hosts, and avoiding `HTTP 401` self-bans with Matrix / Nextcloud / OAuth2.
* **[Troubleshooting, Recovery & Native Host WireGuard](docs/troubleshooting-and-recovery.md)** - Reboot/Docker recovery checklist, `rp_filter` & MTU debugging, clean teardown, and running pure systemd `wg-quick@wg0` without Docker.
* **[Split-Horizon Local DNS](docs/split-horizon-dns.md)** - Eliminate home LAN hairpinning and get full 1 Gbps+ local transfer speeds with Pi-hole, AdGuard Home, or Unbound.
* **[Cloudflare Proxy vs DNS-Only & Real Client IPs](docs/cloudflare-and-real-ip.md)** - Which services belong on Orange Cloud vs Grey Cloud (Jellyfin ToS, >100 MB uploads), NPM `CF-Connecting-IP` config, and `stream` mode PROXY Protocol.
* **[Admin VPN (Hub-Peer vs `wg-easy` vs Tailscale) & Game Servers](docs/admin-vpn-and-gaming.md)** - Choosing the right admin VPN, direct VPS hub peers without WireGuard-in-WireGuard, `wg-easy` MTU tuning, and LAN PC / Pterodactyl forwarding.

---

## Project Structure

```text
Backbone-Vpn/
├── setup.sh                           # Slim CLI & interactive menu entrypoint
├── lib/
│   ├── common.sh                      # Defaults, input validators, env I/O, keygen, ports.conf parser
│   ├── generators.sh                  # Kernel wg-hooks, Nginx streams, UFW & DOCKER-USER generators
│   ├── init.sh                        # First-time setup workflow (kernel or stream)
│   ├── ports.sh                       # Interactive port-forwarding manager
│   ├── peers.sh                       # Direct Hub-Peer admin VPN manager
│   └── ops.sh                         # Tarball exporter, diagnostics (status), and reset
├── vps/
│   ├── docker-compose.kernel.yml      # VPS kernel engine (host networking, zero Nginx)
│   ├── docker-compose.yml             # VPS stream engine (portable bridge + Nginx L4)
│   └── nginx/                         # Stream engine Nginx templates
├── homelab/
│   ├── docker-compose.kernel.yml      # Homelab kernel engine (CONNMARK PBR table 100)
│   ├── docker-compose.yml             # Homelab stream engine (portable bridge + Nginx L4)
│   └── nginx/                         # Stream engine Nginx templates
├── scripts/
│   └── apply-tuning.sh                # TCP BBR + fq + 16 MiB buffers + rp_filter=2 host tuner
├── docs/                              # CrowdSec, Recovery/Native WG, Split-DNS, Cloudflare, Admin VPN guides
└── tests/
    ├── test_unit.sh                   # Validator, ports.conf edge-case & generator unit tests
    └── test_setup.sh                  # End-to-end kernel/stream, firewall, peer & Compose integration tests
```

---

## CLI Reference

```text
./setup.sh                    Interactive menu
./setup.sh init               First-time setup (choose kernel or stream engine, keys, configs)
./setup.sh ports              Interactive port-forwarding manager
./setup.sh peer               Manage direct Hub-Peer admin VPN devices (list|add|show|remove)
./setup.sh sync               Regenerate engine hooks/streams & firewall scripts from ports.conf
./setup.sh export             Build self-contained VPS & Homelab tar.gz bundles in dist/
./setup.sh status             Run full tunnel, routing, firewall, and tuning diagnostics
./setup.sh reset              Remove generated keys, .env files, peers, scripts, and bundles
```

## Testing

Run both the unit test suite and the end-to-end integration suite (completely isolated in temporary directories):

```bash
bash tests/test_unit.sh
bash tests/test_setup.sh
```

## License

GNU General Public License v3.0 (GPLv3) - see [LICENSE](LICENSE).
