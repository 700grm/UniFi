#!/usr/bin/env bash
# =============================================================================
# export_unifi_extended_cgu.sh
# Export all additional UniFi endpoints NOT managed by the Terraform provider.
#
# Optimised for:
#   - Hardware : Cloud Gateway Ultra (UCG-Ultra)
#   - Firmware : UniFi OS 5.x (Cloud Gateways 5.x)
#
# Key CGU / UniFi OS 5 specifics applied:
#   - Login   : POST /api/auth/login  (not /api/login)
#   - All API : prefixed with /proxy/network
#   - Events  : GET with query params (POST deprecated on OS 5)
#   - stat/event returns max 3000 per call — paginated automatically
#   - stat/alarm uses GET  (rest/alarm for full unarchived list)
#   - stat/device/{mac} works on UDM/CGU (not on classic controller)
#   - v2/api/site/{site}/trafficrules  (newer path for traffic rules)
#   - stat/sysinfo  available under site context
#   - stat/ccode / stat/current-channel  available
#   - stat/dynamicdns / rest/dynamicdns  available
#   - rest/account  (RADIUS accounts)
#   - stat/authorization  (guest voucher usage)
#   - Hotspot endpoints under guest/s/{site}/
#   - CSRF token required for any mutating call (fetched automatically)
#   - Legacy USG/UDM-style /api/system/* endpoints not present on CGU
#
# Usage:
#   chmod +x export_unifi_extended_cgu.sh
#   UNIFI_HOST=https://192.168.1.1 UNIFI_USER=admin UNIFI_PASSWORD=secret \
#     UNIFI_INSECURE=true ./export_unifi_extended_cgu.sh
#
# Optional env vars:
#   UNIFI_SITE     Site name             (default: default)
#   UNIFI_INSECURE Skip TLS verify       (default: false)
#   OUTPUT_DIR     Output folder         (default: ./unifi_cgu_export)
#   EVENT_LIMIT    Max events per page   (default: 3000)
#   EVENT_PAGES    Pages of events       (default: 3  → up to 9000 events)
# =============================================================================

set -euo pipefail

# ── Config ────────────────────────────────────────────────────────────────── #
UNIFI_HOST="${UNIFI_HOST:-https://192.168.1.1}"
UNIFI_USER="${UNIFI_USER:-admin}"
UNIFI_PASSWORD="${UNIFI_PASSWORD:-}"
UNIFI_SITE="${UNIFI_SITE:-default}"
UNIFI_INSECURE="${UNIFI_INSECURE:-false}"
TIMESTAMP=$(date +%Y-%m-%d_%H-%M-%S)
OUTPUT_DIR="${OUTPUT_DIR:-./unifi_export/unifi_extended_${TIMESTAMP}}"
EVENT_LIMIT="${EVENT_LIMIT:-3000}"
EVENT_PAGES="${EVENT_PAGES:-3}"

# CGU always uses /proxy/network — no legacy fallback needed
BASE="/proxy/network"
SITE_BASE="${BASE}/api/s/${UNIFI_SITE}"
GUEST_BASE="/guest/s/${UNIFI_SITE}"      # hotspot / guest portal — no proxy prefix

COOKIE_JAR="$(mktemp)"
trap 'rm -f "$COOKIE_JAR"' EXIT

CF=(-s -b "$COOKIE_JAR" -c "$COOKIE_JAR" -H "Content-Type: application/json")
[[ "$UNIFI_INSECURE" == "true" ]] && CF+=(-k)

# ── Helpers ───────────────────────────────────────────────────────────────── #
log()     { printf '[INFO]  %s\n' "$*"; }
section() { printf '\n=== %s ===\n' "$*"; }
warn()    { printf '[WARN]  %s\n' "$*" >&2; }
die()     { printf '[ERROR] %s\n' "$*" >&2; exit 1; }

require_cmd() { command -v "$1" &>/dev/null || die "'$1' is required but not installed."; }

# GET helper — skips silently on non-200
api_get() {
  local path="$1" out="$2"
  local code
  code=$(curl "${CF[@]}" -o "$out" -w "%{http_code}" "${UNIFI_HOST}${path}") || true
  if [[ "$code" != "200" ]]; then
    warn "GET $path → HTTP $code (skipped)"
    printf '{"meta":{"rc":"error","http":%s},"data":[]}' "$code" > "$out"
    return 1
  fi
  return 0
}

# POST helper
api_post() {
  local path="$1" body="$2" out="$3"
  local code
  code=$(curl "${CF[@]}" -X POST -d "$body" -o "$out" -w "%{http_code}" "${UNIFI_HOST}${path}") || true
  if [[ "$code" != "200" ]]; then
    warn "POST $path → HTTP $code (skipped)"
    printf '{"meta":{"rc":"error","http":%s},"data":[]}' "$code" > "$out"
    return 1
  fi
  return 0
}

pretty() {
  python3 -c "
import json
try:
    print(json.dumps(json.load(open('$1')), indent=2))
except:
    print(open('$1').read())
" 2>/dev/null || cat "$1"
}

save() {
  # Usage: save ENDPOINT FILENAME_STEM
  local endpoint="$1" name="$2"
  local tmp; tmp="$(mktemp)"
  log "Fetching $name"
  if api_get "$endpoint" "$tmp"; then
    pretty "$tmp" > "${OUTPUT_DIR}/${name}.json"
  fi
  rm -f "$tmp"
}

save_post() {
  local endpoint="$1" body="$2" name="$3"
  local tmp; tmp="$(mktemp)"
  log "Fetching $name  [POST]"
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
    v = d.get('data', [])
    print(len(v) if isinstance(v, list) else 'n/a')
except:
    print('?')
" 2>/dev/null
}

# ── Pre-flight ────────────────────────────────────────────────────────────── #
require_cmd curl
require_cmd python3

[[ -z "$UNIFI_PASSWORD" ]] && die "UNIFI_PASSWORD is not set."

mkdir -p "$OUTPUT_DIR"
log "Device          : Cloud Gateway Ultra (UCG-Ultra)"
log "Firmware target : UniFi OS 5.x"
log "Controller      : $UNIFI_HOST"
log "Site            : $UNIFI_SITE"
log "Output          : $OUTPUT_DIR"

# ── Login (CGU uses /api/auth/login exclusively) ──────────────────────────── #
log "Logging in..."
LOGIN_CODE=$(curl "${CF[@]}" -X POST \
  -d "{\"username\":\"${UNIFI_USER}\",\"password\":\"${UNIFI_PASSWORD}\"}" \
  -o /dev/null -w "%{http_code}" \
  "${UNIFI_HOST}/api/auth/login") || true

[[ "$LOGIN_CODE" == "200" || "$LOGIN_CODE" == "204" ]] \
  || die "Login failed (HTTP $LOGIN_CODE). Use a local admin account — Ubiquiti SSO does not work with the local API."

log "Login OK (HTTP $LOGIN_CODE)"

# ── CSRF token (required by UniFi OS 5 for all POST/PUT/DELETE) ───────────── #
CSRF=$(curl "${CF[@]}" -I "${UNIFI_HOST}${BASE}/api/users/self" 2>/dev/null \
  | grep -i "^x-csrf-token:" | awk '{print $2}' | tr -d '\r') || true
if [[ -n "$CSRF" ]]; then
  CF+=(-H "X-CSRF-Token: $CSRF")
  log "CSRF token obtained"
fi

# ══════════════════════════════════════════════════════════════════════════════
# 1. Site & Controller info
# ══════════════════════════════════════════════════════════════════════════════
section "1 · Site & Controller info"

# CGU self-info
save "${BASE}/api/users/self"               "self"
save "${BASE}/api/self/sites"               "sites_list"
save "${BASE}/api/stat/sites"               "sites_health"

# Site system info (CGU exposes this under site context)
save "${SITE_BASE}/stat/sysinfo"            "sysinfo"
save "${SITE_BASE}/stat/health"             "stat_health"
save "${SITE_BASE}/stat/ccode"              "country_codes"
save "${SITE_BASE}/stat/current-channel"    "available_channels"

# ══════════════════════════════════════════════════════════════════════════════
# 2. Devices & per-device stats
#    CGU: stat/device/{mac} works (UDM-style), not just stat/device
# ══════════════════════════════════════════════════════════════════════════════
section "2 · Devices"

save "${SITE_BASE}/stat/device-basic"       "devices_basic"
save "${SITE_BASE}/stat/device"             "devices_full"

# Per-device detail files
DEVFILE="${OUTPUT_DIR}/devices_full.json"
if [[ -f "$DEVFILE" ]]; then
  mkdir -p "${OUTPUT_DIR}/devices"
  log "Writing per-device files..."
  python3 - <<PYEOF
import json, subprocess, os, sys

devfile   = "$DEVFILE"
host      = "$UNIFI_HOST"
site_base = "$SITE_BASE"
out_dir   = "${OUTPUT_DIR}/devices"
insecure  = "$UNIFI_INSECURE"
jar       = "$COOKIE_JAR"
csrf      = "$CSRF"

try:
    devices = json.load(open(devfile)).get("data", [])
except Exception as e:
    print(f"  Could not read devices: {e}", file=sys.stderr)
    devices = []

for d in devices:
    mac  = d.get("mac", "")
    name = (d.get("name") or mac).replace(" ", "_").replace("/", "-")
    url  = f"{host}{site_base}/stat/device/{mac}"
    out  = f"{out_dir}/{name}.json"
    cmd  = ["curl", "-s", "-b", jar, "-c", jar, "-H", "Content-Type: application/json"]
    if insecure == "true": cmd.append("-k")
    if csrf: cmd += ["-H", f"X-CSRF-Token: {csrf}"]
    cmd += ["-o", out, url]
    subprocess.run(cmd, capture_output=True)
    print(f"  {name}  ({mac})")

print(f"  → {len(devices)} device file(s) in {out_dir}/")
PYEOF
fi

# ══════════════════════════════════════════════════════════════════════════════
# 3. Active & historical clients
# ══════════════════════════════════════════════════════════════════════════════
section "3 · Clients"

save "${SITE_BASE}/stat/sta"                "clients_active"
save "${SITE_BASE}/stat/alluser"            "clients_all_historical"
save "${SITE_BASE}/rest/user"               "clients_configured"

# Client sessions (Insights → Sessions tab)
save_post "${SITE_BASE}/stat/session" \
  '{"type":"all","_limit":3000}' \
  "client_sessions"

# Client authorisation history (guest voucher usage)
# X-CSRF-Token is required for this POST on OS 5
save_post "${SITE_BASE}/stat/authorization" \
  '{}' \
  "client_authorisations"

# Client fingerprinting / device-type data
save "${SITE_BASE}/stat/fingerbank"         "client_fingerprints"

# ══════════════════════════════════════════════════════════════════════════════
# 4. Events & Logs
#    OS 5 note: stat/event accepts GET with query params.
#               POST body still accepted but GET is preferred.
#               Paginate with _start to retrieve beyond 3000.
# ══════════════════════════════════════════════════════════════════════════════
section "4 · Events & Logs"

# Paginated event fetch — merges all pages into one file
log "Fetching events (${EVENT_PAGES} pages × ${EVENT_LIMIT} each)..."
python3 - <<PYEOF
import json, subprocess, os, sys

host      = "$UNIFI_HOST"
site_base = "$SITE_BASE"
out_dir   = "$OUTPUT_DIR"
limit     = int("$EVENT_LIMIT")
pages     = int("$EVENT_PAGES")
insecure  = "$UNIFI_INSECURE"
jar       = "$COOKIE_JAR"
csrf      = "$CSRF"

all_events = []
for page in range(pages):
    start = page * limit
    url   = f"{host}{site_base}/stat/event?_limit={limit}&_start={start}"
    tmp   = f"/tmp/unifi_events_{page}.json"
    cmd   = ["curl", "-s", "-b", jar, "-c", jar, "-H", "Content-Type: application/json"]
    if insecure == "true": cmd.append("-k")
    if csrf: cmd += ["-H", f"X-CSRF-Token: {csrf}"]
    cmd  += ["-o", tmp, url]
    result = subprocess.run(cmd, capture_output=True)
    try:
        data = json.load(open(tmp)).get("data", [])
    except:
        data = []
    print(f"  Page {page+1}: {len(data)} events")
    all_events.extend(data)
    if len(data) < limit:
        break  # no more pages

out_path = f"{out_dir}/events_full.json"
with open(out_path, "w") as f:
    json.dump({"meta": {"rc": "ok", "count": len(all_events)}, "data": all_events}, f, indent=2)
print(f"  Total events saved: {len(all_events)} → events_full.json")
PYEOF

# Alarms — two endpoints:
#   stat/alarm = most recent (GET, 3000 limit, all)
#   rest/alarm  = full list ordered oldest-first (no documented limit)
save "${SITE_BASE}/stat/alarm"              "alarms_recent"
save "${SITE_BASE}/rest/alarm"              "alarms_all"
save "${SITE_BASE}/rest/alarm?archived=false" "alarms_unarchived"

# Admin activity log
save "${BASE}/api/stat/admin"               "admin_accounts"
save "${SITE_BASE}/stat/admin"              "admin_activity_site"

# Syslog (controller log, not device syslog)
save "${SITE_BASE}/stat/syslog"             "syslog"

# IDS/IPS threat events
save_post "${SITE_BASE}/stat/ips/event" \
  "{\"_limit\":${EVENT_LIMIT}}" \
  "ips_events"

# ══════════════════════════════════════════════════════════════════════════════
# 5. Traffic statistics & historical reports
#    POST to stat/report/{interval}.{type} with required attrs array
# ══════════════════════════════════════════════════════════════════════════════
section "5 · Traffic statistics"

save "${SITE_BASE}/stat/dashboard"          "stat_dashboard"
save "${SITE_BASE}/stat/wan"                "stat_wan"
save "${SITE_BASE}/stat/routing"            "stat_routing_active"

# DPI — requires type param; two modes
save_post "${SITE_BASE}/stat/sitedpi" \
  '{"type":"by_app"}' \
  "dpi_by_app"

save_post "${SITE_BASE}/stat/sitedpi" \
  '{"type":"by_cat"}' \
  "dpi_by_category"

save_post "${SITE_BASE}/stat/stadpi" \
  '{"type":"by_app"}' \
  "dpi_clients_by_app"

# Throughput reports — site
save_post "${SITE_BASE}/stat/report/5minutes.site" \
  '{"attrs":["bytes","wan-tx_bytes","wan-rx_bytes","wlan_bytes","num_sta","lan-num_sta","wlan-num_sta","time"]}' \
  "report_5min_site"

save_post "${SITE_BASE}/stat/report/hourly.site" \
  '{"attrs":["bytes","wan-tx_bytes","wan-rx_bytes","wlan_bytes","num_sta","time"]}' \
  "report_hourly_site"

save_post "${SITE_BASE}/stat/report/daily.site" \
  '{"attrs":["bytes","wan-tx_bytes","wan-rx_bytes","wlan_bytes","num_sta","time"]}' \
  "report_daily_site"

# Throughput reports — access points
save_post "${SITE_BASE}/stat/report/hourly.ap" \
  '{"attrs":["bytes","num_sta","channel","satisfaction","time"]}' \
  "report_hourly_ap"

save_post "${SITE_BASE}/stat/report/daily.ap" \
  '{"attrs":["bytes","num_sta","channel","satisfaction","time"]}' \
  "report_daily_ap"

# Throughput reports — gateway (CGU-specific)
save_post "${SITE_BASE}/stat/report/5minutes.gw" \
  '{"attrs":["wan-tx_bytes","wan-rx_bytes","wan-tx_packets","wan-rx_packets","time","mem","cpu","loadavg_5"]}' \
  "report_5min_gateway"

save_post "${SITE_BASE}/stat/report/hourly.gw" \
  '{"attrs":["wan-tx_bytes","wan-rx_bytes","time","mem","cpu","loadavg_5"]}' \
  "report_hourly_gateway"

save_post "${SITE_BASE}/stat/report/daily.gw" \
  '{"attrs":["wan-tx_bytes","wan-rx_bytes","time","mem","cpu"]}' \
  "report_daily_gateway"

# Switch stats
save_post "${SITE_BASE}/stat/report/5minutes.sw" \
  '{"attrs":["rx_bytes","tx_bytes","rx_errors","tx_errors","time"]}' \
  "report_5min_switch"

# Speed test history
save "${SITE_BASE}/stat/speedtest-status"   "speedtest_status"
save_post "${SITE_BASE}/stat/report/daily.gw" \
  '{"attrs":["wan-tx_bytes","wan-rx_bytes"]}' \
  "report_daily_gw_bandwidth"

# Port forward stats
save "${SITE_BASE}/stat/portforward"        "stat_portforward"

# ══════════════════════════════════════════════════════════════════════════════
# 6. RF / Wireless environment
# ══════════════════════════════════════════════════════════════════════════════
section "6 · RF & Wireless"

# Rogue / neighbouring APs (seen in last 24 hours)
save_post "${SITE_BASE}/stat/rogueap" \
  '{"within":24}' \
  "rogue_aps_24h"

# Full spectrum scan results
save "${SITE_BASE}/stat/spectrumscan"       "spectrum_scan"

# ══════════════════════════════════════════════════════════════════════════════
# 7. Network discovery & topology
# ══════════════════════════════════════════════════════════════════════════════
section "7 · Discovery & Topology"

save "${SITE_BASE}/stat/discovery"          "l2_discovery"
save "${SITE_BASE}/stat/lldp"              "lldp_neighbors"
save "${SITE_BASE}/rest/tag"               "device_tags"
save "${SITE_BASE}/stat/dynamicdns"         "dynamicdns_status"
save "${SITE_BASE}/rest/dynamicdns"         "dynamicdns_config"

# ══════════════════════════════════════════════════════════════════════════════
# 8. Guest portal / hotspot
#    Hotspot uses a different URL root: /guest/s/{site}/
# ══════════════════════════════════════════════════════════════════════════════
section "8 · Guest portal & Hotspot"

save "${UNIFI_HOST}${GUEST_BASE}/hotspotconfig" "hotspot_config" 2>/dev/null || true

# These remain under the standard proxy path
save "${SITE_BASE}/stat/guest"             "guest_sessions"
save "${SITE_BASE}/stat/voucher"           "vouchers_stat"
save "${SITE_BASE}/rest/voucher"           "vouchers"
save "${SITE_BASE}/rest/hotspotop"         "hotspot_operators"
save "${SITE_BASE}/stat/payment"           "guest_payments"

# Hotspot packages
save "${UNIFI_HOST}${GUEST_BASE}/hotspotpackages" "hotspot_packages" 2>/dev/null || true

# ══════════════════════════════════════════════════════════════════════════════
# 9. RADIUS / accounts
# ══════════════════════════════════════════════════════════════════════════════
section "9 · RADIUS & Auth"

save "${SITE_BASE}/rest/radiusprofile"     "radius_profiles"
save "${SITE_BASE}/rest/account"           "radius_accounts"
save "${SITE_BASE}/stat/radius"            "radius_stats"

# ══════════════════════════════════════════════════════════════════════════════
# 10. Traffic rules (v2 API — CGU/OS 5 path)
# ══════════════════════════════════════════════════════════════════════════════
section "10 · Traffic rules (v2 API)"

# On CGU with OS 5 the traffic rules endpoint moved to v2
save "${BASE}/v2/api/site/${UNIFI_SITE}/trafficrules"  "trafficrules_v2"
save "${BASE}/v2/api/site/${UNIFI_SITE}/trafficroutes" "trafficroutes_v2"

# Firewall zones (OS 5 introduced zone-based firewall on CGU)
save "${BASE}/v2/api/site/${UNIFI_SITE}/firewall/zone"        "firewall_zones"
save "${BASE}/v2/api/site/${UNIFI_SITE}/firewall/zone-policy" "firewall_zone_policies"

# ══════════════════════════════════════════════════════════════════════════════
# 11. Granular settings (sub-keys of rest/setting)
# ══════════════════════════════════════════════════════════════════════════════
section "11 · Granular Settings"

for key in mgmt connectivity snmp ntp rsyslogd country locale \
           guest_access network_optimization usg auto_speedtest \
           alerting email broadband super_fwupdate provider_capabilities \
           ips dpi dns_shield teleport; do
  save "${SITE_BASE}/rest/setting/${key}" "setting_${key}"
done

# ══════════════════════════════════════════════════════════════════════════════
# 12. VPN (CGU supports WireGuard Teleport + IPSec + OpenVPN S2S)
# ══════════════════════════════════════════════════════════════════════════════
section "12 · VPN"

save "${SITE_BASE}/rest/vpnclient"         "vpn_clients"
save "${SITE_BASE}/rest/vpnserver"         "vpn_servers"

# Teleport / WireGuard config (OS 5)
save "${BASE}/v2/api/site/${UNIFI_SITE}/teleport"         "teleport_config"
save "${BASE}/v2/api/site/${UNIFI_SITE}/vpn-client"       "vpn_client_v2"
save "${BASE}/v2/api/site/${UNIFI_SITE}/vpn-server"       "vpn_server_v2"

# ══════════════════════════════════════════════════════════════════════════════
# 13. Firmware & system (CGU-specific paths)
# ══════════════════════════════════════════════════════════════════════════════
section "13 · Firmware & System"

# CGU doesn't expose /api/system/certificate or /api/system/backup like UDM Pro
# Instead use these OS 5-compatible endpoints:
save "${BASE}/api/system"                  "system_info"

# Firmware update status via devmgr cmd
save_post "${SITE_BASE}/cmd/devmgr" \
  '{"cmd":"speedtest-status"}' \
  "speedtest_cmd_status"

# ── Logout ───────────────────────────────────────────────────────────────── #
log ""
log "Logging out..."
curl "${CF[@]}" -X POST "${UNIFI_HOST}/api/auth/logout" -o /dev/null 2>/dev/null || true

# ── Summary ──────────────────────────────────────────────────────────────── #
printf '\n%s\n' "════════════════════════════════════════════════════════"
printf ' Export complete → %s\n' "$OUTPUT_DIR"
printf '%s\n\n' "════════════════════════════════════════════════════════"

total_files=0
total_records=0

for f in "${OUTPUT_DIR}"/*.json; do
  [[ -f "$f" ]] || continue
  count=$(record_count "$f")
  printf "  %-54s  %s records\n" "$(basename "$f")" "$count"
  total_files=$((total_files + 1))
  [[ "$count" =~ ^[0-9]+$ ]] && total_records=$((total_records + count)) || true
done

if [[ -d "${OUTPUT_DIR}/devices" ]]; then
  dev_count=$(find "${OUTPUT_DIR}/devices" -name "*.json" | wc -l | tr -d ' ')
  printf '\n  Per-device files  : %s/devices/  (%s files)\n' "$OUTPUT_DIR" "$dev_count"
fi

printf '\n  Total JSON files  : %s\n' "$total_files"
printf '  Total records     : %s\n\n' "$total_records"
