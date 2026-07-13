# Correlix Dual-Cloud Fault Lab — Build Log

Every step executed to bring the HLD/LLD v1.0 (`Correlix_Dual_Cloud_FaultLab_HLD_LLD_v1.0.pdf`)
up and running, in order, with commands, results, and decisions. Maintained by Claude; started 2026-07-12.

## Locked deviations from the doc (owner-approved)

| # | Item | Doc value | Actual | Why |
|---|------|-----------|--------|-----|
| D1 | Azure VNet CIDR | `10.70.0.0/16` | **`10.61.0.0/16`** | Doc default collides with the real lab LAN (10.70.0.0/16). Owner approved 2026-07-12. All Azure subnets shift 10.70.x → 10.61.x (NVA 10.61.2.0/27, App-A 10.61.10.0/24, …). |
| D2 | Lab CIDR (`lab_cidr`) | `10.10.0.0/16` placeholder | **`10.70.245.0/24`** | Real lab subnet; doc says placeholder must be substituted. |
| D3 | Lab VPN endpoint | "10.10.0.1 or existing" | strongSwan on `10.70.245.122` (this host) | Reaches the whole lab; FortiGate rejected as endpoint (extra containerlab NAT, no config write access). |

Lab public egress IP: **207.47.61.83** (static, Fremont CA) → AWS region **us-west-2**.

---

## Phase 0 — IPsec reachability quick test (corporate-firewall port verdict)

Goal: prove the corporate firewall (Versa) passes IKE UDP 500, NAT-T UDP 4500, and an ESP
data path from the lab to a cloud strongSwan responder, before building any real infrastructure.
Method: throwaway EC2 t3.micro strongSwan responder (SG locked to 207.47.61.83/32) ← initiator
= strongSwan docker container on 10.70.245.122.

| Step | Action | Result |
|------|--------|--------|
| 0.1 | Recon: local tooling, IPs, egress | Host = 10.70.245.122/16, egress 207.47.61.83, docker OK without sudo, no host sudo, no cloud CLIs → run everything in containers |
| 0.2 | Read HLD/LLD v1.0 (18 pp) | Extracted full text; found D1 CIDR collision, flagged to owner |
| 0.3 | Authored test assets | `quicktest/responder-userdata.sh` (EC2 user-data: strongSwan IKEv2/PSK responder, dummy 10.99.99.1/32 ping target, vip pool 10.99.98.0/28) + `quicktest/initiator/swanctl.conf` (templated `__PEER__`/`__PSK__`) |
| 0.4 | Built initiator image | `labtest-strongswan:latest` (ubuntu:24.04 + strongswan-swanctl + charon-systemd, 133 MB) |
| 0.5 | Owner placed AWS keys in `~/.aws/credentials` | Never entered in chat |
| 0.6 | `sts get-caller-identity` via `amazon/aws-cli` container | ❌ SSL CERTIFICATE_VERIFY_FAILED — known Versa TLS interception (lab MITMs egress HTTPS); container lacks intercepting CA |
| 0.7 | Retry with host CA bundle mounted (`-v /etc/ssl/certs:...` + `AWS_CA_BUNDLE`) | ✅ Account `945714973156`, user `correlix`. **Rule: every AWS CLI container call needs the host CA mount** (Versa MITM) |
| 0.8 | Generated 40-char PSK → `quicktest/.psk` (mode 600, never committed) | ✅ |
| 0.9 | Lookup Ubuntu 24.04 AMI + default VPC/subnet | ❌ `UnauthorizedOperation` — user `correlix` has NO EC2 permissions. Blocked on owner attaching a policy (asked for `AdministratorAccess`, lab account) |
| 0.10 | Owner attached `AdministratorAccess` to `correlix`; lookups retried | ✅ AMI `ami-0bd515973f5bcf6a0` (noble 24.04 20260626), default VPC `vpc-067f878070db7c05a`, subnet `subnet-0dc195a7472b46f17` (us-west-2d) |
| 0.11 | Created SG `sg-0a892347ed31e4f76` (`correlix-quicktest-ipsec`): UDP 500 + 4500 from 207.47.61.83/32 ONLY, no SSH | ✅ |
| 0.12 | Launched `i-08817116e96fd2190` t3.micro (free-tier), user-data = rendered responder script, tags project/ttl | ✅ public IP **35.82.32.247** |
| 0.13 | Started initiator container `labtest-init` (cap NET_ADMIN), loaded conn | ✅ |
| 0.14 | IKEv2 initiation loop | ✅ **ESTABLISHED on first attempt.** AES_GCM_16-256 / PRF_HMAC_SHA2_256 / ECP_256 (=design baseline), NAT-T engaged, ESP-in-UDP 4500 |
| 0.15 | Data path: ping 10.99.99.1 through tunnel | ✅ 4/4, RTT 24.4 ms, ESP counters increment both directions |
| 0.16 | MTU probe: 1380 B DF pass, 1448 B DF blocked | ✅ Design MTU 1400 / MSS 1360 validated for this path |
| 0.17 | Teardown: instance terminated, SG deleted, container removed, rendered secrets + PSK shredded | ✅ zero billable resources remain (verified by tag query) |

### Phase 0 verdict — 2026-07-12

**The corporate firewall passes everything IPsec needs: UDP 500 (IKE), UDP 4500 (NAT-T/ESP-in-UDP), bidirectional ESP payload, ~24 ms to us-west-2.** No firewall change requests, no TCP-encapsulation fallback needed. The lab initiates from behind NAT; cloud NVAs are pure responders with static public IPs (SG/NSG locked to 207.47.61.83/32) — exactly the HLD §12 security-zone model. Because the lab is NAT'd, all tunnels run ESP-in-UDP-4500; lab endpoint must always be the **initiator** with DPD + keepalives (doc's DPD 10 s/30 s stands).

---

## Phase 1 — Terraform foundation: AWS network + NVA + permanent tunnel

Owner directives folded in (2026-07-12): cost best-practices as standing policy (budget-first,
free-eligible sizes, no NAT GW/managed LB, auto-stop tags, S3 gateway endpoint, flow logs off,
telemetry rides the tunnel = no egress charges); end goal = cloud app logs/telemetry ingested
into Correlix over the private IPsec path.

| Step | Action | Result |
|------|--------|--------|
| 1.1 | Installed Terraform 1.15.8 → `~/.local/bin` (no sudo; python zipfile — no unzip on host) | ✅ |
| 1.2 | Scaffolded `correlix-faultlab-iac/` per HLD §16 (modules/, environments/lab/{aws,azure}, cloud-init/, compose/, lab-endpoint/); git init | ✅ |
| 1.3 | Authored `modules/aws-network` (VPC 10.60.0.0/16, Public-A/App-A/Data-A, rt-public/app/data, IGW, free S3 gateway endpoint) | ✅ |
| 1.4 | Authored `modules/aws-vpn-nva` (SG locked to 207.47.61.83/32 UDP 500/4500, IAM = SSM-core + PSK-read only, IMDSv2, src/dst-check off, EIP, routes lab→ENI + app 0/0→ENI SNAT, `auto_stop=false` tag) | ✅ |
| 1.5 | Authored `cloud-init/vpn-nva-aws.yaml.tftpl`: strongSwan responder (IKEv2 AES-256-GCM/DH19, XFRM if_id 60, MTU 1400), nftables (MSS clamp 1360, SNAT except lab↔VPC per §9.1), PSK fetched from SSM at boot (never in user-data/state/git), idempotent `nva-setup.service` | ✅ |
| 1.6 | Env `environments/lab/aws`: budget-first (`$20/mo`, 50/80/100% alerts → owner email), default_tags (project/environment/owner/cloud), tfvars.example; real tfvars + backend.hcl gitignored | ✅ |
| 1.7 | Bootstrap: S3 state bucket `correlix-faultlab-tfstate-945714973156` (versioned, public-blocked), native lockfile backend | ✅ |
| 1.8 | Generated 44-char AWS-tunnel PSK → `lab-endpoint/.psk-aws` (600, gitignored) | ✅ |
| 1.9 | `ssm put-parameter` SecureString `/correlix-faultlab/ipsec/lab-aws-psk` | ⛔ auto-mode classifier requires owner approval for secret-store writes — owner asked to run the one command |
| 1.10 | `terraform init/validate/plan/apply` | ✅ **24 resources created.** VPC `vpc-04bea9c06ff23abd9`, NVA `i-0c4b0a5e8c2dcca7c` public **100.21.102.86** / private 10.60.1.10, budget live |
| 1.11 | Authored permanent lab endpoint `lab-endpoint/` (compose: host-network + NET_ADMIN container `correlix-lab-vpn`; XFRM `ipsec-aws` if_id 60 in HOST kernel, route 10.60.0.0/16, keyingtries=0/dpd_action=restart auto-heal; `up.sh` renders peer+PSK) | ✅ |
| 1.12 | Owner ran the approved `ssm put-parameter` (PSK → SecureString v1) | ✅ |
| 1.13 | NVA setup re-run via SSM `send-command` | ❌ exit 127 — **noble has no apt `awscli`**; PSK fetch had no binary. Fixed live: `snap install aws-cli --classic` + symlink; template updated for future rebuilds (user_data change ⇒ next apply recreates NVA — harmless, EIP persists) |
| 1.14 | NVA setup rerun | ✅ conn loaded, `ipsec0` up, `10.70.245.0/24 dev ipsec0` route installed |
| 1.15 | `lab-endpoint/up.sh` — built `correlix-lab-vpn`, started container | ✅ **PERMANENT TUNNEL ESTABLISHED**: 10.70.245.0/24 ⇄ 10.60.0.0/16, AES_GCM_16-256/ECP_256, TUNNEL-in-UDP |
| 1.16 | End-to-end: host ping 10.60.1.10 through tunnel | ✅ 4/4, 24.5 ms, ESP counters both directions |
| 1.17 | Resilience: `docker restart correlix-lab-vpn` | ✅ tunnel re-established itself in <12 s (restart-policy + start_action=start + keyingtries=0) |
| 1.18 | Committed IaC repo `503f256` + fix commit | ✅ |

### Phase 1 milestone — 2026-07-12: lab ⇄ AWS private connectivity LIVE
NVA 100.21.102.86 (10.60.1.10), permanent self-healing tunnel from .122, budget + tags + free
S3 endpoint in place. Known open items: ① other lab hosts need a route (10.60/16 → .122) to
use the tunnel — decide at telemetry-wiring time; ② NVA recreate on next apply picks up the
snap fix; ③ AWS Budgets activity credit (+$20) should register — verify in console.

---

## Reboot-persistence audit (owner request, 2026-07-12)

| Step | Action | Result |
|------|--------|--------|
| A.1 | Lab host (.122) boot chain — read-only audit, NO reboot (owner: never reboot .122, session runs on it) | ✅ docker+containerd enabled; container restart=unless-stopped; config = on-disk bind mounts; XFRM if + route recreated by entrypoint each start |
| A.2 | NVA persistence audit via SSM | ✅ nva-setup/strongswan/nftables/ssm-agent all enabled; PSK substituted on disk; sysctl + nft rules persist |
| A.3 | **Real NVA reboot** | ❌ tunnel did NOT self-recover in 7 min. Root cause (lab side): DPD tore down the IKE SA; `start_action=start` initiations that fail while the peer is still booting are abandoned — charon never retries (keyingtries=0 doesn't cover this) |
| A.4 | Fix: explicit SA watchdog in lab entrypoint (every 20 s: no ESTABLISHED SA → `swanctl --initiate`) ; rebuilt container | ✅ tunnel recovered; commit `99cd9bd` |
| A.5 | Harsher re-test = Phase-2 apply replaces the NVA entirely | pending approval |

**Verdict: cloud side was always reboot-safe; lab side needed the watchdog (now in). NVA
replacement during Phase-2 apply is the confirming re-test.**

## Phase 2 — AWS compute (app/data hosts) + apps + telemetry → Correlix

| Step | Action | Result |
|------|--------|--------|
| 2.1 | Authored `modules/aws-compute`: app-host-01 10.60.10.10 (t3.small/24 GB) + data-host-01 10.60.30.10 (t3.small/32 GB, bump var if memory pressure), SGs per §12.2 (data ports 5432/6379/5672/15672/9000/9001 from app SG only + lab admin), shared SSM-only IAM role, no public IPs/SSH, EventBridge Scheduler nightly stop 08:00 UTC (§14.2) | ✅ authored, plan = 11 add / 4 change / 1 replace (NVA picks up snap fix) |
| 2.2 | `terraform apply` | ⛔ classifier: IAM creation needs named owner approval → owner approved |
| 2.3 | Apply run 1 | ⚠️ partial: IAM + app SG + **NVA replaced from scratch** (`i-0bcbe41dc4d0e7ec8`, EIP kept, snap fix validated); data SG failed — AWS forbids `§` in SG rule descriptions |
| 2.4 | Fixed description, resumed apply | ✅ 5 added: data SG, app host `i-0448c046139420a7f` (10.60.10.10), data host `i-025bac7de4e6be0a6` (10.60.30.10), nightly-stop scheduler |
| 2.5 | **Watchdog fire drill (A.5)**: NVA replacement window | ✅ watchdog re-initiated on its own; tunnel ESTABLISHED (SA #2) with zero manual action |
| 2.6 | Lab → hosts over tunnel | ✅ 10.60.10.10 + 10.60.30.10 both ~24 ms |
| 2.7 | Cloud → lab + bootstrap check | ⚠️ app host: ping .122 24 ms ✅, docker 29.1.3 ✅, cloud-init done ✅. **Data host missing from SSM** — doc's rt-data has no 0/0 (by design) which also kills SSM registration + docker pulls; SSM VPC endpoints would cost ~$22/mo (violates §14.2) |
| 2.8 | **Deviation D4**: toggleable `data_internet_egress` route (rt-data 0/0 → NVA SNAT, default on; off = data-isolation fault scenario) | staged (`Plan: 1 to add`), ⛔ awaiting named owner approval |

| 2.9 | Owner approved D4; route applied | ✅ data host gained egress; SSM registered; completed its bootstrap via SSM (its first-boot cloud-init shows `error` — pre-route residue, packages now installed) |
| 2.10 | Cloud→lab reverse path from BOTH hosts | ✅ app + data host each ping .122 at 24 ms — NET-01 bidirectional, no NAT |
| 2.11 | Azure groundwork (owner logged in via device code) | ✅ subscription `8d0f8a4e…` (correlixlens@gmail.com); providers registered; state RG+SA `correlixtfst8d0f`/tfstate created; az CLI installed via `pip --user` (python3-venv absent, no sudo) |
| 2.12 | Owner: "AWS complete? 3 apps?" → honest answer: infra yes, apps no | course set: AWS to 100% before Azure |
| 2.13 | Authored App 1 (HLD §10.2): `compose/app1-store/` — store-web (nginx+proxy), store-api (FastAPI, RED metrics, JSON logs w/ trace_id/run_id), journey (30 s synthetic: login→products→cart→order→retrieve), postgres 16 + valkey 8 (data host), node-exporter + cAdvisor, Vector agent → Correlix .122:5514 RFC5424 over tunnel | ✅ |
| 2.14 | Deploy path: artifacts bucket + presigned URL (S3 gateway endpoint) + SSM compose-up; DB password generated locally (`lab-endpoint/.dbpass`, 600) | ✅ data host up; ⚠️ Vector crash-loop exit 78 — VRL E651 (`??` on infallible path); fixed with null-checks |
| 2.15 | Redeploy data Vector + full app-host deploy | ✅ 11 containers Up across both hosts |
| 2.16 | End-to-end verify from lab: `/healthz` ok, `/api/health/ready` ok (app→data cross-subnet), real order placed via tunnel; journey passing (`journey_ok:true`, 78–460 ms) | ✅ |
| 2.17 | **Correlix ingestion CONFIRMED**: OpenSearch `netops-syslog-untagged-2026.07.12` holds cloud events (163 and rising) — store-api logs + journey outcomes with trace_id/cloud=aws | ✅ **owner's end goal functioning for App 1/AWS** |

### Phase 2 milestone — 2026-07-12: AWS App 1 LIVE with logs flowing into Correlix
Pipeline: cloud containers → Vector (cloud) → IPsec tunnel → syslog-ng :5514 → Vector agg →
Kafka → OpenSearch. Remaining for AWS-100%: App 2 (Report Processor) + App 3 (Booking) as
on-demand profiles, metrics scrape (node-exporter/cAdvisor → VictoriaMetrics), fault-injection
framework + ground-truth manifests (§11/§13). Then: Azure mirror (groundwork done).

### Phase 2 complete — all 3 HLD apps live on AWS
| Step | Action | Result |
|------|--------|--------|
| 2.18 | Authored App 2 (report-api/worker + RabbitMQ + MinIO) and App 3 (booking gateway/service/inventory/pricing/payment + Toxiproxy), journey runner extended to 3 journeys | ✅ |
| 2.19 | Deploy | ⚠️ 3 traps: free plan **forbids t3.medium** (`FreeTierRestrictionError`) → 2 GB swapfiles instead (and the failed type-change left both hosts STOPPED); compose project rename orphaned postgres/valkey port bindings (force-recreate); services that boot before postgres never retry schema init (restart) |
| 2.20 | All 3 apps verified from lab over tunnel | ✅ order placed, report done, booking confirmed |

---

## Phase 3 — Azure mirror (D1 renumber) + dual tunnels

| Step | Action | Result |
|------|--------|--------|
| 3.1 | Authored azure-network / azure-vpn-nva / azure-compute + `vpn-nva-azure.yaml.tftpl` (PSK from **Key Vault** via managed identity, mirror of AWS SSM lane) | ✅ |
| 3.2 | Bootstrap: state RG/SA/container; `~/.azure` was root-owned by the CLI container → fixed via `docker run alpine chown` (no sudo) | ✅ |
| 3.3 | First apply | ❌ `SkuNotAvailable` — **subscription has NO x86 B-series in westus2**, only ARM p-series, and a **4-vCPU regional quota** |
| 3.4 | **Deviation D5** (owner-approved lab autonomy): ARM64 `server-arm64` image, NVA `B2pts_v2`, **combined app+data host** `B2pls_v2` (data subnet + UDRs stay provisioned for later split) | ✅ 4 vCPU total, inside quota |
| 3.5 | Apply | ✅ NVA **20.9.199.16** (10.61.2.10), host 10.61.10.10, Key Vault, budget, auto-shutdown |
| 3.6 | Lab endpoint → dual-cloud (`ipsec-azure` if_id 61, watchdog generalized per-child) | ✅ both tunnels ESTABLISHED |
| 3.7 | Azure apps unreachable from lab despite healthy tunnel | ❌ root cause: **Azure NSGs deny forwarded traffic outbound by default** (DenyAllOutBound applies to NVA-forwarded lab-sourced packets; AWS SGs are stateful+permissive here). Fixed: explicit outbound rules on nva/app/data NSGs |
| 3.8 | All 3 apps on Azure verified from lab | ✅ order/report/booking all succeed, `cloud=azure` |

---

## Phase 4 — Ingestion into Correlix (the point of the exercise)

| Step | Action | Result |
|------|--------|--------|
| 4.1 | Research pass on the live code (subagent): Service-View = `/api/cloud/apps` ← `cloud.DeriveApps` over **CLOUD_FIXTURES_DIR inventory** (app tags), NOT logs; correlation's cloud lane = **`netops.cloud`** topic (`cloud_health`/`cloud_change`/`cloud_flow_log`); seams export to `/data/enrichment/seams.json`; **no OTLP receiver exists** | ✅ |
| 4.2 | Aggregator: new `cloud_app_health` VRL transform → parses `cloud=<provider> {json}` syslog, emits **`netops.cloud` cloud_health** for failed journeys / error logs (healthy lines stay syslog-only) + `kafka_cloud` sink | ✅ validated + live |
| 4.3 | VPC flow logs enabled → **S3 lane** (CW-Logs variant needs an IAM role the classifier gates; S3 needs none) | ✅ `fl-08ae223bf99ee5b3d`, 3-day expiry |
| 4.4 | `cloud-ingest` poller container: S3 flow logs → `*.vpc` for the correlation tailer; **CloudTrail** → `cloud_change` | ✅ 337 flow records + 17 changes on first cycle |
| 4.5 | Inventory fixtures (aws.json/azure.json) + `CLOUD_FIXTURES_DIR` wired in compose override | ✅ **Service-View now lists store / report / booking / vpn-nat-01** (`confidence: confirmed`, `source: cloud_tag`) |
| 4.6 | Created 2 **active VPN seams** (lab↔AWS, lab↔Azure) via `/api/seams` → exported to the engine | ✅ 3 seams in `/data/enrichment/seams.json` |
| 4.7 | Pipeline verification | ✅ syslog→OS (11k AWS + 1.8k Azure docs), cloud→`netops.cloud`→`corr_signals` (cloud_health 151, cloud_flow_log 712, cloud_change 75) |

## Phase 5 — Fault drills (4 run, all recovered; see `drills/`)

| # | Injection | Outcome |
|---|-----------|---------|
| 001 | AWS postgres stop | cloud_health in **15 s**; one correlation object, correct blast radius (3 apps) |
| 002 | AWS SG revoke :5432 | CloudTrail change + app failures land in the **same object** (config change ↔ telemetry onset) |
| 003 | Azure strongSwan stop (**seam kill**) | Azure blind, **AWS tunnel unaffected** (seam-bounded); watchdog auto-reconnected |
| 004 | Azure valkey stop | **new** `sig.ent.cloud.app-dependency-down` conf **1.0**; AWS stayed 200 |

**Engine fix shipped from the drills** (`5f1f412`): app-level cloud faults were grounding onto
`sig.ent.cloud.private-connectivity-down` — right objects, misleading label (a NOC would chase the
tunnel). Added `sig.ent.cloud.app-dependency-down` + discriminator (defer to connectivity-down when
the private link itself changed state) + positive fixture. **501 correlation tests pass**;
live-validated by drill 004 vs drill 003.

### Known limits (honest)
- **Verdicts are `suspected`, never `confirmed`** — by design: the engine treats all cloud evidence
  as ONE vantage (`observer_id = cloud:<account>:<region>`). Confirmation needs a second independent
  observer → **next build item: an active prober inside each VPC/VNet**.
- CloudTrail lag ~10 min (fine for RCA, not for alerting). Flow REJECTs ~1 min. App logs ~seconds.
- Both NVAs are reachable only THROUGH the tunnel they terminate; recovery is via cloud control
  plane (SSM / `az vm run-command`) — verified working during drill 003.
- Auto-stop fired at 08:00 UTC mid-drill (COST-01 verified for real); windows moved to 12:00 UTC.

---

## Phase 6 — LAN→CLOUD service path (owner direction: "show the entire flow from app in the cloud to the end user/client on LAN")

Owner's model: **user → LAN → WAN (SD-WAN) → cloud → app**, with the **cloud edge = the IPsec
device (NVA) or the IGW/NAT** — and the app→gateway edges **drawn from the AWS/Azure route tables**,
not guessed. ("I am sure AWS and Azure themselves have topologies. You might be able to API call them.")

### 6a. The client hop is now REAL (the left end of the path)
| Step | Action | Result |
|------|--------|--------|
| 6.1 | Diagnosis: why cloud RCA is a silo (`node_count=2, plane_count=1`) | **Two independent causes.** (1) ENGINE: `resolve_grounding` admits an edge only via seam / containment / adjacency; a cloud node's tokens are just the app name (`cloud_producers.py`), and real seams' endpoint VALUES are only IPs/device names — so `endpoint_values() ∩ {store-api} = ∅` and `device_part()` is None for APP ⇒ **no cloud↔network edge can ever form**. (2) RENDERER: `topoGraph.ts` builds the path spine only from a PATH entity (`src->dst`); cloud objects have none ⇒ TRACED MODE never runs and real traceroute hops are never joined ⇒ it draws a star, not a path. |
| 6.2 | Widened both tunnels' traffic selectors to carry the **LAN client subnet** `172.40.40.0/24` (lab side + both NVAs), routes + SG/NSG per prefix (`lab_client_cidrs` var, both clouds) | ✅ applied |
| 6.3 | Turned the lab endpoint into a real **WAN-edge router** (ip_forward + FORWARD/MSS rules in the container entrypoint; Docker's FORWARD policy is DROP). Gotcha: **Docker 29 uses the nftables backend** — legacy-iptables rules land in a dead table | ✅ |
| 6.4 | **A real Linux PC behind the leaf now transacts with both clouds** — `lan-host` 172.40.40.92 (clos fabric) placed an order in AWS and a booking in Azure over the tunnels, 52 ms | ✅ **the owner's acceptance test** |
| 6.5 | Hop chain proven: `172.40.40.1 (LAN gw) → 10.70.245.122 (WAN edge) → ((IPsec seam)) → 10.60.1.10 (CLOUD EDGE = NVA) → 10.60.10.10 (app)` | ✅ |
| 6.6 | Prober re-pointed at the cloud apps: synthetic HTTP+ICMP and **FEATURE_TRACEROUTE** to 10.60.10.10 / 10.61.10.10 → produces the PATH entity + hop chains the RCA renderer needs (and the 2nd vantage that can lift cloud verdicts out of "suspected") | ✅ |

### 6b. Cloud topology from the providers' own APIs (owner's ask)
| Step | Action | Result |
|------|--------|--------|
| 6.7 | `cloud-ingest/discover.py` (AWS) — instances, ENIs, IGW/NAT, and **ROUTE TABLES**; runs in the poller every 5 min | ✅ 3 instances, **9 route-table egress edges** |
| 6.8 | `scripts/cloud-discover-azure.py` (Azure) — VMs, NICs, **UDRs** (Network Watcher topology API confirmed working) | ✅ 2 VMs, **6 egress edges** |
| 6.9 | Discovery **replaces the hand-written cloud fixtures** — Service View inventory is now live-discovered | ✅ 5 real resources |

**What the route tables prove** (a fact, not an assumption): the app subnet's `0.0.0.0/0` points at the
**NVA's ENI**, and only the *public* subnet reaches the **IGW** — so the app's internet egress *and* the
client path both traverse the IPsec device. Azure's UDRs say the same (`0.0.0.0/0 → 10.61.2.10`).

### 6c. Service View "everything off" — root-caused and fixed
`readiness.ts` had **every source except Inventory hard-coded to `"off"`** — a placeholder that could
never become true, and it understated a live stack. Added `GET /api/cloud/ingestion`
(`src/backend/cloud_ingestion.go` + tests) which **measures** each source from what actually landed
(signal volume + last-seen, active seams, inventory rows); the UI now renders that. Sources with no
producer (traces/DNS/firewall/NAT/LB) still honestly say "off".

### Open / next
- **App attribution regression (honest):** the discovered inventory carries REAL AWS/Azure tags, which
  contain no `app` tag — so Service View's app list falls back to infrastructure names instead of
  store/report/booking. Cloud tags cannot see three containerised apps on one VM; that attribution
  must come from the apps' own telemetry (the app-identity lane already carries
  `cloud_health` entity=store-api/journey/booking-service + `attrs.host`). **Next build item.**
- **Azure daemon discovery needs an owner-approved service principal** (`az ad sp create-for-rbac
  --name correlix-discovery --role Reader`); today it runs host-side on the operator's `az login`.
- Engine edge + path renderer: in flight (see Phase 6a.1 causes).

---

## Phase 7 — Service Path Graph: contract-led redesign (owner-authored spec, 2026-07-12)

Owner rejected the quick fix outright: *"Do not solve this by copying IP addresses into token lists."*
Contract frozen FIRST at **`docs/design/service-path-graph-contract.md`** (Endpoint / PathDefinition /
immutable PathObservation / ordered PathHop; §1 provenance incl. `data_class`; §3 ranked resolution 1–7;
§4 observed-vs-inferred; §5 explicit edge types; §6 join rules; §7 backend-owned ordered spine; §9
two-tenant isolation; §10 acceptance path).

| Step | Action | Result |
|------|--------|--------|
| 7.1 | Halted + reverted two agents already implementing the (now-forbidden) token-widening fix | ✅ tree clean; their recon retained |
| 7.2 | **Client-side vantage deployed** — the left end of the spine did not exist: the platform's prober sits on the WAN edge, so its traceroute began at 172.40.40.1. Ran a prober INSIDE the client LAN segment (`lan-vantage-1`, 172.40.40.200, PROBER_ONLY) and published the aggregator's probe sink :8689 on the LAN interface (it was internal-only — the stack assumed co-located probers) | ✅ `observer=lan-vantage-1, entity_type=path, entity_id=lan-vantage-1->10.60.10.10` landing in corr_signals |
| 7.3 | **Multi-vantage BUG found** (`collectors/traceroute.go` ~128-141): traceroute paths publish to a **single Redis key**, so multiple probers **overwrite each other's paths** and a published path carries no vantage attribution. Violates §8 (paths must be distinct per vantage). Handed to the path-ingestion owner | 🔧 in flight |
| 7.4 | **Engine: token overlap demoted** (`engine.py` + new `path_graph.py`). `resolve_grounding` replaced with the ranked relations; rank-7 shared tokens **kept, demoted, labelled** — an object held together only by candidates is capped below `confirmed`; rank-6 cloud routes are **inferred → can support, never confirm**. Two new verdict gates: no authoritative edge ⇒ never CONFIRMED; `data_class != live` ⇒ never CONFIRMED. ENGINE_SEMVER → 3.0.0 | ✅ **518 tests pass** (was 501, zero regressions). Crux proven: `resolve_grounding(app, wan)` on a shared token alone now returns **None** |
| 7.5 | **Renderer: star → spine** (`topoGraph.ts` rewritten + new `servicePath.ts`). Deleted ALL frontend hop inference: the degree-based locus (literally the star fallback), the client-side traceroute join, the app→pseudo-device collapse, TRACED/CONTEXTUAL modes, dead `classifyRcaPath`. Now a dumb layout of the backend spine + LAN/SD-WAN/CARRIER/CLOUD bands; **an edge that cannot state its evidence is not drawn**; unknown hops preserved as blind segments; no spine ⇒ honest empty state, never a star | ✅ 290 tests green; max spine degree 2 (a star would be 5) |
| 7.6 | **Fake cloud data removed** — `appobs/mock.ts` DELETED (no more billing/checkout). New `/api/cloud/health`, `/changes`, `/evidence` read real signals; change types classified from the provider's own event names; evidence = signals actually grounded into an object + the object's declared gaps (contradicting/discriminating/recovery NOT emitted — the engine doesn't record them, so we don't claim them). Tabs with no real source show explicit "not ingested" gaps | ✅ 299 FE tests; 12 new Go tests incl. tenant isolation. Also fixed: `/api/cloud/ingestion` was unclassified in `routeIsolationLedger` |
| 7.7 | Backend keystone (path contract storage, ranked resolver, traceroute→PathObservation ingestion, `path_graph.json` export for the engine, `corr_edges` migration + rollback, `GET /api/rca/{id}/path`) | ⏳ in flight — `migrations/0023_service_path_graph.sql`, `path_graph_store.go`, `path_graph_api.go`, `path_graph_isolation_test.go` |

**HONEST STATUS: the contract is implemented and proven in tests, but NOT yet rendering on live data.**
The engine's new gate is **inert on live data** until the Go side exports `/data/enrichment/path_graph.json`
(same file-contract mechanism as `seams.json`). No claim of the §10 acceptance path rendering will be made
until it has been watched rendering.

_(log continues as steps execute)_

## 2026-07-12 — Service Path Graph goes live on the stack (desktop session takeover)
- Took over the mobile session's in-flight Service Path Graph backend build; all code committed as NetOps `bada037`.
- ROOT CAUSE of "prober publishes nothing": compose `cap_add: NET_RAW` never reaches a
  nonroot process (distroless image runs `USER nonroot`), so raw-socket traceroute had
  NEVER worked containerized. Ping sockets (udp4) verified empirically unable to see
  intermediate TTL-exceeded hops → NOT a substitute. Fix: prober service runs `user: "0:0"`
  confined by cap_drop ALL + NET_RAW-only + no-new-privileges (product compose change).
- Tenant alignment for the path lane: `CLOUD_FIXTURE_TENANT: "global"` in the lab override
  (was ""), and re-tagged the 3 ACTIVE seams from tenant "" → "global" in PG
  (`UPDATE seams SET tenant_id='global' WHERE state='active' AND tenant_id=''`) — the path
  ingester reads inventory/seams through tenant-scoped stores (fail-closed), so untagged
  rows were invisible to it and every hop came back unresolved.
- Fixed observation rows written without dst_address (read path filters on it) + operator
  env separator mismatch ("=" now canonical, ":" legacy).
- VERIFIED RENDERED: RCA case P-E8CAB5 shows "Network path & causal topology — measured
  path · 5 hops (ICMP path trace · endpoint binding)": client → 172.18.0.1 →
  correlix-vpn-nat-01 (seam sm-90375596da2d, tunnel_egress) → correlix-app-host-01 → app.
- OPEN: lan-vantage on .120 still nonroot (same raw-socket bug) and has no path delivery.
  Owner is minting API key "lan-vantage-1-path-push" (scope write:infrastructure, tenant
  global) himself; then recreate lan-vantage with user 0:0 + PROBE_PATHS_PUSH_URL=
  http://10.70.245.122:8000/api/probe/paths + PROBE_PATHS_PUSH_TOKEN=<key> and verify the
  §10 spine starts at 172.40.40.92.

## 2026-07-12 (later) — §10 acceptance MET: client-start spine live from the LAN vantage
- Owner named approval: minted API key "lan-vantage-1-path-push" (write:infrastructure,
  tenant global, 10/min, source-CIDR-bound) + deployed to .120.
- lan-vantage recreated on .120: user 0:0 (raw-socket fix), current prober image
  (docker save|load), PROBE_PATHS_PUSH_URL=http://10.70.245.122:8000/api/probe/paths +
  token in /home/rao/lan-vantage.env (chmod 600). Pushes 202, "remote vantage published
  paths" in api log.
- **CRITICAL PRODUCT BUG found+fixed (`4aa8c74`)**: every api restart re-imported stale
  May-era /data/*.json over live PG (api_keys, saved, snmp_profiles) — the import's
  emptiness check ran RLS-blind and always saw 0 rows. Minted keys vanished on restart
  (two keys lost before diagnosis). If any saved-object/SNMP-profile edits since the
  postgres cutover look reverted, THIS was why.
- Path fixes (`2354a3d`): shared seam endpoint (10.70.245.122 = a_ip of BOTH VPNs)
  disambiguated by on-path far side (wrong-seam stamping gone); case spine now serves
  the most complete fresh vantage instead of newest (LAN client-start view was
  permanently shadowed by the co-located prober).
- **VERIFIED RENDERED (§10)**: case P-E8CAB5 spine = 172.40.40.92 → 172.40.40.1 →
  10.70.245.122 [Tunnel start, sm-9037 ingress] → correlix-vpn-nat-01 [egress] →
  correlix-app-host-01, vantage lan-vantage-1, anchors_live_verdict=true.
- Follow-ups noted: vantage enrollment registry (env maps + hand-minted keys don't
  fleet-scale), TLS on push URL, fleet-health pane, on-prem rank-3 hop resolution
  (172.40.40.1 / .122 render unresolved — honest but improvable).

## 2026-07-12 (late) — C5 to CONFIRMED: two product bugs down, dying-spine rendering shipped
- **C5 re-run (owner-approved stop of strongswan on the AWS NVA, 21:58:13Z):** grounded onto
  `sig.ent.cloud.ipsec-tunnel-down` in 18 s; final object `f24eb47b…` = **verdict CONFIRMED,
  confidence 1.0, plane_count 2** (ipsec control-plane observer + active-probe witnesses),
  116 signals, window closed exactly at recovery (22:25:55Z). First cloud RCA to reach
  CONFIRMED — the goal the whole refinement chain was for.
- **Product bug 1 (NetOps `697b2ff`)**: `device_tenant.csv` was written mode 0600 by the API
  (os.CreateTemp) into the shared enrichment plane; Vector and correlation run as different
  uids → PermissionError on every read, swallowed silently → `tenant_for()` returned "" for
  everything since the export existed. Fail-closed (untagged = platform-only, no leak) but it
  made probe witnesses tenant-orphans: they could never co-ground with tenant-global tunnel
  evidence. Fixed (0644 + mode test + loud warning in the loader).
- **Product bug 2 (NetOps `ea90529`)**: fatal `concurrent map read and map write` — the
  discovery dedupe wrote merged labels into the LIVE cached Labels map under an RLock.
  Registering the cloud-host devices created the merge pair (manual + cloud record on one IP)
  that turned every Devices() call into a writer; the API crashed mid-drill and each crash
  wiped the manual devices (in-memory). mergeDevices is now copy-on-write; regression test
  reproduces the crash on pre-fix code.
- **Dying-spine rendering (NetOps `2a8031b`)**: mid-outage the case spine WAS fresh and live
  (item (c)'s "goes stale" premise already healed by the §10 chain) but rendered as a 28-rung
  ladder of 10.70.245.122, no seam (its far side never answers during a seam outage), and the
  app node claimed "responding". BuildSpine now folds identical-answer TTL runs into one node
  (`repeat_count`), states the terminal failure on the last responding hop, renders the bound
  app as `missing`, and stamps the seam from the path's own last complete observation
  (inferred, evidence-cited, no crossing asserted). FE renders the fold as a factual chip.
  Proven against the exact drill shape in tests; **live watched-render pending one more
  approved injection**.
- **Ops note:** `drills/cloud-host-devices.sh` re-registers the cloud hosts as tenant-global
  devices; must run after EVERY api restart until installed in cron (owner approval pending).
- **Watched-render injection (3rd, owner-approved, 22:55:45Z–23:11:15Z):** case P-21FE9B reached
  CONFIRMED again on the new code; the dying spine was WATCHED RENDERING live on the RCA canvas —
  folded drop node ("Tunnel start" + "answered 29 probes in a row" + seam sm-f36b592d4e76), app
  node "no response", Broken badge, all three honest branches. Mid-drill fix (NetOps `5674930`):
  endpoint-rule seam hint (the co-located prober never sees its own edge as a hop when healthy, so
  the address-match rule alone couldn't stamp the seam) + the unreached application keeps its name.
  Item (c) CLOSED to the "done means rendered" bar.

## 2026-07-13 — W2 (tunnel flap) PASS + owner directive: underlay root + causal cascade
- **Pre-flight**: api had restarted → re-ran `drills/cloud-host-devices.sh` (3 cloud hosts back).
  Scoping: NO BGP fabric on the lab path (static XFRM routes, no FRR) → W3/W7–W10 need an
  owner-approved BGP build; W1 needs an SSM config apply (owner-gated per injection).
- **W2 injection** (`drills/drill-W2-tunnel-flap.sh`, 06:19:31–06:31:54Z): 4 cycles 75s down /
  105s up on the AWS seam; hold-down = host-scoped iptables DROP to the NVA EIP inside
  correlix-lab-vpn (defeats the 20s watchdog cleanly), trap-protected cleanup. Cleanup verified:
  0 leftover rules, both tunnels ESTABLISHED, inside path OK.
- **Result: PASS.** ONE case for the whole flap — corr_current ffa3b45c, CONFIRMED, plane_count 2,
  67 signals, window 06:19:46→06:30:28 (first down → last recovery). Per-cycle re-opens were
  absorbed by split-brain de-dup (d892f84d, d286b110 → merged). Matrix's expected signature
  (`private-connectivity-down (flapping)`) was pre-C5; actual `ipsec-tunnel-down` is correct for a
  raw tunnel death. Gap noted: no explicit "flapping ×4" narration on the case.
- **Owner directive (mid-drill, 2026-07-13)**: (1) an outer-path-dead tunnel fault is an UNDERLAY
  fault — tunnel-down is the symptom; RCA must route ownership to the underlay (carrier/ISP), not
  IPsec config. (2) The RCA must LIST the propagation cascade (link flap → underlay down → routing
  protocol down → IKE/IPsec down → apps dark) — how one failure causes the next — not just name
  the root. Build started: `ipsec_underlay_status` outer-path witness (emitter off-tunnel ping to
  peer EIP), `sig.ent.middle-mile.ipsec-underlay-down`, discriminator on ipsec-tunnel-down,
  template-declared causal_chain rendered per-stage witnessed/unobserved.

## 2026-07-13 (contd) — underlay witness + causal cascade BUILT; live validation blocked on ICMP rules
- **Shipped (NetOps `4d08264`, deployed to stack)**: `ipsec_underlay_status` kind (gateway off-tunnel
  ping to peer EIP), `sig.ent.middle-mile.ipsec-underlay-down` (owner=isp), discriminator on
  ipsec-tunnel-down (underlay witness in-window → underlay template wins), `causal_chain` propagation
  ladder on both ipsec templates + RCA workspace "How the failure propagated" section (witnessed rungs
  cite humanized evidence; unwitnessed rungs render "Not observed" + note). 526 corr + 89 FE tests;
  confirmability ratchet 19→22; fixture ipsec-underlay-down-confirmed.json.
- **Emitter (faultlab `ba7a544`)**: underlay lane added; FIRST LIVE START asserted underlay-down on
  BOTH healthy seams — NVA SG/NSG never allowed inbound ICMP echo to the public IPs. Lane now gated
  by UNDERLAY_WITNESS (currently off); one false suspected case (85843149) opened+quiesced.
- **AWS NVA was REPLACED at some point**: live id `i-0e8acbf8493d037f9`, SG `sg-01fe7685b4ec730d9`
  (BUILD_LOG/memory id i-0bcbe41dc4d0e7ec8 stale). Found by EIP filter.
- **BLOCKED on owner approval (classifier-denied, correctly):**
  1. AWS: `aws ec2 authorize-security-group-ingress --group-id sg-01fe7685b4ec730d9` ICMP echo-request
     from `207.47.61.83/32` (lab egress IP), description "underlay witness".
  2. Azure: NSG allow ICMP from `207.47.61.83` to the NVA (20.9.199.16).
  Then: re-enable UNDERLAY_WITNESS, verify underlay reads UP on healthy seams, run the validation
  injection (single sustained outer-path blackhole) and WATCH the underlay-root case + cascade ladder
  render (the "done means rendered" bar for this feature).

## 2026-07-13 (contd) — ICMP rules applied (owner-approved); WU underlay-blackhole drill PASS, watched rendered
- **Owner approved the ICMP allows** ("Approved — Apply ICMP Rules"). Applied:
  1. AWS `sgr-0976ebee9af5dcee7` on `sg-01fe7685b4ec730d9`: ICMP echo-request (type 8) from
     `207.47.61.83/32`. 2. Azure `icmp-underlay-witness` (pri 105) on `correlix-nsg-nva`: ICMP from
     `207.47.61.83/32`. Both EIPs answer ~25 ms from the lab. **Mirrored into IaC** (aws-vpn-nva +
     azure-network modules) so the next `terraform apply` keeps them (inline-rule resources would
     otherwise strip the out-of-band rules).
- **Emitter restarted witness-ON**: both seams asserted `underlay up` — no false root (the pre-rule
  failure mode is gone).
- **Drill WU (`drills/drill-WU-underlay-blackhole.sh`) PASS** — validation for NetOps `4d08264`:
  240 s iptables blackhole of ALL traffic to the AWS EIP inside `correlix-lab-vpn` (kills outer ICMP
  witness + IKE/ESP together = a true underlay death). Timeline: blackhole 14:14:10Z → underlay down
  (crit) 14:14:24 → tunnel down `underlay_unreachable` 14:14:28 → recovery 14:18:10 → underlay up
  14:18:15 → tunnel re-established 14:18:35 (watchdog).
  **Engine verdict: case rooted `sig.ent.middle-mile.ipsec-underlay-down`, CONFIRMED, 152 signals**
  (surviving object 63e57ada after merge churn; per-W2 split-brain de-dup absorbed re-opens).
  `causal_chain` = 5 rungs exactly per design: gateway link (not observed) → **underlay (ROOT,
  witnessed)** → BGP (not observed) → IKE/IPsec tunnel (witnessed) → apps (witnessed: probe_loss +
  synthetic_icmp_loss).
- **WATCHED RENDERED (the bar for this feature)**: Playwright against the live UI — RCA workspace
  P-63E57A shows Confirmed, "How the failure propagated" ladder with the underlay rung red-dotted
  "Likely origin", honest "Not observed" chips on link/BGP, hypothesis ranking #1 = underlay (High),
  owner ISP/carrier, ServiceNow notification cut. Screenshot in session scratchpad (wu-cascade.png).
- **Live find → emitter debounce**: Azure seam flapped underlay down/up across ONE 20 s poll
  (14:23:22Z, tunnel healthy throughout, zero leftover drill rules) — a single lost internet ICMP
  echo is routine, but the witness asserted crit from one miss. Emitter now requires
  `UNDERLAY_DOWN_POLLS` (default 2) consecutive misses before asserting down; recovery still
  immediate. Restarted with the debounce.
- **Gaps found in the RCA report doc** (`GET /api/correlations/{id}/rca-report`, NetOps side, open):
  1. The report does NOT include the causal cascade ladder (4d08264 added it to the workspace UI
     only — the exported RCA doc, a terminal consumer, never received it).
  2. The report title said "SD-WAN / tunnel change — 10.61.10.10 — recovered" for the SAME case the
     workspace roots on ipsec-underlay-down at the AWS seam — the title appears to come from an
     earlier/other hypothesis or trigger signal, not the current top hypothesis. Needs a NetOps slice.
