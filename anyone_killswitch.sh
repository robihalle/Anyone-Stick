#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "$0")/anyone_routing.sh"

case "${1:-status}" in
    status)
        nft list table inet anyone_stick >/dev/null
        if nft list chain inet anyone_stick kill_active >/dev/null 2>&1; then
            echo ON
        else
            echo OFF
        fi
        ;;
    on|enable)
        lock_routing
        initialize_state
        write_state "$KILL" on
        apply_routing "$(effective_mode)" on
        echo ON
        ;;
    off|disable)
        lock_routing
        initialize_state
        mode=$(effective_mode)
        apply_routing "$mode" off
        rm -f -- "$KILL"
        unlock_routing
        if [[ "$mode" == blocked ]]; then
            systemctl restart --no-block anyone-stick-privacy-restore.service
        fi
        echo OFF
        ;;
    *) echo 'Usage: anyone_killswitch.sh {on|off|status}' >&2; exit 2 ;;
esac
