# adguard-home-tv

Turn a dedicated Linux laptop (Ubuntu Server or Desktop) into an autonomous, one-time-setup DNS adblocker (**AdGuard Home**) and Wi-Fi hotspot exclusively for a smart TV.

- No Docker
- No compiling Go binaries in Git
- Preflight DNS & network guard (never breaks `/etc/resolv.conf` mid-run)
- Safe single-radio Wi-Fi detection
- Idempotent setup and clean uninstall

## Quick Start

```bash
git clone https://github.com/subhrajyoti5/adguard-home-tv.git && cd adguard-home-tv
chmod +x setup.sh uninstall.sh
sudo ./setup.sh
```

### Optional Environment Variables

```bash
sudo HOTSPOT_SSID="MyTV-WiFi" \
     HOTSPOT_PASS="StrongPass123" \
     GATEWAY_IP="10.42.0.1" \
     AUTO_APPLY_LISTS=1 \
     ./setup.sh
```

Defaults:
- **`HOTSPOT_SSID`:** `TV-AdGuard`
- **`HOTSPOT_PASS`:** `changeMe1234` (min 8 chars)
- **`GATEWAY_IP`:** `10.42.0.1`
- **`AUTO_APPLY_LISTS`:** `1` (imports URLs from `blocklists.txt` idempotently)
- **`ALLOW_SINGLE_RADIO_AP`:** `0` (safe fail-fast if upstream and AP share one Wi-Fi card)

## Single-Radio Wi-Fi Policy

If your laptop uses the **same Wi-Fi card** for both internet and the hotspot, `setup.sh` exits safely by default so it does not drop your connection.

**Recommended paths:**
1. **Ethernet upstream (best):** Plug the laptop into your router via Ethernet or a USB-Ethernet adapter, then run `sudo ./setup.sh`.
2. **Second USB Wi-Fi dongle:** Plug in an AP-capable USB Wi-Fi adapter so upstream and hotspot use separate radios.
3. **Router-level DNS:** Skip the hotspot and point your router's (or TV's) DNS server to this laptop's LAN IP.
4. **Force single-radio mode (if your driver supports concurrent `managed` + `AP`):**
   ```bash
   sudo ALLOW_SINGLE_RADIO_AP=1 ./setup.sh
   ```
   `setup.sh` checks `iw list` for concurrent `managed` + `AP` support before proceeding and warns about halved throughput.

## Connect Your Smart TV

1. Open your TV's Wi-Fi settings.
2. Connect to **`TV-AdGuard`** (or your custom `HOTSPOT_SSID`).
3. Enter the password (`changeMe1234` by default).
4. The TV automatically receives `10.42.0.1` (or your `GATEWAY_IP`) as its **only** DNS server.

## Access AdGuard Home Web UI

- **First-run setup wizard:** `http://10.42.0.1:3000` (or `http://<laptop-lan-ip>:3000`)
  - Set the DNS listen interface to `10.42.0.1` on port `53`.
  - After completing the wizard, re-run `sudo ./setup.sh` to automatically bind `10.42.0.1:53` and load `blocklists.txt`.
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
