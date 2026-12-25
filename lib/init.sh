#!/usr/bin/env bash
# Backbone VPN - First-time interactive & non-interactive initializer
# License: GNU GPLv3
# Sourced by setup.sh (do not execute directly).

cmd_init() {
    load_env

    local noninteractive="${NONINTERACTIVE:-0}"

    if [[ "$noninteractive" != "1" ]]; then
        if [[ -f "vps/wireguard/wg_confs/wg0.conf" || -f "homelab/wireguard/wg_confs/wg0.conf" || -f ".env" ]]; then
            local overwrite=""
            read -rp "[!] Existing configuration files detected. Overwrite keys & configs? (y/N): " overwrite
            if [[ ! "$overwrite" =~ ^[Yy]$ ]]; then
                echo "[*] Aborted by user."
                return 0
            fi
        fi
    fi

    local VPS_PRIV="" VPS_PUB="" HL_PRIV="" HL_PUB="" WG_PSK=""
    echo "[*] Generating WireGuard keypairs + post-quantum PresharedKey..."
    gen_wg_keypair
    VPS_PRIV="$GEN_PRIV"
    VPS_PUB="$GEN_PUB"
    WG_PSK="$GEN_PSK"

    gen_wg_keypair
    HL_PRIV="$GEN_PRIV"
    HL_PUB="$GEN_PUB"
    echo "[OK] Keys generated."
    echo ""

    if [[ "$noninteractive" != "1" ]]; then
        local input=""
        echo "Choose Forwarding Engine:"
        echo "  1) kernel (Recommended) - Pure kernel WireGuard + iptables DNAT + CONNMARK PBR."
        echo "                            Fastest, native Real Client IPs for TCP & UDP, zero Nginx."
        echo "  2) stream (Portable)    - Bridge-mode WireGuard + Nginx L4 stream containers."
        echo "                            Zero host iptables changes (best for Synology/NAS)."
        echo "                            Note: Real IPs in stream mode are TCP-only (via PROXY protocol)."
        local eng_default="1"
        [[ "$FORWARDING_ENGINE" == "stream" ]] && eng_default="2"
        while true; do
            read -rp "Forwarding Engine [1=kernel, 2=stream] [$eng_default]: " input
            input="${input:-$eng_default}"
            case "$input" in
                1|kernel) FORWARDING_ENGINE="kernel"; WG_MTU="${WG_MTU:-1420}"; break ;;
                2|stream) FORWARDING_ENGINE="stream"; [[ "$WG_MTU" == "1420" ]] && WG_MTU="1380"; break ;;
                *) echo "[!] Enter 1 (kernel) or 2 (stream)." ;;
            esac
        done

        while true; do
            if [[ -n "$VPS_PUBLIC_IP" ]]; then
                read -rp "VPS Public IP or Hostname [$VPS_PUBLIC_IP]: " input
                input="${input:-$VPS_PUBLIC_IP}"
            else
                read -rp "VPS Public IP or Hostname (e.g. 203.0.113.1 or vpn.example.com): " input
            fi
            if is_valid_endpoint_host "$input"; then
                VPS_PUBLIC_IP="$input"
                break
            else
                echo "[!] Invalid IPv4 address or hostname. Try again."
            fi
        done

        if [[ "$FORWARDING_ENGINE" == "kernel" ]]; then
            while true; do
                read -rp "VPS Public WAN interface ('auto' detects from default route, or e.g. enp0s6/eth0) [$VPS_WAN_IF]: " input
                input="${input:-$VPS_WAN_IF}"
                if is_valid_iface "$input"; then
                    VPS_WAN_IF="$input"
                    break
                else
                    echo "[!] Invalid interface name."
                fi
            done
        fi

        while true; do
            read -rp "VPS WireGuard Tunnel UDP Port [$VPS_WG_PORT]: " input
            input="${input:-$VPS_WG_PORT}"
            if is_valid_port "$input"; then
                VPS_WG_PORT="$input"
                break
            else
                echo "[!] Port must be between 1 and 65535."
            fi
        done

        while true; do
            read -rp "WireGuard MTU (1420 for fiber/cable, 1380 for PPPoE) [$WG_MTU]: " input
            input="${input:-$WG_MTU}"
            if is_valid_mtu "$input"; then
                WG_MTU="$input"
                break
            else
                echo "[!] MTU must be between 1280 and 1500."
            fi
        done

        while true; do
            read -rp "Homelab LAN subnet for optional Admin VPN routing [$HOMELAB_LAN_SUBNET]: " input
            input="${input:-$HOMELAB_LAN_SUBNET}"
            if is_valid_cidr "$input"; then
                HOMELAB_LAN_SUBNET="$input"
                break
            else
                echo "[!] Invalid CIDR (example: 192.168.1.0/24)."
            fi
        done

        if [[ "$FORWARDING_ENGINE" == "stream" ]]; then
            while true; do
                read -rp "Homelab Docker Network name [$HOMELAB_DOCKER_NETWORK]: " input
                input="${input:-$HOMELAB_DOCKER_NETWORK}"
                if is_valid_docker_net "$input"; then
                    HOMELAB_DOCKER_NETWORK="$input"
                    break
                else
                    echo "[!] Invalid Docker network name."
                fi
            done

            echo ""
            echo "PROXY protocol preserves real client IPs on TCP forwards ONLY (not UDP),"
            echo "and requires a compatible reverse proxy (NPMplus, Traefik, or Caddy)."
            local pp_default="N"
            [[ "$ENABLE_PROXY_PROTOCOL" == "true" ]] && pp_default="Y"
            read -rp "Enable PROXY protocol for HTTP/HTTPS ('auto' rules)? (y/N) [$pp_default]: " input
            input="${input:-$pp_default}"
            if [[ "$input" =~ ^[Yy]$ ]]; then
                ENABLE_PROXY_PROTOCOL="true"
            else
                ENABLE_PROXY_PROTOCOL="false"
            fi
        fi
    else
        if ! is_valid_endpoint_host "$VPS_PUBLIC_IP"; then
            echo "[X] NONINTERACTIVE=1 requires a valid VPS_PUBLIC_IP." >&2
            return 1
        fi
    fi

    echo ""
    echo "[*] Building directory structures..."
    mkdir -p vps/wireguard/wg_confs homelab/wireguard/wg_confs
    chmod 700 vps/wireguard/wg_confs homelab/wireguard/wg_confs

    echo "[*] Writing environment files (.env, vps/.env, homelab/.env)..."
    write_env_files

    echo "[*] Writing VPS WireGuard config (vps/wireguard/wg_confs/wg0.conf)..."
    if [[ "$FORWARDING_ENGINE" == "kernel" ]]; then
        cat <<EOF > vps/wireguard/wg_confs/wg0.conf
[Interface]
Address = ${VPS_TUNNEL_IP}/24
ListenPort = ${VPS_WG_PORT}
MTU = ${WG_MTU}
PrivateKey = ${VPS_PRIV}
PostUp = /config/wg-hooks.sh up
PostDown = /config/wg-hooks.sh down

[Peer]
# Homelab Backbone Client
PublicKey = ${HL_PUB}
PresharedKey = ${WG_PSK}
AllowedIPs = ${HOMELAB_TUNNEL_IP}/32, ${HOMELAB_LAN_SUBNET}
EOF
    else
        cat <<EOF > vps/wireguard/wg_confs/wg0.conf
[Interface]
Address = ${VPS_TUNNEL_IP}/24
ListenPort = ${VPS_WG_PORT}
MTU = ${WG_MTU}
PrivateKey = ${VPS_PRIV}

[Peer]
# Homelab Backbone Client
PublicKey = ${HL_PUB}
PresharedKey = ${WG_PSK}
AllowedIPs = ${HOMELAB_TUNNEL_IP}/32
EOF
    fi
    chmod 600 vps/wireguard/wg_confs/wg0.conf

    echo "[*] Writing Homelab WireGuard config (homelab/wireguard/wg_confs/wg0.conf)..."
    if [[ "$FORWARDING_ENGINE" == "kernel" ]]; then
        cat <<EOF > homelab/wireguard/wg_confs/wg0.conf
[Interface]
Address = ${HOMELAB_TUNNEL_IP}/24
MTU = ${WG_MTU}
Table = off
PrivateKey = ${HL_PRIV}
PostUp = /config/wg-hooks.sh up
PostDown = /config/wg-hooks.sh down

[Peer]
# VPS Backbone Hub
PublicKey = ${VPS_PUB}
PresharedKey = ${WG_PSK}
Endpoint = ${VPS_PUBLIC_IP}:${VPS_WG_PORT}
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25
EOF
    else
        cat <<EOF > homelab/wireguard/wg_confs/wg0.conf
[Interface]
Address = ${HOMELAB_TUNNEL_IP}/24
MTU = ${WG_MTU}
PrivateKey = ${HL_PRIV}

[Peer]
# VPS Backbone Hub
PublicKey = ${VPS_PUB}
PresharedKey = ${WG_PSK}
Endpoint = ${VPS_PUBLIC_IP}:${VPS_WG_PORT}
AllowedIPs = ${TUNNEL_SUBNET}
PersistentKeepalive = 25
EOF
    fi
    chmod 600 homelab/wireguard/wg_confs/wg0.conf

    sync_ports

    echo ""
    echo "=============================================================================="
    echo "  [OK] Setup Completed Successfully! (Engine: ${FORWARDING_ENGINE})"
    echo "=============================================================================="
    echo "  Public Key Summary (safe to share):"
    echo "    - VPS Public Key:     $VPS_PUB"
    echo "    - Homelab Public Key: $HL_PUB"
    echo ""
    echo "  Tunnel Settings:"
    echo "    - VPS Endpoint:       ${VPS_PUBLIC_IP}:${VPS_WG_PORT}/udp"
    echo "    - Tunnel Subnet:      ${TUNNEL_SUBNET} (VPS=${VPS_TUNNEL_IP}, Homelab=${HOMELAB_TUNNEL_IP})"
    echo "    - MTU:                ${WG_MTU}"
    if [[ "$FORWARDING_ENGINE" == "kernel" ]]; then
        echo "    - VPS WAN Interface:  ${VPS_WAN_IF}"
        echo "    - Real Client IPs:    Native (CONNMARK PBR, MASQUERADE_FALLBACK=${MASQUERADE_FALLBACK})"
    else
        echo "    - Homelab Network:    ${HOMELAB_DOCKER_NETWORK}"
        echo "    - PROXY Protocol:     ${ENABLE_PROXY_PROTOCOL} (TCP only)"
    fi
    echo ""
    echo "  Private keys & PresharedKey are locked down with chmod 600."
    echo ""
    echo "  Next Steps:"
    echo "    1. Review or edit ports:   ./setup.sh ports"
    echo "    2. Optional admin VPN:     ./setup.sh peer add phone"
    echo "    3. Package for deploy:     ./setup.sh export"
    echo "    4. On VPS & Homelab:       sudo bash scripts/apply-tuning.sh"
    echo "                               sudo bash apply-firewall.sh"
    echo "                               docker compose up -d"
    echo "=============================================================================="
}
