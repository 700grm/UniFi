#!/usr/bin/env bash
# =============================================================================
# export_unifi_extended.sh
# Export all additional UniFi controller endpoints NOT managed by the
# Terraform provider — statistics, logs, clients, hardware, cloud, etc.
#
# Usage:
#   chmod +x export_unifi_extended.sh
#   ./export_unifi_extended.sh
#
# Environment variables:
#   UNIFI_HOST      - Controller base URL, e.g. https://192.168.1.1
#   UNIFI_USER      - Local admin username
#   UNIFI_PASSWORD  - Local admin password
#   UNIFI_SITE      - Site name (default: "default")
#   UNIFI_INSECURE  - Set to "true" to skip TLS verification
#   OUTPUT_DIR      - Directory to write JSON files (default: ./unifi_extended_export)
#   EVENT_LIMIT     - Max events/logs to fetch (default: 3000)
# =============================================================================

set -euo pipefail

UNIFI_HOST="${UNIFI_HOST:-https://192.168.1.1}"
UNIFI_USER="${UNIFI_USER:-admin}"
UNIFI_PASSWORD="${UNIFI_PASSWORD:-}"
UNIFI_SITE="${UNIFI_SITE:-default}"
UNIFI_INSECURE="${UNIFI_INSECURE:-false}"
TIMESTAMP=$(date +%Y-%m-%d_%H-%M-%S)
OUTPUT_DIR="${OUTPUT_DIR:-./unifi_export/unifi_extended_${TIMESTAMP}}"
EVENT_LIMIT="${EVENT_LIMIT:-3000}"

COOKIE_JAR="$(mktemp)"
trap 'rm -f "$COOKIE_JAR"' EXIT

CURL_FLAGS=(-s -b "$COOKIE_JAR" -c "$COOKIE_JAR" -H "Content-Type: application/json")
[[ "$UNIFI_INSECURE" == "true" ]] && CURL_FLAGS+=(-k)

log()     { echo "[INFO]  $*"; }
section() { echo ""; echo "=== $* ==="; }
warn()    { echo "[WARN]  $*" >&2; }
die()     { echo "[ERROR] $*" >&2; exit 1; }

require_cmd() { command -v "$1" &>/dev/null || die "'$1' is required but not found."; }

api_get() {
  local path="$1" out="$2"
  local http_code
  http_code=$(curl "${CURL_FLAGS[@]}" -o "$out" -w "%{http_code}" "${UNIFI_HOST}${path}") || true
  if [[ "$http_code" != "200" ]]; then
    warn "GET $path returned HTTP $http_code — skipping"
    echo '{"meta":{"rc":"error"},"data":[]}' > "$out"
    return 1
  fi
  return 0
}

api_post() {
  local path="$1" body="$2" out="$3"
  local http_code
  http_code=$(curl "${CURL_FLAGS[@]}" -X POST -d "$body" -o "$out" -w "%{http_code}" "${UNIFI_HOST}${path}") || true
  if [[ "$http_code" != "200" ]]; then
    warn "POST $path returned HTTP $http_code — skipping"
    echo '{"meta":{"rc":"error"},"data":[]}' > "$out"
    return 1
  fi
  return 0
}

pretty() {
  python3 -c "
import sys, json
try:
    d = json.load(open('$1'))
    print(json.dumps(d, indent=2))
except:
    print(open('$1').read())
" 2>/dev/null || cat "$1"
}

save() {
  local endpoint="$1" name="$2"
  local tmp; tmp="$(mktemp)"
  log "Fetching: $name"
  if api_get "$endpoint" "$tmp"; then
    pretty "$tmp" > "${OUTPUT_DIR}/${name}.json"
  fi
  rm -f "$tmp"
}

save_post() {
  local endpoint="$1" body="$2" name="$3"
  local tmp; tmp="$(mktemp)"
  log "Fetching: $name"
  if api_post "$endpoint" "$body" "$tmp"; then
    pretty "$tmp" > "${OUTPUT_DIR}/${name}.json"
  fi
  rm -f "$tmp"
}

record_count() {
  python3 -c "
import json
try:
    d = json.load(open('$1'))
    data = d.get('data', [])
    print(len(data) if isinstance(data, list) else 'n/a')
except:
    print('?')
" 2>/dev/null
}

# --------------------------------------------------------------------------- #
# Pre-flight
# --------------------------------------------------------------------------- #
require_cmd curl
require_cmd python3
[[ -z "$UNIFI_PASSWORD" ]] && die "UNIFI_PASSWORD is not set."

mkdir -p "$OUTPUT_DIR"
log "Output directory : $OUTPUT_DIR"
log "Controller       : $UNIFI_HOST"
log "Site             : $UNIFI_SITE"
log "Event limit      : $EVENT_LIMIT"

# --------------------------------------------------------------------------- #
# Login
# --------------------------------------------------------------------------- #
log "Logging in..."
LOGIN_RESP=$(curl "${CURL_FLAGS[@]}" -X POST \
  -d "{\"username\":\"${UNIFI_USER}\",\"password\":\"${UNIFI_PASSWORD}\"}" \
  -o /dev/null -w "%{http_code}" \
  "${UNIFI_HOST}/api/auth/login") || true

if [[ "$LOGIN_RESP" == "200" || "$LOGIN_RESP" == "204" ]]; then
  log "Logged in via modern API (/api/auth/login)"
  BASE="/proxy/network"
else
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

CSRF=$(curl "${CURL_FLAGS[@]}" -I "${UNIFI_HOST}${BASE}/api/users/self" 2>/dev/null \
  | grep -i "x-csrf-token" | awk '{print $2}' | tr -d '\r') || true
if [[ -n "$CSRF" ]]; then
  CURL_FLAGS+=(-H "X-CSRF-Token: $CSRF")
  log "CSRF token obtained"
fi

# --------------------------------------------------------------------------- #
# 1. Statistics & Monitoring
# --------------------------------------------------------------------------- #
section "Statistics & Monitoring"
save "${SITE_BASE}/stat/health"                        "stat_health"
save "${SITE_BASE}/stat/device"                        "stat_devices_full"
save "${SITE_BASE}/stat/sta"                           "stat_clients_active"
save "${SITE_BASE}/stat/alluser"                       "stat_clients_all"
save "${SITE_BASE}/stat/sitedpi"                       "stat_dpi_site"
save "${SITE_BASE}/stat/stadpi"                        "stat_dpi_clients"
save "${SITE_BASE}/stat/rogueap"                       "stat_rogue_aps"
save "${SITE_BASE}/stat/spectrumscan"                  "stat_spectrum_scan"
save "${SITE_BASE}/stat/portforward"                   "stat_port_forwards"
save "${SITE_BASE}/stat/routing"                       "stat_routing_table"
save "${SITE_BASE}/stat/dashboard"                     "stat_dashboard"

# Per-device detailed stats
DEVICES_FILE="${OUTPUT_DIR}/stat_devices_full.json"
if [[ -f "$DEVICES_FILE" ]]; then
  mkdir -p "${OUTPUT_DIR}/devices"
  log "Fetching per-device stats..."
  python3 - <<PYEOF
import json, subprocess, os, sys

devices_file = "$DEVICES_FILE"
site_base    = "$SITE_BASE"
output_dir   = "${OUTPUT_DIR}/devices"
host         = "$UNIFI_HOST"
insecure     = "$UNIFI_INSECURE"
cookie_jar   = "$COOKIE_JAR"
csrf         = "$CSRF"

try:
    data = json.load(open(devices_file)).get("data", [])
except Exception as e:
    print(f"  Could not parse devices file: {e}", file=sys.stderr)
    data = []

for dev in data:
    mac  = dev.get("mac", "")
    name = dev.get("name", mac) or mac
    safe = name.replace(" ", "_").replace("/", "-")
    url  = f"{host}{site_base}/stat/device/{mac}"
    out  = f"{output_dir}/{safe}.json"
    cmd  = ["curl", "-s", "-b", cookie_jar, "-c", cookie_jar,
            "-H", "Content-Type: application/json"]
    if insecure == "true":
        cmd.append("-k")
    if csrf:
        cmd += ["-H", f"X-CSRF-Token: {csrf}"]
    cmd += ["-o", out, url]
    result = subprocess.run(cmd, capture_output=True)
    print(f"  [device] {name} ({mac})")

print(f"  Wrote {len(data)} device files to {output_dir}/")
PYEOF
fi

# --------------------------------------------------------------------------- #
# 2. Throughput / Historical Stats
# --------------------------------------------------------------------------- #
section "Throughput & Historical Stats"
save_post "${SITE_BASE}/stat/report/5minutes.site" \
  '{"attrs":["bytes","wan-tx_bytes","wan-rx_bytes","wlan_bytes","num_sta","lan-num_sta","wlan-num_sta"],"start":0}' \
  "stat_report_5min_site"

save_post "${SITE_BASE}/stat/report/hourly.site" \
  '{"attrs":["bytes","wan-tx_bytes","wan-rx_bytes","wlan_bytes","num_sta"],"start":0}' \
  "stat_report_hourly_site"

save_post "${SITE_BASE}/stat/report/daily.site" \
  '{"attrs":["bytes","wan-tx_bytes","wan-rx_bytes","wlan_bytes","num_sta"],"start":0}' \
  "stat_report_daily_site"

save_post "${SITE_BASE}/stat/report/hourly.ap" \
  '{"attrs":["bytes","num_sta","channel","satisfaction"],"start":0}' \
  "stat_report_hourly_ap"

save_post "${SITE_BASE}/stat/report/daily.ap" \
  '{"attrs":["bytes","num_sta","channel","satisfaction"],"start":0}' \
  "stat_report_daily_ap"

save_post "${SITE_BASE}/stat/report/5minutes.sw" \
  '{"attrs":["rx_bytes","tx_bytes","rx_errors","tx_errors"],"start":0}' \
  "stat_report_5min_switch"

save_post "${SITE_BASE}/stat/report/daily.gw" \
  '{"attrs":["wan-rx_bytes","wan-tx_bytes","wan-rx_packets","wan-tx_packets"],"start":0}' \
  "stat_report_daily_gw"

# --------------------------------------------------------------------------- #
# 3. Events & Logs
# --------------------------------------------------------------------------- #
section "Events & Logs"
save_post "${SITE_BASE}/stat/event" \
  "{\"_limit\":${EVENT_LIMIT},\"_start\":0}" \
  "events_full"

save "${SITE_BASE}/stat/alarm"                         "alarms_all"
save "${SITE_BASE}/stat/syslog"                        "syslog"
save "${SITE_BASE}/stat/admin"                         "admin_activity"

save_post "${SITE_BASE}/stat/ips/event" \
  "{\"_limit\":${EVENT_LIMIT}}" \
  "ips_events"

# --------------------------------------------------------------------------- #
# 4. Clients & Presence
# --------------------------------------------------------------------------- #
section "Clients & Presence"
save "${SITE_BASE}/rest/user"                          "clients_known"
save "${SITE_BASE}/stat/guest"                         "guest_sessions"
save "${SITE_BASE}/stat/voucher"                       "vouchers_stat"
save "${SITE_BASE}/rest/voucher"                       "vouchers"
save "${SITE_BASE}/rest/hotspotop"                     "hotspot_operators"
save "${SITE_BASE}/stat/payment"                       "guest_payments"
save "${SITE_BASE}/stat/fingerbank"                    "client_fingerprints"

# --------------------------------------------------------------------------- #
# 5. Certificates & Auth
# --------------------------------------------------------------------------- #
section "Certificates & Auth"
save "${BASE}/api/system/certificate"                  "certificates"
save "${SITE_BASE}/stat/radius"                        "radius_stats"

# --------------------------------------------------------------------------- #
# 6. Settings (granular — not all exposed via Terraform)
# --------------------------------------------------------------------------- #
section "Granular Settings"
save "${SITE_BASE}/rest/setting/mgmt"                  "setting_mgmt"
save "${SITE_BASE}/rest/setting/connectivity"          "setting_connectivity"
save "${SITE_BASE}/rest/setting/snmp"                  "setting_snmp"
save "${SITE_BASE}/rest/setting/ntp"                   "setting_ntp"
save "${SITE_BASE}/rest/setting/rsyslogd"              "setting_syslog_remote"
save "${SITE_BASE}/rest/setting/country"               "setting_country"
save "${SITE_BASE}/rest/setting/locale"                "setting_locale"
save "${SITE_BASE}/rest/setting/guest_access"          "setting_guest_access"
save "${SITE_BASE}/rest/setting/network_optimization"  "setting_network_optimization"
save "${SITE_BASE}/rest/setting/usg"                   "setting_usg"
save "${SITE_BASE}/rest/setting/auto_speedtest"        "setting_auto_speedtest"
save "${SITE_BASE}/rest/setting/alerting"              "setting_alerting"
save "${SITE_BASE}/rest/setting/email"                 "setting_email"
save "${SITE_BASE}/rest/setting/broadband"             "setting_broadband"

# --------------------------------------------------------------------------- #
# 7. Hardware & Discovery
# --------------------------------------------------------------------------- #
section "Hardware & Discovery"
save "${SITE_BASE}/stat/discovery"                     "l2_discovery"
save "${SITE_BASE}/stat/lldp"                          "lldp_neighbors"
save "${SITE_BASE}/rest/tag"                           "device_tags"

# --------------------------------------------------------------------------- #
# 8. WAN / ISP
# --------------------------------------------------------------------------- #
section "WAN / ISP"
save "${SITE_BASE}/stat/wan"                           "stat_wan"
save "${SITE_BASE}/stat/speedtest-status"              "speedtest_status"

# --------------------------------------------------------------------------- #
# 9. Cloud & Remote Access
# --------------------------------------------------------------------------- #
section "Cloud & Remote Access"
save "${BASE}/api/system"                              "cloud_system_info"
save "${BASE}/api/self/sites"                          "cloud_sites"
save "${BASE}/api/users/self"                          "cloud_self"

# --------------------------------------------------------------------------- #
# 10. Firmware
# --------------------------------------------------------------------------- #
section "Firmware"
save_post "${SITE_BASE}/stat/fwupdate" '{}' "firmware_update_status"
save "${BASE}/api/system/backup/latest"                "backup_info"

# --------------------------------------------------------------------------- #
# Logout
# --------------------------------------------------------------------------- #
log ""
log "Logging out..."
curl "${CURL_FLAGS[@]}" -X POST "${UNIFI_HOST}${BASE}/api/auth/logout" \
  -o /dev/null 2>/dev/null || \
curl "${CURL_FLAGS[@]}" -X POST "${UNIFI_HOST}/api/logout" \
  -o /dev/null 2>/dev/null || true

# --------------------------------------------------------------------------- #
# Summary
# --------------------------------------------------------------------------- #
log ""
log "========================================"
log " Export complete: $OUTPUT_DIR"
log "========================================"
log ""

total_files=0
total_records=0

for f in "${OUTPUT_DIR}"/*.json; do
  [[ -f "$f" ]] || continue
  count=$(record_count "$f")
  printf "  %-52s  %s records\n" "$(basename "$f")" "$count"
  total_files=$((total_files + 1))
  [[ "$count" =~ ^[0-9]+$ ]] && total_records=$((total_records + count)) || true
done

if [[ -d "${OUTPUT_DIR}/devices" ]]; then
  dev_count=$(ls "${OUTPUT_DIR}/devices/"*.json 2>/dev/null | wc -l | tr -d ' ')
  log ""
  log "  Per-device files: ${OUTPUT_DIR}/devices/ ($dev_count files)"
fi

log ""
log "  Total files  : $total_files"
log "  Total records: $total_records"
log ""
