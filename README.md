# Anyone Privacy Stick

A Raspberry Pi Zero 2 W provides a USB Ethernet gateway and a local management portal. In Normal mode the Pi forwards IPv4 traffic over Wi-Fi. In Privacy mode client TCP connections use the Anyone transparent proxy. The firewall blocks direct forwarding, including UDP applications such as QUIC. These settings apply to traffic the host sends through the USB gateway.

## Install or upgrade

Use **Raspberry Pi OS Lite 64-bit, Debian Bookworm** on a Pi Zero 2 W. The installer uses the signed ARM64 Bookworm repository for `anon` (0.4.10.2 or newer), the signed Node.js 24 repository and the SDK revision in `package-lock.json`. Use a USB data cable in the Pi's USB data port. Configure Wi-Fi and a local administrator account in Raspberry Pi Imager.

Run these commands on the Pi from a local console or SSH session.

```sh
sudo apt-get update
sudo apt-get install -y git
git clone https://github.com/robihalle/Anyone-Stick.git
cd Anyone-Stick
sudo bash installer.sh
sudo reboot
```

For an existing installation, run the installer from a checkout of the desired release. The old `pi/install_final.sh` entry point also starts this installer. It preserves the SD card's boot partition identifier, backs up replaced legacy configuration in `/var/backups/anyone-stick` and replaces the manually installed daemon with the distribution package. Reboot after installation. Keep access to the console during the first upgrade of an older image.

## Open the portal

Connect the host to the Pi's USB data port. The host should receive an address on `192.168.7.0/24`. Open **http://192.168.7.1/** and sign in as **admin**. On the Pi, use the following command to read that device's password.

```sh
sudo cat /etc/anyone-stick/portal-password
```

The HTTP management socket accepts connections on `usb0`. Treat the device attached to this USB link as a trusted administrator. The portal uses a dedicated service account. Its helper can perform six fixed Wi-Fi, routing and kill-switch operations.

## Routing and verification

| Selection | USB client behaviour |
|---|---|
| Normal | IPv4 internet access via the Pi's Wi-Fi using NAT. |
| Privacy requested | Direct forwarding is blocked immediately. The local portal and DHCP stay available while the tunnel starts. |
| Privacy active | TCP is sent to the transparent proxy. DNS uses the Anyone resolver. Unsupported traffic is blocked. |
| Kill switch on | Existing and new external connections are blocked. Local USB management and DHCP remain available. |

The stick remembers the selected mode and manual kill switch across reboots. If Privacy cannot be restored, forwarding stays blocked. Use **Retry Privacy** after Wi-Fi or the Anyone service recovers, or explicitly select Normal. The dashboard reports a verified connection only when the official Anyone checker returns a positive result through the local SOCKS proxy and the circuit manager reports a usable circuit.

Use the dashboard to scan Wi-Fi, change the exit country, choose the hop count or rotate circuits. A web page loaded through another network interface on the host can use a different route.

## Troubleshooting

Run these commands on the Pi.

```sh
ip -br address show usb0
systemctl status anyone-stick.service anyone-stick-portal.socket dnsmasq
systemctl status anon@default.service anyone-stick-circuit-manager.service
journalctl -b -u anyone-stick-privacy-restore.service -u anyone-stick-portal.service
curl -fsS http://127.0.0.1:8787/health
sudo nft list table inet anyone_stick
```

The portal API requires the same administrator credentials as the dashboard. Authenticated clients can read `/api/mode` and `/api/status`. For changes, fetch `/api/session` and send its `csrf_token` in the `X-CSRF-Token` header. The circuit manager listens on the Pi's loopback interface.

## Prepare a distributable image

On a dedicated image-building Pi, use the local console to run `sudo bash prepare_for_image.sh`. This removes saved network profiles other than loopback and the wired USB gateway, checks the remaining profiles, removes the portal password, and shuts the Pi down. Each clone creates its own portal password at startup. Provision a separate OS administrator account and SSH credentials for each device.

## Development checks

With Node.js 24, Python 3, Flask and Bash installed, run the following from the repository root.

```sh
npm ci --omit=dev --ignore-scripts
npm run build:sdk
npm test
npm audit --omit=dev
python3 -m unittest discover -s tests -v
```

GitHub Actions also runs the kernel packet-flow tests with nftables and isolated Linux network namespaces.
