#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "$0")/anyone_routing.sh"

case "${1:-}" in
    ""|--restore) ;;
    *) echo "Usage: mode_privacy.sh [--restore]" >&2; exit 2 ;;
esac
lock_routing
initialize_state
if [[ "${1:-}" == --restore && "$(desired_mode)" != privacy ]]; then
    exit 0
fi
apply_routing blocked "$(kill_state)"
rm -f -- "$VERIFIED"
write_state "$DESIRED" privacy
if [[ -e "$KILL" ]]; then
    rm -f -- "$PENDING"
    echo "Privacy selected. The manual kill switch is active."
    exit 0
fi
request_id=$(cat /proc/sys/kernel/random/uuid)
write_state "$PENDING" "$request_id"
unlock_routing

still_requested() {
    [[ -e "$PENDING" ]] && [[ "$(cat -- "$PENDING" 2>/dev/null)" == "$request_id" ]]
}

tunnel_ready() {
    ss -H -ltn 'sport = :9040' | grep -F '127.0.0.1:9040' >/dev/null &&
    ss -H -lun 'sport = :9053' | grep -F '127.0.0.1:9053' >/dev/null &&
    curl --noproxy '*' -fsS --max-time 2 http://127.0.0.1:8787/health |
        jq -e '.ok == true and .ready == true and .bootstrapping != true' >/dev/null &&
    curl --noproxy '*' -fsS --max-time 2 http://127.0.0.1:8787/circuit |
        jq -e '.ok == true and (.hops | type == "array" and length >= 2)' >/dev/null &&
    curl --noproxy '' --proxy socks5h://127.0.0.1:9050 -fsS --max-time 8 \
        https://check.en.anyone.tech/api/ip |
        jq -e '.IsAnon == true and (.IP | type == "string" and length > 0)' >/dev/null
}

deadline=$((SECONDS + 120))
while (( SECONDS < deadline )); do
    still_requested || exit 0
    [[ ! -e "$KILL" ]] || exit 0
    if tunnel_ready; then
        lock_routing
        if still_requested && [[ "$(desired_mode)" == privacy ]]; then
            apply_routing privacy "$(kill_state)"
            write_state "$VERIFIED" "$request_id"
            rm -f -- "$PENDING"
            echo "Privacy routing active."
        fi
        exit 0
    fi
    sleep 2
done

# Keep the USB guard and the persistent privacy request in force on any failure.
echo "Privacy tunnel unavailable. Direct forwarding remains blocked." >&2
exit 1
