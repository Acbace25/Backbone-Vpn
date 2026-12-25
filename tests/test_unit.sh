#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Backbone VPN Unit & Edge-Case Test Suite
# License: GNU GPLv3
# Exercises validators (lib/common.sh), ports.conf parsing edge cases, and
# generator edge cases (CRLF, quoted comments, empty ports, WAN auto, PROXY_PROTO
# matrix, full peer teardown) in an isolated temp workspace.
# ==============================================================================

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# shellcheck source=../lib/common.sh
source "${REPO_DIR}/lib/common.sh"

PASS_COUNT=0
pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    echo "  [PASS] $1"
}

fail() {
    echo "  [FAIL] $1" >&2
    exit 1
}

assert_ok() {
    local desc="$1"; shift
    "$@" || fail "$desc (expected success)"
    pass "$desc"
}

assert_fail() {
    local desc="$1"; shift
    if "$@"; then
        fail "$desc (expected failure)"
    fi
    pass "$desc"
}

echo "=== [1/4] Validator unit tests (lib/common.sh) ==="
assert_ok   "valid IPv4 203.0.113.1"       is_valid_ipv4 "203.0.113.1"
assert_ok   "valid IPv4 0.0.0.0"           is_valid_ipv4 "0.0.0.0"
assert_fail "reject leading-zero IPv4"     is_valid_ipv4 "01.2.3.4"
assert_fail "reject octet > 255"           is_valid_ipv4 "256.0.0.1"
assert_fail "reject 3-octet IPv4"          is_valid_ipv4 "192.168.1"

assert_ok   "valid CIDR 192.168.1.0/24"    is_valid_cidr "192.168.1.0/24"
assert_ok   "valid CIDR 10.13.13.2/32"     is_valid_cidr "10.13.13.2/32"
assert_fail "reject CIDR /7"               is_valid_cidr "10.0.0.0/7"
assert_fail "reject CIDR /33"              is_valid_cidr "10.0.0.1/33"
assert_fail "reject CIDR without mask"     is_valid_cidr "192.168.1.0"

assert_ok   "valid FQDN vpn.example.com"   is_valid_fqdn "vpn.example.com"
assert_fail "reject single-label FQDN"     is_valid_fqdn "localhost"
assert_fail "reject FQDN with spaces"      is_valid_fqdn "bad host.com"

assert_ok   "valid port 1"                 is_valid_port "1"
assert_ok   "valid port 65535"             is_valid_port "65535"
assert_fail "reject port 0"                is_valid_port "0"
assert_fail "reject port 65536"            is_valid_port "65536"
assert_fail "reject leading-zero port 080" is_valid_port "080"
assert_fail "reject non-numeric port"      is_valid_port "http"

assert_ok   "valid MTU 1280"               is_valid_mtu "1280"
assert_ok   "valid MTU 1420"               is_valid_mtu "1420"
assert_ok   "valid MTU 1500"               is_valid_mtu "1500"
assert_fail "reject MTU 1279"              is_valid_mtu "1279"
assert_fail "reject MTU 1501"              is_valid_mtu "1501"

assert_ok   "valid iface auto"             is_valid_iface "auto"
assert_ok   "valid iface enp0s6"           is_valid_iface "enp0s6"
assert_fail "reject iface with semicolon"  is_valid_iface "eth0;id"

assert_ok   "valid peer name my-phone_1"   is_valid_peer_name "my-phone_1"
assert_fail "reject peer starting with -"  is_valid_peer_name "-bad"
assert_fail "reject peer with space"       is_valid_peer_name "my phone"
assert_fail "reject 33-char peer name"     is_valid_peer_name "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"

echo ""
echo "=== [2/4] ports.conf parser edge cases (CRLF, quotes, empty, bad fields, both+dup) ==="
mkdir -p "${TMP_DIR}/edge"
cp -a "${REPO_DIR}/setup.sh" "${REPO_DIR}/lib" "${REPO_DIR}/.env.example" "${REPO_DIR}/ports.conf.example" \
      "${REPO_DIR}/vps" "${REPO_DIR}/homelab" "${REPO_DIR}/scripts" "${TMP_DIR}/edge/"

pushd "${TMP_DIR}/edge" >/dev/null
cat <<'EOF' > .env
FORWARDING_ENGINE=kernel
VPS_PUBLIC_IP=203.0.113.55
VPS_WAN_IF=auto
VPS_WG_PORT=51700
TUNNEL_SUBNET=10.13.13.0/24
VPS_TUNNEL_IP=10.13.13.1
HOMELAB_TUNNEL_IP=10.13.13.2
WG_MTU=1420
MASQUERADE_FALLBACK=false
HOMELAB_LAN_SUBNET=192.168.1.0/24
EOF
NONINTERACTIVE=1 bash ./setup.sh init >/dev/null

# 2a. CRLF line endings + quoted comments in ports.conf
printf '80 tcp nginx-proxy-manager 80 auto # "Quoted" HTTP\r\n443 tcp nginx-proxy-manager 443 auto # HTTPS\r\n' > ports.conf
bash ./setup.sh sync >/dev/null
bash -n vps/apply-firewall.sh || fail "CRLF + quoted comment broke vps/apply-firewall.sh syntax"
fw_quoted="$(bash vps/apply-firewall.sh --dry-run)"
grep -q 'comment Backbone: Quoted HTTP' <<< "$fw_quoted" || fail "quotes were not sanitized in UFW comment"
pass "CRLF line endings and quoted comments handled cleanly"

# 2b. Empty / comment-only ports.conf works in BOTH kernel and stream modes
printf '# comment only\n\n' > ports.conf
bash ./setup.sh sync >/dev/null
bash -n vps/wireguard/wg-hooks.sh || fail "empty ports.conf broke kernel wg-hooks.sh"
sed -i 's/^FORWARDING_ENGINE=kernel/FORWARDING_ENGINE=stream/' .env
bash ./setup.sh sync >/dev/null
grep -q '^services: {}$' vps/docker-compose.override.yml || fail "empty ports.conf did not emit services: {}"
sed -i 's/^FORWARDING_ENGINE=stream/FORWARDING_ENGINE=kernel/' .env
pass "empty comment-only ports.conf handled in both engines"

# 2c. Reject invalid ports, protos, proxy_proto, missing columns, and 'both' collision
for bad_case in \
    "70000 tcp app 80 off" \
    "80 icmp app 80 off" \
    "80 tcp app 80 yes" \
    "80 tcp app" \
    $'2456 both valheim 2456 off\n2456 tcp valheim 2456 off'
do
    printf '%s\n' "$bad_case" > ports.conf
    if bash ./setup.sh sync >/dev/null 2>&1; then
        fail "invalid ports.conf case was not rejected: $bad_case"
    fi
done
pass "all malformed ports.conf & 'both'+duplicate collision cases rejected"

echo ""
echo "=== [3/4] Generator edge cases (VPS_WAN_IF=auto, full peer teardown, DOCKER-USER structure) ==="
printf '80 tcp nginx-proxy-manager 80 auto # HTTP\n443 tcp nginx-proxy-manager 443 auto # HTTPS\n' > ports.conf
bash ./setup.sh sync >/dev/null

# Verify VPS_WAN_IF=auto uses dynamic route detection rather than literal '-i auto'
if grep -q -- "-i auto" vps/wireguard/wg-hooks.sh; then
    fail "VPS_WAN_IF=auto wrote literal '-i auto' into wg-hooks.sh"
fi
grep -q 'detect_wan_if' vps/wireguard/wg-hooks.sh || fail "wg-hooks.sh missing detect_wan_if"
pass "VPS_WAN_IF=auto uses runtime default-route detection"

# Add a peer then remove ALL peers -> verify admin blocks disappear cleanly from wg0.conf & firewalls
bash ./setup.sh peer add tablet >/dev/null
grep -q "# BEGIN BACKBONE-ADMIN-PEERS" vps/wireguard/wg_confs/wg0.conf || fail "admin peer block missing after add"
vps_fw_with_peer="$(bash vps/apply-firewall.sh --dry-run)"
grep -q "route allow in on wg0 out on wg0" <<< "$vps_fw_with_peer" || fail "VPS wg0->wg0 route missing with peer"

bash ./setup.sh peer remove tablet >/dev/null
if grep -q "# BEGIN BACKBONE-ADMIN-PEERS" vps/wireguard/wg_confs/wg0.conf; then
    fail "empty admin peer block remained in vps wg0.conf after removing last peer"
fi
hl_fw_no_peer="$(bash homelab/apply-firewall.sh --dry-run)"
if grep -q "10.13.13.10/32" <<< "$hl_fw_no_peer"; then
    fail "removed peer IP still present in homelab DOCKER-USER"
fi
grep -q '^\*filter$' <<< "$hl_fw_no_peer" || fail "homelab DOCKER-USER block missing *filter"
grep -q '^COMMIT$' <<< "$hl_fw_no_peer" || fail "homelab DOCKER-USER block missing COMMIT"
pass "all-peers-removed teardown & DOCKER-USER structure verified"

echo ""
echo "=== [4/4] Stream mode PROXY_PROTO matrix (on / auto / off / UDP) ==="
sed -i 's/^FORWARDING_ENGINE=kernel/FORWARDING_ENGINE=stream/' .env
sed -i 's/^ENABLE_PROXY_PROTOCOL=.*/ENABLE_PROXY_PROTOCOL=false/' .env
cat <<'EOF' > ports.conf
80    tcp  npm     80    on   # Forced PROXY protocol ON
443   tcp  npm     443   auto # Follows global false -> OFF
8080  tcp  app     8080  off  # Explicit OFF
51820 udp  wg-easy 51820 on   # UDP must NEVER emit proxy_protocol on
EOF
bash ./setup.sh sync >/dev/null

pp_count="$(grep -c "proxy_protocol on;" vps/nginx/streams.conf)"
[[ "$pp_count" -eq 1 ]] || fail "expected exactly 1 'proxy_protocol on;' (for port 80 tcp only), got $pp_count"
pass "stream PROXY_PROTO matrix (on=1, auto+false=0, off=0, udp+on=0) verified"
popd >/dev/null

echo ""
echo "=============================================================================="
echo "  ALL UNIT & EDGE-CASE TESTS PASSED (${PASS_COUNT} checks)!"
echo "=============================================================================="
