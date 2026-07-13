# Layered Fault Campaign — Dual-Cloud RCA Hardening

Purpose: inject faults **layer by layer** (cloud → carrier/WAN → LAN), validate that RCA
renders the correct **failure path (spine), owner, and seam**, and where a signature is
missing, **create it**. Grounded in three research catalogs (cloud 22 modes, WAN/BGP/IPsec 15,
LAN 12) synthesized 2026-07-12 and mapped to our 85 enabled signatures.

**Lab injection points**
- AWS us-west-2: app-host 10.60.10.10, data-host 10.60.30.10, NVA 10.60.1.10 (strongSwan). SG/route/IAM via `aws` CLI (~/.aws), in-host via SSM.
- Azure westus2: app+data 10.61.10.10, NVA 10.61.2.10. NSG/route via `az`, in-host via `az vm run-command`.
- Seam edge: `correlix-lab-vpn` on .122 (XFRM if_id 60→AWS, 61→Azure); dual IPsec + watchdog.
- LAN: clab fabric on .120 (leaf1-4, lan-sw1/2, wan-r2, dmz-fw) + `lan-vantage` prober (172.40.40.200).
- Vantages: `prober` (co-located, 10.70.245.122) + `lan-vantage-1` (client 172.40.40.92) → **two independent observers now, so cloud verdicts can reach CONFIRMED** (prior 4 drills were stuck "suspected", single vantage).

**Validation per drill** (§ acceptance): (1) a correlation object forms with the right blast radius;
(2) its **signature label** matches the fault class (not a near-miss); (3) the RCA **spine** renders the
failure path with correct **owner** + **seam**; (4) verdict tier is honest (confirmed only with ≥2 vantages).
A drill FAILS validation if the label is wrong, the spine mis-attributes the layer, or the seam is wrong →
root-cause the engine and, if the class has no signature, create one.

---

## READINESS (blockers before cloud wave)
- **R1. Cloud apps DOWN** — app ports 8080/80 closed on 10.60.10.10 & 10.61.10.10; `cloud_health` stale since 08:34Z, `change_audit` stale since 13:49Z. Hosts up, tunnels up, flow_logs flowing. **Must restart the app compose on both cloud hosts before any cloud drill** (no app = no symptom to correlate).
- **R2. cloud_health lane** must return to `flowing` (verify `/api/cloud/ingestion`) before cloud drills.

---

## LAYER 1 — CLOUD (inject first)

| # | Drill | Injection (reversible) | Expected signature | Owner / Seam | Coverage |
|---|-------|------------------------|--------------------|--------------|----------|
| C1 | DB dependency down | `docker stop` postgres on data-host | `cloud.app-dependency-down` | cloud-app / app→data edge | ✅ HAVE (shipped 5f1f412; re-validate now = CONFIRMED w/ 2 vantages) |
| C2 | Cache down → stampede | `docker stop` redis on data-host | `cloud.app-dependency-down` | cloud-app / app→data edge | ✅ HAVE |
| C3 | SG ingress revoke | `aws ec2 revoke-security-group-ingress` :app from client CIDR | `cloud.sg-nacl-block` | security-config / ingress edge | ✅ HAVE (drill-002) |
| C4 | Route blackhole | `aws ec2 replace-route` onprem CIDR → detached ENI | `cloud.route-table-blackhole` | cloud-network / routed edge | ✅ HAVE |
| C5 | NVA / tunnel down | `systemctl stop strongswan` on NVA | `cloud.private-connectivity-down` | cloud-network / IPsec seam | ✅ HAVE (drill-003) |
| C6 | App-process crash | `systemctl stop app2` (kill, RST not timeout) | **`cloud.app-process-crash`** | cloud-app / no seam | ❌ **GAP → create** (discriminator: HTTP RST + ICMP-host OK + no FLOW REJECT) |
| C7 | Bad config-change → degradation | SSM write bad config + reload; CloudTrail-visible | **`cloud.config-change-induced`** | cloud-app / change→effect seam | ❌ **GAP → create** (highest-value: `cloud_change` ≤10min BEFORE health/probe degrade) |
| C8 | Instance stop / host down | `aws ec2 stop-instances` app-host | **`cloud.instance-stopped`** | cloud-provider / no seam | ❌ **GAP → create** (ICMP+HTTP+HEALTH all dark + INV=stopped; vs C5 by blast radius) |
| C9 | Conn-pool exhaustion (brownout) | toxiproxy latency / pool cap=1 + tgen load | **`cloud.connection-pool-exhaustion`** | cloud-app / app→data edge | ❌ **GAP → create** (probe success-RATE 0<r<1; NOT binary) |
| C10 | Cert expiry (TLS) | swap app/toxiproxy cert w/ expired self-signed | `app.tls-cert-expired` | cloud-app / no seam | ✅ HAVE (needs TLS-verifying probe) |
| C11 | DNS resolution failure | `iptables DROP udp/53` on host | `cloud.private-dns-ruleset-gap` | cloud-network / resolution edge | ✅ HAVE (works-by-IP/fails-by-name) |
| C12 | SNAT/port exhaustion (egress) | shrink `ip_local_port_range` on NVA + egress load | `security.nat-snat-exhaustion` | cloud-network / egress-NVA edge | ✅ HAVE |
| C13 | MTU blackhole (tunnel) | lower tun MTU + drop large DF | `wan-edge.tunnel-mtu-blackhole` | cloud-network / IPsec seam | ✅ HAVE (needs large-payload probe) |

**Cloud gaps → new signatures:** C6 app-process-crash, C7 config-change-induced, C8 instance-stopped, C9 connection-pool-exhaustion.
**Deferred (need new ingest lane, robustness build):** IAM/throttling (data-plane CloudTrail), disk-full/CPU-steal/clock-skew (host-metric lane), Azure flow/change corroboration (NSG flow logs + Activity Log).

---

## LAYER 2 — CARRIER / WAN / BGP / IPsec

| # | Drill | Injection | Expected signature | Owner / Seam | Coverage |
|---|-------|-----------|--------------------|--------------|----------|
| W1 | IPsec rekey/lifetime mismatch (periodic) | mismatch P2 lifetime on NVA; drop every ~3600s | `wan-edge.ipsec-rekey-mismatch` | enterprise/cloud cfg / VPN seam | ✅ HAVE |
| W2 | Tunnel flap | `ipsec down;sleep;up` loop on NVA | `cloud.private-connectivity-down` (flapping) | VPN seam | ✅ HAVE (temporal recurrence) |
| W3 | BGP session down / flap | flap BGP over tunnel (if BGP configured) | `wan-edge.bgp-peer-flap` | VPN seam | ✅ HAVE |
| W4 | Carrier brownout (loss/latency) | `tc netem` loss+delay on lab-vpn egress | `middle-mile.physical-degradation` / `dia-egress-latency` | carrier / DIA seam | ✅ HAVE (partial, probe-only) |
| W5 | Last-mile flap | `tc`/link flap on egress, ~90s period | `middle-mile.lastmile-circuit-flap` | carrier / DIA seam | ✅ HAVE |
| W6 | MTU/PMTUD blackhole | MSS clamp off + drop large DF on tunnel | `wan-edge.tunnel-mtu-blackhole` | cfg / VPN seam | ✅ HAVE |
| W7 | Silent route withdrawal | stop advertising a prefix | `middle-mile.private-interconnect-missing-prefix` | VPN/DX seam | ✅ HAVE (prefix-count baseline) |
| W8 | Max-prefix teardown | advertise > max-prefix → Cease 6/1 latching | **`wan-edge.bgp-maxprefix-teardown`** | enterprise cfg / VPN seam | ❌ **GAP → create** (breaker-vs-fault; staggered both tunnels) |
| W9 | Flap-damping after-effect | flap 10min → heal → prefix still suppressed | **`wan-edge.bgp-route-damping-suppressed`** | enterprise cfg / VPN seam | ❌ **GAP → create** (fault outlives cause; up to 60min) |
| W10 | ECMP asymmetric return drop | route return via other NVA (stateful drop) | **`wan-edge.ecmp-asymmetric-return-drop`** | enterprise CGW / VPN seam | ❌ **GAP → create** (per-flow 5-tuple determinism) |

**WAN gaps → new signatures:** W8 max-prefix-teardown, W9 damping-suppressed, W10 ecmp-asymmetric-return-drop.
**Cross-layer validation:** tunnel-UP/BGP-DOWN and BGP-UP/data-plane-dead must NOT be blamed on carrier (probe-corroboration is the arbiter).

---

## LAYER 3 — LAN (user cannot reach cloud app; blame LAN, not cloud)

| # | Drill | Injection (clab .120) | Expected signature | Owner | Coverage |
|---|-------|------------------------|--------------------|-------|----------|
| L1 | Access port down | shut client port on lan-sw | `access.local-link-fault` | LAN access | ✅ HAVE |
| L2 | STP loop / broadcast storm | create L2 loop | `access.stp-loop-broadcast-storm` | LAN L2 | ✅ HAVE |
| L3 | STP TCN churn | flap uplink → TCN bursts | `access.stp-topology-change` | LAN L2 | ✅ HAVE |
| L4 | MAC flap | dup MAC on two ports | `access.mac-flap` | LAN L2 | ✅ HAVE |
| L5 | HSRP/VRRP flap | flap FHRP hello | `access.fhrp-failover` / `fhrp-split-brain` | LAN L3 | ✅ HAVE |
| L6 | DHCP exhaustion | exhaust scope | `access.dhcp-scope-exhaustion` | LAN services | ✅ HAVE |
| L7 | DNS resolver down/slow | break resolver for cloud FQDN | `access.dns-local-resolver-failure` | LAN services | ✅ HAVE (#1 blame-the-cloud) |
| L8 | VLAN trunk prune | remove VLAN from uplink trunk | `access.vlan-trunk-mismatch` | LAN L2 | ✅ HAVE |
| L9 | PMTUD blackhole (LAN) | drop large DF + block ICMP frag-needed | `access.pmtud-blackhole` | LAN L3 | ✅ HAVE |
| L10 | Duplicate IP / ARP flux | dup gateway IP | `access.dupip-arp-flux` | LAN L3 | ✅ HAVE |
| L11 | LAG member blackhole | one bundle member up-but-blackholing | **`access.lag-member-blackhole`** | LAN L2 | ❌ **GAP → create** (per-flow hash blackhole; no down alarm) |
| L12 | NTP skew → auth break | skew host clock >5min | **`access.ntp-clock-skew`** | LAN services | ❌ **GAP → create** (transport OK, auth fails) |
| L13 | 802.1X / RADIUS down | stop RADIUS | **`access.dot1x-radius-failure`** | LAN security | ❌ **GAP → create** (all-users = infra; staggered onset) |
| L14 | LAN egress ACL blocks one app | ACL deny app CIDR on egress | **`security.lan-egress-acl-block`** | LAN security | ❌ **GAP → create** (blast radius = exactly one cloud app) |
| L15 | Uplink microburst congestion | tgen burst on uplink | **`access.uplink-microburst`** | LAN capacity | ❌ **GAP → create** (ifOutDiscards at moderate util) |

**LAN gaps → new signatures:** L11 lag-member-blackhole, L12 ntp-clock-skew, L13 dot1x-radius-failure, L14 lan-egress-acl-block, L15 uplink-microburst.

---

## Signature gap summary (14 to create)
Cloud (4): app-process-crash, config-change-induced, instance-stopped, connection-pool-exhaustion.
WAN (3): bgp-maxprefix-teardown, bgp-route-damping-suppressed, ecmp-asymmetric-return-drop.
LAN (5): lag-member-blackhole, ntp-clock-skew, dot1x-radius-failure, lan-egress-acl-block, uplink-microburst.
Cross-cutting discriminators to encode (from research): RST-vs-timeout, HEALTH-OK-while-probe-fails,
REJECT-at-dest-vs-traceroute-dies, blast-radius shape, CHANGE→effect adjacency, periodicity detection,
per-flow-hash determinism, fault-outlives-cause (damping).

## New ingest lanes (full robustness build — separate cost-flagged slices)
1. **Host-resource metric lane** (disk/inode/CPU/CPU-credits/mem/conntrack/NTP-offset) — unblocks disk-full, CPU-steal, SNAT-visibility, clock-skew. Highest-leverage gap.
2. **Second in-VPC probe vantage** — moves cloud verdicts suspected→confirmed (partly delivered via lan-vantage; a true in-VPC prober confirms from the cloud side).
3. **Azure NSG flow logs + Activity Log** — gives Azure the FLOW/CHANGE corroboration AWS has.
4. **Payload-size + directional probes** — unblocks MTU-blackhole and asymmetric-route detection.
5. **CloudTrail data-plane events** (selective) — unblocks throttling / IAM AccessDenied.
6. **Richer cloud app topology** — LB + DNS + multi-tier so LB/ingress and cascade drills have real components.
