#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Backbone VPN Automated Test Suite
# Runs completely isolated inside a temporary directory (never touches repo state).
# ==============================================================================

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PASS_COUNT=0
pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    echo "  [PASS] $1"
}

fail() {
    echo "  [FAIL] $1" >&2
    exit 1
}

assert_file_mode() {
    local file="$1" expected="$2"
    local actual
    actual="$(stat -c '%a' "$file" 2>/dev/null || stat -f '%Lp' "$file")"
    [[ "$actual" == "$expected" ]] || fail "$file permissions: expected $expected, got $actual"
}

echo "=== [1/5] Bash syntax checks on repo scripts ==="
for s in setup.sh scripts/apply-tuning.sh tests/test_setup.sh; do
    bash -n "${REPO_DIR}/${s}" || fail "bash -n failed on ${s}"
    pass "bash -n ${s}"
done

# Copy clean repo files into isolated workspace
mkdir -p "${TMP_DIR}/kernel" "${TMP_DIR}/stream"
cp -a "${REPO_DIR}/setup.sh" "${REPO_DIR}/.env.example" "${REPO_DIR}/ports.conf.example" \
      "${REPO_DIR}/vps" "${REPO_DIR}/homelab" "${REPO_DIR}/scripts" "${TMP_DIR}/kernel/"
cp -a "${REPO_DIR}/setup.sh" "${REPO_DIR}/.env.example" "${REPO_DIR}/ports.conf.example" \
      "${REPO_DIR}/vps" "${REPO_DIR}/homelab" "${REPO_DIR}/scripts" "${TMP_DIR}/stream/"

echo ""
echo "=== [2/5] Testing KERNEL engine (init, LAN target, firewalls, peers, export) ==="
(
    cd "${TMP_DIR}/kernel"
    cat <<'EOF' > .env
FORWARDING_ENGINE=kernel
VPS_PUBLIC_IP=203.0.113.10
VPS_WAN_IF=enp0s6
VPS_WG_PORT=51700
TUNNEL_SUBNET=10.13.13.0/24
VPS_TUNNEL_IP=10.13.13.1
HOMELAB_TUNNEL_IP=10.13.13.2
WG_MTU=1420
MASQUERADE_FALLBACK=false
HOMELAB_LAN_SUBNET=192.168.1.0/24
EOF
    NONINTERACTIVE=1 bash ./setup.sh init >/dev/null
    pass "kernel init succeeded"

    # Check 0600 permissions on keys & env
    assert_file_mode ".env" "600"
    assert_file_mode "vps/.env" "600"
    assert_file_mode "homelab/.env" "600"
    assert_file_mode "vps/wireguard/wg_confs/wg0.conf" "600"
    assert_file_mode "homelab/wireguard/wg_confs/wg0.conf" "600"
    assert_file_mode "vps/wireguard/wg-hooks.sh" "700"
    assert_file_mode "homelab/wireguard/wg-hooks.sh" "700"
    pass "kernel secret & hook permissions verified"

    # Check WireGuard split-tunnel real-IP directives
    grep -q "^COMPOSE_FILE=docker-compose.kernel.yml$" vps/.env || fail "vps/.env missing kernel COMPOSE_FILE"
    grep -q "^COMPOSE_FILE=docker-compose.kernel.yml$" homelab/.env || fail "homelab/.env missing kernel COMPOSE_FILE"
    grep -q "^Table = off$" homelab/wireguard/wg_confs/wg0.conf || fail "homelab wg0.conf missing Table = off"
    grep -q "^AllowedIPs = 0.0.0.0/0$" homelab/wireguard/wg_confs/wg0.conf || fail "homelab wg0.conf missing AllowedIPs = 0.0.0.0/0"
    grep -q "^PresharedKey = " vps/wireguard/wg_confs/wg0.conf || fail "vps wg0.conf missing PresharedKey"
    grep -q "^PostUp = /config/wg-hooks.sh up$" vps/wireguard/wg_confs/wg0.conf || fail "vps wg0.conf missing PostUp hook"
    pass "kernel wg0.conf real-IP & split-tunnel directives verified"

    # Add a LAN gaming PC rule and re-sync
    echo "25565 tcp 192.168.1.50 25565 off # Minecraft LAN PC" >> ports.conf
    bash ./setup.sh sync >/dev/null

    bash -n vps/wireguard/wg-hooks.sh || fail "vps wg-hooks.sh syntax error"
    bash -n homelab/wireguard/wg-hooks.sh || fail "homelab wg-hooks.sh syntax error"
    bash -n vps/apply-firewall.sh || fail "vps apply-firewall.sh syntax error"
    bash -n homelab/apply-firewall.sh || fail "homelab apply-firewall.sh syntax error"
    grep -q "BACKBONE_DNAT" vps/wireguard/wg-hooks.sh || fail "vps wg-hooks.sh missing BACKBONE_DNAT"
    grep -q "TCPMSS --clamp-mss-to-pmtu" vps/wireguard/wg-hooks.sh || fail "vps wg-hooks.sh missing TCPMSS clamping"
    grep -q "BACKBONE_CONNMARK" homelab/wireguard/wg-hooks.sh || fail "homelab wg-hooks.sh missing BACKBONE_CONNMARK"
    grep -q "BACKBONE_HL_DNAT" homelab/wireguard/wg-hooks.sh || fail "homelab wg-hooks.sh missing LAN PC DNAT"
    pass "kernel wg-hooks.sh syntax and chains verified"

    # Dry-run firewall scripts
    vps_fw_out="$(bash vps/apply-firewall.sh --dry-run)"
    hl_fw_out="$(bash homelab/apply-firewall.sh --dry-run)"
    grep -q "ufw limit 22/tcp" <<< "$vps_fw_out" || fail "vps firewall dry-run missing SSH limit"
    grep -q "route allow in on enp0s6 out on wg0 to 10.13.13.2 port 443 proto tcp" <<< "$vps_fw_out" || fail "vps firewall dry-run missing 443 route"
    grep -q -- "-A DOCKER-USER -i wg0 -p tcp --dport 443 -j RETURN" <<< "$hl_fw_out" || fail "homelab firewall dry-run missing 443 allow"
    grep -q -- "-A DOCKER-USER -i wg0 -j backbone-wg0-deny" <<< "$hl_fw_out" || fail "homelab firewall dry-run missing default wg0 drop"
    pass "VPS & Homelab firewall --dry-run verified"

    # Test Hub-Peer Admin VPN lifecycle
    bash ./setup.sh peer add phone >/dev/null
    bash ./setup.sh peer add laptop >/dev/null
    assert_file_mode "peers.conf" "600"
    assert_file_mode "peers/phone.conf" "600"
    assert_file_mode "peers/laptop.conf" "600"
    grep -q "Address = 10.13.13.10/32" peers/phone.conf || fail "phone peer IP expected 10.13.13.10/32"
    grep -q "Address = 10.13.13.11/32" peers/laptop.conf || fail "laptop peer IP expected 10.13.13.11/32"
    grep -q "# Admin Peer: phone" vps/wireguard/wg_confs/wg0.conf || fail "phone peer missing from vps wg0.conf"
    hl_fw_peer_out="$(bash homelab/apply-firewall.sh --dry-run)"
    grep -q -- "-A DOCKER-USER -i wg0 -s 10.13.13.10/32 -j RETURN" <<< "$hl_fw_peer_out" || fail "phone peer missing from homelab DOCKER-USER"
    peer_list_out="$(bash ./setup.sh peer list)"
    grep -q "phone" <<< "$peer_list_out" || fail "peer list missing phone"
    bash ./setup.sh peer remove phone >/dev/null
    if grep -q "# Admin Peer: phone" vps/wireguard/wg_confs/wg0.conf; then
        fail "removed phone peer still in vps wg0.conf"
    fi
    pass "Hub-Peer admin VPN add/list/remove & firewall integration verified"

    # Test export bundles
    bash ./setup.sh export >/dev/null
    assert_file_mode "dist/backbone-vps.tar.gz" "600"
    assert_file_mode "dist/backbone-homelab.tar.gz" "600"
    vps_tar_list="$(tar -tzf dist/backbone-vps.tar.gz)"
    hl_tar_list="$(tar -tzf dist/backbone-homelab.tar.gz)"
    grep -q "vps/wireguard/wg-hooks.sh" <<< "$vps_tar_list" || fail "vps tarball missing wg-hooks.sh"
    grep -q "scripts/apply-tuning.sh" <<< "$vps_tar_list" || fail "vps tarball missing apply-tuning.sh"
    grep -q "homelab/apply-firewall.sh" <<< "$hl_tar_list" || fail "homelab tarball missing apply-firewall.sh"
    pass "kernel export bundles verified"
)

echo ""
echo "=== [3/5] Testing STREAM engine (init, PROXY protocol, export) ==="
(
    cd "${TMP_DIR}/stream"
    cat <<'EOF' > .env
FORWARDING_ENGINE=stream
VPS_PUBLIC_IP=203.0.113.20
VPS_WG_PORT=51700
TUNNEL_SUBNET=10.13.13.0/24
VPS_TUNNEL_IP=10.13.13.1
HOMELAB_TUNNEL_IP=10.13.13.2
WG_MTU=1380
ENABLE_PROXY_PROTOCOL=true
HOMELAB_DOCKER_NETWORK=proxy_net
EOF
    NONINTERACTIVE=1 bash ./setup.sh init >/dev/null
    pass "stream init succeeded"

    grep -q "^COMPOSE_FILE=docker-compose.yml:docker-compose.override.yml$" vps/.env || fail "vps/.env missing stream COMPOSE_FILE"
    grep -q "proxy_protocol on;" vps/nginx/streams.conf || fail "vps streams.conf missing proxy_protocol on"
    grep -q "nginx-proxy-manager:443" homelab/nginx/streams.conf || fail "homelab streams.conf missing upstream"
    grep -q "443:443/tcp" vps/docker-compose.override.yml || fail "vps override missing 443 port"
    stream_fw_out="$(bash vps/apply-firewall.sh --dry-run)"
    grep -q "ufw allow 443/tcp" <<< "$stream_fw_out" || fail "stream vps firewall missing allow 443/tcp"
    bash ./setup.sh export >/dev/null
    stream_tar_list="$(tar -tzf dist/backbone-vps.tar.gz)"
    grep -q "vps/nginx/streams.conf" <<< "$stream_tar_list" || fail "stream vps tarball missing streams.conf"
    pass "stream configs, PROXY protocol & export verified"
)

echo ""
echo "=== [4/5] Testing validation error handling ==="
(
    cd "${TMP_DIR}/kernel"
    # Duplicate port should fail
    cp ports.conf ports.conf.bak
    echo "443 tcp nginx-proxy-manager 443 auto # duplicate" >> ports.conf
    if bash ./setup.sh sync >/dev/null 2>&1; then
        fail "duplicate 443/tcp rule was not rejected"
    fi
    mv ports.conf.bak ports.conf
    pass "duplicate port rule rejected"

    # WG port collision should fail
    cp ports.conf ports.conf.bak
    echo "51700 udp wg-easy 51700 off # conflict" >> ports.conf
    if bash ./setup.sh sync >/dev/null 2>&1; then
        fail "VPS_WG_PORT UDP conflict was not rejected"
    fi
    mv ports.conf.bak ports.conf
    pass "VPS_WG_PORT UDP collision rejected"

    # Invalid peer name should fail
    if bash ./setup.sh peer add "bad peer!" >/dev/null 2>&1; then
        fail "invalid peer name was not rejected"
    fi
    pass "invalid peer name rejected"
)

echo ""
echo "=== [5/5] Testing Docker Compose YAML syntax (if docker compose available) ==="
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
    for cf in \
        "${TMP_DIR}/kernel/vps/docker-compose.kernel.yml" \
        "${TMP_DIR}/kernel/homelab/docker-compose.kernel.yml" \
        "${TMP_DIR}/stream/vps/docker-compose.yml" \
        "${TMP_DIR}/stream/homelab/docker-compose.yml"
    do
        docker compose -f "$cf" config -q || fail "docker compose config failed on $cf"
        pass "docker compose config $(basename "$(dirname "$cf")")/$(basename "$cf")"
    done
else
    echo "  [SKIP] docker compose not available in environment"
fi

echo ""
echo "=============================================================================="
echo "  ALL TESTS PASSED (${PASS_COUNT} checks)!"
echo "=============================================================================="
