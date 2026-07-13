# Fault drills — dual-cloud lab → Correlix

Each drill has a ground-truth manifest (`drill-0NN-*.json`, HLD §11 schema: run_id,
expected_root_cause, expected_symptoms, started_at, recovered_at, observed).
All drills executed 2026-07-12 against the live lab; all recovered.

| # | Injection | Expected | Observed | Verdict |
|---|-----------|----------|----------|---------|
| 001 | `docker stop postgres` on AWS data-host | shared DB dependency breaks store+report+booking | `cloud_health` signals in **15 s** (journey=crit, store-api/booking-service=high); correlation object `sig.ent.cloud.private-connectivity-down` conf 0.5 **suspected**, affected = `[booking-service, journey, store-api]` — one object, three apps, correct blast radius | ✅ PASS |
| 002 | Revoke data-SG :5432 ingress from app-SG (AWS) | policy denies flow; path exists | store → 503; CloudTrail `RevokeSecurityGroupIngress` → `cloud_change`; correlation object carries **`sg-043e50b6c1a1430ec` AND the failing apps together** — config change tied to telemetry onset (HLD §13 "cloud control plane" row) | ✅ PASS |
| 003 | `systemctl stop strongswan` on Azure NVA (seam kill) | Azure blind, AWS unaffected, seam implicated | Azure unreachable; **AWS tunnel stayed ESTABLISHED** (blast radius bounded by the seam); lab watchdog retried every 20 s and **reconnected automatically** when the peer came back (308 s) | ✅ PASS |

## Findings worth keeping

1. **Verdict tier is correctly `suspected`, not `confirmed`.** The engine's independence gate
   treats all cloud evidence as ONE vantage (`observer_id = cloud:<account>:<region>`), so a
   cloud-only picture can never self-confirm. Confirmation needs a second observer
   (active probe / underlay / firewall). This is by design (`cloud_producers.py:9-18`) and it
   is the honest answer — but it means **an active prober inside each VPC/VNet is the next
   build item** if we want CONFIRMED cloud verdicts.
2. **Signature naming is misleading, not wrong.** App-level cloud faults currently ground onto
   `sig.ent.cloud.private-connectivity-down` because it is the only catalog signature whose
   required modalities (`control_plane` + `cloud_health/cloud_flow_log`) the cloud lane
   satisfies. Correlation is right (right objects, right blast radius); the *label* would read
   wrong to a NOC. Needs a `sig.ent.cloud.app-dependency-down` catalog entry.
3. **Out-of-band recovery trap (operational).** Both NVAs are reachable ONLY through the tunnel
   they terminate. When the tunnel dies, SSH dies with it. Recovery must go through the cloud
   control plane (`az vm run-command` / AWS SSM). Verified working — but SSM's agent also needs
   egress, so on AWS the D4 route is what keeps that door open.
4. **Cost control fired for real.** The 08:00 UTC auto-stop scheduler stopped both AWS hosts
   mid-drill (mistaken at first for collateral damage). HLD acceptance criterion COST-01
   verified by accident. Window moved to 12:00 UTC.
5. **CloudTrail lag is ~10 min** for management events — fine for RCA, useless for real-time
   alerting. Flow-log REJECTs (S3, 1-min aggregation) and app logs (seconds) carry the fast lane.
6. **SSM heartbeats polluted the change lane** (`UpdateInstanceInformation` every ~30 s per
   host). Filtered in the poller (`TRAIL_EXCLUDE`).
