#!/usr/bin/env bash
set -euo pipefail
source "$(dirname -- "$0")/anyone_routing.sh"

lock_routing
initialize_state
# Only this explicit action may opt the device into direct routing.
apply_routing normal "$(kill_state)"
write_state "$DESIRED" normal
rm -f -- "$PENDING" "$VERIFIED"
echo "Normal mode active."
