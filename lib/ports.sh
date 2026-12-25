#!/usr/bin/env bash
# Backbone VPN - Interactive port forwarding manager
# License: GNU GPLv3
# Sourced by setup.sh (do not execute directly).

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
        echo "    Note: PROXY protocol is TCP-only and requires NPMplus, Traefik, or Caddy."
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
