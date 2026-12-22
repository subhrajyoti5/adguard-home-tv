#!/usr/bin/env bash
set -euo pipefail

CON_NAME="tv-adguard-hotspot"
RESOLVED_DROPIN="/etc/systemd/resolved.conf.d/no-stub.conf"
LOGIND_DROPIN="/etc/systemd/logind.conf.d/no-sleep.conf"
SYSCTL_CONF="/etc/sysctl.d/99-tv-adguard-forward.conf"
NM_DNSMASQ_CONF="/etc/NetworkManager/dnsmasq-shared.d/tv-adguard.conf"
AGH_DIR="/opt/AdGuardHome"

log() { printf '[INFO] %s\n' "$*"; }
err() { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

if [[ "${EUID}" -ne 0 ]]; then
  err "This script must be run as root (use: sudo ./uninstall.sh)."
fi

# 1. Stop, disable, and remove AdGuard Home
if [[ -x "${AGH_DIR}/AdGuardHome" ]]; then
  log "Uninstalling AdGuard Home service..."
  "${AGH_DIR}/AdGuardHome" -s stop >/dev/null 2>&1 || true
  "${AGH_DIR}/AdGuardHome" -s uninstall >/dev/null 2>&1 || true
fi
systemctl disable --now AdGuardHome >/dev/null 2>&1 || true
if [[ -d "${AGH_DIR}" ]]; then
  log "Removing ${AGH_DIR}..."
  rm -rf "${AGH_DIR}"
fi

# 2. Remove hotspot NetworkManager profile and dnsmasq override
if nmcli -t -f NAME connection show | grep -Fxq "${CON_NAME}"; then
  log "Removing hotspot connection '${CON_NAME}'..."
  nmcli connection down "${CON_NAME}" >/dev/null 2>&1 || true
  nmcli connection delete "${CON_NAME}" >/dev/null 2>&1 || true
fi
rm -f "${NM_DNSMASQ_CONF}"

# 3. Remove IPv4 forwarding override
rm -f "${SYSCTL_CONF}"
sysctl -w net.ipv4.ip_forward=0 >/dev/null 2>&1 || true

# 4. Restore systemd-resolved
log "Restoring systemd-resolved..."
rm -f "${RESOLVED_DROPIN}"
if [[ -e /run/systemd/resolve/stub-resolv.conf ]]; then
  ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
fi
systemctl restart systemd-resolved

# 5. Restore lid-close sleep behavior
log "Restoring systemd-logind defaults..."
rm -f "${LOGIND_DROPIN}"
systemctl restart systemd-logind

log "Uninstall complete. All tv-adguard-hotspot changes have been reverted."
