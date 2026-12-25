#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Backbone VPN Initializer & Manager
# Author: Acbace25 (https://github.com/Acbace25)
# Repository: https://github.com/Acbace25/Backbone-Vpn
# License: GNU GPLv3
# Description: Dual-engine (kernel DNAT + CONNMARK PBR, or portable Nginx L4
#              stream) VPS-to-Homelab WireGuard ingress tunnel, firewall
#              generator, Hub-Peer admin VPN manager, bundler, and diagnostics.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Load modular sub-libraries
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/generators.sh
source "${SCRIPT_DIR}/lib/generators.sh"
# shellcheck source=lib/init.sh
source "${SCRIPT_DIR}/lib/init.sh"
# shellcheck source=lib/ports.sh
source "${SCRIPT_DIR}/lib/ports.sh"
# shellcheck source=lib/peers.sh
source "${SCRIPT_DIR}/lib/peers.sh"
# shellcheck source=lib/ops.sh
source "${SCRIPT_DIR}/lib/ops.sh"

show_help() {
    cat <<'EOF'
Usage: ./setup.sh [command] [args...]

Commands:
  init                 First-time setup (choose kernel or stream engine, keys, wg0.conf)
  ports                Interactive port-forwarding manager (add/remove TCP/UDP rules)
  peer [action]        Manage direct Hub-Peer admin VPN devices (list | add <name> | show <name> | remove <name>)
  sync                 Regenerate engine configs & VPS/Homelab firewall scripts from ports.conf
  export               Package self-contained VPS and Homelab tar.gz bundles in dist/
  status               Run diagnostics (configs, BBR/rp_filter, wg show, PBR/chains, ping, nginx -t)
  reset                Remove generated secrets, WireGuard configs, peers, and bundles
  help                 Show this help message

Run with no arguments for the interactive menu.
EOF
}

if [[ "${1:-}" != "" ]]; then
    case "$1" in
        init)          cmd_init ;;
        ports)         cmd_ports ;;
        peer|peers)    shift; cmd_peer "$@" ;;
        sync)          sync_ports ;;
        export)        cmd_export ;;
        status|doctor) cmd_status ;;
        reset)         cmd_reset ;;
        -h|--help|help) show_help ;;
        *)
            echo "[X] Unknown command: $1" >&2
            echo "" >&2
            show_help >&2
            exit 1
            ;;
    esac
    exit 0
fi

# Interactive menu
if [[ -t 1 ]]; then
    clear || true
fi

echo "=============================================================================="
echo "          Backbone VPN Manager - By Acbace25"
echo "=============================================================================="
echo ""
echo "Select an option:"
echo "  1) Install & Generate Configurations (init)"
echo "  2) Manage Forwarded Ports (ports)"
echo "  3) Manage Direct Admin VPN Peers (peer)"
echo "  4) Re-sync Engine & Firewall Configs from ports.conf (sync)"
echo "  5) Export VPS & Homelab Deploy Bundles (export)"
echo "  6) Tunnel Diagnostics & Status (status)"
echo "  7) Reset & Clean Configurations (reset)"
echo "  0) Exit"
echo ""
read -rp "Selection [0-7]: " choice
echo ""

case "$choice" in
    1) cmd_init ;;
    2) cmd_ports ;;
    3) cmd_peer ;;
    4) sync_ports ;;
    5) cmd_export ;;
    6) cmd_status ;;
    7) cmd_reset ;;
    0) exit 0 ;;
    *)
        echo "[X] Invalid choice selection. Exiting." >&2
        exit 1
        ;;
esac
