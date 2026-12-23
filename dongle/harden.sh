#!/usr/bin/env bash
set -euo pipefail
GUEST_IF="${1:?usage: harden.sh <interface-invitee>}"
cat > /etc/nftables.conf <<NFT
table inet filter {
  chain input {
    type filter hook input priority 0; policy drop;
    ct state established,related accept
    iif lo accept
    iifname "$GUEST_IF" tcp dport { 80, 443 } accept
    iifname "$GUEST_IF" tcp dport { 631, 9100, 5353 } drop
    tcp dport 22 accept
    udp dport 53 accept
    ip protocol icmp accept
  }
  chain forward { type filter hook forward priority 0; policy accept; }
  chain output { type filter hook output priority 0; policy accept; }
}
NFT
systemctl enable --now nftables && nft -f /etc/nftables.conf
sed -i 's/^Listen .*/Listen localhost:631/' /etc/cups/cupsd.conf
for l in 'Browsing Off' 'BrowseLocalProtocols none' 'PreserveJobFiles No'; do
  grep -qxF "$l" /etc/cups/cupsd.conf || echo "$l" >> /etc/cups/cupsd.conf
done
systemctl restart cups
echo "durci — nft list ruleset"
