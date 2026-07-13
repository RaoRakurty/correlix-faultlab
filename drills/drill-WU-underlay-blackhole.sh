#!/usr/bin/env bash
# drill-WU-underlay-blackhole.sh — validation drill for the underlay-root +
# causal-cascade feature (NetOps 4d08264). Sustained blackhole of ALL traffic
# to the AWS NVA EIP: kills the outer ICMP witness AND IKE/ESP in one rule, so
# the emitter sees underlay_unreachable while the tunnel dies → the engine must
# root the case on sig.ent.middle-mile.ipsec-underlay-down (owner=isp) with the
# tunnel + apps as CASCADE rungs, not as independent roots.
#
# Prereq: cloud-side ICMP echo allow from the lab egress (207.47.61.83/32) —
# AWS sgr-0976ebee9af5dcee7 + Azure NSG rule icmp-underlay-witness, both
# applied 2026-07-13 (owner-approved) — and the emitter running with the
# underlay witness ON (default).
set -euo pipefail

EIP="${EIP:-100.21.102.86}"   # AWS NVA public EIP (tunnel outer dst)
GW="${GW:-correlix-lab-vpn}"  # host-net gateway container (NET_ADMIN)
DOWN_S="${DOWN_S:-240}"       # blackhole hold (s) — long enough for DPD death
RULE=(-d "$EIP" -j DROP -m comment --comment "drill-WU-underlay-blackhole")

log() { echo "[$(date -u +%FT%TZ)] $*"; }

cleanup() {
  while docker exec "$GW" iptables -C OUTPUT "${RULE[@]}" 2>/dev/null; do
    docker exec "$GW" iptables -D OUTPUT "${RULE[@]}"
  done
}
trap cleanup EXIT

log "WU START — underlay blackhole ${DOWN_S}s, seam sm-f36b592d4e76 ($EIP)"
docker exec "$GW" iptables -I OUTPUT "${RULE[@]}"
log "blackhole IN (outer ICMP + IKE/ESP all dropped)"
sleep "$DOWN_S"
cleanup
log "blackhole OUT — watchdog will re-initiate within 20s"
