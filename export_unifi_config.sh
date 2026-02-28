#!/usr/bin/env bash
# =============================================================================
# export_unifi_config.sh
# Export all configuration from a UniFi Cloud Gateway Ultra (or any UniFi
# controller) via the UniFi API — the same endpoints used by the community
# Terraform provider: ubiquiti-community/terraform-provider-unifi
#
# Usage:
#   chmod +x export_unifi_config.sh
#   ./export_unifi_config.sh
#
# Environment variables (set these or export them before running):
#   UNIFI_HOST      - Controller base URL, e.g. https://192.168.1.1
#   UNIFI_USER      - Local admin username
#   UNIFI_PASSWORD  - Local admin password
#   UNIFI_SITE      - Site name (default: "default")
#   UNIFI_INSECURE  - Set to "true" to skip TLS verification (self-signed cert)
#   OUTPUT_DIR      - Directory to write JSON files (default: ./unifi_export)
# =============================================================================

set -euo pipefail

# --------------------------------------------------------------------------- #
# Configuration
# --------------------------------------------------------------------------- #
UNIFI_HOST="${UNIFI_HOST:-https://192.168.1.1}"
UNIFI_USER="${UNIFI_USER:-admin}"
UNIFI_PASSWORD="${UNIFI_PASSWORD:-}"
UNIFI_SITE="${UNIFI_SITE:-default}"
UNIFI_INSECURE="${UNIFI_INSECURE:-false}"
TIMESTAMP=$(date +%Y-%m-%d_%H-%M-%S)
OUTPUT_DIR="${OUTPUT_DIR:-./unifi_export/unifi_config_${TIMESTAMP}/}"

COOKIE_JAR="$(mktemp)"
trap 'rm -f "$COOKIE_JAR"' EXIT

# Build curl base flags
CURL_FLAGS=(-s -b "$COOKIE_JAR" -c "$COOKIE_JAR" -H "Content-Type: application/json")
if [[ "$UNIFI_INSECURE" == "true" ]]; then
  CURL_FLAGS+=(-k)
fi

# --------------------------------------------------------------------------- #
# Helpers
# --------------------------------------------------------------------------- #
log()  { echo "[INFO]  $*"; }
warn() { echo "[WARN]  $*" >&2; }
die()  { echo "[ERROR] $*" >&2; exit 1; }

require_cmd() { command -v "$1" &>/dev/null || die "'$1' is required but not found."; }

api_get() {
  # $1 = relative path under /proxy/network (or /api for legacy)
  local path="$1"
  local out="$2"
  local url="${UNIFI_HOST}${path}"
  local http_code
  http_code=$(curl "${CURL_FLAGS[@]}" -o "$out" -w "%{http_code}" "$url") || true
  if [[ "$http_code" != "200" ]]; then
    warn "GET $path returned HTTP $http_code — skipping"
    echo '{"meta":{"rc":"error"},"data":[]}' > "$out"
  fi
}

save() {
  # $1 = endpoint (relative), $2 = output filename (without .json)
  local endpoint="$1"
  local name="$2"
  local tmp
  tmp="$(mktemp)"
  log "Fetching: $name"
  api_get "$endpoint" "$tmp"
  # Pretty-print and save
  python3 -c "import sys,json; d=json.load(open('$tmp')); print(json.dumps(d,indent=2))" \
    > "${OUTPUT_DIR}/${name}.json" 2>/dev/null || cp "$tmp" "${OUTPUT_DIR}/${name}.json"
  rm -f "$tmp"
}

# --------------------------------------------------------------------------- #
# Pre-flight
# --------------------------------------------------------------------------- #
require_cmd curl
require_cmd python3

[[ -z "$UNIFI_PASSWORD" ]] && die "UNIFI_PASSWORD is not set."

mkdir -p "$OUTPUT_DIR"
log "Output directory: $OUTPUT_DIR"
log "Controller:       $UNIFI_HOST"
log "Site:             $UNIFI_SITE"

# --------------------------------------------------------------------------- #
# Login
# --------------------------------------------------------------------------- #
log "Logging in..."

# Modern UDM/Cloud Gateway use /api/auth/login
LOGIN_RESP=$(curl "${CURL_FLAGS[@]}" -X POST \
  -d "{\"username\":\"${UNIFI_USER}\",\"password\":\"${UNIFI_PASSWORD}\"}" \
  -o /dev/null -w "%{http_code}" \
  "${UNIFI_HOST}/api/auth/login") || true

if [[ "$LOGIN_RESP" == "200" || "$LOGIN_RESP" == "204" ]]; then
  log "Logged in via modern API (/api/auth/login)"
  BASE="/proxy/network"
else
  # Legacy USG / non-UDM controllers use /api/login
  log "Trying legacy login endpoint (/api/login)..."
  LOGIN_RESP=$(curl "${CURL_FLAGS[@]}" -X POST \
    -d "{\"username\":\"${UNIFI_USER}\",\"password\":\"${UNIFI_PASSWORD}\"}" \
    -o /dev/null -w "%{http_code}" \
    "${UNIFI_HOST}/api/login") || true
  [[ "$LOGIN_RESP" == "200" ]] || die "Login failed (HTTP $LOGIN_RESP). Check credentials and host."
  log "Logged in via legacy API (/api/login)"
  BASE=""
fi

SITE_BASE="${BASE}/api/s/${UNIFI_SITE}"

# --------------------------------------------------------------------------- #
# Fetch CSRF token (required for UDM Pro / Cloud Gateway on newer firmware)
# --------------------------------------------------------------------------- #
CSRF=$(curl "${CURL_FLAGS[@]}" -I "${UNIFI_HOST}${BASE}/api/users/self" 2>/dev/null \
  | grep -i "x-csrf-token" | awk '{print $2}' | tr -d '\r') || true
if [[ -n "$CSRF" ]]; then
  CURL_FLAGS+=(-H "X-CSRF-Token: $CSRF")
  log "CSRF token obtained"
fi

# --------------------------------------------------------------------------- #
# Global / controller-level resources
# --------------------------------------------------------------------------- #
log "--- Controller-level resources ---"
save "${BASE}/api/users/self"                          "self"
save "${BASE}/api/system"                              "system_info"
save "${BASE}/api/stat/sites"                          "sites"

# --------------------------------------------------------------------------- #
# Site-level resources (mirrors terraform-provider-unifi resource types)
# --------------------------------------------------------------------------- #
log "--- Site: ${UNIFI_SITE} ---"

# Networks (unifi_network)
save "${SITE_BASE}/rest/networkconf"                   "networks"

# WLANs / SSIDs (unifi_wlan)
save "${SITE_BASE}/rest/wlanconf"                      "wlans"

# WLAN Groups (unifi_wlan_group)
save "${SITE_BASE}/rest/wlangroup"                     "wlan_groups"

# Devices — APs, switches, gateways (unifi_device)
save "${SITE_BASE}/stat/device"                        "devices"

# Clients / users (unifi_user)
save "${SITE_BASE}/rest/user"                          "users"
save "${SITE_BASE}/stat/sta"                           "clients_active"

# Firewall rules (unifi_firewall_rule)
save "${SITE_BASE}/rest/firewallrule"                  "firewall_rules"

# Firewall groups (unifi_firewall_group)
save "${SITE_BASE}/rest/firewallgroup"                 "firewall_groups"

# Port forwarding (unifi_port_forward)
save "${SITE_BASE}/rest/portforward"                   "port_forwards"

# Port profiles / overrides (unifi_port_profile)
save "${SITE_BASE}/rest/portconf"                      "port_profiles"

# RADIUS profiles (unifi_radius_profile)
save "${SITE_BASE}/rest/radiusprofile"                 "radius_profiles"

# AP Groups (unifi_ap_group)
save "${SITE_BASE}/rest/apgroup"                       "ap_groups"

# User groups (unifi_user_group)
save "${SITE_BASE}/rest/usergroup"                     "user_groups"

# Dynamic DNS
save "${SITE_BASE}/rest/dynamicdns"                    "dynamic_dns"

# Static routes
save "${SITE_BASE}/rest/routing"                       "static_routes"

# Settings (site-wide config blob)
save "${SITE_BASE}/rest/setting"                       "settings"

# Alarms / events (informational)
save "${SITE_BASE}/stat/alarm"                         "alarms"
save "${SITE_BASE}/stat/event"                         "events_recent"

# VPN / IKE (Cloud Gateway Ultra)
save "${SITE_BASE}/rest/vpnclient"                     "vpn_clients"
save "${SITE_BASE}/rest/vpnserver"                     "vpn_servers"

# Traffic rules (newer firmware)
save "${SITE_BASE}/rest/trafficrule"                   "traffic_rules"
save "${SITE_BASE}/rest/trafficroute"                  "traffic_routes"

# --------------------------------------------------------------------------- #
# Logout
# --------------------------------------------------------------------------- #
log "Logging out..."
curl "${CURL_FLAGS[@]}" -X POST "${UNIFI_HOST}${BASE}/api/auth/logout" \
  -o /dev/null 2>/dev/null || \
curl "${CURL_FLAGS[@]}" -X POST "${UNIFI_HOST}/api/logout" \
  -o /dev/null 2>/dev/null || true

# --------------------------------------------------------------------------- #
# Summary
# --------------------------------------------------------------------------- #
log ""
log "Done! Files written to: $OUTPUT_DIR"
log ""
log "Files exported:"
ls -1 "$OUTPUT_DIR"/*.json 2>/dev/null | while read -r f; do
  count=$(python3 -c "
import json,sys
try:
    d=json.load(open('$f'))
    data=d.get('data',[])
    print(len(data) if isinstance(data,list) else 'n/a')
except:
    print('?')
" 2>/dev/null)
  printf "  %-40s  %s records\n" "$(basename "$f")" "$count"
done
