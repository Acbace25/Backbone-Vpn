#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Backbone VPN - Host Network Performance & Routing Tuning
# License: GNU GPLv3
# Run on BOTH the VPS and the Homelab host (especially recommended for kernel mode).
# Enables TCP BBR + fq, 16 MB socket buffers, IPv4 forwarding, and loose rp_filter=2
# (required so asymmetric CONNMARK Policy-Based Routing works without packet drops).
# ==============================================================================

if [[ "${EUID}" -ne 0 ]]; then
    echo "[X] Please run as root: sudo bash $0" >&2
    exit 1
fi

SYSCTL_FILE="/etc/sysctl.d/99-backbone-vpn.conf"

echo "=== [1/3] Loading TCP BBR kernel module (if not built in) ==="
modprobe tcp_bbr 2>/dev/null || true

CONGESTION_CTRL="bbr"
if ! grep -qw bbr < <(sysctl -n net.ipv4.tcp_available_congestion_control 2>/dev/null || true); then
    echo "[!] Warning: TCP BBR not available in this kernel; keeping current congestion control."
    CONGESTION_CTRL="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo cubic)"
fi

echo "=== [2/3] Writing ${SYSCTL_FILE} ==="
cat <<EOF > "${SYSCTL_FILE}"
# Managed by Backbone VPN (scripts/apply-tuning.sh)
# High-throughput WAN WireGuard tuning + Policy-Based Routing support

# Fair Queueing + TCP BBR for higher single-stream WAN throughput
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = ${CONGESTION_CTRL}

# 16 MiB socket buffers for high-BDP WireGuard links
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216

# Required for kernel DNAT forwarding and CONNMARK Policy-Based Routing
net.ipv4.ip_forward = 1
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv4.conf.all.src_valid_mark = 1
EOF
chmod 644 "${SYSCTL_FILE}"

echo "=== [3/3] Applying sysctl settings ==="
sysctl --system >/dev/null

echo ""
echo "[OK] Active host tuning:"
echo "  qdisc:              $(sysctl -n net.core.default_qdisc)"
echo "  congestion_control: $(sysctl -n net.ipv4.tcp_congestion_control)"
echo "  ip_forward:         $(sysctl -n net.ipv4.ip_forward)"
echo "  all.rp_filter:      $(sysctl -n net.ipv4.conf.all.rp_filter)"
echo "  default.rp_filter:  $(sysctl -n net.ipv4.conf.default.rp_filter)"
echo "  rmem_max / wmem_max: $(sysctl -n net.core.rmem_max) / $(sysctl -n net.core.wmem_max)"
