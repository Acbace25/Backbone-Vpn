# Troubleshooting, Recovery & Native Host WireGuard Fallback

Because **`kernel` mode** manages Linux `iptables` chains, `CONNMARK` marks, and Policy-Based Routing (`table 100`), a host reboot, Docker daemon upgrade, or kernel update can occasionally cause one part of the pipeline to fall out of sync. Use this runbook to diagnose and recover cleanly in under 2 minutes.

---

## 1. Quick Triage Checklist ("Worked Once, Then Stopped After Reboot / Update")

Run `./setup.sh status` on both the VPS and the Homelab first, then check the 5 most common causes in order:

### A. Sites time out completely, but `ping 10.13.13.1` works over `wg0`
1. **Check `rp_filter` on the Homelab:**
   ```bash
   sysctl net.ipv4.conf.all.rp_filter net.ipv4.conf.default.rp_filter net.ipv4.conf.wg0.rp_filter
   ```
   If any of these reverted to `1` (strict reverse-path filtering), the kernel silently drops real-IP packets arriving on `wg0`. Fix permanently with:
   ```bash
   sudo bash scripts/apply-tuning.sh
   ```
2. **Check `CONNMARK` & `table 100` on the Homelab:**
   ```bash
   docker exec homelab-backbone-wg ip rule show
   docker exec homelab-backbone-wg ip -4 route show table 100
   docker exec homelab-backbone-wg iptables -t mangle -S BACKBONE_CONNMARK
   ```
   If `BACKBONE_CONNMARK` or `table 100` is missing (for example after a firewall reload), restart the WireGuard container so `wg-hooks.sh up` rebuilds them cleanly:
   ```bash
   cd ~/backbone-vpn/homelab && docker compose restart
   ```
3. **Check CrowdSec / Firewall Bans (self-ban trap!):**
   If **only** your own IP times out on DNS-only sites while Cloudflare-proxied sites still load, check whether Homelab CrowdSec banned your WAN IP:
   ```bash
   sudo cscli decisions list --origin crowdsec
   sudo cscli decisions delete --ip <YOUR_PUBLIC_IP>
   ```
   See [docs/crowdsec-and-firewall.md](crowdsec-and-firewall.md) for removing the noisy `crowdsecurity/http-generic-bf` scenario.

### B. Handshake succeeds, `curl` starts TLS handshake then stalls / hangs forever
* **Classic MTU / TCP MSS clamping issue** (especially on Oracle Cloud where `enp0s6` is MTU `9000` or on PPPoE home connections):
  Verify `BACKBONE_MSS` is loaded on the VPS:
  ```bash
  docker exec vps-backbone-wg iptables -t mangle -S BACKBONE_MSS
  ```
  You should see `-A BACKBONE_MSS -p tcp -m tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu`.
  If your ISP uses PPPoE (`1492` WAN MTU), lower `WG_MTU=1380` in `.env`, run `./setup.sh sync`, and restart both WireGuard containers.

### C. Docker updated and `DOCKER-USER` rules disappeared or blocked traffic
Docker can flush or reorder `DOCKER-USER` after a daemon upgrade. Re-apply your UFW `after.rules` cleanly:
```bash
sudo bash homelab/apply-firewall.sh
```

### D. `iptables-nft` vs `iptables-legacy` mismatch inside the container
On newer Linux distributions (Ubuntu 24.04/26.04, Debian 12+), the host uses `iptables-nft` by default. `ghcr.io/linuxserver/wireguard:latest` auto-detects `nft` vs `legacy`, *but* if you see rules inside `docker exec ... iptables -t nat -S BACKBONE_DNAT` that do **not** show up on the host's `sudo iptables -t nat -S`, verify both host and container report the same backend (`nf_tables` vs `legacy`):
```bash
iptables --version
docker exec vps-backbone-wg iptables --version
```

---

## 2. Cleanly Tearing Down Stuck Rules (Emergency Recovery)

Every rule Backbone VPN creates lives inside dedicated chains (`BACKBONE_DNAT`, `BACKBONE_MSS`, `BACKBONE_MASQ`, `BACKBONE_CONNMARK`, `BACKBONE_HL_DNAT`, `BACKBONE_HL_MASQ`) and routing `table 100`. To wipe all Backbone routing/NAT state cleanly without rebooting:

* **On VPS:**
  ```bash
  sudo bash ~/backbone-vpn/vps/wireguard/wg-hooks.sh down
  ```
* **On Homelab:**
  ```bash
  sudo bash ~/backbone-vpn/homelab/wireguard/wg-hooks.sh down
  ```
* **To remove the Homelab `DOCKER-USER` block from `/etc/ufw/after.rules`:**
  Restore the timestamped backup printed when you ran `homelab/apply-firewall.sh` (stored in `/root/ufw-after.rules.backbone-bak-*`) and run `sudo ufw reload`.

---

## 3. Alternative: Pure Native Host WireGuard (Without `linuxserver/wireguard`)

Backbone VPN uses `ghcr.io/linuxserver/wireguard:latest` for portable one-command Docker deployment, **but** in `kernel` mode the generated `wg0.conf` and `wg-hooks.sh` files are standard `wg-quick` configs!

If you prefer running native systemd `wg-quick@wg0` directly on the Linux host (zero Docker dependency for the tunnel itself):

1. Install WireGuard tools on the host:
   ```bash
   sudo apt update && sudo apt install -y wireguard wireguard-tools
   ```
2. Copy the generated `wg0.conf` and `wg-hooks.sh` onto the host (example for VPS; repeat with `homelab/` on the Homelab):
   ```bash
   sudo install -d -m 700 /etc/wireguard
   sudo install -m 700 vps/wireguard/wg-hooks.sh /etc/wireguard/wg-hooks.sh
   sudo sed 's|/config/wg-hooks.sh|/etc/wireguard/wg-hooks.sh|g' vps/wireguard/wg_confs/wg0.conf | sudo tee /etc/wireguard/wg0.conf >/dev/null
   sudo chmod 600 /etc/wireguard/wg0.conf
   ```
3. Enable and start the native systemd unit:
   ```bash
   sudo systemctl enable --now wg-quick@wg0
   sudo wg show
   ```
4. Apply host tuning and firewall scripts as normal:
   ```bash
   sudo bash scripts/apply-tuning.sh
   sudo bash vps/apply-firewall.sh
   ```
