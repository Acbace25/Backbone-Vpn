#!/usr/bin/env bash
# Backbone VPN - Bundle exporter, diagnostics (status), and reset
# License: GNU GPLv3
# Sourced by setup.sh (do not execute directly).

cmd_export() {
    load_env
    if [[ ! -f "vps/wireguard/wg_confs/wg0.conf" || ! -f "homelab/wireguard/wg_confs/wg0.conf" ]]; then
        echo "[X] Configs have not been generated yet. Run './setup.sh init' first." >&2
        exit 1
    fi

    sync_ports
    mkdir -p dist

    echo "[*] Packaging deployment bundles (engine=${FORWARDING_ENGINE})..."
    if [[ "$FORWARDING_ENGINE" == "kernel" ]]; then
        tar -czf dist/backbone-vps.tar.gz \
            vps/docker-compose.kernel.yml \
            vps/.env \
            vps/wireguard/wg_confs/wg0.conf \
            vps/wireguard/wg-hooks.sh \
            vps/apply-firewall.sh \
            scripts/apply-tuning.sh

        tar -czf dist/backbone-homelab.tar.gz \
            homelab/docker-compose.kernel.yml \
            homelab/.env \
            homelab/wireguard/wg_confs/wg0.conf \
            homelab/wireguard/wg-hooks.sh \
            homelab/apply-firewall.sh \
            scripts/apply-tuning.sh
    else
        tar -czf dist/backbone-vps.tar.gz \
            vps/docker-compose.yml \
            vps/docker-compose.override.yml \
            vps/.env \
            vps/nginx/nginx.conf \
            vps/nginx/streams.conf \
            vps/wireguard/wg_confs/wg0.conf \
            vps/apply-firewall.sh \
            scripts/apply-tuning.sh

        tar -czf dist/backbone-homelab.tar.gz \
            homelab/docker-compose.yml \
            homelab/.env \
            homelab/nginx/nginx.conf \
            homelab/nginx/streams.conf \
            homelab/wireguard/wg_confs/wg0.conf \
            homelab/apply-firewall.sh \
            scripts/apply-tuning.sh
    fi

    chmod 600 dist/backbone-vps.tar.gz dist/backbone-homelab.tar.gz

    echo ""
    echo "[OK] Created self-contained bundles (chmod 600 - contain WireGuard private keys):"
    echo "    - dist/backbone-vps.tar.gz"
    echo "    - dist/backbone-homelab.tar.gz"
    echo ""
    echo "  Deploy to VPS:"
    echo "    scp dist/backbone-vps.tar.gz user@<VPS_IP>:~/"
    echo "    ssh user@<VPS_IP> 'mkdir -p ~/backbone-vpn && tar -xzf ~/backbone-vps.tar.gz -C ~/backbone-vpn && cd ~/backbone-vpn && sudo bash scripts/apply-tuning.sh && sudo bash vps/apply-firewall.sh && cd vps && docker compose up -d'"
    echo ""
    echo "  Deploy to Homelab:"
    echo "    scp dist/backbone-homelab.tar.gz user@<HOMELAB_IP>:~/"
    echo "    ssh user@<HOMELAB_IP> 'mkdir -p ~/backbone-vpn && tar -xzf ~/backbone-homelab.tar.gz -C ~/backbone-vpn && cd ~/backbone-vpn && sudo bash scripts/apply-tuning.sh && sudo bash homelab/apply-firewall.sh && cd homelab && docker compose up -d'"
}

cmd_status() {
    load_env

    echo "=============================================================================="
    echo "  Backbone VPN Diagnostics (Engine: ${FORWARDING_ENGINE})"
    echo "=============================================================================="

    # 1. Config files check
    echo ""
    echo "[1] Local Configuration Files:"
    local -a check_files=(".env" "ports.conf" "vps/.env" "vps/wireguard/wg_confs/wg0.conf" "vps/apply-firewall.sh" "homelab/.env" "homelab/wireguard/wg_confs/wg0.conf" "homelab/apply-firewall.sh")
    if [[ "$FORWARDING_ENGINE" == "kernel" ]]; then
        check_files+=("vps/wireguard/wg-hooks.sh" "homelab/wireguard/wg-hooks.sh")
    else
        check_files+=("vps/nginx/streams.conf" "vps/docker-compose.override.yml" "homelab/nginx/streams.conf")
    fi

    local f
    for f in "${check_files[@]}"; do
        if [[ -f "$f" ]]; then
            echo "    [OK] $f"
        else
            echo "    [  ] $f (not present on this host)"
        fi
    done

    for f in "vps/wireguard/wg_confs/wg0.conf" "homelab/wireguard/wg_confs/wg0.conf" "peers.conf"; do
        if [[ -f "$f" ]]; then
            local perms
            perms="$(stat -c '%a' "$f" 2>/dev/null || stat -f '%Lp' "$f" 2>/dev/null || echo "unknown")"
            if [[ "$perms" != "600" && "$perms" != "unknown" ]]; then
                echo "    [!] Warning: $f permissions are $perms (recommended: 600)"
            fi
        fi
    done

    # 2. Host kernel tuning & defensive checks
    echo ""
    echo "[2] Host Kernel Tuning & Safety Checks:"
    local qdisc cc ipfwd rpf
    qdisc="$(sysctl -n net.core.default_qdisc 2>/dev/null || echo '?')"
    cc="$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '?')"
    ipfwd="$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo '?')"
    rpf="$(sysctl -n net.ipv4.conf.all.rp_filter 2>/dev/null || echo '?')"
    echo "    qdisc / cc:    ${qdisc} / ${cc}"
    echo "    ip_forward:    ${ipfwd}"
    echo "    all.rp_filter: ${rpf}"
    if [[ "$FORWARDING_ENGINE" == "kernel" && "$rpf" == "1" ]]; then
        echo "    [!] WARNING: rp_filter=1 (strict) breaks CONNMARK PBR! Run: sudo bash scripts/apply-tuning.sh"
    fi
    if [[ "$FORWARDING_ENGINE" == "kernel" && "$ipfwd" == "0" ]]; then
        echo "    [!] WARNING: ip_forward=0 blocks kernel DNAT forwarding! Run: sudo bash scripts/apply-tuning.sh"
    fi
    if command -v iptables >/dev/null 2>&1; then
        echo "    iptables:      $(iptables --version 2>/dev/null || echo 'installed')"
    fi
    if [[ -r /etc/ufw/after.rules ]]; then
        if grep -q "BEGIN BACKBONE-VPN DOCKER-USER" /etc/ufw/after.rules 2>/dev/null; then
            echo "    [OK] Homelab DOCKER-USER block present in /etc/ufw/after.rules"
        else
            echo "    [  ] Homelab DOCKER-USER block not installed in /etc/ufw/after.rules"
        fi
    fi

    # 3. Docker checks
    echo ""
    echo "[3] Docker & Containers:"
    if ! command -v docker &> /dev/null || ! docker info &> /dev/null; then
        echo "    [!] Docker is not running or not accessible by current user."
        return 0
    fi

    if [[ "$FORWARDING_ENGINE" == "stream" && -f "homelab/docker-compose.yml" ]]; then
        if docker network inspect "$HOMELAB_DOCKER_NETWORK" &> /dev/null; then
            echo "    [OK] Docker network '${HOMELAB_DOCKER_NETWORK}' exists."
        else
            echo "    [!] Docker network '${HOMELAB_DOCKER_NETWORK}' not found on this host."
            echo "        Create it with: docker network create ${HOMELAB_DOCKER_NETWORK}"
        fi
    fi

    local c state
    for c in vps-backbone-wg vps-nginx-forwarder homelab-backbone-wg homelab-nginx-forwarder; do
        if grep -qx "$c" < <(docker ps -a --format '{{.Names}}'); then
            state="$(docker inspect --format '{{.State.Status}}{{if .State.Health}} ({{.State.Health.Status}}){{end}}' "$c" 2>/dev/null || echo "unknown")"
            echo "    [*] Container ${c}: ${state}"
        fi
    done

    # 4. WireGuard tunnel & routing checks
    echo ""
    echo "[4] WireGuard Tunnel & Engine Status:"
    local checked_wg="false"
    if grep -qx "vps-backbone-wg" < <(docker ps --format '{{.Names}}'); then
        checked_wg="true"
        echo "    --- vps-backbone-wg (wg show) ---"
        docker exec vps-backbone-wg wg show 2>/dev/null | sed 's/^/    /' || echo "    [X] Failed to run 'wg show'"
        if docker exec vps-backbone-wg ping -c 2 -W 2 "$HOMELAB_TUNNEL_IP" &> /dev/null; then
            echo "    [OK] Tunnel reachable: VPS -> Homelab (${HOMELAB_TUNNEL_IP})"
        else
            echo "    [X] Cannot ping Homelab (${HOMELAB_TUNNEL_IP}) over wg0"
        fi
        if [[ "$FORWARDING_ENGINE" == "kernel" ]]; then
            echo "    --- VPS BACKBONE_DNAT / BACKBONE_MSS chains ---"
            docker exec vps-backbone-wg iptables -t nat -S BACKBONE_DNAT 2>/dev/null | sed 's/^/    /' || echo "    [!] BACKBONE_DNAT chain not loaded"
            docker exec vps-backbone-wg iptables -t mangle -S BACKBONE_MSS 2>/dev/null | sed 's/^/    /' || echo "    [!] BACKBONE_MSS chain not loaded"
        fi
    fi

    if grep -qx "homelab-backbone-wg" < <(docker ps --format '{{.Names}}'); then
        checked_wg="true"
        echo "    --- homelab-backbone-wg (wg show) ---"
        docker exec homelab-backbone-wg wg show 2>/dev/null | sed 's/^/    /' || echo "    [X] Failed to run 'wg show'"
        if docker exec homelab-backbone-wg ping -c 2 -W 2 "$VPS_TUNNEL_IP" &> /dev/null; then
            echo "    [OK] Tunnel reachable: Homelab -> VPS (${VPS_TUNNEL_IP})"
        else
            echo "    [X] Cannot ping VPS (${VPS_TUNNEL_IP}) over wg0"
        fi
        if [[ "$FORWARDING_ENGINE" == "kernel" ]]; then
            echo "    --- Homelab CONNMARK PBR (table 100) ---"
            docker exec homelab-backbone-wg ip rule show 2>/dev/null | grep -E "fwmark|table 100" | sed 's/^/    /' || echo "    [!] fwmark 0x100 rule missing"
            docker exec homelab-backbone-wg ip -4 route show table 100 2>/dev/null | sed 's/^/    /' || echo "    [!] table 100 empty"
            docker exec homelab-backbone-wg iptables -t mangle -S BACKBONE_CONNMARK 2>/dev/null | sed 's/^/    /' || echo "    [!] BACKBONE_CONNMARK chain missing"
        fi
    fi

    if [[ "$checked_wg" == "false" ]]; then
        echo "    [  ] No running Backbone WireGuard containers found on this host."
    fi

    # 5. Nginx stream checks (stream mode)
    if [[ "$FORWARDING_ENGINE" == "stream" ]]; then
        echo ""
        echo "[5] Nginx Stream Validation:"
        local checked_ngx="false"
        for c in vps-nginx-forwarder homelab-nginx-forwarder; do
            if grep -qx "$c" < <(docker ps --format '{{.Names}}'); then
                checked_ngx="true"
                if docker exec "$c" nginx -t &> /dev/null; then
                    echo "    [OK] ${c}: nginx -t passed"
                else
                    echo "    [X] ${c}: nginx -t FAILED:"
                    docker exec "$c" nginx -t 2>&1 | sed 's/^/        /' || true
                fi
            fi
        done
        if [[ "$checked_ngx" == "false" ]]; then
            echo "    [  ] No running Backbone Nginx forwarder containers found on this host."
        fi
    fi
    echo ""
}

cmd_reset() {
    local confirm=""
    read -rp "[!] Warning: This will delete generated .env files, WireGuard keys, admin peers, firewall scripts, streams, and bundles. Continue? (y/N): " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "[*] Reset cancelled."
        return 0
    fi

    echo "[*] Cleaning up generated files..."
    rm -f .env vps/.env homelab/.env
    rm -f vps/docker-compose.override.yml vps/nginx/streams.conf homelab/nginx/streams.conf
    rm -f vps/apply-firewall.sh homelab/apply-firewall.sh peers.conf
    rm -rf vps/wireguard homelab/wireguard peers dist

    if [[ -f "ports.conf" ]]; then
        local del_ports=""
        read -rp "Also delete your custom ports.conf? (y/N): " del_ports
        if [[ "$del_ports" =~ ^[Yy]$ ]]; then
            rm -f ports.conf
            echo "[*] Removed ports.conf."
        else
            echo "[*] Kept ports.conf."
        fi
    fi

    echo "[OK] Reset complete."
}
