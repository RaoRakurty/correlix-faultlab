#!/usr/bin/env bash
# drill-W2-tunnel-flap.sh — CAMPAIGN_MATRIX W2: IPsec tunnel FLAP (AWS seam).
#
# Injects a flapping (not steady-state-down) tunnel fault on the AWS IPsec
# seam, entirely from the lab side (standing owner approval: reversible lab
# injection, no SSM, no cloud-side state touched).
#
# Mechanism per DOWN phase: insert a host-scoped iptables DROP toward the AWS
# NVA's public EIP (kills IKE UDP 500/4500 + ESP-in-UDP in one rule), then
# terminate the IKE SA once. The 20s charon watchdog keeps trying to re-init
# and FAILS while the rule is in — a clean hold-down, no terminate-loop bounce.
# UP phase: delete the rule; the watchdog restores the tunnel in <=20s.
#
# Expected RCA: sig.ent.cloud.ipsec-tunnel-down (raw IKE/DPD death, no
# cloud_change in-window), ipsec:<gw> control-plane observer + active-probe
# witness co-grounded; flap cycles represented as ONE recurring case (the W2
# validation question), window closing only after the final recovery.
set -uo pipefail

EIP="100.21.102.86"          # AWS NVA public EIP (tunnel outer dst)
IKE="aws"                    # swanctl IKE SA name on correlix-lab-vpn
GW="correlix-lab-vpn"
CYCLES="${W2_CYCLES:-4}"
DOWN_S="${W2_DOWN:-75}"      # > emitter 15s poll, > probe interval
UP_S="${W2_UP:-105}"
RULE=(-d "$EIP" -j DROP -m comment --comment "drill-W2-tunnel-flap")

log() { printf '[%s] %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }

unblock() { # idempotent: strip every copy of the drill rule
  while docker exec "$GW" iptables -C OUTPUT "${RULE[@]}" 2>/dev/null; do
    docker exec "$GW" iptables -D OUTPUT "${RULE[@]}"
  done
}
cleanup() {
  log "CLEANUP: removing drill rule (if present), letting watchdog restore"
  unblock
  sleep 30
  docker exec "$GW" swanctl --list-sas | grep -A1 '^aws' || true
}
trap cleanup EXIT

log "W2 START — $CYCLES cycles, down=${DOWN_S}s up=${UP_S}s, seam sm-f36b592d4e76 ($EIP)"
for i in $(seq 1 "$CYCLES"); do
  log "cycle $i/$CYCLES DOWN"
  docker exec "$GW" iptables -I OUTPUT "${RULE[@]}"
  docker exec "$GW" swanctl --terminate --ike "$IKE" --timeout 5 >/dev/null 2>&1
  sleep "$DOWN_S"
  log "cycle $i/$CYCLES UP"
  unblock
  sleep "$UP_S"
done
log "W2 END — final recovery phase"
