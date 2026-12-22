# tv-adguard-hotspot

Turn a dedicated Linux laptop (Ubuntu Server or Desktop) into an autonomous, one-time-setup DNS adblocker (**AdGuard Home**) and Wi-Fi hotspot exclusively for a smart TV.

- No Docker
- No compiling Go binaries in Git
- Idempotent single-script setup and clean uninstall

## Quick Start

```bash
git clone https://github.com/subhrajyoti5/adguard-home-tv.git
cd adguard-home-tv
sudo ./setup.sh
```

### Optional Environment Variables

Customize the Wi-Fi hotspot name and password (minimum 8 characters):

```bash
sudo HOTSPOT_SSID="MyTV-WiFi" HOTSPOT_PASS="StrongPass123" ./setup.sh
```

Default values:
- **SSID:** `TV-AdGuard`
- **Password:** `changeMe1234`
- **Gateway / DNS IP:** `10.42.0.1`

## Connect Your Smart TV

1. Open your TV's Wi-Fi settings.
2. Connect to **`TV-AdGuard`** (or your custom `HOTSPOT_SSID`).
3. Enter the password (`changeMe1234` by default).
4. The TV automatically receives `10.42.0.1` as its **only** DNS server.

## Access AdGuard Home Web UI

- **First-run setup wizard:** `http://10.42.0.1:3000` (or `http://<laptop-lan-ip>:3000`)
  - Set the DNS listen interface to `10.42.0.1` on port `53`.
  - After completing the wizard, re-run `sudo ./setup.sh` to automatically load the blocklists from `blocklists.txt`.
- **Dashboard (after setup):** `http://10.42.0.1:80`

## Verify Blocking

```bash
dig @10.42.0.1 doubleclick.net
```

A blocked domain returns `0.0.0.0`.

## Uninstall / Rollback

```bash
sudo ./uninstall.sh
```

This stops and removes AdGuard Home, deletes the `tv-adguard-hotspot` NetworkManager profile, and restores `systemd-resolved` and lid-close sleep defaults.
