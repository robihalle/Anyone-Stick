#!/bin/bash
# Raspberry Pi OS Lite 64-bit (Bookworm), Pi Zero 2 W.
set -euo pipefail
export LC_ALL=C DEBIAN_FRONTEND=noninteractive
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022

die() { printf 'Installation failed: %s\n' "$*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die 'Run sudo bash installer.sh.'
source /etc/os-release
[[ $(dpkg --print-architecture) == arm64 && ${VERSION_CODENAME:-} == bookworm ]] ||
    die 'This release requires Raspberry Pi OS Lite 64-bit Bookworm (ARM64).'

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
prefix=/opt/anyone-stick
units=(usb-gadget.service anyone-stick.service anyone-stick-circuit-manager.service
       anyone-stick-privacy-restore.service anyone-stick-portal.socket anyone-stick-portal.service)
scripts=(usb_gadget_setup.sh start_anyone_stack.sh mode_normal.sh mode_privacy.sh
         anyone_routing.sh anyone_killswitch.sh)
for file in "${units[@]}" "${scripts[@]}" app.py anonrc boot-config.awk logo.png server.mjs package.json package-lock.json \
        anyone-stick.sudoers anyone-portal-helper anyone-portal-credentials; do
    [[ -s "$repo/$file" ]] || die "Missing $file. Run the installer from a complete checkout."
done
boot=/boot/firmware
[[ -f $boot/config.txt ]] || boot=/boot
[[ -f $boot/config.txt && -f $boot/cmdline.txt ]] || die 'Raspberry Pi boot files missing.'
exec 9>/run/anyone-stick-install.lock
flock -n 9 || die 'Another installation is running.'
work=$(mktemp -d)
release=''
published=false
transaction=false
recovery=''
cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    if "$transaction"; then
        printf 'Restoring the previous stick configuration after an interrupted upgrade.\n' >&2
        rollback || printf 'Some services could not be restored. Recovery files: %s\n' "$recovery" >&2
    fi
    rm -rf -- "$work"
    if [[ -n $release && $published == false ]]; then rm -rf -- "$release"; fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
backup=/var/backups/anyone-stick
install -d -m 0700 "$backup"
save_original() {
    local src=$1 saved="$backup/${1#/}"
    if [[ -e $src || -L $src ]] && [[ ! -e $saved && ! -L $saved ]]; then
        install -d -m 0700 "$(dirname "$saved")"
        cp -a -- "$src" "$saved"
    fi
}

printf 'Installing system dependencies…\n'
apt-get update
apt-get install -y --no-install-recommends ca-certificates curl gnupg sudo \
    python3 python3-dbus python3-flask python3-requests gunicorn network-manager dnsmasq \
    nftables iptables iproute2 util-linux jq
visudo -cf "$repo/anyone-stick.sudoers"

# Reject both an unexpected signing key and any additional primary key.
install_key() {
    local url=$1 fingerprint=$2 target=$3 actual
    curl -fsSL --retry 3 "$url" -o "$work/key"
    actual=$(gpg --batch --show-keys --with-colons "$work/key" |
        awk -F: '$1=="pub" {want=1} want && $1=="fpr" {print $10; want=0}')
    [[ $actual == "$fingerprint" ]] || die "Unexpected signing key from $url."
    gpg --batch --yes --dearmor -o "$work/key.gpg" "$work/key"
    install -o root -g root -m 0644 "$work/key.gpg" "$target"
}
install -d -m 0755 /etc/apt/keyrings
install_key https://deb.en.anyone.tech/anon.asc DC73B31AA1F797B180A87CBC7571AA42A0CBEFE9 /etc/apt/keyrings/anyone-stick-anon.gpg
install_key https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key 6F71F525282841EEDAF851B42F59B5F99B1BE0B4 /etc/apt/keyrings/anyone-stick-node.gpg
anyone_list=/etc/apt/sources.list.d/anon.list
save_original "$anyone_list"
echo 'deb [arch=arm64 signed-by=/etc/apt/keyrings/anyone-stick-anon.gpg] https://deb.en.anyone.tech anon-live-bookworm main' > "$anyone_list"
# Previous NodeSource setup scripts used either one-line or deb822 files.
for old in /etc/apt/sources.list.d/nodesource.list /etc/apt/sources.list.d/nodesource.sources; do
    if [[ -f $old ]] && grep -q 'deb.nodesource.com/node_' "$old"; then
        save_original "$old"
        rm -- "$old"
    fi
done
echo 'deb [arch=arm64 signed-by=/etc/apt/keyrings/anyone-stick-node.gpg] https://deb.nodesource.com/node_24.x nodistro main' \
    > /etc/apt/sources.list.d/anyone-stick-node.list
apt-get -o APT::Update::Error-Mode=any update

repo_version() {
    apt-cache madison "$1" | awk -F '|' -v repo="$2" 'index($3,repo) && !found {
        gsub(/[[:space:]]/, "", $2); print $2; found=1
    }'
}
anon_version=$(repo_version anon https://deb.en.anyone.tech)
node_version=$(repo_version nodejs https://deb.nodesource.com/node_24.x)
if [[ -z $anon_version ]] || ! dpkg --compare-versions "$anon_version" ge 0.4.10.2; then
    die 'Expected anon 0.4.10.2 or newer in the signed ARM64 Bookworm repository.'
fi
[[ $node_version == 24.* ]] || die 'Node.js 24 package unavailable.'
printf 'anon anon/terms boolean true\n' | debconf-set-selections
apt-get install -y --download-only "anon=$anon_version" "nodejs=$node_version"
apt-get install -y "nodejs=$node_version"
[[ $(/usr/bin/node -p 'process.versions.node.split(".")[0]') == 24 ]] || die 'Expected /usr/bin/node 24.'

for account in anyone-build anyone-circuit anyone-portal; do
    if ! id "$account" >/dev/null 2>&1; then
        useradd --system --user-group --no-create-home --home-dir /nonexistent \
            --shell /usr/sbin/nologin "$account"
    fi
done
install -d -o root -g root -m 0755 "$prefix" "$prefix/releases"
# Build as an unprivileged user in a private, fresh directory. Existing deploys
# (including user-owned portal files from older installers) are never executed.
chmod 0711 "$work"
build="$work/build"
install -d -o anyone-build -g anyone-build -m 0700 "$build" "$build/circuit-manager"
install -m 0644 "$repo"/{server.mjs,package.json,package-lock.json} "$build/circuit-manager/"
(
    cd "$build/circuit-manager"
    as_builder=(runuser -u anyone-build -- env HOME="$build")
    "${as_builder[@]}" /usr/bin/npm ci --omit=dev --ignore-scripts --no-fund --no-audit
    "${as_builder[@]}" /usr/bin/npm run build:sdk
    "${as_builder[@]}" /usr/bin/node --input-type=module -e \
        'import {StateManager, VPNManager} from "@anyone-protocol/anyone-client"; if (!StateManager || !VPNManager) process.exit(1)'
)
/usr/bin/node --check "$build/circuit-manager/server.mjs"
release=$(mktemp -d "$prefix/releases/stick.XXXXXXXX")
install -d -m 0755 "$release/portal/static"
cp -a -- "$build/circuit-manager" "$release/"
chown -hR root:root "$release/circuit-manager"
chmod 0755 "$release" "$release/circuit-manager"
install -m 0644 "$repo/app.py" "$release/portal/app.py"
install -m 0644 "$repo/logo.png" "$release/portal/static/logo.png"
/usr/bin/python3 -m py_compile "$release/portal/app.py"

# Preserve any operator configuration and only then hand over the old daemon.
# Record exactly the managed files and services touched beyond this point. Keep
# the per-run recovery directory on failure, including when a service fails to restart.
recovery=$(mktemp -d "$backup/upgrade.XXXXXXXX")
managed=(/etc/anon/anonrc /etc/anonrc /usr/local/bin/anon "$boot/config.txt"
         /etc/modules-load.d/anyone-stick.conf /etc/NetworkManager/conf.d/90-anyone-stick-usb.conf
         /etc/dnsmasq.conf /etc/dnsmasq.d/usb0.conf /etc/systemd/system/dnsmasq.service.d/anyone-stick.conf
         /etc/sudoers.d/anyone-stick /etc/anyone-stick/portal-password "$prefix/current"
         /usr/local/libexec/anyone-portal-credentials /usr/local/libexec/anyone-portal-helper
         /var/lib/anyone-stick/desired_mode /var/lib/anyone-stick/killswitch_active
         /var/lib/anyone-stick/privacy_verified)
for file in "${units[@]}"; do managed+=("/etc/systemd/system/$file"); done
for file in "${scripts[@]}"; do managed+=("/usr/local/bin/$file"); done
for path in "${managed[@]}"; do
    if [[ -e $path || -L $path ]]; then
        [[ ! -d $path || -L $path ]] || die "Unexpected directory at $path."
        dest="$recovery/files$path"
        install -d -m 0700 "$(dirname "$dest")"
        cp -a -- "$path" "$dest"
    fi
done
services=("${units[@]}" anon.service anon@default.service dnsmasq.service)
runtime_services=()
active_before=()
declare -A enabled_before
for service in "${services[@]}"; do
    enabled_before[$service]=$(systemctl is-enabled "$service" 2>/dev/null || true)
    # The installer only changes the gadget's unit file and boot enablement.
    # Preserve the bound configfs device, including during recovery.
    if [[ $service == usb-gadget.service ]]; then continue; fi
    runtime_services+=("$service")
    if systemctl is-active --quiet "$service"; then active_before+=("$service"); fi
done

rollback() {
    local path service state failed=0
    for service in "${runtime_services[@]}"; do
        if systemctl is-active --quiet "$service"; then systemctl stop "$service" || failed=1; fi
    done
    for service in "${services[@]}"; do
        state=$(systemctl is-enabled "$service" 2>/dev/null || true)
        if [[ $state == enabled && ${enabled_before[$service]} != enabled ]]; then
            systemctl disable "$service" || failed=1
        fi
    done
    for path in "${managed[@]}"; do
        rm -f -- "$path" || { failed=1; continue; }
        if [[ -e $recovery/files$path || -L $recovery/files$path ]]; then
            cp -a -- "$recovery/files$path" "$path" || failed=1
        fi
    done
    systemctl daemon-reload || failed=1
    nmcli general reload conf || failed=1
    for service in "${services[@]}"; do
        if [[ ${enabled_before[$service]} == enabled ]]; then systemctl enable "$service" || failed=1; fi
    done
    if (( ${#active_before[@]} )); then systemctl start "${active_before[@]}" || failed=1; fi
    return "$failed"
}
transaction=true
save_original /etc/anon/anonrc
save_original /etc/anonrc
for service in anyone-stick-portal.socket anyone-stick-portal.service \
        anyone-stick-privacy-restore.service anyone-stick-circuit-manager.service anyone-stick.service anon@default.service; do
    if systemctl is-active --quiet "$service"; then systemctl stop "$service"; fi
done
# Capture the old live firewall state before a reboot loses V5's in-memory mode.
install -o root -g root -m 0644 "$repo/anyone_routing.sh" "$work/routing.sh"
(
    source "$work/routing.sh"
    lock_routing
    initialize_state
    unlock_routing
)
apt-get install -y "anon=$anon_version"
# The package post-install may have started its default instance with the old file.
systemctl stop anon@default.service
dpkg --compare-versions "$(dpkg-query -W -f='${Version}' anon)" ge 0.4.10.2 ||
    die 'The required anon package was not installed.'
[[ -x /usr/bin/anon ]] || die 'Missing /usr/bin/anon.'
if [[ -f /usr/local/bin/anon && ! /usr/local/bin/anon -ef /usr/bin/anon ]]; then
    save_original /usr/local/bin/anon
    old_anon="$backup/usr/local/bin/anon"
    if ! cmp -s /usr/local/bin/anon "$old_anon"; then
        other_anon=$(mktemp "$old_anon.XXXXXXXX")
        cp --preserve=mode,timestamps /usr/local/bin/anon "$other_anon"
    fi
    rm -- /usr/local/bin/anon
fi
install -d -m 0755 /etc/anon
install -o root -g root -m 0644 "$repo/anonrc" /etc/anon/anonrc
ln -sfn /etc/anon/anonrc /etc/anonrc
/usr/bin/anon --defaults-anonrc /usr/share/anon/anon-service-defaults-anonrc -f /etc/anon/anonrc --verify-config

# Retain the SD card's PARTUUID, its original cmdline and model-specific overlays.
# Module loading can be configured independently of the boot command line.
save_original "$boot/config.txt"
awk -f "$repo/boot-config.awk" "$boot/config.txt" > "$work/config.txt"
if ! cmp -s "$work/config.txt" "$boot/config.txt"; then
    # Rename within the boot filesystem so an interrupted copy preserves the old file.
    boot_tmp=$(mktemp "$boot/.anyone-config.XXXXXX")
    cat "$work/config.txt" > "$boot_tmp"
    mv -fT -- "$boot_tmp" "$boot/config.txt"
fi
printf 'dwc2\nlibcomposite\n' > /etc/modules-load.d/anyone-stick.conf

install -d -m 0755 /etc/NetworkManager/conf.d
cat > /etc/NetworkManager/conf.d/90-anyone-stick-usb.conf <<'NM'
[device-anyone-stick-usb]
match-device=interface-name:usb0
managed=0
NM
systemctl enable --now NetworkManager
nmcli general reload conf

# Main's V5 installer replaced the entire dnsmasq.conf; remove precisely its
# original configuration after backing it up, so DHCP ranges cannot overlap.
cat > "$work/legacy-dnsmasq" <<'LEGACY'
interface=usb0
bind-interfaces
dhcp-range=192.168.7.2,192.168.7.10,255.255.255.0,12h
address=/anyone.stick/192.168.7.1
server=8.8.8.8
LEGACY
if cmp -s /etc/dnsmasq.conf "$work/legacy-dnsmasq"; then
    save_original /etc/dnsmasq.conf
    printf '# Anyone Stick USB options are in /etc/dnsmasq.d/usb0.conf\n' > /etc/dnsmasq.conf
fi
install -d -m 0755 /etc/dnsmasq.d
save_original /etc/dnsmasq.d/usb0.conf
cat > /etc/dnsmasq.d/usb0.conf <<'DNS'
interface=usb0
except-interface=lo
bind-interfaces
dhcp-range=192.168.7.2,192.168.7.10,255.255.255.0,12h
dhcp-option=option:router,192.168.7.1
dhcp-option=option:dns-server,192.168.7.1
local=/anyone.stick/
address=/anyone.stick/192.168.7.1
DNS
# Debian's packaged systemd helper includes /etc/dnsmasq.d by default.
/usr/share/dnsmasq/systemd-helper checkconfig
install -d -m 0755 /etc/systemd/system/dnsmasq.service.d
printf '[Unit]\nRequires=anyone-stick.service\nAfter=anyone-stick.service\n' > /etc/systemd/system/dnsmasq.service.d/anyone-stick.conf

install -d -o root -g root -m 0755 /usr/local/bin /usr/local/libexec /var/lib/anyone-stick
install -d -o root -g anyone-portal -m 0750 /etc/anyone-stick
for file in "${scripts[@]}"; do install -o root -g root -m 0755 "$repo/$file" "/usr/local/bin/$file"; done
for file in anyone-portal-helper anyone-portal-credentials; do
    install -o root -g root -m 0755 "$repo/$file" "/usr/local/libexec/$file"
done
install -o root -g root -m 0440 "$repo/anyone-stick.sudoers" /etc/sudoers.d/anyone-stick
/usr/local/libexec/anyone-portal-credentials
for file in "${units[@]}"; do install -o root -g root -m 0644 "$repo/$file" "/etc/systemd/system/$file"; done

# Publish a fully built release with one rename, retaining the previous release
# for a rollback. A rerun removes older, installer-generated releases only.
previous=$(readlink -f "$prefix/current" || true)
ln -s "$release" "$prefix/.current-$$"
mv -Tf -- "$prefix/.current-$$" "$prefix/current"
published=true
systemctl daemon-reload
systemctl enable anon.service dnsmasq.service usb-gadget.service anyone-stick.service \
    anyone-stick-circuit-manager.service anyone-stick-privacy-restore.service anyone-stick-portal.socket
transaction=false
rm -rf -- "$recovery"
for old in "$prefix"/releases/stick.*; do
    [[ $old == "$release" || $old == "$previous" ]] || rm -rf -- "$old"
done
printf 'Installation complete. Reboot the Pi to apply the USB and routing changes.\n'
printf 'USB portal: http://192.168.7.1/ (admin). Read the password with sudo cat /etc/anyone-stick/portal-password\n'
