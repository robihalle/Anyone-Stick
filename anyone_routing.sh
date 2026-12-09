#!/usr/bin/env bash
# Shared by the root-owned routing entry points. Only this table belongs to the stick.
set -euo pipefail

STATE_DIR=/var/lib/anyone-stick
RUN_DIR=/run/anyone-stick
DESIRED="$STATE_DIR/desired_mode"
KILL="$STATE_DIR/killswitch_active"
VERIFIED="$RUN_DIR/privacy_verified"
PENDING="$RUN_DIR/privacy_request"
PI_IP=192.168.7.1

write_state() {
    local temp
    temp=$(mktemp "$1.XXXXXX")
    printf '%s\n' "$2" > "$temp"
    chmod 644 "$temp"
    mv -f -- "$temp" "$1"
}

lock_routing() {
    install -d -m 755 "$STATE_DIR" "$RUN_DIR"
    exec 9>"$RUN_DIR/routing.lock"
    flock -x 9
}

unlock_routing() {
    flock -u 9
    exec 9>&-
}

desired_mode() {
    # Invalid persistent state must never grant direct internet.
    if [[ -f "$DESIRED" ]] && [[ "$(<"$DESIRED")" == normal ]]; then
        echo normal
    else
        echo privacy
    fi
}

effective_mode() {
    if [[ "$(desired_mode)" == normal ]]; then echo normal
    elif [[ -f "$VERIFIED" ]]; then echo privacy
    else echo blocked
    fi
}

kill_state() {
    if [[ -e "$KILL" ]]; then echo on; else echo off; fi
}

initialize_state() {
    if [[ ! -e "$DESIRED" ]]; then
        local first=normal
        if [[ -e "$STATE_DIR/privacy_verified" ]] ||
           iptables -t nat -C PREROUTING -i usb0 -p tcp -j DNAT --to-destination 127.0.0.1:9040 2>/dev/null ||
           iptables -t nat -C PREROUTING -i usb0 -p tcp --syn -j REDIRECT --to-ports 9040 2>/dev/null; then
            first=privacy
        fi
        if iptables -C OUTPUT -j ANYONE_KS 2>/dev/null; then
            write_state "$KILL" on
        fi
        write_state "$DESIRED" "$first"
    fi
    rm -f -- "$STATE_DIR/privacy_verified"
}

routing_rules() {
    local mode=$1 kill=$2
    cat <<EOF
add table inet anyone_stick
delete table inet anyone_stick
table inet anyone_stick {
    chain input {
        type filter hook input priority -10; policy accept;
        iifname != "lo" iifname != "usb0" ip daddr $PI_IP drop
        iifname != "lo" iifname != "usb0" ip daddr 127.0.0.0/8 drop
        iifname "usb0" meta nfproto ipv4 udp sport 68 udp dport 67 accept
        iifname "usb0" ip daddr $PI_IP udp dport 53 accept
        iifname "usb0" ip daddr $PI_IP tcp dport { 22, 53, 80 } accept
EOF
    if [[ "$mode" == privacy && "$kill" == off ]]; then
        echo '        iifname "usb0" ip daddr 127.0.0.1 tcp dport 9040 ct status dnat accept'
    fi
    cat <<'EOF'
        iifname "usb0" drop
    }
    chain forward {
        type filter hook forward priority -10; policy accept;
EOF
    if [[ "$mode" == normal && "$kill" == off ]]; then
        cat <<'EOF'
        iifname "usb0" oifname "wlan0" meta nfproto ipv4 accept
        iifname "wlan0" oifname "usb0" meta nfproto ipv4 ct state established,related accept
EOF
    fi
    cat <<'EOF'
        iifname "usb0" drop
        oifname "usb0" drop
    }
    chain output {
        type filter hook output priority filter; policy accept;
EOF
    if [[ "$mode" != normal || "$kill" == on ]]; then
        # DNS sockets can keep old NAT associations after switching modes.
        # Also refuse upstream TCP/53 when the configured DNSPort supports UDP only.
        echo '        oifname != "lo" meta l4proto { tcp, udp } th dport 53 reject'
    fi
    if [[ "$kill" == on ]]; then
        cat <<'EOF'
        jump kill_active
    }
    chain kill_active {
        oifname "lo" accept
        oifname "usb0" ip saddr 192.168.7.1 udp sport { 53, 67 } accept
        oifname "usb0" ip saddr 192.168.7.1 tcp sport { 22, 53, 80 } accept
        udp sport 68 udp dport 67 accept
        drop
EOF
    fi
    cat <<'EOF'
    }
    chain prerouting {
        type nat hook prerouting priority -105; policy accept;
EOF
    if [[ "$mode" == privacy && "$kill" == off ]]; then
        cat <<EOF
        iifname "usb0" meta nfproto ipv4 udp dport 53 dnat ip to $PI_IP:53
        iifname "usb0" ip daddr != $PI_IP meta l4proto tcp dnat ip to 127.0.0.1:9040
EOF
    fi
    cat <<'EOF'
    }
    chain dns_output {
        type nat hook output priority -105; policy accept;
EOF
    if [[ "$mode" == privacy && "$kill" == off ]]; then
        echo '        meta nfproto ipv4 udp dport 53 dnat ip to 127.0.0.1:9053'
    fi
    cat <<'EOF'
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
EOF
    if [[ "$mode" == normal && "$kill" == off ]]; then
        echo '        iifname "usb0" oifname "wlan0" ip saddr 192.168.7.0/24 masquerade'
    fi
    echo '    }'
    echo '}'
}

apply_routing() {
    if ! routing_rules "$1" "$2" | nft -f -; then
        # The previous mode could still be direct. Disable the USB data path if
        # the kernel cannot install the new guard, and report a failed transition.
        ip link set dev usb0 down || true
        rm -f -- "$VERIFIED"
        echo "Failed to install routing rules; USB networking stopped." >&2
        return 1
    fi
}

delete_legacy_rule() {
    local command=$1 table=$2 chain=$3
    shift 3
    while "$command" -w -t "$table" -C "$chain" "$@" 2>/dev/null; do
        "$command" -w -t "$table" -D "$chain" "$@"
    done
}

migrate_legacy_rules() {
    local old_privacy=false old_main=false cmd
    # Match the actual shipped rules. Never flush a system table or replace a
    # global policy. The nft guard is already in place while these hooks move.
    if iptables -t nat -C PREROUTING -i usb0 -p tcp -j DNAT --to-destination 127.0.0.1:9040 2>/dev/null; then
        old_privacy=true
    fi
    if iptables -t nat -C PREROUTING -i usb0 -p tcp --syn -j REDIRECT --to-ports 9040 2>/dev/null; then
        old_main=true
    fi
    if "$old_privacy"; then
        delete_legacy_rule iptables nat PREROUTING -i usb0 -p udp --dport 53 -j DNAT --to-destination 127.0.0.1:9053
        delete_legacy_rule iptables filter INPUT -i usb0 -p udp -j DROP
        delete_legacy_rule ip6tables filter INPUT -i usb0 -j DROP
        delete_legacy_rule ip6tables filter FORWARD -i usb0 -j DROP
        delete_legacy_rule ip6tables filter OUTPUT -o usb0 -j DROP
        # The old image used FORWARD policy DROP. Preserve it for all unrelated
        # paths. The nft rules above decide whether the two stick paths may pass.
        if iptables -S FORWARD | grep -Fx -- '-P FORWARD DROP' >/dev/null; then
            iptables -w -C FORWARD -i usb0 -o wlan0 -j ACCEPT 2>/dev/null ||
                iptables -w -A FORWARD -i usb0 -o wlan0 -j ACCEPT
            iptables -w -C FORWARD -i wlan0 -o usb0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null ||
                iptables -w -A FORWARD -i wlan0 -o usb0 -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
        fi
        delete_legacy_rule iptables nat PREROUTING -i usb0 -p tcp -j DNAT --to-destination 127.0.0.1:9040
    fi
    if "$old_main"; then
        delete_legacy_rule iptables nat PREROUTING -i usb0 -p udp --dport 53 -j REDIRECT --to-ports 9053
        delete_legacy_rule iptables nat PREROUTING -i usb0 -p tcp --dport 53 -j REDIRECT --to-ports 9053
        delete_legacy_rule iptables nat PREROUTING -i usb0 -p tcp --syn -j REDIRECT --to-ports 9040
    fi
    if "$old_main" || "$old_privacy"; then
        delete_legacy_rule iptables nat PREROUTING -i usb0 -d "$PI_IP" -j RETURN
        if "$old_main"; then
            delete_legacy_rule iptables nat PREROUTING -i usb0 -p tcp --dport 80 -j RETURN
        fi
    fi
    for cmd in iptables ip6tables; do
        delete_legacy_rule "$cmd" filter OUTPUT -j ANYONE_KS
        delete_legacy_rule "$cmd" filter FORWARD -j ANYONE_KS
    done
}
