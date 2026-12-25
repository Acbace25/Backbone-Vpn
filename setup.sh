#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Backbone VPN Initializer & Manager
# Author: Acbace25 (https://github.com/Acbace25)
# Repository: https://github.com/Acbace25/Backbone-Vpn
# Description: Dual-engine (kernel DNAT + CONNMARK PBR, or portable Nginx L4
#              stream) VPS-to-Homelab WireGuard ingress tunnel, firewall
#              generator, Hub-Peer admin VPN manager, bundler, and diagnostics.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Default configuration values
FORWARDING_ENGINE="kernel"
VPS_PUBLIC_IP=""
VPS_WAN_IF="auto"
VPS_WG_PORT="51700"
TUNNEL_SUBNET="10.13.13.0/24"
VPS_TUNNEL_IP="10.13.13.1"
HOMELAB_TUNNEL_IP="10.13.13.2"
WG_MTU="1420"
MASQUERADE_FALLBACK="false"
HOMELAB_LAN_SUBNET="192.168.1.0/24"
ENABLE_PROXY_PROTOCOL="false"
HOMELAB_DOCKER_NETWORK="proxy_net"
PUID="1000"
PGID="1000"
TZ="Etc/UTC"

# ------------------------------------------------------------------------------
# Helpers & Validators
# ------------------------------------------------------------------------------

is_valid_ipv4() {
    local ip="$1"
    local IFS='.'
    local -a octets=()
    read -ra octets <<< "$ip"
    [[ "${#octets[@]}" -eq 4 ]] || return 1
    local o
    for o in "${octets[@]}"; do
        [[ "$o" =~ ^[0-9]+$ ]] || return 1
        [[ "${#o}" -gt 1 && "$o" == 0* ]] && return 1
        (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
    done
    return 0
}

is_valid_cidr() {
    local cidr="$1"
    [[ "$cidr" == */* ]] || return 1
    local ip="${cidr%/*}"
    local mask="${cidr#*/}"
    is_valid_ipv4 "$ip" || return 1
    [[ "$mask" =~ ^[0-9]+$ ]] || return 1
    (( 10#$mask >= 8 && 10#$mask <= 32 ))
}

is_valid_fqdn() {
    local host="$1"
    [[ "${#host}" -le 253 ]] || return 1
    [[ "$host" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$ ]]
}

is_valid_endpoint_host() {
    local host="$1"
    is_valid_ipv4 "$host" || is_valid_fqdn "$host"
}

is_valid_target_host() {
    local host="$1"
    is_valid_ipv4 "$host" && return 0
    [[ "${#host}" -le 253 ]] || return 1
    [[ "$host" =~ ^[a-zA-Z0-9]([a-zA-Z0-9_.-]{0,251}[a-zA-Z0-9])?$ ]]
}

is_valid_iface() {
    local iface="$1"
    [[ "$iface" == "auto" ]] && return 0
    [[ "$iface" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.:-]{0,14}$ ]]
}

is_valid_peer_name() {
    local name="$1"
    [[ "$name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,31}$ ]]
}

is_valid_port() {
    local p="$1"
    [[ "$p" =~ ^[1-9][0-9]*$ ]] || return 1
    (( 10#$p >= 1 && 10#$p <= 65535 ))
}

is_valid_mtu() {
    local m="$1"
    [[ "$m" =~ ^[1-9][0-9]*$ ]] || return 1
    (( 10#$m >= 1280 && 10#$m <= 1500 ))
}

is_valid_docker_net() {
    local n="$1"
    [[ "$n" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,62}$ ]]
}

gen_wg_keypair() {
    # Sets globals: GEN_PRIV, GEN_PUB, GEN_PSK
    GEN_PRIV=""
    GEN_PUB=""
    GEN_PSK=""
    if command -v wg &> /dev/null; then
        GEN_PRIV="$(wg genkey)"
        GEN_PUB="$(printf '%s' "$GEN_PRIV" | wg pubkey)"
        GEN_PSK="$(wg genpsk)"
    elif command -v docker &> /dev/null && docker info &> /dev/null; then
        GEN_PRIV="$(docker run --rm ghcr.io/linuxserver/wireguard:latest wg genkey)"
        GEN_PUB="$(printf '%s' "$GEN_PRIV" | docker run --rm -i ghcr.io/linuxserver/wireguard:latest wg pubkey)"
        GEN_PSK="$(docker run --rm ghcr.io/linuxserver/wireguard:latest wg genpsk)"
    else
        echo "[X] Error: Neither 'wireguard-tools' (wg) nor an active 'docker' daemon was found." >&2
        echo "    Please install wireguard-tools (e.g. 'sudo apt install wireguard-tools') and rerun." >&2
        return 1
    fi
}

load_env() {
    local env_file=".env"
    if [[ ! -f "$env_file" && -f "vps/.env" ]]; then
        env_file="vps/.env"
    elif [[ ! -f "$env_file" && -f "homelab/.env" ]]; then
        env_file="homelab/.env"
    fi

    [[ -f "$env_file" ]] || return 0

    local line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        key="${key//[[:space:]]/}"
        val="${val#\"}"
        val="${val%\"}"
        case "$key" in
            FORWARDING_ENGINE)      FORWARDING_ENGINE="$val" ;;
            VPS_PUBLIC_IP)          VPS_PUBLIC_IP="$val" ;;
            VPS_WAN_IF)             VPS_WAN_IF="$val" ;;
            VPS_WG_PORT)            VPS_WG_PORT="$val" ;;
            TUNNEL_SUBNET)          TUNNEL_SUBNET="$val" ;;
            VPS_TUNNEL_IP)          VPS_TUNNEL_IP="$val" ;;
            HOMELAB_TUNNEL_IP)      HOMELAB_TUNNEL_IP="$val" ;;
            WG_MTU)                 WG_MTU="$val" ;;
            MASQUERADE_FALLBACK)    MASQUERADE_FALLBACK="$val" ;;
            HOMELAB_LAN_SUBNET)     HOMELAB_LAN_SUBNET="$val" ;;
            ENABLE_PROXY_PROTOCOL)  ENABLE_PROXY_PROTOCOL="$val" ;;
            HOMELAB_DOCKER_NETWORK) HOMELAB_DOCKER_NETWORK="$val" ;;
            PUID)                   PUID="$val" ;;
            PGID)                   PGID="$val" ;;
            TZ)                     TZ="$val" ;;
        esac
    done < "$env_file"

    if [[ "$FORWARDING_ENGINE" != "kernel" && "$FORWARDING_ENGINE" != "stream" ]]; then
        FORWARDING_ENGINE="kernel"
    fi
}

write_env_files() {
    local vps_compose_file="docker-compose.kernel.yml"
    local hl_compose_file="docker-compose.kernel.yml"
    if [[ "$FORWARDING_ENGINE" == "stream" ]]; then
        vps_compose_file="docker-compose.yml:docker-compose.override.yml"
        hl_compose_file="docker-compose.yml"
    fi

    cat <<EOF > .env
# Generated by Backbone VPN Initializer (Acbace25)
FORWARDING_ENGINE=$FORWARDING_ENGINE
VPS_PUBLIC_IP=$VPS_PUBLIC_IP
VPS_WAN_IF=$VPS_WAN_IF
VPS_WG_PORT=$VPS_WG_PORT
TUNNEL_SUBNET=$TUNNEL_SUBNET
VPS_TUNNEL_IP=$VPS_TUNNEL_IP
HOMELAB_TUNNEL_IP=$HOMELAB_TUNNEL_IP
WG_MTU=$WG_MTU
MASQUERADE_FALLBACK=$MASQUERADE_FALLBACK
HOMELAB_LAN_SUBNET=$HOMELAB_LAN_SUBNET
ENABLE_PROXY_PROTOCOL=$ENABLE_PROXY_PROTOCOL
HOMELAB_DOCKER_NETWORK=$HOMELAB_DOCKER_NETWORK
PUID=$PUID
PGID=$PGID
TZ=$TZ
EOF
    chmod 600 .env

    cat <<EOF > vps/.env
# Generated by Backbone VPN Initializer (VPS - engine=${FORWARDING_ENGINE})
COMPOSE_FILE=$vps_compose_file
FORWARDING_ENGINE=$FORWARDING_ENGINE
VPS_PUBLIC_IP=$VPS_PUBLIC_IP
VPS_WAN_IF=$VPS_WAN_IF
VPS_WG_PORT=$VPS_WG_PORT
TUNNEL_SUBNET=$TUNNEL_SUBNET
VPS_TUNNEL_IP=$VPS_TUNNEL_IP
HOMELAB_TUNNEL_IP=$HOMELAB_TUNNEL_IP
WG_MTU=$WG_MTU
MASQUERADE_FALLBACK=$MASQUERADE_FALLBACK
HOMELAB_LAN_SUBNET=$HOMELAB_LAN_SUBNET
ENABLE_PROXY_PROTOCOL=$ENABLE_PROXY_PROTOCOL
PUID=$PUID
PGID=$PGID
TZ=$TZ
EOF
    chmod 600 vps/.env

    cat <<EOF > homelab/.env
# Generated by Backbone VPN Initializer (Homelab - engine=${FORWARDING_ENGINE})
COMPOSE_FILE=$hl_compose_file
FORWARDING_ENGINE=$FORWARDING_ENGINE
TUNNEL_SUBNET=$TUNNEL_SUBNET
VPS_TUNNEL_IP=$VPS_TUNNEL_IP
HOMELAB_TUNNEL_IP=$HOMELAB_TUNNEL_IP
WG_MTU=$WG_MTU
HOMELAB_LAN_SUBNET=$HOMELAB_LAN_SUBNET
HOMELAB_DOCKER_NETWORK=$HOMELAB_DOCKER_NETWORK
PUID=$PUID
PGID=$PGID
TZ=$TZ
EOF
    chmod 600 homelab/.env
}

ensure_ports_conf() {
    if [[ ! -f "ports.conf" ]]; then
        if [[ -f "ports.conf.example" ]]; then
            cp ports.conf.example ports.conf
            echo "[*] Created ports.conf from ports.conf.example."
        else
            cat <<'EOF' > ports.conf
# PUBLIC_PORT  PROTO  TARGET_HOST           TARGET_PORT  PROXY_PROTO  # Comment
80    tcp   nginx-proxy-manager   80      auto   # HTTP to Reverse Proxy
443   tcp   nginx-proxy-manager   443     auto   # HTTPS to Reverse Proxy
51820 udp   wg-easy               51820   off    # wg-easy WireGuard VPN
EOF
            echo "[*] Created default ports.conf."
        fi
    fi
}

# ------------------------------------------------------------------------------
# Parse & Validate ports.conf into parallel arrays
# Sets globals: PARSED_PUB_PORTS, PARSED_PROTOS, PARSED_TARGETS,
#               PARSED_TARGET_PORTS, PARSED_PROXY_PROTOS, PARSED_LABELS
# ------------------------------------------------------------------------------

parse_ports_conf() {
    PARSED_PUB_PORTS=()
    PARSED_PROTOS=()
    PARSED_TARGETS=()
    PARSED_TARGET_PORTS=()
    PARSED_PROXY_PROTOS=()
    PARSED_LABELS=()

    local -a seen_keys=()
    local line_num=0
    local raw_line code_part comment_part
    local pub_port proto target_host target_port proxy_proto _extra

    while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
        line_num=$((line_num + 1))
        raw_line="${raw_line%$'\r'}"

        if [[ "$raw_line" == *"#"* ]]; then
            code_part="${raw_line%%#*}"
            comment_part="${raw_line#*#}"
            comment_part="$(printf '%s' "$comment_part" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        else
            code_part="$raw_line"
            comment_part=""
        fi

        [[ "$code_part" =~ ^[[:space:]]*$ ]] && continue

        pub_port="" proto="" target_host="" target_port="" proxy_proto="" _extra=""
        read -r pub_port proto target_host target_port proxy_proto _extra <<< "$code_part"

        if [[ -z "$pub_port" || -z "$proto" || -z "$target_host" || -z "$target_port" ]]; then
            echo "[X] Error in ports.conf line $line_num: expected 'PUBLIC_PORT PROTO TARGET_HOST TARGET_PORT [PROXY_PROTO]'" >&2
            return 1
        fi

        proxy_proto="${proxy_proto:-off}"
        proto="${proto,,}"
        proxy_proto="${proxy_proto,,}"

        if ! is_valid_port "$pub_port"; then
            echo "[X] Error in ports.conf line $line_num: invalid public port '$pub_port'" >&2
            return 1
        fi
        if [[ "$proto" != "tcp" && "$proto" != "udp" && "$proto" != "both" ]]; then
            echo "[X] Error in ports.conf line $line_num: protocol must be tcp, udp, or both (got '$proto')" >&2
            return 1
        fi
        if ! is_valid_target_host "$target_host"; then
            echo "[X] Error in ports.conf line $line_num: invalid target host '$target_host'" >&2
            return 1
        fi
        if ! is_valid_port "$target_port"; then
            echo "[X] Error in ports.conf line $line_num: invalid target port '$target_port'" >&2
            return 1
        fi
        if [[ "$proxy_proto" != "auto" && "$proxy_proto" != "on" && "$proxy_proto" != "off" ]]; then
            echo "[X] Error in ports.conf line $line_num: proxy_proto must be auto, on, or off (got '$proxy_proto')" >&2
            return 1
        fi

        local -a expand_protos=()
        if [[ "$proto" == "both" ]]; then
            expand_protos=("tcp" "udp")
        else
            expand_protos=("$proto")
        fi

        local p key seen
        for p in "${expand_protos[@]}"; do
            if [[ "$p" == "udp" && "$pub_port" == "$VPS_WG_PORT" ]]; then
                echo "[X] Error in ports.conf line $line_num: port ${pub_port}/udp conflicts with VPS_WG_PORT ($VPS_WG_PORT/udp)" >&2
                return 1
            fi

            key="${pub_port}/${p}"
            if [[ "${#seen_keys[@]}" -gt 0 ]]; then
                for seen in "${seen_keys[@]}"; do
                    if [[ "$seen" == "$key" ]]; then
                        echo "[X] Error in ports.conf line $line_num: duplicate forwarding rule for $key" >&2
                        return 1
                    fi
                done
            fi
            seen_keys+=("$key")

            PARSED_PUB_PORTS+=("$pub_port")
            PARSED_PROTOS+=("$p")
            PARSED_TARGETS+=("$target_host")
            PARSED_TARGET_PORTS+=("$target_port")
            PARSED_PROXY_PROTOS+=("$proxy_proto")
            PARSED_LABELS+=("${comment_part:-Forward}")
        done
    done < ports.conf
}

# ------------------------------------------------------------------------------
# Generate Kernel Mode WireGuard Hook Scripts (vps & homelab)
# ------------------------------------------------------------------------------

generate_kernel_hooks() {
    mkdir -p vps/wireguard homelab/wireguard

    local vps_hooks="vps/wireguard/wg-hooks.sh"
    local hl_hooks="homelab/wireguard/wg-hooks.sh"
    local vps_tmp hl_tmp
    vps_tmp="$(mktemp)"
    hl_tmp="$(mktemp)"

    # --- 1. VPS wg-hooks.sh ---
    cat <<EOF > "$vps_tmp"
#!/usr/bin/env bash
set -euo pipefail

# Auto-generated by Backbone VPN (./setup.sh sync) - do not edit manually.
# Manages kernel DNAT forwarding and TCP MSS clamping using dedicated chains
# so restarts/reloads never leave stale iptables rules behind.

ACTION="\${1:-}"
VPS_WAN_IF="${VPS_WAN_IF}"
HOMELAB_TUNNEL_IP="${HOMELAB_TUNNEL_IP}"
TUNNEL_SUBNET="${TUNNEL_SUBNET}"
MASQUERADE_FALLBACK="${MASQUERADE_FALLBACK}"

detect_wan_if() {
    if [[ "\$VPS_WAN_IF" != "auto" && -n "\$VPS_WAN_IF" ]]; then
        printf '%s\n' "\$VPS_WAN_IF"
    else
        ip -4 route show default | awk '{print \$5; exit}'
    fi
}

cleanup_chains() {
    while iptables -t nat -C PREROUTING -j BACKBONE_DNAT 2>/dev/null; do
        iptables -t nat -D PREROUTING -j BACKBONE_DNAT
    done
    iptables -t nat -F BACKBONE_DNAT 2>/dev/null || true
    iptables -t nat -X BACKBONE_DNAT 2>/dev/null || true

    while iptables -t nat -C POSTROUTING -j BACKBONE_MASQ 2>/dev/null; do
        iptables -t nat -D POSTROUTING -j BACKBONE_MASQ
    done
    iptables -t nat -F BACKBONE_MASQ 2>/dev/null || true
    iptables -t nat -X BACKBONE_MASQ 2>/dev/null || true

    while iptables -t mangle -C FORWARD -j BACKBONE_MSS 2>/dev/null; do
        iptables -t mangle -D FORWARD -j BACKBONE_MSS
    done
    iptables -t mangle -F BACKBONE_MSS 2>/dev/null || true
    iptables -t mangle -X BACKBONE_MSS 2>/dev/null || true
}

case "\$ACTION" in
    up)
        WAN_IF="\$(detect_wan_if)"
        if [[ -z "\$WAN_IF" ]]; then
            echo "[X] Backbone VPS hook: unable to detect default WAN interface" >&2
            exit 1
        fi
        sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true

        cleanup_chains
        iptables -t nat -N BACKBONE_DNAT
        iptables -t nat -I PREROUTING 1 -j BACKBONE_DNAT

        iptables -t mangle -N BACKBONE_MSS
        iptables -t mangle -I FORWARD 1 -j BACKBONE_MSS
        iptables -t mangle -A BACKBONE_MSS -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
EOF

    local i
    for ((i = 0; i < ${#PARSED_PUB_PORTS[@]}; i++)); do
        local pub_port="${PARSED_PUB_PORTS[$i]}"
        local p="${PARSED_PROTOS[$i]}"
        local label="${PARSED_LABELS[$i]}"
        cat <<EOF >> "$vps_tmp"
        # ${label}
        iptables -t nat -A BACKBONE_DNAT -i "\$WAN_IF" -p ${p} --dport ${pub_port} -j DNAT --to-destination "\${HOMELAB_TUNNEL_IP}:${pub_port}"
EOF
    done

    cat <<'EOF' >> "$vps_tmp"

        if [[ "$MASQUERADE_FALLBACK" == "true" ]]; then
            iptables -t nat -N BACKBONE_MASQ
            iptables -t nat -A POSTROUTING -j BACKBONE_MASQ
            iptables -t nat -A BACKBONE_MASQ -o wg0 -j MASQUERADE
        fi
        ;;
    down)
        cleanup_chains
        ;;
    *)
        echo "Usage: $0 {up|down}" >&2
        exit 1
        ;;
esac
EOF

    # --- 2. Homelab wg-hooks.sh ---
    local has_lan_target="false"
    for ((i = 0; i < ${#PARSED_PUB_PORTS[@]}; i++)); do
        if is_valid_ipv4 "${PARSED_TARGETS[$i]}"; then
            has_lan_target="true"
            break
        fi
    done

    cat <<EOF > "$hl_tmp"
#!/usr/bin/env bash
set -euo pipefail

# Auto-generated by Backbone VPN (./setup.sh sync) - do not edit manually.
# Configures CONNMARK Policy-Based Routing (table 100, fwmark 0x100) so traffic
# arriving via wg0 keeps its real external client IP and routes replies back
# through wg0, while standard homelab outbound traffic stays on your local ISP.

ACTION="\${1:-}"
VPS_TUNNEL_IP="${VPS_TUNNEL_IP}"
TUNNEL_SUBNET="${TUNNEL_SUBNET}"
HAS_LAN_TARGET="${has_lan_target}"

detect_lan_if() {
    ip -4 route show default | awk '{print \$5; exit}'
}

cleanup_rules() {
    while iptables -t mangle -C PREROUTING -j BACKBONE_CONNMARK 2>/dev/null; do
        iptables -t mangle -D PREROUTING -j BACKBONE_CONNMARK
    done
    while iptables -t mangle -C OUTPUT -j BACKBONE_CONNMARK_OUT 2>/dev/null; do
        iptables -t mangle -D OUTPUT -j BACKBONE_CONNMARK_OUT
    done
    iptables -t mangle -F BACKBONE_CONNMARK 2>/dev/null || true
    iptables -t mangle -X BACKBONE_CONNMARK 2>/dev/null || true
    iptables -t mangle -F BACKBONE_CONNMARK_OUT 2>/dev/null || true
    iptables -t mangle -X BACKBONE_CONNMARK_OUT 2>/dev/null || true

    while iptables -t nat -C PREROUTING -j BACKBONE_HL_DNAT 2>/dev/null; do
        iptables -t nat -D PREROUTING -j BACKBONE_HL_DNAT
    done
    iptables -t nat -F BACKBONE_HL_DNAT 2>/dev/null || true
    iptables -t nat -X BACKBONE_HL_DNAT 2>/dev/null || true

    while iptables -t nat -C POSTROUTING -j BACKBONE_HL_MASQ 2>/dev/null; do
        iptables -t nat -D POSTROUTING -j BACKBONE_HL_MASQ
    done
    iptables -t nat -F BACKBONE_HL_MASQ 2>/dev/null || true
    iptables -t nat -X BACKBONE_HL_MASQ 2>/dev/null || true

    ip rule del fwmark 0x100 lookup 100 2>/dev/null || true
    ip route flush table 100 2>/dev/null || true
}

case "\$ACTION" in
    up)
        # Loose reverse-path filtering is required for asymmetric CONNMARK PBR
        sysctl -w net.ipv4.ip_forward=1 >/dev/null 2>&1 || true
        sysctl -w net.ipv4.conf.all.rp_filter=2 >/dev/null 2>&1 || true
        sysctl -w net.ipv4.conf.default.rp_filter=2 >/dev/null 2>&1 || true
        sysctl -w net.ipv4.conf.wg0.rp_filter=2 >/dev/null 2>&1 || true
        sysctl -w net.ipv4.conf.all.src_valid_mark=1 >/dev/null 2>&1 || true

        cleanup_rules

        # Dedicated routing table 100 for wg0 return traffic
        ip route replace "\$TUNNEL_SUBNET" dev wg0
        ip route replace "\$TUNNEL_SUBNET" dev wg0 table 100
        ip route replace default via "\$VPS_TUNNEL_IP" dev wg0 table 100
        ip rule add fwmark 0x100 lookup 100 pref 100

        # Mark incoming wg0 connections and restore mark on Docker & host replies
        iptables -t mangle -N BACKBONE_CONNMARK
        iptables -t mangle -N BACKBONE_CONNMARK_OUT
        iptables -t mangle -A BACKBONE_CONNMARK -i wg0 -j CONNMARK --set-mark 0x100
        iptables -t mangle -A BACKBONE_CONNMARK -i br-+ -m connmark --mark 0x100 -j CONNMARK --restore-mark
        iptables -t mangle -A BACKBONE_CONNMARK -i docker0 -m connmark --mark 0x100 -j CONNMARK --restore-mark
        if [[ "\$HAS_LAN_TARGET" == "true" ]]; then
            LAN_IF="\$(detect_lan_if)"
            if [[ -n "\$LAN_IF" ]]; then
                iptables -t mangle -A BACKBONE_CONNMARK -i "\$LAN_IF" -m connmark --mark 0x100 -j CONNMARK --restore-mark
            fi
        fi
        iptables -t mangle -A BACKBONE_CONNMARK_OUT -m connmark --mark 0x100 -j CONNMARK --restore-mark
        iptables -t mangle -I PREROUTING 1 -j BACKBONE_CONNMARK
        iptables -t mangle -I OUTPUT 1 -j BACKBONE_CONNMARK_OUT
EOF

    # Add optional homelab DNAT rules ONLY for LAN IP targets or port remaps (pub != target)
    local has_hl_dnat="false"
    for ((i = 0; i < ${#PARSED_PUB_PORTS[@]}; i++)); do
        if is_valid_ipv4 "${PARSED_TARGETS[$i]}" || [[ "${PARSED_PUB_PORTS[$i]}" != "${PARSED_TARGET_PORTS[$i]}" ]]; then
            has_hl_dnat="true"
            break
        fi
    done

    if [[ "$has_hl_dnat" == "true" ]]; then
        cat <<'EOF' >> "$hl_tmp"

        # Forward rules targeting separate LAN hosts or remapped ports
        iptables -t nat -N BACKBONE_HL_DNAT
        iptables -t nat -I PREROUTING 1 -j BACKBONE_HL_DNAT
        iptables -t nat -N BACKBONE_HL_MASQ
        iptables -t nat -A POSTROUTING -j BACKBONE_HL_MASQ
EOF
        for ((i = 0; i < ${#PARSED_PUB_PORTS[@]}; i++)); do
            local pub_port="${PARSED_PUB_PORTS[$i]}"
            local p="${PARSED_PROTOS[$i]}"
            local thost="${PARSED_TARGETS[$i]}"
            local tport="${PARSED_TARGET_PORTS[$i]}"
            local label="${PARSED_LABELS[$i]}"
            if is_valid_ipv4 "$thost"; then
                cat <<EOF >> "$hl_tmp"
        # ${label} (LAN target ${thost}:${tport})
        iptables -t nat -A BACKBONE_HL_DNAT -i wg0 -p ${p} --dport ${pub_port} -j DNAT --to-destination ${thost}:${tport}
        iptables -t nat -A BACKBONE_HL_MASQ -d ${thost}/32 -p ${p} --dport ${tport} -j MASQUERADE
EOF
            elif [[ "$pub_port" != "$tport" ]]; then
                cat <<EOF >> "$hl_tmp"
        # ${label} (local port remap ${pub_port} -> ${tport})
        iptables -t nat -A BACKBONE_HL_DNAT -i wg0 -p ${p} --dport ${pub_port} -j REDIRECT --to-ports ${tport}
EOF
            fi
        done
    fi

    # Optional MASQUERADE for Hub-Peer admin VPN traffic heading onto local LAN
    if [[ -f "peers.conf" && -s "peers.conf" ]]; then
        cat <<'EOF' >> "$hl_tmp"

        # Allow Hub-Peer admin VPN clients on wg0 to reach local LAN smoothly
        LAN_IF="$(detect_lan_if)"
        if [[ -n "$LAN_IF" ]]; then
            if ! iptables -t nat -L BACKBONE_HL_MASQ >/dev/null 2>&1; then
                iptables -t nat -N BACKBONE_HL_MASQ
                iptables -t nat -A POSTROUTING -j BACKBONE_HL_MASQ
            fi
            iptables -t nat -A BACKBONE_HL_MASQ -s "$TUNNEL_SUBNET" -o "$LAN_IF" -j MASQUERADE
        fi
EOF
    fi

    cat <<'EOF' >> "$hl_tmp"
        ;;
    down)
        cleanup_rules
        ;;
    *)
        echo "Usage: $0 {up|down}" >&2
        exit 1
        ;;
esac
EOF

    chmod 700 "$vps_tmp" "$hl_tmp"
    mv "$vps_tmp" "$vps_hooks"
    mv "$hl_tmp" "$hl_hooks"
}

# ------------------------------------------------------------------------------
# Generate Stream Mode Nginx & Compose Override Files
# ------------------------------------------------------------------------------

generate_stream_configs() {
    mkdir -p vps/nginx homelab/nginx

    local vps_streams="vps/nginx/streams.conf"
    local hl_streams="homelab/nginx/streams.conf"
    local vps_override="vps/docker-compose.override.yml"

    local vps_tmp hl_tmp ovr_tmp
    vps_tmp="$(mktemp)"
    hl_tmp="$(mktemp)"
    ovr_tmp="$(mktemp)"

    cat <<'EOF' > "$vps_tmp"
# Auto-generated from ports.conf by ./setup.sh - do not edit manually.
# Run './setup.sh sync' after editing ports.conf.
EOF

    cat <<'EOF' > "$hl_tmp"
# Auto-generated from ports.conf by ./setup.sh - do not edit manually.
# Uses Docker's embedded 127.0.0.11 DNS resolver for dynamic container resolution.
# Run './setup.sh sync' after editing ports.conf.
EOF

    local -a compose_ports=()
    local i
    for ((i = 0; i < ${#PARSED_PUB_PORTS[@]}; i++)); do
        local pub_port="${PARSED_PUB_PORTS[$i]}"
        local p="${PARSED_PROTOS[$i]}"
        local target_host="${PARSED_TARGETS[$i]}"
        local target_port="${PARSED_TARGET_PORTS[$i]}"
        local proxy_proto="${PARSED_PROXY_PROTOS[$i]}"
        local label="${PARSED_LABELS[$i]}"

        compose_ports+=("${pub_port}:${pub_port}/${p}")

        local use_pp="false"
        if [[ "$p" == "tcp" ]]; then
            if [[ "$proxy_proto" == "on" ]] || [[ "$proxy_proto" == "auto" && "$ENABLE_PROXY_PROTOCOL" == "true" ]]; then
                use_pp="true"
            fi
        fi

        {
            echo ""
            echo "# ${label} (${pub_port}/${p} -> ${target_host}:${target_port})"
            echo "server {"
            if [[ "$p" == "udp" ]]; then
                echo "    listen ${pub_port} udp;"
                echo "    proxy_pass ${HOMELAB_TUNNEL_IP}:${pub_port};"
                echo "    proxy_timeout 120s;"
            else
                echo "    listen ${pub_port};"
                echo "    proxy_pass ${HOMELAB_TUNNEL_IP}:${pub_port};"
                if [[ "$use_pp" == "true" ]]; then
                    echo "    proxy_protocol on;"
                fi
            fi
            echo "}"
        } >> "$vps_tmp"

        {
            echo ""
            echo "# ${label} (${pub_port}/${p} -> ${target_host}:${target_port})"
            echo "server {"
            if [[ "$p" == "udp" ]]; then
                echo "    listen ${pub_port} udp;"
                echo "    set \$upstream \"${target_host}:${target_port}\";"
                echo "    proxy_pass \$upstream;"
                echo "    proxy_timeout 120s;"
            else
                echo "    listen ${pub_port};"
                echo "    set \$upstream \"${target_host}:${target_port}\";"
                echo "    proxy_pass \$upstream;"
            fi
            echo "}"
        } >> "$hl_tmp"
    done

    if [[ "${#compose_ports[@]}" -gt 0 ]]; then
        {
            echo "# Auto-generated from ports.conf by ./setup.sh - do not edit manually."
            echo "# Docker Compose merges this automatically in stream mode."
            echo "services:"
            echo "  backbone-wg:"
            echo "    ports:"
            local cp_entry
            for cp_entry in "${compose_ports[@]}"; do
                echo "      - \"${cp_entry}\""
            done
        } > "$ovr_tmp"
    else
        {
            echo "# Auto-generated from ports.conf by ./setup.sh (no active port rules)."
            echo "services: {}"
        } > "$ovr_tmp"
    fi

    mv "$vps_tmp" "$vps_streams"
    mv "$hl_tmp" "$hl_streams"
    mv "$ovr_tmp" "$vps_override"
}

# ------------------------------------------------------------------------------
# Generate Hardened Firewall Scripts (vps/apply-firewall.sh & homelab/apply-firewall.sh)
# ------------------------------------------------------------------------------

generate_firewall_scripts() {
    local vps_fw="vps/apply-firewall.sh"
    local hl_fw="homelab/apply-firewall.sh"
    local vps_tmp hl_tmp
    vps_tmp="$(mktemp)"
    hl_tmp="$(mktemp)"

    # --- 1. vps/apply-firewall.sh ---
    cat <<EOF > "$vps_tmp"
#!/usr/bin/env bash
set -euo pipefail

# Auto-generated by Backbone VPN (./setup.sh sync) - do not edit manually.
# Configures UFW on your VPS safely: rate-limits SSH first, opens WireGuard,
# and allows ONLY the forwarded ports declared in ports.conf.
# Pass --dry-run to preview rules without modifying UFW.

DRY_RUN="false"
if [[ "\${1:-}" == "--dry-run" ]]; then
    DRY_RUN="true"
fi

if [[ "\$DRY_RUN" != "true" && "\${EUID}" -ne 0 ]]; then
    echo "[X] Please run as root: sudo bash \$0 (or use --dry-run)" >&2
    exit 1
fi

ENGINE="${FORWARDING_ENGINE}"
VPS_WAN_IF="${VPS_WAN_IF}"
VPS_WG_PORT="${VPS_WG_PORT}"
HOMELAB_TUNNEL_IP="${HOMELAB_TUNNEL_IP}"

WAN_IF="\$VPS_WAN_IF"
if [[ "\$WAN_IF" == "auto" || -z "\$WAN_IF" ]]; then
    WAN_IF="\$(ip -4 route show default 2>/dev/null | awk '{print \$5; exit}')"
    WAN_IF="\${WAN_IF:-eth0}"
fi

run_ufw() {
    if [[ "\$DRY_RUN" == "true" ]]; then
        echo "[DRY-RUN] ufw \$*"
    else
        ufw "\$@"
    fi
}

if [[ "\$DRY_RUN" != "true" ]] && ! command -v ufw >/dev/null 2>&1; then
    echo "[X] UFW is not installed. Install with: sudo apt install ufw" >&2
    exit 1
fi

echo "=== Applying Backbone VPN VPS Firewall Rules (engine=\${ENGINE}, WAN=\${WAN_IF}) ==="
# Always protect SSH first so you cannot lock yourself out
run_ufw default deny incoming
run_ufw default allow outgoing
run_ufw default deny routed
run_ufw limit 22/tcp comment "Backbone VPN: Rate-limited SSH"
run_ufw allow "\${VPS_WG_PORT}/udp" comment "Backbone VPN: WireGuard tunnel"
EOF

    local i
    for ((i = 0; i < ${#PARSED_PUB_PORTS[@]}; i++)); do
        local pub_port="${PARSED_PUB_PORTS[$i]}"
        local p="${PARSED_PROTOS[$i]}"
        local label="${PARSED_LABELS[$i]}"
        # Sanitize quotes from comment
        local safe_label="${label//\"/}"
        if [[ "$FORWARDING_ENGINE" == "kernel" ]]; then
            cat <<EOF >> "$vps_tmp"
run_ufw route allow in on "\$WAN_IF" out on wg0 to "\${HOMELAB_TUNNEL_IP}" port "${pub_port}" proto "${p}" comment "Backbone: ${safe_label}"
EOF
        else
            cat <<EOF >> "$vps_tmp"
run_ufw allow "${pub_port}/${p}" comment "Backbone: ${safe_label}"
EOF
        fi
    done

    if [[ -f "peers.conf" && -s "peers.conf" ]]; then
        cat <<'EOF' >> "$vps_tmp"
# Allow Hub-Peer admin VPN clients on wg0 to reach the homelab peer
run_ufw route allow in on wg0 out on wg0 comment "Backbone: Hub-Peer admin VPN"
EOF
    fi

    cat <<'EOF' >> "$vps_tmp"

if [[ "$DRY_RUN" != "true" ]]; then
    ufw --force enable
    echo ""
    echo "[OK] VPS UFW status:"
    ufw status numbered
else
    echo "[DRY-RUN] Complete. Run 'sudo bash vps/apply-firewall.sh' on the VPS to apply."
fi
EOF

    # --- 2. homelab/apply-firewall.sh (DOCKER-USER strict wg0 ingress allowlist) ---
    local -a peer_ips=()
    if [[ -f "peers.conf" ]]; then
        local pname pip ppub ppsk
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%$'\r'}"
            [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
            read -r pname pip ppub ppsk <<< "$line"
            if [[ -n "$pip" ]] && is_valid_ipv4 "${pip%/*}"; then
                peer_ips+=("${pip%/*}")
            fi
        done < peers.conf
    fi

    cat <<EOF > "$hl_tmp"
#!/usr/bin/env bash
set -euo pipefail

# Auto-generated by Backbone VPN (./setup.sh sync) - do not edit manually.
# Enforces a strict DOCKER-USER allowlist on wg0 in /etc/ufw/after.rules so
# Docker containers NEVER bypass UFW and wg0 can ONLY reach ports in ports.conf.
# Pass --dry-run to preview the generated block without modifying /etc/ufw/after.rules.

DRY_RUN="false"
if [[ "\${1:-}" == "--dry-run" ]]; then
    DRY_RUN="true"
fi

if [[ "\$DRY_RUN" != "true" && "\${EUID}" -ne 0 ]]; then
    echo "[X] Please run as root: sudo bash \$0 (or use --dry-run)" >&2
    exit 1
fi

AFTER_RULES="/etc/ufw/after.rules"
BEGIN_MARK="# BEGIN BACKBONE-VPN DOCKER-USER"
END_MARK="# END BACKBONE-VPN DOCKER-USER"

read -r -d '' BLOCK_CONTENT <<'RULES_EOF' || true
# BEGIN BACKBONE-VPN DOCKER-USER
*filter
:ufw-user-forward - [0:0]
:backbone-wg0-deny - [0:0]
:DOCKER-USER - [0:0]

# Pass through UFW forward rules and active replies
-A DOCKER-USER -j ufw-user-forward
-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN
EOF

    if [[ "${#peer_ips[@]}" -gt 0 ]]; then
        echo "" >> "$hl_tmp"
        echo "# Trusted Hub-Peer admin VPN clients" >> "$hl_tmp"
        local pip_entry
        for pip_entry in "${peer_ips[@]}"; do
            echo "-A DOCKER-USER -i wg0 -s ${pip_entry}/32 -j RETURN" >> "$hl_tmp"
        done
    fi

    echo "" >> "$hl_tmp"
    echo "# Strict wg0 ingress allowlist (auto-generated from ports.conf)" >> "$hl_tmp"
    for ((i = 0; i < ${#PARSED_PUB_PORTS[@]}; i++)); do
        local pub_port="${PARSED_PUB_PORTS[$i]}"
        local p="${PARSED_PROTOS[$i]}"
        local tport="${PARSED_TARGET_PORTS[$i]}"
        local label="${PARSED_LABELS[$i]}"
        echo "# ${label}" >> "$hl_tmp"
        echo "-A DOCKER-USER -i wg0 -p ${p} --dport ${pub_port} -j RETURN" >> "$hl_tmp"
        if [[ "$pub_port" != "$tport" ]]; then
            echo "-A DOCKER-USER -i wg0 -p ${p} --dport ${tport} -j RETURN" >> "$hl_tmp"
        fi
    done

    cat <<'EOF' >> "$hl_tmp"

# Drop and log any other unsolicited traffic arriving from the WireGuard tunnel
-A DOCKER-USER -i wg0 -j backbone-wg0-deny

# Allow local LAN and Docker internal bridges
-A DOCKER-USER -s 192.168.0.0/16 -j RETURN
-A DOCKER-USER -s 172.16.0.0/12 -j RETURN
-A DOCKER-USER -s 10.0.0.0/8 -j RETURN
-A DOCKER-USER -p udp --sport 53 --dport 1024:65535 -j RETURN
-A DOCKER-USER -j RETURN

-A backbone-wg0-deny -m limit --limit 5/min --limit-burst 10 -j LOG --log-prefix "[BACKBONE-WG0-BLOCK] "
-A backbone-wg0-deny -j DROP
COMMIT
# END BACKBONE-VPN DOCKER-USER
RULES_EOF

if [[ "$DRY_RUN" == "true" ]]; then
    echo "=== [DRY-RUN] Generated DOCKER-USER block for ${AFTER_RULES} ==="
    printf '%s\n' "$BLOCK_CONTENT"
    exit 0
fi

if [[ ! -f "$AFTER_RULES" ]]; then
    echo "[X] ${AFTER_RULES} not found. Install and enable UFW first." >&2
    exit 1
fi

TS="$(date +%Y%m%d-%H%M%S)"
BACKUP="/root/ufw-after.rules.backbone-bak-${TS}"
cp -a "$AFTER_RULES" "$BACKUP"
chmod 600 "$BACKUP"
echo "[*] Backed up ${AFTER_RULES} -> ${BACKUP}"

TMP_FILE="$(mktemp)"
awk -v b="$BEGIN_MARK" -v e="$END_MARK" '
    $0 == b { skip = 1; next }
    $0 == e { skip = 0; next }
    !skip { print }
' "$AFTER_RULES" > "$TMP_FILE"

printf '\n%s\n' "$BLOCK_CONTENT" >> "$TMP_FILE"
install -m 640 -o root -g root "$TMP_FILE" "$AFTER_RULES"
rm -f "$TMP_FILE"

echo "[*] Reloading UFW..."
ufw reload
echo "[OK] Homelab DOCKER-USER strict wg0 ingress policy applied:"
iptables -S DOCKER-USER
EOF

    chmod 750 "$vps_tmp" "$hl_tmp"
    mv "$vps_tmp" "$vps_fw"
    mv "$hl_tmp" "$hl_fw"
}

# ------------------------------------------------------------------------------
# Rebuild VPS wg0.conf Peer Stanzas (Homelab + Hub-Peer Admin VPN peers)
# ------------------------------------------------------------------------------

sync_vps_wg_peers() {
    local wg_conf="vps/wireguard/wg_confs/wg0.conf"
    [[ -f "$wg_conf" ]] || return 0

    local begin_mark="# BEGIN BACKBONE-ADMIN-PEERS"
    local end_mark="# END BACKBONE-ADMIN-PEERS"
    local tmp
    tmp="$(mktemp)"

    awk -v b="$begin_mark" -v e="$end_mark" '
        $0 == b { skip = 1; next }
        $0 == e { skip = 0; next }
        !skip { print }
    ' "$wg_conf" > "$tmp"

    if [[ -f "peers.conf" && -s "peers.conf" ]]; then
        {
            echo ""
            echo "$begin_mark"
            local line pname pip ppub ppsk
            while IFS= read -r line || [[ -n "$line" ]]; do
                line="${line%$'\r'}"
                [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
                read -r pname pip ppub ppsk <<< "$line"
                [[ -z "$pname" || -z "$pip" || -z "$ppub" ]] && continue
                echo ""
                echo "[Peer]"
                echo "# Admin Peer: ${pname}"
                echo "PublicKey = ${ppub}"
                if [[ -n "$ppsk" && -f "$ppsk" ]]; then
                    echo "PresharedKey = $(tr -d '\r\n' < "$ppsk")"
                fi
                echo "AllowedIPs = ${pip}"
            done < peers.conf
            echo ""
            echo "$end_mark"
        } >> "$tmp"
    fi

    chmod 600 "$tmp"
    mv "$tmp" "$wg_conf"
}

# ------------------------------------------------------------------------------
# Command: sync (Regenerate Engine Configs & Firewall Scripts from ports.conf)
# ------------------------------------------------------------------------------

sync_ports() {
    load_env
    ensure_ports_conf
    parse_ports_conf || return 1

    local rule_count="${#PARSED_PUB_PORTS[@]}"

    if [[ "$FORWARDING_ENGINE" == "kernel" ]]; then
        generate_kernel_hooks
    else
        generate_stream_configs
    fi

    generate_firewall_scripts
    sync_vps_wg_peers

    if [[ -f ".env" ]]; then
        write_env_files
    fi

    echo "[OK] Synced $rule_count active forwarding rule(s) (engine=${FORWARDING_ENGINE}):"
    if [[ "$FORWARDING_ENGINE" == "kernel" ]]; then
        echo "    - vps/wireguard/wg-hooks.sh       (kernel DNAT + TCPMSS clamping)"
        echo "    - homelab/wireguard/wg-hooks.sh   (CONNMARK PBR table 100)"
        echo "    - Real Client IPs:                NATIVE (MASQUERADE_FALLBACK=${MASQUERADE_FALLBACK})"
    else
        echo "    - vps/nginx/streams.conf"
        echo "    - vps/docker-compose.override.yml"
        echo "    - homelab/nginx/streams.conf"
        echo "    - PROXY protocol ('auto' TCP):    ${ENABLE_PROXY_PROTOCOL}"
    fi
    echo "    - vps/apply-firewall.sh           (UFW route/allow + rate-limited SSH)"
    echo "    - homelab/apply-firewall.sh       (DOCKER-USER strict wg0 allowlist)"
}

# ------------------------------------------------------------------------------
# Command: init (Install & Generate Configurations)
# ------------------------------------------------------------------------------

cmd_init() {
    load_env

    local noninteractive="${NONINTERACTIVE:-0}"

    # 1. Overwrite check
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

    # 2. Key generation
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

    # 3. Configuration prompts (skipped if NONINTERACTIVE=1)
    if [[ "$noninteractive" != "1" ]]; then
        local input=""
        echo "Choose Forwarding Engine:"
        echo "  1) kernel (Recommended) - Pure kernel WireGuard + iptables DNAT + CONNMARK PBR."
        echo "                            Fastest, native Real Client IPs for TCP & UDP, zero Nginx."
        echo "  2) stream (Portable)    - Bridge-mode WireGuard + Nginx L4 stream containers."
        echo "                            Zero host iptables changes (best for Synology/NAS)."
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
            echo "PROXY protocol preserves real client IPs into Nginx Proxy Manager / Traefik / Caddy,"
            echo "but requires enabling PROXY protocol on your reverse proxy (see docs/cloudflare-and-real-ip.md)."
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
        # Non-interactive validation
        if ! is_valid_endpoint_host "$VPS_PUBLIC_IP"; then
            echo "[X] NONINTERACTIVE=1 requires a valid VPS_PUBLIC_IP." >&2
            return 1
        fi
    fi

    # 4. Directory & file creation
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
        # Table = off + AllowedIPs = 0.0.0.0/0 lets WireGuard accept real public client IPs
        # while wg-hooks.sh (CONNMARK + table 100) keeps strict split-tunneling intact!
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

    # 5. Generate engine rules & firewall scripts
    sync_ports

    # 6. Summary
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
        echo "    - PROXY Protocol:     ${ENABLE_PROXY_PROTOCOL}"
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

# ------------------------------------------------------------------------------
# Command: ports (Interactive Port Forwarding Manager)
# ------------------------------------------------------------------------------

list_ports() {
    ensure_ports_conf
    echo ""
    printf "  %-4s %-8s %-6s %-24s %-8s %-12s %s\n" "#" "PUBLIC" "PROTO" "TARGET HOST" "TARGET" "PROXY_PROTO" "COMMENT"
    echo "  ----------------------------------------------------------------------------------------"

    local idx=0 raw_line code_part comment_part
    local pub_port proto target_host target_port proxy_proto _extra
    while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
        raw_line="${raw_line%$'\r'}"
        if [[ "$raw_line" == *"#"* ]]; then
            code_part="${raw_line%%#*}"
            comment_part="${raw_line#*#}"
            comment_part="$(printf '%s' "$comment_part" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
        else
            code_part="$raw_line"
            comment_part=""
        fi
        [[ "$code_part" =~ ^[[:space:]]*$ ]] && continue

        pub_port="" proto="" target_host="" target_port="" proxy_proto="" _extra=""
        read -r pub_port proto target_host target_port proxy_proto _extra <<< "$code_part"
        idx=$((idx + 1))
        printf "  %-4s %-8s %-6s %-24s %-8s %-12s %s\n" \
            "$idx" "$pub_port" "$proto" "$target_host" "$target_port" "${proxy_proto:-off}" "$comment_part"
    done < ports.conf

    if [[ "$idx" -eq 0 ]]; then
        echo "  (no active port forwarding rules)"
    fi
    echo ""
}

add_port_interactive() {
    load_env
    ensure_ports_conf

    local pub_port="" proto="" target_host="" target_port="" proxy_proto="off" comment=""

    while true; do
        read -rp "Public port on VPS (1-65535): " pub_port
        is_valid_port "$pub_port" && break
        echo "[!] Invalid port."
    done

    while true; do
        read -rp "Protocol (tcp / udp / both) [tcp]: " proto
        proto="${proto:-tcp}"
        proto="${proto,,}"
        [[ "$proto" == "tcp" || "$proto" == "udp" || "$proto" == "both" ]] && break
        echo "[!] Enter tcp, udp, or both."
    done

    if [[ ( "$proto" == "udp" || "$proto" == "both" ) && "$pub_port" == "$VPS_WG_PORT" ]]; then
        echo "[X] Port ${pub_port}/udp is reserved for the WireGuard backbone tunnel (VPS_WG_PORT)."
        return 1
    fi

    while true; do
        read -rp "Target host (Docker service name, 'local', or LAN IP e.g. 192.168.1.50): " target_host
        is_valid_target_host "$target_host" && break
        echo "[!] Invalid hostname or IPv4 address."
    done

    while true; do
        read -rp "Target port [$pub_port]: " target_port
        target_port="${target_port:-$pub_port}"
        is_valid_port "$target_port" && break
        echo "[!] Invalid port."
    done

    if [[ "$FORWARDING_ENGINE" == "stream" && ( "$proto" == "tcp" || "$proto" == "both" ) ]]; then
        while true; do
            read -rp "PROXY protocol (off / auto / on) [off]: " proxy_proto
            proxy_proto="${proxy_proto:-off}"
            proxy_proto="${proxy_proto,,}"
            [[ "$proxy_proto" == "off" || "$proxy_proto" == "auto" || "$proxy_proto" == "on" ]] && break
            echo "[!] Enter off, auto, or on."
        done
    else
        proxy_proto="off"
    fi

    read -rp "Optional description (e.g. Minecraft server): " comment

    local entry
    if [[ -n "$comment" ]]; then
        entry="$(printf "%-5s %-5s %-21s %-7s %-6s # %s" "$pub_port" "$proto" "$target_host" "$target_port" "$proxy_proto" "$comment")"
    else
        entry="$(printf "%-5s %-5s %-21s %-7s %s" "$pub_port" "$proto" "$target_host" "$target_port" "$proxy_proto")"
    fi

    local backup
    backup="$(mktemp)"
    cp ports.conf "$backup"
    printf '%s\n' "$entry" >> ports.conf

    if sync_ports; then
        rm -f "$backup"
        echo "[OK] Rule added. Re-export or re-apply firewall & restart containers on VPS and Homelab."
    else
        mv "$backup" ports.conf
        echo "[!] Rule reverted due to validation error."
        return 1
    fi
}

remove_port_interactive() {
    ensure_ports_conf
    list_ports

    local target_idx=""
    read -rp "Enter rule # to remove (or Enter to cancel): " target_idx
    [[ -z "$target_idx" ]] && return 0
    if ! [[ "$target_idx" =~ ^[1-9][0-9]*$ ]]; then
        echo "[!] Invalid rule number."
        return 1
    fi

    local tmp idx=0 removed="false" raw_line code_part
    tmp="$(mktemp)"
    while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
        raw_line="${raw_line%$'\r'}"
        code_part="${raw_line%%#*}"
        if [[ ! "$code_part" =~ ^[[:space:]]*$ ]]; then
            idx=$((idx + 1))
            if [[ "$idx" -eq "$target_idx" ]]; then
                removed="true"
                continue
            fi
        fi
        printf '%s\n' "$raw_line" >> "$tmp"
    done < ports.conf

    if [[ "$removed" == "true" ]]; then
        mv "$tmp" ports.conf
        sync_ports
        echo "[OK] Rule #$target_idx removed."
    else
        rm -f "$tmp"
        echo "[!] Rule #$target_idx not found."
    fi
}

toggle_proxy_protocol() {
    load_env
    if [[ "$FORWARDING_ENGINE" == "kernel" ]]; then
        echo "[*] You are using 'kernel' mode, which preserves Real Client IPs natively (no PROXY protocol needed)."
        return 0
    fi
    if [[ "$ENABLE_PROXY_PROTOCOL" == "true" ]]; then
        ENABLE_PROXY_PROTOCOL="false"
        echo "[*] Global PROXY protocol set to: false"
    else
        ENABLE_PROXY_PROTOCOL="true"
        echo "[*] Global PROXY protocol set to: true"
        echo "    Make sure your homelab reverse proxy accepts PROXY protocol on ports 80/443."
    fi
    if [[ -f ".env" ]]; then
        write_env_files
    fi
    sync_ports
}

cmd_ports() {
    load_env
    ensure_ports_conf

    while true; do
        list_ports
        echo "Port Manager (Engine=${FORWARDING_ENGINE}, PROXY_PROTOCOL=${ENABLE_PROXY_PROTOCOL}):"
        echo "  1) Add port forward"
        echo "  2) Remove port forward"
        echo "  3) Toggle global PROXY protocol (stream mode)"
        echo "  4) Re-sync configs & firewall scripts from ports.conf"
        echo "  0) Back / Exit"
        local pchoice=""
        read -rp "Selection [0-4]: " pchoice
        echo ""
        case "$pchoice" in
            1) add_port_interactive || true ;;
            2) remove_port_interactive || true ;;
            3) toggle_proxy_protocol ;;
            4) sync_ports ;;
            0) break ;;
            *) echo "[!] Invalid selection." ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Command: peer (Direct Hub-Peer Admin VPN Manager)
# ------------------------------------------------------------------------------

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
        local line pname pip rest
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%$'\r'}"
            [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
            read -r pname pip rest <<< "$line"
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
        local line pname pip ppub ppsk
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%$'\r'}"
            [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue
            read -r pname pip ppub ppsk <<< "$line"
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

# ------------------------------------------------------------------------------
# Command: export (Build Self-Contained VPS & Homelab Tarballs)
# ------------------------------------------------------------------------------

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

# ------------------------------------------------------------------------------
# Command: status (Diagnostics & Health Check)
# ------------------------------------------------------------------------------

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

    # 2. Host kernel tuning check
    echo ""
    echo "[2] Host Kernel Tuning:"
    echo "    qdisc / cc:    $(sysctl -n net.core.default_qdisc 2>/dev/null || echo '?') / $(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo '?')"
    echo "    ip_forward:    $(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo '?')"
    echo "    all.rp_filter: $(sysctl -n net.ipv4.conf.all.rp_filter 2>/dev/null || echo '?') (2 recommended for kernel PBR)"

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

# ------------------------------------------------------------------------------
# Command: reset (Clean Generated Files)
# ------------------------------------------------------------------------------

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

# ------------------------------------------------------------------------------
# CLI & Interactive Menu Entrypoint
# ------------------------------------------------------------------------------

show_help() {
    cat <<'EOF'
Usage: ./setup.sh [command] [args...]

Commands:
  init                 Interactive first-time setup (choose kernel or stream engine, keys, wg0.conf)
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
            echo "[X] Unknown command: $1"
            echo ""
            show_help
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
        echo "[X] Invalid choice selection. Exiting."
        exit 1
        ;;
esac
