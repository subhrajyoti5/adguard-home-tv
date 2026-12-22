#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BLOCKLISTS_FILE="${SCRIPT_DIR}/blocklists.txt"

CON_NAME="tv-adguard-hotspot"
GATEWAY_IP="${GATEWAY_IP:-10.42.0.1}"
HOTSPOT_CIDR="${GATEWAY_IP}/24"
HOTSPOT_SUBNET="${GATEWAY_IP%.*}.0/24"
HOTSPOT_SSID="${HOTSPOT_SSID:-TV-AdGuard}"
HOTSPOT_PASS="${HOTSPOT_PASS:-changeMe1234}"
ALLOW_SINGLE_RADIO_AP="${ALLOW_SINGLE_RADIO_AP:-0}"
AUTO_APPLY_LISTS="${AUTO_APPLY_LISTS:-1}"

RESOLVED_DROPIN="/etc/systemd/resolved.conf.d/no-stub.conf"
LOGIND_DROPIN="/etc/systemd/logind.conf.d/no-sleep.conf"
SYSCTL_CONF="/etc/sysctl.d/99-tv-adguard-forward.conf"
NM_DNSMASQ_CONF="/etc/NetworkManager/dnsmasq-shared.d/tv-adguard.conf"
AGH_DIR="/opt/AdGuardHome"
AGH_CONFIG="${AGH_DIR}/AdGuardHome.yaml"
AGH_INSTALL_URL="https://raw.githubusercontent.com/AdguardTeam/AdGuardHome/master/scripts/install.sh"
TMP_INSTALLER=""

cleanup() {
  if [[ -n "${TMP_INSTALLER}" && -f "${TMP_INSTALLER}" ]]; then
    rm -f "${TMP_INSTALLER}"
  fi
}
trap cleanup EXIT

log()  { printf '[INFO] %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
err()  { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

# 1. Preflight Checks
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

# 2. Preflight DNS & Network Guard (BEFORE touching /etc/resolv.conf or systemd-resolved)
log "Verifying outbound connectivity and DNS..."
if ! curl -fsSL --max-time 8 https://1.1.1.1 >/dev/null 2>&1 && ! ping -c 1 -W 3 1.1.1.1 >/dev/null 2>&1; then
  err "No outbound internet reachability (1.1.1.1 unreachable). Check your network connection before running setup.sh."
fi

if ! curl -fsSLI --max-time 10 "${AGH_INSTALL_URL}" >/dev/null 2>&1; then
  err "Cannot reach raw.githubusercontent.com (DNS or firewall issue). Aborting before modifying system DNS."
fi

# Download & verify AdGuard Home installer BEFORE freeing port 53
if [[ ! -x "${AGH_DIR}/AdGuardHome" ]]; then
  TMP_INSTALLER="$(mktemp /tmp/agh-install.XXXXXX.sh)"
  log "Downloading official AdGuard Home installer..."
  curl -fsSL --retry 3 --retry-delay 2 "${AGH_INSTALL_URL}" -o "${TMP_INSTALLER}"
  if ! grep -q "AdGuardHome" "${TMP_INSTALLER}"; then
    err "Downloaded AdGuard Home installer failed verification."
  fi
fi

# 3. Autonomous Interface Detection & Single-Radio Policy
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

WIFI_IFS=()
while IFS=: read -r dev type _ _; do
  if [[ "${type}" == "wifi" ]]; then
    WIFI_IFS+=("${dev}")
  fi
done < <(nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device status)

[[ "${#WIFI_IFS[@]}" -gt 0 ]] || err "No wireless interface found. A Wi-Fi card is required for the hotspot."

AP_IF=""
for wif in "${WIFI_IFS[@]}"; do
  if [[ "${wif}" != "${UPSTREAM_IF}" ]]; then
    AP_IF="${wif}"
    break
  fi
done
if [[ -z "${AP_IF}" ]]; then
  AP_IF="${WIFI_IFS[0]}"
fi

log "Upstream interface    : ${UPSTREAM_IF:-none}"
log "Hotspot (AP) interface: ${AP_IF}"

# Verify AP mode support via iw list
IW_LIST="$(iw list 2>/dev/null || true)"
if ! grep -qE '^\s+\*\s+AP(\s|$)' <<<"${IW_LIST}"; then
  err "Wireless card (${AP_IF}) does not report AP mode support in 'iw list'."
fi

# Single-radio safety policy
if [[ "${UPSTREAM_IF}" == "${AP_IF}" ]]; then
  if [[ "${ALLOW_SINGLE_RADIO_AP}" != "1" ]]; then
    cat >&2 <<EOF
[ERROR] Single-radio Wi-Fi detected: upstream (${UPSTREAM_IF}) and hotspot AP (${AP_IF}) share the same card.
        Running both on one radio is unreliable on many laptops and can drop Wi-Fi or cut throughput.

Recommended options:
  1. Connect the laptop via Ethernet (or USB-Ethernet adapter) and re-run: sudo ./setup.sh
  2. Plug in a second USB Wi-Fi dongle (AP-capable) and re-run: sudo ./setup.sh
  3. Set your router's DNS to this laptop's LAN IP instead of using a hotspot.
  4. Force single-radio mode (if supported by your driver):
     sudo ALLOW_SINGLE_RADIO_AP=1 ./setup.sh
EOF
    exit 1
  fi

  # Check iw list for concurrent managed + AP interface combination
  HAS_CONCURRENT_AP="$(python3 - <<'PYEOF'
import subprocess, re
out = subprocess.run(["iw", "list"], capture_output=True, text=True).stdout
m = re.search(r"valid interface combinations:(.*?)(?:\n\t\S|\Z)", out, re.S)
if not m:
    print("no")
    raise SystemExit(0)
block = m.group(1)
ok = any(("managed" in line and "AP" in line) for line in block.splitlines())
print("yes" if ok else "no")
PYEOF
)"

  if [[ "${HAS_CONCURRENT_AP}" != "yes" ]]; then
    cat >&2 <<EOF
[ERROR] ALLOW_SINGLE_RADIO_AP=1 was set, but '${AP_IF}' does NOT support concurrent managed + AP mode.
        Enabling the hotspot would disconnect your upstream Wi-Fi.

Recommended alternatives:
  - Add a USB-Ethernet adapter or a second USB Wi-Fi dongle.
  - Or run AdGuard Home on your LAN and point your router/TV DNS to this laptop.
EOF
    exit 1
  fi

  warn "ALLOW_SINGLE_RADIO_AP=1 enabled: sharing single radio (${AP_IF}) cuts TV streaming bandwidth in half."
fi

# 4. Free Port 53 (keep working upstream DNS fallback)
log "Configuring systemd-resolved to free port 53 (with 1.1.1.1 / 9.9.9.9 fallback)..."
mkdir -p "$(dirname "${RESOLVED_DROPIN}")"
cat > "${RESOLVED_DROPIN}" <<EOF
[Resolve]
DNS=1.1.1.1 9.9.9.9
FallbackDNS=1.1.1.1 9.9.9.9
DNSStubListener=no
EOF

if [[ -e /run/systemd/resolve/resolv.conf ]]; then
  ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
fi
systemctl restart systemd-resolved

# 5. Hotspot + NAT for the TV
log "Configuring NetworkManager hotspot '${CON_NAME}' (SSID: ${HOTSPOT_SSID}, Gateway: ${GATEWAY_IP})..."

# Ensure NetworkManager's built-in shared dnsmasq hands out ONLY GATEWAY_IP as DNS
# and does not bind port 53 (so AdGuard Home can own GATEWAY_IP:53).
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
  iptables -t nat -C POSTROUTING -s "${HOTSPOT_SUBNET}" -o "${UPSTREAM_IF}" -j MASQUERADE 2>/dev/null \
    || iptables -t nat -A POSTROUTING -s "${HOTSPOT_SUBNET}" -o "${UPSTREAM_IF}" -j MASQUERADE
  iptables -C FORWARD -i "${AP_IF}" -o "${UPSTREAM_IF}" -j ACCEPT 2>/dev/null \
    || iptables -A FORWARD -i "${AP_IF}" -o "${UPSTREAM_IF}" -j ACCEPT
  iptables -C FORWARD -i "${UPSTREAM_IF}" -o "${AP_IF}" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
    || iptables -A FORWARD -i "${UPSTREAM_IF}" -o "${AP_IF}" -m state --state RELATED,ESTABLISHED -j ACCEPT
fi

# 6. Install & Configure AdGuard Home (Non-Interactive)
if [[ ! -x "${AGH_DIR}/AdGuardHome" ]]; then
  log "Installing official AdGuard Home release..."
  sh "${TMP_INSTALLER}" -v
else
  log "AdGuard Home is already installed at ${AGH_DIR}."
fi

# Pre-seed bind address and blocklists if AdGuardHome.yaml exists
if [[ -f "${AGH_CONFIG}" ]]; then
  log "Updating AdGuard Home config (bind ${GATEWAY_IP}:53, AUTO_APPLY_LISTS=${AUTO_APPLY_LISTS})..."
  python3 - "${AGH_CONFIG}" "${GATEWAY_IP}" "${BLOCKLISTS_FILE}" "${AUTO_APPLY_LISTS}" <<'PYEOF'
import sys, re, pathlib

cfg_path = pathlib.Path(sys.argv[1])
gw_ip = sys.argv[2]
bl_path = pathlib.Path(sys.argv[3])
auto_apply = sys.argv[4] == "1"

text = cfg_path.read_text(encoding="utf-8")

# Ensure DNS bind_hosts includes only the hotspot gateway IP
if re.search(r"(?m)^  bind_hosts:\n(?:    - .*\n)+", text):
    text = re.sub(r"(?m)^  bind_hosts:\n(?:    - .*\n)+", f"  bind_hosts:\n    - {gw_ip}\n", text, count=1)

if auto_apply and bl_path.exists():
    urls = [
        line.strip()
        for line in bl_path.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    existing = set(re.findall(r"url:\s*(https?://\S+)", text))
    ids = [int(i) for i in re.findall(r"(?m)^\s*id:\s*(\d+)\s*$", text)]
    next_id = max(ids + [100]) + 1
    new_entries = []
    for url in urls:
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
PYEOF
  systemctl enable --now AdGuardHome
  systemctl restart AdGuardHome
  AGH_UI_URL="http://${GATEWAY_IP}:80"
else
  log "First-run setup required: AdGuardHome.yaml not created yet."
  systemctl enable --now AdGuardHome
  AGH_UI_URL="http://${GATEWAY_IP}:3000"
fi

# 7. Keep the Laptop Awake 24/7
log "Disabling lid-close sleep..."
mkdir -p "$(dirname "${LOGIND_DROPIN}")"
cat > "${LOGIND_DROPIN}" <<EOF
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
EOF
systemctl restart systemd-logind

# 8. Final Output Summary
UPSTREAM_IP="$(ip -4 addr show dev "${UPSTREAM_IF:-}" 2>/dev/null | awk '/inet / {print $2}' | cut -d/ -f1 | head -n1 || true)"

cat <<EOF

============================================================
  adguard-home-tv Setup Complete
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
