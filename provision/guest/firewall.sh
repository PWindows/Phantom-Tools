#!/usr/bin/env bash
set -euo pipefail
read -r gateway guest nic < /etc/phantom-tools/network
# This dedicated VM uses an independent nftables base chain before Docker's
# forward hooks and after destination NAT. Docker restarts leave it in place.
modprobe br_netfilter
sysctl -q -w net.bridge.bridge-nf-call-iptables=1
rules=$(mktemp)
trap 'rm -f "$rules"' EXIT
if nft list table inet phantom >/dev/null 2>&1; then echo 'delete table inet phantom' >> "$rules"; fi
cat >> "$rules" <<EOF
table inet phantom {
    set private4 {
        type ipv4_addr
        flags interval
        elements = { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 198.18.0.0/15, 224.0.0.0/4, 240.0.0.0/4 }
    }
    chain input {
        type filter hook input priority -5; policy drop;
        iifname "lo" accept
        ct state invalid drop
        ct state established,related accept
        iifname "$nic" ip saddr $gateway ip daddr $guest tcp dport { 22, 2022, 8080, 25565, 25566 } accept
        iifname "$nic" ip saddr $gateway ip daddr $guest udp dport { 25565, 25566 } accept
    }
    chain forward {
        type filter hook forward priority -5; policy drop;
        meta nfproto ipv6 drop
        ct state invalid drop
        ct state established,related accept
        iifname "$nic" ip saddr $gateway ct original ip daddr $guest ct status dnat tcp dport { 25565, 25566 } accept
        iifname "$nic" ip saddr $gateway ct original ip daddr $guest ct status dnat udp dport { 25565, 25566 } accept
        ip daddr @private4 drop
        oifname "$nic" tcp dport { 53, 443 } accept
        oifname "$nic" udp dport 53 accept
    }
}
EOF
nft -c -f "$rules"
nft -f "$rules"
