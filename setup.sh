#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BLOCKLISTS_FILE="${SCRIPT_DIR}/blocklists.txt"

CON_NAME="tv-adguard-hotspot"
GATEWAY_IP="10.42.0.1"
HOTSPOT_CIDR="${GATEWAY_IP}/24"
HOTSPOT_SSID="${HOTSPOT_SSID:-TV-AdGuard}"
HOTSPOT_PASS="${HOTSPOT_PASS:-changeMe1234}"

RESOLVED_DROPIN="/etc/systemd/resolved.conf.d/no-stub.conf"
LOGIND_DROPIN="/etc/systemd/logind.conf.d/no-sleep.conf"
SYSCTL_CONF="/etc/sysctl.d/99-tv-adguard-forward.conf"
NM_DNSMASQ_CONF="/etc/NetworkManager/dnsmasq-shared.d/tv-adguard.conf"
AGH_DIR="/opt/AdGuardHome"
AGH_CONFIG="${AGH_DIR}/AdGuardHome.yaml"

log()  { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
err()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

# 1. Preflight & Hardware Checks
if [[ "${EUID}" -ne 0 ]]; then
  err "This script must be run as root (use: sudo ./setup.sh)."
fi

if [[ "${#HOTSPOT_PASS}" -lt 8 ]]; then
  err "HOTSPOT_PASS must be at least 8 characters long (got ${#HOTSPOT_PASS})."
fi

log "Checking required packages..."
MISSING_PKGS=()
for cmd_pkg in "nmcli:network-manager" "curl:curl" "tar:tar" "iptables:iptables" "iw:iw" "python3:python3"; do
  cmd="${cmd_pkg%%:*}"
  pkg="${cmd_pkg##*:}"
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    MISSING_PKGS+=("${pkg}")
  fi
done

if [[ "${#MISSING_PKGS[@]}" -gt 0 ]]; then
  log "Installing missing packages: ${MISSING_PKGS[*]}"
  apt-get update -qq
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${MISSING_PKGS[@]}"
fi

# Ensure NetworkManager is running
systemctl enable --now NetworkManager >/dev/null 2>&1 || true

# Auto-detect upstream internet interface (prefer Ethernet if connected, else Wi-Fi)
UPSTREAM_IF=""
while IFS=: read -r dev type state _; do
  if [[ "${type}" == "ethernet" && "${state}" == "connected" ]]; then
    UPSTREAM_IF="${dev}"
    break
  fi
done < <(nmcli -t -f DEVICE,TYPE,STATE device status)

if [[ -z "${UPSTREAM_IF}" ]]; then
  while IFS=: read -r dev type state _; do
    if [[ "${type}" == "wifi" && "${state}" == "connected" ]]; then
      UPSTREAM_IF="${dev}"
      break
    fi
  done < <(nmcli -t -f DEVICE,TYPE,STATE device status)
fi

if [[ -z "${UPSTREAM_IF}" ]]; then
  UPSTREAM_IF="$(ip route show default | awk '/default/ {print $5; exit}' || true)"
fi

[[ -n "${UPSTREAM_IF}" ]] || warn "Could not auto-detect an active upstream interface. NAT may need manual verification."

# Auto-detect wireless interface for AP mode (prefer a second idle Wi-Fi interface if available)
AP_IF=""
WIFI_IFS=()
while IFS=: read -r dev type _ _; do
  if [[ "${type}" == "wifi" ]]; then
    WIFI_IFS+=("${dev}")
  fi
done < <(nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device status)

[[ "${#WIFI_IFS[@]}" -gt 0 ]] || err "No wireless interface found. A Wi-Fi card is required for the hotspot."

for wif in "${WIFI_IFS[@]}"; do
  if [[ "${wif}" != "${UPSTREAM_IF}" ]]; then
    AP_IF="${wif}"
    break
  fi
done
if [[ -z "${AP_IF}" ]]; then
  AP_IF="${WIFI_IFS[0]}"
fi

log "Upstream interface: ${UPSTREAM_IF:-none}"
log "Hotspot (AP) interface: ${AP_IF}"

# Verify AP mode support via iw list
if ! iw list 2>/dev/null | grep -qE '^\s+\*\s+AP(\s|$)'; then
  err "Wireless card does not report AP mode support in 'iw list'."
fi

if [[ "${UPSTREAM_IF}" == "${AP_IF}" ]]; then
  warn "Upstream and AP share the same single radio (${AP_IF}). This works on some cards but cuts throughput in half. Use Ethernet for upstream if possible."
fi

# 2. Free Port 53 (disable systemd-resolved stub listener)
log "Configuring systemd-resolved to free port 53..."
mkdir -p "$(dirname "${RESOLVED_DROPIN}")"
cat > "${RESOLVED_DROPIN}" <<EOF
[Resolve]
DNSStubListener=no
FallbackDNS=1.1.1.1
EOF

if [[ -e /run/systemd/resolve/resolv.conf ]]; then
  ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
fi
systemctl restart systemd-resolved

# 3. Hotspot + NAT for the TV
log "Configuring NetworkManager hotspot '${CON_NAME}' (SSID: ${HOTSPOT_SSID})..."

# Ensure NetworkManager's built-in shared dnsmasq hands out ONLY 10.42.0.1 as DNS
# and does not bind port 53 (so AdGuard Home can own 10.42.0.1:53).
mkdir -p "$(dirname "${NM_DNSMASQ_CONF}")"
cat > "${NM_DNSMASQ_CONF}" <<EOF
port=0
dhcp-option=6,${GATEWAY_IP}
EOF

# Remove existing profile for idempotency
if nmcli -t -f NAME connection show | grep -Fxq "${CON_NAME}"; then
  nmcli connection delete "${CON_NAME}" >/dev/null
fi

nmcli connection add \
  type wifi \
  ifname "${AP_IF}" \
  con-name "${CON_NAME}" \
  autoconnect yes \
  ssid "${HOTSPOT_SSID}" \
  802-11-wireless.mode ap \
  802-11-wireless.band bg \
  wifi-sec.key-mgmt wpa-psk \
  wifi-sec.psk "${HOTSPOT_PASS}" \
  ipv4.method shared \
  ipv4.addresses "${HOTSPOT_CIDR}" \
  ipv6.method ignore >/dev/null

nmcli connection up "${CON_NAME}" >/dev/null

# Enable IPv4 forwarding persistently
cat > "${SYSCTL_CONF}" <<EOF
net.ipv4.ip_forward=1
EOF
sysctl -p "${SYSCTL_CONF}" >/dev/null

# Ensure explicit iptables NAT/forwarding rules exist (idempotent)
if [[ -n "${UPSTREAM_IF}" && "${UPSTREAM_IF}" != "${AP_IF}" ]]; then
  iptables -t nat -C POSTROUTING -s 10.42.0.0/24 -o "${UPSTREAM_IF}" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -s 10.42.0.0/24 -o "${UPSTREAM_IF}" -j MASQUERADE
  iptables -C FORWARD -i "${AP_IF}" -o "${UPSTREAM_IF}" -j ACCEPT 2>/dev/null \
    || iptables -A FORWARD -i "${AP_IF}" -o "${UPSTREAM_IF}" -j ACCEPT
  iptables -C FORWARD -i "${UPSTREAM_IF}" -o "${AP_IF}" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
    || iptables -A FORWARD -i "${UPSTREAM_IF}" -o "${AP_IF}" -m state --state RELATED,ESTABLISHED -j ACCEPT
fi

# 4. Install & Configure AdGuard Home (Non-Interactive)
if [[ ! -x "${AGH_DIR}/AdGuardHome" ]]; then
  log "Installing official AdGuard Home release..."
  curl -s -S -L https://raw.githubusercontent.com/AdguardTeam/AdGuardHome/master/scripts/install.sh | sh -s -- -v
else
  log "AdGuard Home is already installed at ${AGH_DIR}."
fi

# Pre-seed bind address and blocklists if AdGuardHome.yaml exists
if [[ -f "${AGH_CONFIG}" ]]; then
  log "Updating AdGuard Home config (bind ${GATEWAY_IP}:53 and sync blocklists)..."
  python3 - "${AGH_CONFIG}" "${GATEWAY_IP}" "${BLOCKLISTS_FILE}" <<'PYEOF'
import sys, re, pathlib

cfg_path = pathlib.Path(sys.argv[1])
gw_ip = sys.argv[2]
bl_path = pathlib.Path(sys.argv[3])

text = cfg_path.read_text(encoding="utf-8")

# Ensure DNS bind_hosts includes only the hotspot gateway IP
if re.search(r"(?m)^  bind_hosts:\n(?:    - .*\n)+", text):
    text = re.sub(r"(?m)^  bind_hosts:\n(?:    - .*\n)+", f"  bind_hosts:\n    - {gw_ip}\n", text, count=1)

# Collect URLs from blocklists.txt
urls = []
if bl_path.exists():
    for line in bl_path.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            urls.append(line)

# Append missing filter URLs cleanly
existing = set(re.findall(r"url:\s*(https?://\S+)", text))
new_entries = []
next_id = max([int(i) for i in re.findall(r"(?m)^\s*-\s*enabled:.*\n\s*url:.*\n\s*name:.*\n\s*id:\s*(\d+)", text)] + [100]) + 1
for idx, url in enumerate(urls, start=1):
    if url not in existing:
        new_entries.append(
            f"  - enabled: true\n"
            f"    url: {url}\n"
            f"    name: tv-adguard-list-{next_id}\n"
            f"    id: {next_id}\n"
        )
        next_id += 1

if new_entries and re.search(r"(?m)^filters:\n", text):
    text = re.sub(r"(?m)^filters:\n", "filters:\n" + "".join(new_entries), text, count=1)
    cfg_path.write_text(text, encoding="utf-8")
else:
    cfg_path.write_text(text, encoding="utf-8")
PYEOF
  systemctl enable --now AdGuardHome
  systemctl restart AdGuardHome
  AGH_UI_URL="http://${GATEWAY_IP}:80"
else
  log "First-run setup required: AdGuardHome.yaml not created yet."
  systemctl enable --now AdGuardHome
  AGH_UI_URL="http://${GATEWAY_IP}:3000"
fi

# 5. Keep the Laptop Awake 24/7
log "Disabling lid-close sleep..."
mkdir -p "$(dirname "${LOGIND_DROPIN}")"
cat > "${LOGIND_DROPIN}" <<EOF
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
EOF
systemctl restart systemd-logind

# 6. Final Output Summary
UPSTREAM_IP="$(ip -4 addr show dev "${UPSTREAM_IF:-}" 2>/dev/null | awk '/inet / {print $2}' | cut -d/ -f1 | head -n1 || true)"

cat <<EOF

============================================================
  tv-adguard-hotspot Setup Complete
============================================================
  Hotspot SSID       : ${HOTSPOT_SSID}
  Hotspot Password   : ${HOTSPOT_PASS}
  Hotspot Gateway IP : ${GATEWAY_IP}
  AdGuard Home UI    : ${AGH_UI_URL}
EOF
if [[ -n "${UPSTREAM_IP}" ]]; then
  printf '  LAN Web UI (alt)   : http://%s:%s\n' "${UPSTREAM_IP}" "$( [[ -f "${AGH_CONFIG}" ]] && echo 80 || echo 3000 )"
fi
cat <<EOF
  Verify DNS blocking: dig @${GATEWAY_IP} doubleclick.net
============================================================
EOF

if [[ ! -f "${AGH_CONFIG}" ]]; then
  cat <<EOF

[NEXT STEP] Complete the AdGuard Home first-run wizard:
  1. Open ${AGH_UI_URL} in a browser.
  2. Set the DNS server listen interface to ${GATEWAY_IP} (port 53).
  3. Re-run: sudo ./setup.sh
     (This will automatically bind ${GATEWAY_IP}:53 and load blocklists.txt.)
EOF
fi
