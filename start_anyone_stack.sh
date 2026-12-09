#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "$0")/anyone_routing.sh"

lock_routing
initialize_state
apply_routing blocked "$(kill_state)"
rm -f -- "$VERIFIED" "$PENDING"
migrate_legacy_rules

# usb-gadget.service provides the interface. Do not expose it to clients
# until its forwarding guard is in place, also when rerunning this unit.
sysctl -qw net.ipv4.ip_forward=1
sysctl -qw net.ipv4.conf.all.route_localnet=0
sysctl -qw net.ipv4.conf.usb0.route_localnet=1
ip address replace "$PI_IP/24" dev usb0
ip link set dev usb0 up

if [[ "$(desired_mode)" == normal ]]; then
    apply_routing normal "$(kill_state)"
fi
# systemd starts DHCP, the USB-only portal and the privacy restore independently.
