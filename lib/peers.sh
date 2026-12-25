#!/usr/bin/env bash
# Backbone VPN - Direct Hub-Peer Admin VPN manager
# License: GNU GPLv3
# Sourced by setup.sh (do not execute directly).

get_vps_pubkey() {
    local wg_conf="vps/wireguard/wg_confs/wg0.conf"
    if [[ ! -f "$wg_conf" ]]; then
        echo "[X] VPS wg0.conf not found. Run './setup.sh init' first." >&2
        return 1
    fi
    local priv
    priv="$(sed -nE 's/^[[:space:]]*PrivateKey[[:space:]]*=[[:space:]]*([^[:space:]]+).*/\1/p' "$wg_conf" | head -n 1)"
    if [[ -z "$priv" ]]; then
        echo "[X] Could not read VPS PrivateKey from $wg_conf." >&2
        return 1
    fi
    if command -v wg &> /dev/null; then
        printf '%s' "$priv" | wg pubkey
    elif command -v docker &> /dev/null && docker info &> /dev/null; then
        printf '%s' "$priv" | docker run --rm -i ghcr.io/linuxserver/wireguard:latest wg pubkey
    else
        echo "[X] Need 'wg' or 'docker' to derive VPS public key." >&2
        return 1
    fi
}

next_peer_ip() {
    local prefix="${VPS_TUNNEL_IP%.*}"
    local -a used=()
    if [[ -f "peers.conf" ]]; then
        local line _pname pip _rest
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%$'\r'}"
            [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
            read -r _pname pip _rest <<< "$line"
            used+=("${pip%/*}")
        done < peers.conf
    fi

    local octet candidate found u
    for ((octet = 10; octet <= 250; octet++)); do
        candidate="${prefix}.${octet}"
        found="false"
        if [[ "${#used[@]}" -gt 0 ]]; then
            for u in "${used[@]}"; do
                [[ "$u" == "$candidate" ]] && { found="true"; break; }
            done
        fi
        if [[ "$found" == "false" ]]; then
            printf '%s/32\n' "$candidate"
            return 0
        fi
    done
    echo "[X] No free peer IPs available in ${prefix}.10-250." >&2
    return 1
}

peer_list() {
    echo ""
    printf "  %-18s %-18s %s\n" "PEER NAME" "TUNNEL IP" "CLIENT CONFIG"
    echo "  --------------------------------------------------------------------"
    local count=0
    if [[ -f "peers.conf" ]]; then
        local line pname pip _ppub _ppsk
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%$'\r'}"
            [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
            read -r pname pip _ppub _ppsk <<< "$line"
            count=$((count + 1))
            printf "  %-18s %-18s %s\n" "$pname" "$pip" "peers/${pname}.conf"
        done < peers.conf
    fi
    if [[ "$count" -eq 0 ]]; then
        echo "  (no Hub-Peer admin VPN devices configured)"
    fi
    echo ""
}

peer_add() {
    load_env
    local name="${1:-}"
    if [[ -z "$name" ]]; then
        read -rp "Device / peer name (e.g. phone, laptop): " name
    fi
    if ! is_valid_peer_name "$name"; then
        echo "[X] Invalid peer name '$name'. Use 1-32 alphanumeric, dash, or underscore characters." >&2
        return 1
    fi
    if [[ ! -f "vps/wireguard/wg_confs/wg0.conf" ]]; then
        echo "[X] Run './setup.sh init' before adding admin VPN peers." >&2
        return 1
    fi
    if [[ -f "peers.conf" ]] && grep -qx "$name" < <(awk '{print $1}' peers.conf); then
        echo "[X] Peer '$name' already exists." >&2
        return 1
    fi

    local vps_pub peer_ip
    vps_pub="$(get_vps_pubkey)" || return 1
    peer_ip="$(next_peer_ip)" || return 1

    gen_wg_keypair || return 1
    local peer_priv="$GEN_PRIV"
    local peer_pub="$GEN_PUB"
    local peer_psk="$GEN_PSK"

    mkdir -p peers
    chmod 700 peers
    printf '%s\n' "$peer_psk" > "peers/${name}.psk"
    chmod 600 "peers/${name}.psk"

    local allowed_ips="${TUNNEL_SUBNET}"
    if [[ -n "$HOMELAB_LAN_SUBNET" ]]; then
        allowed_ips="${TUNNEL_SUBNET}, ${HOMELAB_LAN_SUBNET}"
    fi

    cat <<EOF > "peers/${name}.conf"
# Backbone VPN Hub-Peer Admin Client: ${name}
# Import into WireGuard (iOS, Android, Windows, macOS, Linux)
# Direct VPS hub connection - zero WireGuard-in-WireGuard overhead!
[Interface]
PrivateKey = ${peer_priv}
Address = ${peer_ip}
MTU = ${WG_MTU}

[Peer]
PublicKey = ${vps_pub}
PresharedKey = ${peer_psk}
Endpoint = ${VPS_PUBLIC_IP}:${VPS_WG_PORT}
AllowedIPs = ${allowed_ips}
PersistentKeepalive = 25
EOF
    chmod 600 "peers/${name}.conf"

    if [[ ! -f "peers.conf" ]]; then
        printf '# NAME  PEER_IP  PUBLIC_KEY  PSK_FILE\n' > peers.conf
        chmod 600 peers.conf
    fi
    printf '%-16s %-16s %s %s\n' "$name" "$peer_ip" "$peer_pub" "peers/${name}.psk" >> peers.conf
    chmod 600 peers.conf

    sync_ports
    echo "[OK] Created Hub-Peer admin device '${name}' (${peer_ip})."
    echo "     Client config (chmod 600): peers/${name}.conf"
    echo "     Re-export or update VPS wg0.conf and Homelab firewall to activate."
}

peer_remove() {
    load_env
    local name="${1:-}"
    if [[ -z "$name" ]]; then
        peer_list
        read -rp "Enter peer name to remove (or Enter to cancel): " name
        [[ -z "$name" ]] && return 0
    fi
    if [[ ! -f "peers.conf" ]] || ! grep -qx "$name" < <(awk '{print $1}' peers.conf); then
        echo "[X] Peer '$name' not found." >&2
        return 1
    fi

    local tmp
    tmp="$(mktemp)"
    awk -v target="$name" '$1 != target { print }' peers.conf > "$tmp"
    chmod 600 "$tmp"
    mv "$tmp" peers.conf
    rm -f "peers/${name}.conf" "peers/${name}.psk"

    sync_ports
    echo "[OK] Removed peer '${name}' and updated VPS wg0.conf & Homelab firewall."
}

peer_show() {
    local name="${1:-}"
    if [[ -z "$name" ]]; then
        peer_list
        read -rp "Enter peer name to display: " name
        [[ -z "$name" ]] && return 0
    fi
    local cfg="peers/${name}.conf"
    if [[ ! -f "$cfg" ]]; then
        echo "[X] Client config not found: $cfg" >&2
        return 1
    fi
    echo "=== ${cfg} ==="
    cat "$cfg"
    echo ""
    if command -v qrencode >/dev/null 2>&1; then
        echo "=== QR Code (scan with WireGuard mobile app) ==="
        qrencode -t ansiutf8 < "$cfg"
    else
        echo "[*] Tip: install 'qrencode' to render a scannable mobile QR code here."
    fi
}

cmd_peer() {
    load_env
    local sub="${1:-}"
    local arg="${2:-}"

    case "$sub" in
        list)   peer_list ;;
        add)    peer_add "$arg" ;;
        remove|rm|del) peer_remove "$arg" ;;
        show|qr) peer_show "$arg" ;;
        "")
            while true; do
                peer_list
                echo "Hub-Peer Admin VPN Manager (direct VPS hub peers, zero WG-in-WG):"
                echo "  1) Add admin device (phone / laptop)"
                echo "  2) Show device config / QR code"
                echo "  3) Remove admin device"
                echo "  0) Back / Exit"
                local pchoice=""
                read -rp "Selection [0-3]: " pchoice
                echo ""
                case "$pchoice" in
                    1) peer_add || true ;;
                    2) peer_show || true ;;
                    3) peer_remove || true ;;
                    0) break ;;
                    *) echo "[!] Invalid selection." ;;
                esac
            done
            ;;
        *)
            echo "[X] Unknown peer action: $sub (use: list | add <name> | show <name> | remove <name>)" >&2
            return 1
            ;;
    esac
}
