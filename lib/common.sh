#!/usr/bin/env bash
# Backbone VPN - Shared defaults, validators, env I/O, keygen, and ports.conf parser
# License: GNU GPLv3
# Sourced by setup.sh (do not execute directly).
# shellcheck disable=SC2034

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

# Parsed ports.conf arrays (populated by parse_ports_conf)
PARSED_PUB_PORTS=()
PARSED_PROTOS=()
PARSED_TARGETS=()
PARSED_TARGET_PORTS=()
PARSED_PROXY_PROTOS=()
PARSED_LABELS=()

# Generated key globals (populated by gen_wg_keypair)
GEN_PRIV=""
GEN_PUB=""
GEN_PSK=""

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
