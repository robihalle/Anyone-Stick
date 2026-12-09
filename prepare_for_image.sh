#!/bin/bash
# Run from the local console of the image-building Pi.
set -euo pipefail
export LC_ALL=C

# UUIDs are unambiguous even for duplicate profile names or embedded whitespace.
list_profiles() { nmcli --terse --fields UUID connection show; }
keep_profile() {
    local uuid="$1" kind name
    kind=$(nmcli -g connection.type connection show uuid "$uuid") || return 2
    name=$(nmcli -g connection.id connection show uuid "$uuid") || return 2
    [[ "$kind" == loopback || ( "$kind" == 802-3-ethernet && "$name" == Stick-Gateway ) ]]
}

clear_network_profiles() {
    local profiles uuid rc
    profiles=$(list_profiles)
    while IFS= read -r uuid; do
        [[ -n "$uuid" ]] || continue
        if keep_profile "$uuid"; then continue; else rc=$?; fi
        (( rc == 1 )) || return "$rc"
        nmcli connection delete uuid "$uuid"
    done <<< "$profiles"

    profiles=$(list_profiles)
    while IFS= read -r uuid; do
        [[ -n "$uuid" ]] || continue
        keep_profile "$uuid" || { echo "Unexpected saved network profile; image preparation stopped." >&2; return 1; }
    done <<< "$profiles"
}

main() {
    if (( EUID != 0 )); then
        echo "Run this script as root on the image-building Pi." >&2
        exit 1
    fi
    clear_network_profiles
    systemctl stop anyone-stick-portal.socket anyone-stick-portal.service \
        anyone-stick-privacy-restore.service anyone-stick-circuit-manager.service \
        anyone-stick.service anon@default.service
    hostnamectl set-hostname anyone-stick
    rm -f -- /etc/anyone-stick/portal-password \
        /var/backups/anyone-stick/upgrade.*/files/etc/anyone-stick/portal-password
    rm -f -- /root/.bash_history /home/*/.bash_history
    rm -f -- /var/log/*.log /root/.anon/cached-* /var/lib/anon/cached-*
    journalctl --rotate
    journalctl --vacuum-time=1s
    apt-get clean
    sync
    systemctl poweroff
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
