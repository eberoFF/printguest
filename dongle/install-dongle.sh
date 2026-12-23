#!/usr/bin/env bash
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "root requis"; exit 1; }
apt-get update
apt-get install -y cups cups-client cups-filters printer-driver-brlaser nodejs nftables unattended-upgrades
lpadmin -p HL2400 -E -v "usb://Brother/HL-L2400DWE" -m brlaser
lpadmin -d HL2400
lpoptions -d HL2400 -o media=A4 -o Duplex=DuplexNoTumble
install -d /opt/printagent /var/lib/printagent
cp agent.js /opt/printagent/
printf 'API_URL=%s\nDONGLE_KEY=%s\n' "$API_URL" "$DONGLE_KEY" > /etc/printagent.env
chmod 600 /etc/printagent.env
cp units/printagent.service /etc/systemd/system/
systemctl daemon-reload && systemctl enable --now printagent
cp units/nightly-reboot.service units/nightly-reboot.timer /etc/systemd/system/
systemctl enable --now nightly-reboot.timer
echo "terminé — systemctl status printagent"
