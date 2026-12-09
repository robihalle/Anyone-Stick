#!/bin/bash
set -euo pipefail

log() { echo "[usb-gadget] $*"; }

mountpoint -q /sys/kernel/config || mount -t configfs none /sys/kernel/config
modprobe libcomposite
modprobe dwc2 2>/dev/null || true

GADGET_DIR="/sys/kernel/config/usb_gadget/g1"
UDC_NAME=""

# configfs attributes cannot be removed recursively. Reuse an existing NCM
# gadget when systemd restarts, including one created by an earlier release.
if [[ -s "$GADGET_DIR/UDC" && -n "$(cat "$GADGET_DIR/UDC")" ]]; then
  if [[ -L "$GADGET_DIR/configs/c.1/ncm.usb0" ]] && ip link show usb0 >/dev/null 2>&1; then
    log "Existing USB network gadget is ready"
    exit 0
  fi
  log "USB controller already bound to another configuration at $GADGET_DIR"
  exit 1
fi

mkdir -p "$GADGET_DIR"
cd "$GADGET_DIR"

echo 0x1d6b > idVendor
echo 0x0104 > idProduct
echo 0x0100 > bcdDevice
echo 0x0200 > bcdUSB

SERIAL="ANYONE0002"
if [[ -r /proc/device-tree/serial-number ]]; then
  SERIAL="$(tr -d '\0' < /proc/device-tree/serial-number | tail -c 16)"
fi

mkdir -p strings/0x409
echo "$SERIAL" > strings/0x409/serialnumber
echo "Anyone Foundation" > strings/0x409/manufacturer
echo "Privacy Stick NCM" > strings/0x409/product

mkdir -p configs/c.1/strings/0x409
echo "NCM Network" > configs/c.1/strings/0x409/configuration
echo 0x80 > configs/c.1/bmAttributes
echo 250 > configs/c.1/MaxPower

mkdir -p functions/ncm.usb0
echo "02:11:22:33:44:55" > functions/ncm.usb0/dev_addr
echo "02:11:22:33:44:56" > functions/ncm.usb0/host_addr
if [[ ! -L configs/c.1/ncm.usb0 ]]; then
  ln -s "$GADGET_DIR/functions/ncm.usb0" configs/c.1/ncm.usb0
fi

for i in $(seq 1 30); do
  UDC_NAME="$(ls /sys/class/udc 2>/dev/null | head -n 1 || true)"
  [[ -n "$UDC_NAME" ]] && break
  sleep 1
done

[[ -n "$UDC_NAME" ]] || { log "No UDC found after 30s - dwc2/peripheral mode not ready"; exit 1; }

echo "$UDC_NAME" > UDC
udevadm settle 2>/dev/null || true

for i in $(seq 1 20); do
  ip link show usb0 >/dev/null 2>&1 && break
  sleep 0.5
done

if ip link show usb0 >/dev/null 2>&1; then
  # The routing service raises usb0 after installing its firewall.
  log "Gadget bound to UDC $UDC_NAME; usb0 present"
else
  log "Gadget bound to UDC $UDC_NAME but usb0 did not appear"
  exit 1
fi
