```bash
#!/bin/bash

# Backbone VPN Setup Script by Acbace25
echo "=========================================="
echo "      Backbone VPN Initializer            "
echo "=========================================="

echo "Select an option:"
echo "  1) Install & Generate Keys"
echo "  2) Reset & Clean Configurations"
read -p "Input (1 or 2): " choice

if [ "$choice" == "2" ]; then
    echo "[!] Cleaning up generated files..."
    rm -f .env
    rm -f vps/wireguard/wg0.conf
    rm -f homelab/wireguard/wg0.conf
    echo "[✓] Reset complete."
    exit 0
fi

if [ "$choice" == "1" ]; then
    echo "[*] Generating WireGuard Keys via Docker..."
    
    # Generate keys using an ephemeral container (no host dependencies required)
    VPS_PRIV=$(docker run --rm ghcr.io/linuxserver/wireguard wg genkey)
    VPS_PUB=$(echo "$VPS_PRIV" | docker run --rm -i ghcr.io/linuxserver/wireguard wg pubkey)
    
    HL_PRIV=$(docker run --rm ghcr.io/linuxserver/wireguard wg genkey)
    HL_PUB=$(echo "$HL_PRIV" | docker run --rm -i ghcr.io/linuxserver/wireguard wg pubkey)

    echo ""
    echo "--- YOUR GENERATED KEYS ---"
    echo "VPS Private Key: $VPS_PRIV"
    echo "VPS Public Key:  $VPS_PUB"
    echo "Homelab Private: $HL_PRIV"
    echo "Homelab Public:  $HL_PUB"
    echo "---------------------------"

    read -p "Enter your VPS Public IP: " VPS_IP
    
    # Generate .env file
    cat <<EOF > .env
VPS_PUBLIC_IP=$VPS_IP
VPS_WG_PORT=51700
TUNNEL_SUBNET=10.13.13.0/24
VPS_TUNNEL_IP=10.13.13.1
HOMELAB_TUNNEL_IP=10.13.13.2
EOF

    echo "[*] Generating VPS wg0.conf..."
    cat <<EOF > vps/wireguard/wg0.conf
[Interface]
Address = 10.13.13.1/24
ListenPort = 51700
PrivateKey = $VPS_PRIV
PostUp = iptables -A FORWARD -i wg0 -j ACCEPT; iptables -t nat -A POSTROUTING -o eth0 -j MASQUERADE
PostDown = iptables -D FORWARD -i wg0 -j ACCEPT; iptables -t nat -D POSTROUTING -o eth0 -j MASQUERADE

[Peer]
PublicKey = $HL_PUB
AllowedIPs = 10.13.13.2/32
EOF

    echo "[*] Generating Homelab wg0.conf..."
    cat <<EOF > homelab/wireguard/wg0.conf
[Interface]
Address = 10.13.13.2/24
PrivateKey = $HL_PRIV

[Peer]
PublicKey = $VPS_PUB
Endpoint = $VPS_IP:51700
AllowedIPs = 10.13.13.0/24
PersistentKeepalive = 25
EOF

    echo "[✓] Installation complete! Files generated in /vps and /homelab directories."
    exit 0
fi