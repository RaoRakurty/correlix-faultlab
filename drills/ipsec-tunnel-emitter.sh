#!/usr/bin/env bash
# ipsec-tunnel-emitter.sh — the enterprise VPN gateway's IPsec/IKE tunnel-state
# telemetry, feeding sig.ent.cloud.ipsec-tunnel-down. Polls each seam's tunnel
# liveness from the gateway container (correlix-lab-vpn) and produces an
# ipsec_tunnel_status event to netops.cloud whenever a tunnel is DOWN (and one
# clear when it recovers). This is the lab stand-in for a strongSwan updown hook
# / swanctl poller shipping to the platform.
#
# Seam map (seam_id : remote-NVA-inside-IP : peer-OUTER-public-IP : region :
# CIDR : app-host-IPs behind it, space-separated). The app HOST IPs are carried
# as tokens so the tunnel-status signal co-grounds with the customer-path probes
# (whose entity is the app IP) — that shared token is what pairs the gateway
# control-plane witness with the independent probe witness → a CONFIRMED verdict.
# The OUTER IP feeds the underlay witness (owner directive 2026-07-13): the
# gateway pings the peer's public address OFF-tunnel (default route). Outer dead
# → the transport UNDER the tunnel is the root (ipsec_underlay_status, feeding
# sig.ent.middle-mile.ipsec-underlay-down); outer alive but tunnel dead → the
# fault is IKE/peer-side (ipsec-tunnel-down keeps ownership).
SEAMS=(
  "sm-f36b592d4e76:10.60.1.10:100.21.102.86:us-west-2:10.60.0.0/16:10.60.10.10 10.60.30.10"
  "sm-90375596da2d:10.61.2.10:20.9.199.16:westus2:10.61.0.0/16:10.61.10.10"
)
GW_CONTAINER="correlix-lab-vpn"
GW_ID="lab-vpn-edge"
KAFKA="netops-kafka-1"
INTERVAL="${IPSEC_EMIT_INTERVAL:-15}"
TENANT="${IPSEC_TENANT:-global}"

produce() { # $1=json
  printf '%s\n' "$1" | docker exec -i "$KAFKA" /opt/kafka/bin/kafka-console-producer.sh \
    --bootstrap-server localhost:9092 --topic netops.cloud >/dev/null 2>&1
}

declare -A LAST           # seam -> last tunnel state emitted (up|down)
declare -A LAST_UNDERLAY  # seam -> last underlay state emitted (up|down)
declare -A UNDER_MISSES   # seam -> consecutive failed outer pings

# A single lost ICMP echo over the internet middle-mile is routine (live-proven:
# Azure seam flapped down/up across one 20s poll on 2026-07-13 with the tunnel
# healthy throughout). Assert underlay DOWN only after N consecutive misses;
# recovery still reports on the first successful poll.
DOWN_POLLS="${UNDERLAY_DOWN_POLLS:-2}"

echo "ipsec-tunnel-emitter started (gw=$GW_ID, ${#SEAMS[@]} seams, ${INTERVAL}s, underlay witness ${UNDERLAY_WITNESS:-on})"
while true; do
  for row in "${SEAMS[@]}"; do
    IFS=: read -r seam remote outer region cidr apps <<<"$row"
    if docker exec "$GW_CONTAINER" ping -c1 -W2 "$remote" >/dev/null 2>&1; then
      state="up"
    else
      state="down"
    fi
    # Underlay witness: ping the peer's OUTER public address. This rides the
    # default route (never the tunnel), so it measures the transport UNDER the
    # tunnel. Outer dead while the tunnel dies → underlay is the root.
    if docker exec "$GW_CONTAINER" ping -c1 -W2 "$outer" >/dev/null 2>&1; then
      UNDER_MISSES[$seam]=0
      understate="up"
    else
      UNDER_MISSES[$seam]=$(( ${UNDER_MISSES[$seam]:-0} + 1 ))
      # below the debounce threshold: hold the last asserted state
      if [ "${UNDER_MISSES[$seam]}" -ge "$DOWN_POLLS" ]; then
        understate="down"
      else
        understate="${LAST_UNDERLAY[$seam]:-up}"
      fi
    fi
    # tokens = ONLY the app-host IPs behind the tunnel (shared with the probes).
    # The /16 CIDR is deliberately NOT a token: it over-grounds the event onto
    # every NVA flow-log object in the VPC (~310 objects in the C5 drill) and
    # drowns the case. $cidr stays in the seam map for documentation only.
    toks=""
    for ip in $apps; do toks="$toks${toks:+,}\"$ip\""; done

    # UNDERLAY_WITNESS=off disables the lane. Required until the cloud side
    # answers ICMP echo from the lab egress IP (AWS SG + Azure NSG rules,
    # owner-gated): without the allow rules the outer ping fails on HEALTHY
    # seams and this lane would assert a false underlay root forever.
    if [ "${UNDERLAY_WITNESS:-on}" = on ] && [ "${LAST_UNDERLAY[$seam]}" != "$understate" ]; then
      ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      sev=$([ "$understate" = down ] && echo crit || echo info)
      evt=$(printf '{"kind":"ipsec_underlay_status","tenant_id":"%s","resource_id":"%s","gateway_id":"%s","region":"%s","state":"%s","reason":"%s","severity":"%s","ts":"%s","entity_tokens":[%s],"attrs":{"state":"%s","seam_id":"%s","peer_outer":"%s"}}' \
        "$TENANT" "$seam" "$GW_ID" "$region" "$understate" \
        "$([ "$understate" = down ] && echo underlay_unreachable || echo underlay_reachable)" \
        "$sev" "$ts" "$toks" "$understate" "$seam" "$outer")
      produce "$evt"
      echo "[$ts] $seam underlay $understate -> emitted ($sev) peer_outer=$outer"
      LAST_UNDERLAY[$seam]="$understate"
    fi

    if [ "${LAST[$seam]}" != "$state" ]; then
      ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
      sev=$([ "$state" = down ] && echo crit || echo info)
      # reason distinguishes the layers for the operator: tunnel dead WITH the
      # outer path dead = underlay_unreachable; tunnel dead while the outer
      # path still answers = the peer/IKE itself (peer_unreachable).
      if [ "$state" = down ]; then
        reason=$([ "$understate" = down ] && echo underlay_unreachable || echo peer_unreachable)
      else
        reason=established
      fi
      evt=$(printf '{"kind":"ipsec_tunnel_status","tenant_id":"%s","resource_id":"%s","gateway_id":"%s","region":"%s","state":"%s","reason":"%s","severity":"%s","ts":"%s","entity_tokens":[%s],"attrs":{"state":"%s","seam_id":"%s","remote":"%s"}}' \
        "$TENANT" "$seam" "$GW_ID" "$region" "$state" "$reason" \
        "$sev" "$ts" "$toks" "$state" "$seam" "$remote")
      produce "$evt"
      echo "[$ts] $seam $state ($reason) -> emitted ($sev) tokens=[$toks]"
      LAST[$seam]="$state"
    fi
  done
  sleep "$INTERVAL"
done
