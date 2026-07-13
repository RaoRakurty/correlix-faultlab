#!/usr/bin/env bash
# cloud-host-devices.sh — idempotently (re-)registers the fault-lab cloud app
# hosts as tenant-"global" devices in Correlix inventory.
#
# WHY THIS EXISTS: the correlation engine stamps probe/synthetic signals with
# tenant_for(<target>) from /data/enrichment/device_tenant.csv, which the API
# projects from DEVICE INVENTORY every 60 s. The cloud/ipsec lanes run as
# tenant "global"; without these device rows the probes to the cloud hosts stay
# UNTAGGED ("" tenant) and can never co-ground with the ipsec/cloud evidence
# (run_window never correlates across tenants) — which is exactly why C5's
# verdict was stuck at "suspected". Manual devices are held in the API's
# in-memory discovery cache and DO NOT survive an api restart (platform gap,
# reported 2026-07-12), so this script runs from cron every 5 minutes.
set -euo pipefail

API="${CORRELIX_API:-http://localhost:8000}"
USER="${CORRELIX_USER:-admin}"
PASS="${CORRELIX_PASS:?set CORRELIX_PASS (stack admin password)}"

TOK=$(curl -s -X POST "$API/api/auth/login" -H 'Content-Type: application/json' \
  -d "{\"username\":\"$USER\",\"password\":\"$PASS\"}" \
  | python3 -c 'import sys,json;print(json.load(sys.stdin)["token"])')

have=$(curl -s "$API/api/devices" -H "Authorization: Bearer $TOK")

register() { # id name address
  if ! grep -q "\"$3\"" <<<"$have"; then
    curl -s -X POST "$API/api/devices" -H "Authorization: Bearer $TOK" \
      -H 'Content-Type: application/json' \
      -d "{\"id\":\"$1\",\"name\":\"$2\",\"address\":\"$3\",\"tenant_id\":\"global\",\"type\":\"cloud-gw\",\"source\":\"manual\",\"labels\":{\"role\":\"cloud-app-host\",\"lab\":\"faultlab\"}}" >/dev/null
    echo "registered $2 ($3 -> tenant global)"
  fi
}

register manual-aws-app-host-01   correlix-aws-app-host-01   10.60.10.10
register manual-aws-data-host-01  correlix-aws-data-host-01  10.60.30.10
register manual-azure-app-host-01 correlix-azure-app-host-01 10.61.10.10
