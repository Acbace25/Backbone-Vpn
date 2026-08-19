# backbone-vpn
Connect a VPS to your homelab over WireGuard without opening home router ports.

# THIS PROJECT IS CURRENTLY UNDER DEVELOPMENT / NOT FINISHED

Backbone VPN is a lightweight self-hosted tool designed to connect your homelab to your VPS using wireguard. It also allows you to mask your public IP address and securely port-forward without ever opening a single port on your home router.

This was something I built for myself when I began building my homelab as I didn't like the port-forwarding and exposed IP address.

Features:
* **No Router Port-Forwarding:** No need to open ports on your home network.
* **IP Masking By Design:** The public internet only sees your Cloud VPS. 
* **Strict Split-Tunneling:** Only ingress traffic runs over the VPN. Your homelab's standard outbound traffic (downloads, system updates) routes through your normal network.
* **Layer-4 Stream Proxying:** Uses Nginx stream blocks on the VPS for ultra-low latency TCP/UDP forwarding.

Simple architecture diagram:

```text
[Public Internet] --> (Ports 80, 443, 51820) --> [VPS] --> [Backbone-Vps Container]
                                                                      |
                                                         ({Nginx Proxy & Wireguard VPN})
                                                                      |
                                                            (WireGuard UDP Tunnel)
                                                                      |
                                                                  [Homelab] --> [Reverse Proxy / Apps]
