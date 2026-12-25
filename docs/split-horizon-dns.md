# Split-Horizon Local DNS Guide (Full 1 Gbps Speed at Home)

## Why Home LAN Downloads Feel Slow Without Split-Horizon DNS

When you access `https://nextcloud.example.com` or `https://immich.example.com` from a phone or PC **on your home Wi-Fi**, standard public DNS resolves your domain to your **VPS IP** (or Cloudflare). Your traffic takes a massive detour ("hairpinning"):

```text
Without Split-Horizon DNS (Hairpinned):
Home PC -> Home ISP Upload (often 50-100 Mbps cap!) -> Cloud VPS
        -> WireGuard -> Home ISP Download -> Homelab Server
        -> Home ISP Upload (AGAIN!) -> Cloud VPS -> Home PC
```

Even if your homelab and PC sit on a **1 Gbps or 2.5 Gbps local LAN**, hairpinning caps your transfer speed to your home ISP's upload bandwidth (typically 8-12 MB/s on a 100 Mbps upload line) and adds 20-40 ms of round-trip latency.

```text
With Split-Horizon DNS (Direct LAN):
Home PC -> Homelab Reverse Proxy (192.168.1.35:443)  [Full 1 Gbps+ LAN speed, <1 ms!]
```

Because your SSL certificates (Let's Encrypt via DNS-01 challenge) live on your homelab reverse proxy, HTTPS works **with zero certificate warnings** directly over your LAN!

---

## Option 1: AdGuard Home (Easiest Wildcard Rewrite)

1. Open AdGuard Home -> **Filters -> DNS rewrites -> Add DNS rewrite**.
2. Set:
   * **Domain:** `*.example.com` (and a second entry for root `example.com`)
   * **Answer:** `192.168.1.35` *(your homelab LAN IP)*
3. Point your home router's DHCP DNS server to AdGuard Home.

---

## Option 2: Pi-hole / dnsmasq

Create `/etc/dnsmasq.d/02-homelab-local.conf` on your Pi-hole host:

```ini
# Resolve *.example.com directly to the homelab reverse proxy on LAN
address=/example.com/192.168.1.35
```

> **Important exception:** If your root domain uses external email or a specific subdomain (like `vpn.example.com` for WireGuard) that **must** always resolve to your public VPS IP even from home, add an explicit override:
> ```ini
> host-record=vpn.example.com,203.0.113.1
> ```

Then restart Pi-hole DNS:

```bash
pihole restartdns
```

---

## Option 3: Unbound (OPNsense / pfSense / Linux)

Add a `local-zone` block to your Unbound config:

```yaml
server:
    local-zone: "example.com." redirect
    local-data: "example.com. IN A 192.168.1.35"
```

---

## Option 4: Quick Single-PC Test (`/etc/hosts`)

To test the speed boost on a single machine before touching your home router DNS, add one line to `/etc/hosts` (Linux/macOS) or `C:\Windows\System32\drivers\etc\hosts` (Windows):

```text
192.168.1.35  nextcloud.example.com immich.example.com jellyfin.example.com
```

Verify with `ping nextcloud.example.com` (should reply from `192.168.1.35` in `<1 ms`), then test a file download - you will immediately see full LAN line rate instead of your ISP upload ceiling.
