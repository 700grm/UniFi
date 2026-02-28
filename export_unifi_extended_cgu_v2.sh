#!/usr/bin/env bash
# =============================================================================
# export_unifi_extended_cgu_v2.sh
# Export all additional UniFi endpoints NOT managed by the Terraform provider.
#
# Optimised for:
#   Hardware : Cloud Gateway Ultra (UCG-Ultra)
#   Firmware : UniFi OS 5.x
#
# v2 changes vs previous version:
#   - Removed set -e: script always runs to completion
#   - save/save_post never propagate failures upward
#   - Python blocks protected with || true
#   - CSRF token only appended when non-empty
#   - All skipped endpoints logged clearly at the end
#   - Progress counter shown while running
# =============================================================================

# Keep -u (catch undefined vars) and -o pipefail but drop -e
set -uo pipefail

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

BASE="/proxy/network"
SITE_BASE="${BASE}/api/s/${UNIFI_SITE}"

COOKIE_JAR="$(mktemp)"
trap 'rm -f "$COOKIE_JAR"' EXIT

CF=(-s -b "$COOKIE_JAR" -c "$COOKIE_JAR" -H "Content-Type: application/json")
[[ "$UNIFI_INSECURE" == "true" ]] && CF+=(-k)

# Tracking
FETCHED=0
SKIPPED=0
SKIPPED_LIST=()

# ── Helpers ───────────────────────────────────────────────────────────────── #
log()     { printf '[INFO]  %s\n' "$*"; }
section() { printf '\n=== %s ===\n' "$*"; }
warn()    { printf '[WARN]  %s\n' "$*" >&2; }
die()     { printf '[ERROR] %s\n' "$*" >&2; exit 1; }
ok()      { printf '[OK]    %-45s  %s records\n' "$1" "$2"; }
skip()    { printf '[SKIP]  %-45s  HTTP %s\n' "$1" "$2"; }

require_cmd() { command -v "$1" &>/dev/null || die "'$1' is required but not installed."; }

pretty() {
  # Pretty-print JSON file in place; fall back to raw content on parse error
  python3 -c "
import json, sys
try:
    print(json.dumps(json.load(open('$1')), indent=2))
except Exception:
    print(open('$1').read())
" 2>/dev/null || cat "$1"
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

# GET — never exits on failure; returns 0 on success, 1 on HTTP error
api_get() {
  local path="$1" out="$2"
  local code
  code=$(curl "${CF[@]}" -o "$out" -w "%{http_code}" "${UNIFI_HOST}${path}" 2>/dev/null) || code="000"
  if [[ "$code" != "200" ]]; then
    printf '{"meta":{"rc":"error","http_code":"%s"},"data":[]}' "$code" > "$out"
    return 1
  fi
  return 0
}

# POST — never exits on failure
api_post() {
  local path="$1" body="$2" out="$3"
  local code
  code=$(curl "${CF[@]}" -X POST -d "$body" -o "$out" -w "%{http_code}" "${UNIFI_HOST}${path}" 2>/dev/null) || code="000"
  if [[ "$code" != "200" ]]; then
    printf '{"meta":{"rc":"error","http_code":"%s"},"data":[]}' "$code" > "$out"
    return 1
  fi
  return 0
}

# save GET endpoint — always returns 0 (never kills script)
save() {
  local endpoint="$1" name="$2"
  local tmp code_ok
  tmp="$(mktemp)"

  if api_get "$endpoint" "$tmp"; then
    pretty "$tmp" > "${OUTPUT_DIR}/${name}.json"
    count=$(record_count "${OUTPUT_DIR}/${name}.json")
    ok "$name" "$count"
    FETCHED=$((FETCHED + 1))
  else
    code=$(python3 -c "import json; print(json.load(open('$tmp'))['meta']['http_code'])" 2>/dev/null || echo "err")
    skip "$name" "$code"
    SKIPPED=$((SKIPPED + 1))
    SKIPPED_LIST+=("$name (GET $endpoint → HTTP $code)")
  fi

  rm -f "$tmp"
  return 0
}

# save POST endpoint — always returns 0
save_post() {
  local endpoint="$1" body="$2" name="$3"
  local tmp
  tmp="$(mktemp)"

  if api_post "$endpoint" "$body" "$tmp"; then
    pretty "$tmp" > "${OUTPUT_DIR}/${name}.json"
    count=$(record_count "${OUTPUT_DIR}/${name}.json")
    ok "$name" "$count"
    FETCHED=$((FETCHED + 1))
  else
    code=$(python3 -c "import json; print(json.load(open('$tmp'))['meta']['http_code'])" 2>/dev/null || echo "err")
    skip "$name" "$code"
    SKIPPED=$((SKIPPED + 1))
    SKIPPED_LIST+=("$name (POST $endpoint → HTTP $code)")
  fi

  rm -f "$tmp"
  return 0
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
log "Event pages     : ${EVENT_PAGES} × ${EVENT_LIMIT} = up to $((EVENT_PAGES * EVENT_LIMIT)) events"

# ── Login ─────────────────────────────────────────────────────────────────── #
log "Logging in..."
LOGIN_CODE=$(curl "${CF[@]}" -X POST \
  -d "{\"username\":\"${UNIFI_USER}\",\"password\":\"${UNIFI_PASSWORD}\"}" \
  -o /dev/null -w "%{http_code}" \
  "${UNIFI_HOST}/api/auth/login" 2>/dev/null) || LOGIN_CODE="000"

[[ "$LOGIN_CODE" == "200" || "$LOGIN_CODE" == "204" ]] \
  || die "Login failed (HTTP $LOGIN_CODE). Use a local admin account — Ubiquiti SSO does not work with the local API."

log "Login OK (HTTP $LOGIN_CODE)"

# ── CSRF token ────────────────────────────────────────────────────────────── #
CSRF=$(curl "${CF[@]}" -I "${UNIFI_HOST}${BASE}/api/users/self" 2>/dev/null \
  | grep -i "^x-csrf-token:" | awk '{print $2}' | tr -d '\r') || CSRF=""

if [[ -n "$CSRF" ]]; then
  CF+=(-H "X-CSRF-Token: $CSRF")
  log "CSRF token obtained"
else
  log "No CSRF token (may cause POST failures on some firmware builds)"
fi

# ══════════════════════════════════════════════════════════════════════════════
section "1 · Site & Controller info"
# ══════════════════════════════════════════════════════════════════════════════
save "${BASE}/api/users/self"                                   "self"
save "${BASE}/api/self/sites"                                   "sites_list"
save "${BASE}/api/stat/sites"                                   "sites_health"
save "${SITE_BASE}/stat/sysinfo"                                "sysinfo"
save "${SITE_BASE}/stat/health"                                 "stat_health"
save "${SITE_BASE}/stat/ccode"                                  "country_codes"
save "${SITE_BASE}/stat/current-channel"                        "available_channels"

# ══════════════════════════════════════════════════════════════════════════════
section "2 · Devices"
# ══════════════════════════════════════════════════════════════════════════════
save "${SITE_BASE}/stat/device-basic"                           "devices_basic"
save "${SITE_BASE}/stat/device"                                 "devices_full"

# Per-device detail — protected python block
DEVFILE="${OUTPUT_DIR}/devices_full.json"
if [[ -f "$DEVFILE" ]]; then
  mkdir -p "${OUTPUT_DIR}/devices"
  log "Writing per-device files..."
  python3 - <<PYEOF || true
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
    print(f"  [WARN] Could not read devices file: {e}", file=sys.stderr)
    sys.exit(0)

written = 0
for d in devices:
    mac  = d.get("mac", "")
    name = (d.get("name") or mac).replace(" ", "_").replace("/", "-")
    url  = f"{host}{site_base}/stat/device/{mac}"
    out  = f"{out_dir}/{name}.json"
    cmd  = ["curl", "-s", "-b", jar, "-c", jar, "-H", "Content-Type: application/json"]
    if insecure == "true":
        cmd.append("-k")
    if csrf:
        cmd += ["-H", f"X-CSRF-Token: {csrf}"]
    cmd += ["-o", out, url]
    result = subprocess.run(cmd, capture_output=True)
    if result.returncode == 0:
        written += 1
        print(f"  [OK]   {name}  ({mac})")
    else:
        print(f"  [SKIP] {name}  ({mac}) — curl error", file=sys.stderr)

print(f"  → {written}/{len(devices)} device file(s) written to {out_dir}/")
PYEOF
fi

# ══════════════════════════════════════════════════════════════════════════════
section "3 · Clients"
# ══════════════════════════════════════════════════════════════════════════════
save "${SITE_BASE}/stat/sta"                                    "clients_active"
save "${SITE_BASE}/stat/alluser"                                "clients_all_historical"
save "${SITE_BASE}/rest/user"                                   "clients_configured"
save_post "${SITE_BASE}/stat/session" \
  '{"type":"all","_limit":3000}'                               "client_sessions"
save_post "${SITE_BASE}/stat/authorization" \
  '{}'                                                          "client_authorisations"
save "${SITE_BASE}/stat/fingerbank"                             "client_fingerprints"

# ══════════════════════════════════════════════════════════════════════════════
section "4 · Events & Logs"
# ══════════════════════════════════════════════════════════════════════════════

# Paginated event fetch using GET (OS 5 preferred method)
log "Fetching events (${EVENT_PAGES} pages × ${EVENT_LIMIT})..."
python3 - <<PYEOF || true
import json, subprocess, sys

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
    tmp   = f"/tmp/unifi_ev_{page}.json"
    cmd   = ["curl", "-s", "-b", jar, "-c", jar, "-H", "Content-Type: application/json"]
    if insecure == "true":
        cmd.append("-k")
    if csrf:
        cmd += ["-H", f"X-CSRF-Token: {csrf}"]
    cmd += ["-o", tmp, "-w", "%{http_code}", url]
    result = subprocess.run(cmd, capture_output=True, text=True)
    http_code = result.stdout.strip() if result.stdout else "000"

    try:
        data = json.load(open(tmp)).get("data", [])
    except Exception:
        data = []

    print(f"  Page {page+1}: {len(data)} events (HTTP {http_code})")
    all_events.extend(data)

    # Stop paginating when a page returns fewer results than the limit
    if len(data) < limit:
        break

out_path = f"{out_dir}/events_full.json"
with open(out_path, "w") as f:
    json.dump({"meta": {"rc": "ok", "count": len(all_events)}, "data": all_events}, f, indent=2)
print(f"  [OK]   events_full  →  {len(all_events)} total events")
PYEOF

save "${SITE_BASE}/stat/alarm"                                  "alarms_recent"
save "${SITE_BASE}/rest/alarm"                                  "alarms_all"
save "${SITE_BASE}/rest/alarm?archived=false"                   "alarms_unarchived"
save "${BASE}/api/stat/admin"                                   "admin_accounts"
save "${SITE_BASE}/stat/admin"                                  "admin_activity_site"
save "${SITE_BASE}/stat/syslog"                                 "syslog"
save_post "${SITE_BASE}/stat/ips/event" \
  "{\"_limit\":${EVENT_LIMIT}}"                                "ips_events"

# ══════════════════════════════════════════════════════════════════════════════
section "5 · Traffic statistics"
# ══════════════════════════════════════════════════════════════════════════════
save "${SITE_BASE}/stat/dashboard"                              "stat_dashboard"
save "${SITE_BASE}/stat/wan"                                    "stat_wan"
save "${SITE_BASE}/stat/routing"                                "stat_routing_active"
save "${SITE_BASE}/stat/portforward"                            "stat_portforward"
save "${SITE_BASE}/stat/speedtest-status"                       "speedtest_status"

save_post "${SITE_BASE}/stat/sitedpi" \
  '{"type":"by_app"}'                                          "dpi_by_app"
save_post "${SITE_BASE}/stat/sitedpi" \
  '{"type":"by_cat"}'                                          "dpi_by_category"
save_post "${SITE_BASE}/stat/stadpi" \
  '{"type":"by_app"}'                                          "dpi_clients_by_app"

save_post "${SITE_BASE}/stat/report/5minutes.site" \
  '{"attrs":["bytes","wan-tx_bytes","wan-rx_bytes","wlan_bytes","num_sta","lan-num_sta","wlan-num_sta","time"]}' \
  "report_5min_site"
save_post "${SITE_BASE}/stat/report/hourly.site" \
  '{"attrs":["bytes","wan-tx_bytes","wan-rx_bytes","wlan_bytes","num_sta","time"]}' \
  "report_hourly_site"
save_post "${SITE_BASE}/stat/report/daily.site" \
  '{"attrs":["bytes","wan-tx_bytes","wan-rx_bytes","wlan_bytes","num_sta","time"]}' \
  "report_daily_site"
save_post "${SITE_BASE}/stat/report/hourly.ap" \
  '{"attrs":["bytes","num_sta","channel","satisfaction","time"]}' \
  "report_hourly_ap"
save_post "${SITE_BASE}/stat/report/daily.ap" \
  '{"attrs":["bytes","num_sta","channel","satisfaction","time"]}' \
  "report_daily_ap"
save_post "${SITE_BASE}/stat/report/5minutes.gw" \
  '{"attrs":["wan-tx_bytes","wan-rx_bytes","wan-tx_packets","wan-rx_packets","time","mem","cpu","loadavg_5"]}' \
  "report_5min_gateway"
save_post "${SITE_BASE}/stat/report/hourly.gw" \
  '{"attrs":["wan-tx_bytes","wan-rx_bytes","time","mem","cpu","loadavg_5"]}' \
  "report_hourly_gateway"
save_post "${SITE_BASE}/stat/report/daily.gw" \
  '{"attrs":["wan-tx_bytes","wan-rx_bytes","time","mem","cpu"]}' \
  "report_daily_gateway"
save_post "${SITE_BASE}/stat/report/5minutes.sw" \
  '{"attrs":["rx_bytes","tx_bytes","rx_errors","tx_errors","time"]}' \
  "report_5min_switch"

# ══════════════════════════════════════════════════════════════════════════════
section "6 · RF & Wireless"
# ══════════════════════════════════════════════════════════════════════════════
save_post "${SITE_BASE}/stat/rogueap" \
  '{"within":24}'                                              "rogue_aps_24h"
save "${SITE_BASE}/stat/spectrumscan"                           "spectrum_scan"

# ══════════════════════════════════════════════════════════════════════════════
section "7 · Discovery & Topology"
# ══════════════════════════════════════════════════════════════════════════════
save "${SITE_BASE}/stat/discovery"                              "l2_discovery"
save "${SITE_BASE}/stat/lldp"                                   "lldp_neighbors"
save "${SITE_BASE}/rest/tag"                                    "device_tags"
save "${SITE_BASE}/stat/dynamicdns"                             "dynamicdns_status"
save "${SITE_BASE}/rest/dynamicdns"                             "dynamicdns_config"

# ══════════════════════════════════════════════════════════════════════════════
section "8 · Guest portal & Hotspot"
# ══════════════════════════════════════════════════════════════════════════════
save "${SITE_BASE}/stat/guest"                                  "guest_sessions"
save "${SITE_BASE}/stat/voucher"                                "vouchers_stat"
save "${SITE_BASE}/rest/voucher"                                "vouchers"
save "${SITE_BASE}/rest/hotspotop"                              "hotspot_operators"
save "${SITE_BASE}/stat/payment"                                "guest_payments"

# Guest portal uses a different URL root — no /proxy/network prefix
GUEST_TMP="$(mktemp)"
if api_get "/guest/s/${UNIFI_SITE}/hotspotconfig" "$GUEST_TMP"; then
  pretty "$GUEST_TMP" > "${OUTPUT_DIR}/hotspot_config.json"
  ok "hotspot_config" "$(record_count "${OUTPUT_DIR}/hotspot_config.json")"
  FETCHED=$((FETCHED + 1))
else
  skip "hotspot_config" "guest portal not enabled"
  SKIPPED=$((SKIPPED + 1))
fi
rm -f "$GUEST_TMP"

GUEST_TMP2="$(mktemp)"
if api_get "/guest/s/${UNIFI_SITE}/hotspotpackages" "$GUEST_TMP2"; then
  pretty "$GUEST_TMP2" > "${OUTPUT_DIR}/hotspot_packages.json"
  ok "hotspot_packages" "$(record_count "${OUTPUT_DIR}/hotspot_packages.json")"
  FETCHED=$((FETCHED + 1))
else
  skip "hotspot_packages" "guest portal not enabled"
  SKIPPED=$((SKIPPED + 1))
fi
rm -f "$GUEST_TMP2"

# ══════════════════════════════════════════════════════════════════════════════
section "9 · RADIUS & Auth"
# ══════════════════════════════════════════════════════════════════════════════
save "${SITE_BASE}/rest/radiusprofile"                          "radius_profiles"
save "${SITE_BASE}/rest/account"                                "radius_accounts"
save "${SITE_BASE}/stat/radius"                                 "radius_stats"

# ══════════════════════════════════════════════════════════════════════════════
section "10 · Traffic rules (v2 API)"
# ══════════════════════════════════════════════════════════════════════════════
save "${BASE}/v2/api/site/${UNIFI_SITE}/trafficrules"           "trafficrules_v2"
save "${BASE}/v2/api/site/${UNIFI_SITE}/trafficroutes"          "trafficroutes_v2"
save "${BASE}/v2/api/site/${UNIFI_SITE}/firewall/zone"          "firewall_zones"
save "${BASE}/v2/api/site/${UNIFI_SITE}/firewall/zone-policy"   "firewall_zone_policies"

# ══════════════════════════════════════════════════════════════════════════════
section "11 · Granular Settings"
# ══════════════════════════════════════════════════════════════════════════════
for key in mgmt connectivity snmp ntp rsyslogd country locale \
           guest_access network_optimization usg auto_speedtest \
           alerting email broadband super_fwupdate provider_capabilities \
           ips dpi dns_shield teleport; do
  save "${SITE_BASE}/rest/setting/${key}" "setting_${key}" || true
done

# ══════════════════════════════════════════════════════════════════════════════
section "12 · VPN"
# ══════════════════════════════════════════════════════════════════════════════
save "${SITE_BASE}/rest/vpnclient"                              "vpn_clients"
save "${SITE_BASE}/rest/vpnserver"                              "vpn_servers"
save "${BASE}/v2/api/site/${UNIFI_SITE}/teleport"               "teleport_config"
save "${BASE}/v2/api/site/${UNIFI_SITE}/vpn-client"             "vpn_client_v2"
save "${BASE}/v2/api/site/${UNIFI_SITE}/vpn-server"             "vpn_server_v2"

# ══════════════════════════════════════════════════════════════════════════════
section "13 · Firmware & System"
# ══════════════════════════════════════════════════════════════════════════════
save "${BASE}/api/system"                                       "system_info"
save_post "${SITE_BASE}/cmd/devmgr" \
  '{"cmd":"speedtest-status"}'                                 "speedtest_cmd_status"

# ── Logout ────────────────────────────────────────────────────────────────── #
log ""
log "Logging out..."
curl "${CF[@]}" -X POST "${UNIFI_HOST}/api/auth/logout" \
  -o /dev/null -w "" 2>/dev/null || true

# ── Summary ───────────────────────────────────────────────────────────────── #
printf '\n%s\n' "════════════════════════════════════════════════════════════"
printf '  Export complete  →  %s\n' "$OUTPUT_DIR"
printf '%s\n\n' "════════════════════════════════════════════════════════════"

total_records=0
for f in "${OUTPUT_DIR}"/*.json; do
  [[ -f "$f" ]] || continue
  c=$(record_count "$f")
  [[ "$c" =~ ^[0-9]+$ ]] && total_records=$((total_records + c)) || true
done

if [[ -d "${OUTPUT_DIR}/devices" ]]; then
  dev_count=$(find "${OUTPUT_DIR}/devices" -name "*.json" 2>/dev/null | wc -l | tr -d ' ')
  printf '  Per-device files  :  %s/devices/  (%s files)\n' "$OUTPUT_DIR" "$dev_count"
fi

printf '  Fetched           :  %s files\n' "$FETCHED"
printf '  Skipped           :  %s endpoints\n' "$SKIPPED"
printf '  Total records     :  %s\n' "$total_records"

if [[ ${#SKIPPED_LIST[@]} -gt 0 ]]; then
  printf '\n  Skipped endpoints:\n'
  for entry in "${SKIPPED_LIST[@]}"; do
    printf '    - %s\n' "$entry"
  done
fi

printf '\n'
