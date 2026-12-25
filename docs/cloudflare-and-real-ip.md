# Cloudflare Proxy (Orange Cloud) vs DNS-Only (Grey Cloud) & Real Client IPs

Backbone VPN's **`kernel` mode** works cleanly with **both** Cloudflare-proxied domains and DNS-only domains at the same time. Knowing which subdomains belong on each mode gives you the best balance of speed, privacy, DDoS protection, and compliance.

---

## Recommended DNS Policy

| Mode | Best Subdomains | Why |
| :--- | :--- | :--- |
| **Orange Cloud (Cloudflare Proxied)** | Dashboard (`example.com`), SSO (`auth`), Wiki (`wiki`), Password Manager (`vw`), Monitoring (`grafana`), Small Web Apps | Hides even your VPS IP, adds Cloudflare DDoS/WAF protection, and handles IPv6-to-IPv4 translation automatically for mobile carriers. |
| **Grey Cloud (DNS-Only -> VPS IP)** | **Jellyfin / Plex**, **Immich**, **Nextcloud**, **Matrix**, **Large AI/File Uploads**, **VPN (`vpn`)** | Avoids Cloudflare's **100 MB per-request upload limit**, complies with Cloudflare's Free Terms of Service (which prohibits proxying high-bandwidth video streaming), preserves **true end-to-end TLS** directly to your homelab (Cloudflare cannot inspect payloads), and allows UDP WireGuard/WebRTC. |

---

## How Real Client IPs Work in Each Mode

### 1. Grey Cloud (DNS-Only) in `kernel` Mode
* **Zero reverse proxy configuration required!**
* Because `vps/wireguard/wg-hooks.sh` uses pure `DNAT` (no `MASQUERADE`) and `homelab/wireguard/wg-hooks.sh` uses `CONNMARK` Policy-Based Routing (`table 100`), packets arrive at your homelab reverse proxy with the visitor's **exact public IPv4 address** already in the TCP/UDP packet header.
* Both your **VPS CrowdSec** (`FORWARD` chain) and **Homelab CrowdSec** see and block the real IP natively.

### 2. Orange Cloud (Cloudflare Proxied)
* Because traffic arrives from Cloudflare's edge servers, the TCP source IP is a Cloudflare IP, while the visitor's real IP is sent in the `CF-Connecting-IP` HTTP header.
* Configure your homelab reverse proxy to trust Cloudflare IP ranges and read `CF-Connecting-IP`:

#### Nginx Proxy Manager (`data/nginx/custom/http_top.conf`)

```nginx
# Restore real visitor IPs on Cloudflare-proxied proxy hosts
# (DNS-only hosts already carry the real client IP natively via kernel mode)
set_real_ip_from 173.245.48.0/20;
set_real_ip_from 103.21.244.0/22;
set_real_ip_from 103.22.200.0/22;
set_real_ip_from 103.31.4.0/22;
set_real_ip_from 141.101.64.0/18;
set_real_ip_from 108.162.192.0/18;
set_real_ip_from 190.93.240.0/20;
set_real_ip_from 188.114.96.0/20;
set_real_ip_from 197.234.240.0/22;
set_real_ip_from 198.41.128.0/17;
set_real_ip_from 162.158.0.0/15;
set_real_ip_from 104.16.0.0/13;
set_real_ip_from 104.24.0.0/14;
set_real_ip_from 172.64.0.0/13;
set_real_ip_from 131.0.72.0/22;

real_ip_header CF-Connecting-IP;
real_ip_recursive on;

# Prevent nginx proxy_headers_hash warnings on large proxy_host configs
proxy_headers_hash_max_size 1024;
proxy_headers_hash_bucket_size 128;
```

Validate and reload NPM:

```bash
docker exec nginx-proxy-manager nginx -t && docker exec nginx-proxy-manager nginx -s reload
```

---

## Preserving Real Client IPs in `stream` Mode (PROXY Protocol)

If you chose **`stream` mode** (container-only Nginx forwarding) instead of `kernel` mode:

1. Toggle PROXY protocol on via `./setup.sh ports` (option 3) or set `ENABLE_PROXY_PROTOCOL=true` in `.env` and run `./setup.sh sync`.
2. Configure your homelab reverse proxy to accept PROXY protocol on ports `80` and `443` **before** enabling it (otherwise requests will fail with `400 Bad Request`):
   * **Nginx Proxy Manager:** Standard `jc21/nginx-proxy-manager` requires either switching to **[NPMplus](https://github.com/ZoeyVid/NPMplus)** or customizing its `listen 80 proxy_protocol;` / `listen 443 ssl proxy_protocol;` templates with `real_ip_header proxy_protocol;`.
   * **Traefik / Caddy:** Both support PROXY protocol natively on their `web` / `websecure` entrypoints.
3. Note that PROXY protocol is **TCP-only** and cannot preserve real client IPs for UDP services. If you want real IPs on UDP or standard NPM without template edits, use **`kernel` mode**.
