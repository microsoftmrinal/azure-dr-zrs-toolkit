# DR Landing Zone — Azure VMs (ZRS disks) + Application Gateway

This repo contains a **scalable, config-driven** Disaster Recovery (DR) toolkit for a customer running:

- Azure **Virtual Machines** whose data disks (and OS disks) are **ZRS** managed disks
- Azure **Application Gateway(s)** (v2 SKU) fronting those VMs

It is designed to let you run a **DR test (DRP test)** in a secondary Azure region without disrupting production, and to scale to many VMs / app gateways via a JSON inventory.

---

## 1. Why a custom toolkit? (the ZRS gotcha)

Azure Site Recovery (ASR) is the default answer for VM DR — **but ASR does not support ZRS managed disks** for replication. Today ASR only replicates **LRS** managed disks. See: https://learn.microsoft.com/azure/site-recovery/azure-to-azure-support-matrix#managed-disks

Therefore, for ZRS-backed VMs you have **three** valid patterns:

| # | Pattern | Pros | Cons |
|---|---------|------|------|
| A | **Convert ZRS → LRS** and use ASR | Fully managed failover, low RPO | Lose ZRS in-region resilience; conversion required per disk |
| B | **Azure Backup** with vault `GeoRedundant` + cross-region restore | Managed, point-in-time, app-consistent | Higher RTO (restore time), backups are daily/hourly granularity |
| C | **Incremental snapshots + cross-region copy** (this repo's primary path) | Works with ZRS as-is, low RPO controllable, scriptable, cheap | You own the orchestration |

This toolkit implements **pattern C** as the primary mechanism and notes where **pattern B** can be substituted. Application Gateway is a **regional** PaaS resource, so a **warm-standby** App Gateway is pre-deployed in the secondary region and activated via Azure Front Door / Traffic Manager during failover.

---

## 2. Target architecture

```
            ┌────────────────────────── Azure Front Door / Traffic Manager ──────────────────────────┐
            │                                       (global)                                          │
            │   priority 1 → primary AppGw     priority 2 → secondary AppGw (disabled until DR test) │
            └─────────────────┬────────────────────────────────────────────┬───────────────────────────┘
                              │                                            │
                  ┌───────────▼───────────┐                    ┌───────────▼───────────┐
                  │  PRIMARY REGION       │                    │  SECONDARY REGION     │
                  │  (e.g. eastus2)       │                    │  (e.g. centralus)     │
                  │                       │                    │                       │
                  │  App Gateway v2       │                    │  App Gateway v2       │
                  │  (active)             │                    │  (warm standby)       │
                  │                       │                    │                       │
                  │  VMSS / VMs           │                    │  Recovery VMs created │
                  │  ZRS OS + data disks  │ ── snapshot copy ─▶│  from copied snaps    │
                  │                       │   (incremental)    │  (LRS in DR region)   │
                  │                       │                    │                       │
                  │  Recovery Services    │                    │  Storage for snap     │
                  │  Vault (GRS) — backup │                    │  blobs (optional)     │
                  └───────────────────────┘                    └───────────────────────┘
```

Notes:
- Snapshots in the **secondary** region are **LRS** (ZRS snapshots are not the goal there — DR only needs the data).
- The secondary App Gateway uses the **same listener/host names** and certificates so cutover is just a routing flip.
- Production cutover and DR-test cutover use the **same scripts** with a `-Mode Test|Failover` switch.

---

## 3. What you (customer) must put in place once

These are the “additionally needed” items beyond the existing primary workload:

1. **Secondary region** chosen (Azure paired region recommended).
2. **Resource groups** in the secondary region: `rg-dr-network`, `rg-dr-compute`, `rg-dr-snapshots`.
3. **VNet + subnets** in the secondary region with **non-overlapping** address space (or peered hub if hub-and-spoke).
4. **Pre-deployed App Gateway** in the secondary region (this repo: `bicep/appgw.bicep`).
5. **Azure Front Door (Standard/Premium)** or **Traffic Manager** in front of both AppGws (priority routing). Backend `secondary` is **disabled** in steady state.
6. **Recovery Services Vault** with `GeoRedundant` storage if you also want pattern B as a safety net.
7. **Managed Identity** (user-assigned) with the following RBAC on both regions:
   - `Disk Snapshot Contributor` (or `Contributor`) on the snapshot RGs
   - `Virtual Machine Contributor` on the compute RGs
   - `Network Contributor` on the network RGs
8. **Key Vault** in the secondary region with replicas of any disk encryption keys (CMK), TLS certs for App Gateway, and VM admin secrets.
9. **DNS strategy**: private DNS zones linked to both VNets; Front Door custom domain points to public hostname.
10. **Runbook owner + RTO/RPO targets documented** (this repo assumes RPO ≤ 1 h, RTO ≤ 2 h — tune the snapshot cadence).

---

## 4. Step-by-step DR test

| Step | Script | What it does | Disruptive? |
|------|--------|--------------|-------------|
| 0 | `scripts/00-Validate-Prerequisites.ps1` | Validates the inventory, RBAC, regions, quotas | No |
| 1 | `scripts/01-Snapshot-And-Copy-Disks.ps1` | Creates incremental snapshots in primary, copies to secondary region (LRS) | No |
| 2 | `scripts/02-Deploy-Secondary-AppGateway.ps1` | Idempotently ensures secondary App Gateway exists (skip if already deployed) | No |
| 3 | `scripts/03-Invoke-DRTest.ps1 -Mode Test` | Builds **isolated test VMs** in an **isolated test VNet** from the latest copied snapshots; does **not** touch Front Door | **No (safe DRP test)** |
| 4 | `scripts/04-Validate-DRTest.ps1` | Health-checks recovery VMs + AppGw backend pool + smoke tests | No |
| 5 | `scripts/99-Cleanup-DRTest.ps1` | Tears down test VMs, NICs, test VNet, leaves snapshots | No |

For a **real failover**, run step 3 with `-Mode Failover` — it provisions VMs into the **production** secondary VNet, attaches them to the **secondary App Gateway** backend pool, and flips Front Door priority.

---

## 5. Repo layout

```
.
├── README.md
├── config/
│   └── dr-config.sample.json     # inventory: VMs, disks, regions, naming, RBAC
├── modules/
│   └── DRHelpers.psm1            # shared PS functions (logging, retry, Az calls)
├── bicep/
│   └── appgw.bicep               # secondary App Gateway template
└── scripts/
    ├── 00-Validate-Prerequisites.ps1
    ├── 01-Snapshot-And-Copy-Disks.ps1
    ├── 02-Deploy-Secondary-AppGateway.ps1
    ├── 03-Invoke-DRTest.ps1
    ├── 04-Validate-DRTest.ps1
    └── 99-Cleanup-DRTest.ps1
```

---

## 6. How it scales

- **Inventory-driven**: add VMs/AppGws to [config/dr-config.sample.json](config/dr-config.sample.json) — no script edits.
- **Idempotent**: every script can be re-run; it will only do delta work.
- **Parallelism**: the snapshot/copy script uses PowerShell `ForEach-Object -Parallel` (throttle configurable) so 10 VMs and 1,000 VMs use the same code path.
- **CI/CD ready**: scripts accept parameters and emit structured JSON to stdout — wire into Azure DevOps / GitHub Actions on a schedule (e.g., snapshot every 30 min, DR test monthly).
- **Auditability**: every run writes a transcript to `./logs/<utc-timestamp>.log` and a per-run summary JSON.

---

## 7. Running it — step-by-step walkthrough

This is the full lifecycle, from a clean clone to a green DR test. Every step is idempotent; rerun anytime.

### Step 0 — Install tooling (once per workstation / build agent)

```powershell
# PowerShell 7+ required (for ForEach-Object -Parallel)
$PSVersionTable.PSVersion        # must be >= 7.2

Install-Module Az    -Scope CurrentUser -Repository PSGallery -Force
Install-Module Az.FrontDoor -Scope CurrentUser -Force        # only if using Front Door cutover
winget install -e --id Microsoft.Bicep                        # for the AppGw deployment
```

### Step 1 — Sign in and pick the subscription

```powershell
Connect-AzAccount
Set-AzContext -SubscriptionId <your-sub-id>
```

### Step 2 — Create your inventory

```powershell
cd "C:\DR - ASR Landing Zone"
Copy-Item config/dr-config.sample.json config/dr-config.json
code config/dr-config.json   # edit
```

Fill in:

- `subscriptionId`
- `primary.location` and `primary.resourceGroups.*` — your existing prod RGs
- `secondary.location` — Azure-paired region recommended
- `secondary.vnet.addressSpace` — must NOT overlap your primary VNet
- `secondary.appGateway.*` — names you want for the standby AppGw
- `vms[]` — one entry per production VM, including:
  - `os`: **`"Windows"` or `"Linux"`** (required for mixed estates)
  - `osDisk.name` and every `dataDisks[].name` (must match real disk resource names)
  - `appGatewayBackendPool` — the backend pool on the secondary AppGw to wire into on real failover

> Tip: generate the `vms[]` array from the live environment with
> `Get-AzVM -ResourceGroupName <rg> | Select-Object Name, @{n='os';e={$_.StorageProfile.OsDisk.OsType}}, ...`

### Step 3 — Validate prerequisites (no Azure changes)

```powershell
./scripts/00-Validate-Prerequisites.ps1 -ConfigPath ./config/dr-config.json
```

This confirms login, region availability, RG existence, VM/disk inventory accuracy, OS fields, and quota in the secondary region. Fix every issue it prints before continuing — exit code `1` means stop.

### Step 4 — Deploy the secondary App Gateway (once)

```powershell
./scripts/02-Deploy-Secondary-AppGateway.ps1 -ConfigPath ./config/dr-config.json
```

Creates the secondary VNet (workload + appgw + drtest subnets), public IP, and zone-redundant App Gateway v2 with empty backend pools. This is your **warm standby** — it costs money but keeps RTO low. Re-running is safe; Bicep deploys in `Incremental` mode.

After this step, in the Azure Portal add the standby AppGw as a **secondary origin** in your **Front Door** (or Traffic Manager) profile, with `Priority = 2` and `Enabled = false`. The names should match `secondary.frontDoor.*` in your config.

### Step 5 — Start the snapshot pipeline (recurring)

```powershell
./scripts/01-Snapshot-And-Copy-Disks.ps1 -ConfigPath ./config/dr-config.json
```

What it does each run:
1. For every disk in inventory: take an **incremental snapshot** in the primary region.
2. Issue a **CopyStart** to a same-named incremental snapshot in the secondary region (Azure handles the bytes async, server-side).
3. Tag the secondary snapshot with `drSourceDisk`, `drVm`, `drCreatedUtc`.
4. Prune secondary snapshots older than `snapshotPolicy.retainCopiesInSecondary`.

**Schedule it** for production. Pick the cadence that meets your RPO:

- Azure Automation Runbook (PowerShell 7.2 runtime) on a recurring schedule, OR
- Azure DevOps / GitHub Actions pipeline with `cron` trigger, OR
- Windows Scheduled Task on a jumpbox (dev/test only)

A 30-minute cadence gives RPO ≤ 1 h with retry headroom.

### Step 6 — Run the actual DR test (non-disruptive)

This is the part the customer will demo to auditors. **Production keeps serving traffic** the entire time.

```powershell
./scripts/03-Invoke-DRTest.ps1 -ConfigPath ./config/dr-config.json -Mode Test
```

What happens:
- Reads the latest secondary snapshot per source disk.
- Provisions disks (LRS) and VMs in the **isolated `snet-drtest` subnet** with names prefixed `drtest-`.
- Does **not** touch the secondary App Gateway backend pool.
- Does **not** touch Front Door / Traffic Manager.

### Step 7 — Validate

```powershell
./scripts/04-Validate-DRTest.ps1 -ConfigPath ./config/dr-config.json -SmokeTestPath /healthz
```

Confirms each `drtest-*` VM is in `PowerState/running` and (optionally) hits the secondary AppGw public IP. Add your own functional smoke tests here (DB connection, app-level pings, etc.).

You can also **RDP/SSH from a jumpbox in the same secondary VNet** and run any application-level validation your auditors want recorded.

### Step 8 — Tear down the test

```powershell
./scripts/99-Cleanup-DRTest.ps1 -ConfigPath ./config/dr-config.json -Force
```

Deletes only `drtest-*` VMs, NICs, and disks in the secondary compute RG. Snapshots are kept so the next test is fast.

### Step 9 — Real failover (production cutover, when needed)

Same script, different mode:

```powershell
./scripts/03-Invoke-DRTest.ps1 -ConfigPath ./config/dr-config.json -Mode Failover
```

Differences from Step 6:
- VMs are placed in the **production workload subnet** (not the test subnet) and use the original `vm.size`.
- Each VM's NIC private IP is added to the secondary App Gateway's `appGatewayBackendPool`.
- The Front Door `secondary` origin is enabled and promoted to `Priority = 1` (best-effort; comment out if you use Traffic Manager).

### Recommended automation cadence

| Cadence       | Action                                                          |
|---------------|-----------------------------------------------------------------|
| Every 30 min  | `01-Snapshot-And-Copy-Disks.ps1` (Azure Automation / pipeline)  |
| Daily         | `00-Validate-Prerequisites.ps1` (drift + quota + ZRS reminder)  |
| Monthly       | Steps 6 → 7 → 8 (full DR test, archive the JSON output as evidence) |
| Quarterly     | Same monthly drill + execute application-team runbooks          |
| Annually      | Real `-Mode Failover` to the secondary, then fail back          |

### Step-summary cheat sheet

```powershell
# one-time setup
./scripts/00-Validate-Prerequisites.ps1     -ConfigPath ./config/dr-config.json
./scripts/02-Deploy-Secondary-AppGateway.ps1 -ConfigPath ./config/dr-config.json

# recurring
./scripts/01-Snapshot-And-Copy-Disks.ps1     -ConfigPath ./config/dr-config.json

# DR test cycle
./scripts/03-Invoke-DRTest.ps1               -ConfigPath ./config/dr-config.json -Mode Test
./scripts/04-Validate-DRTest.ps1             -ConfigPath ./config/dr-config.json
./scripts/99-Cleanup-DRTest.ps1              -ConfigPath ./config/dr-config.json -Force

# real failover
./scripts/03-Invoke-DRTest.ps1               -ConfigPath ./config/dr-config.json -Mode Failover
```

---

## 8. References

- ASR support matrix (ZRS exclusion): https://learn.microsoft.com/azure/site-recovery/azure-to-azure-support-matrix
- Incremental snapshots: https://learn.microsoft.com/azure/virtual-machines/disks-incremental-snapshots
- Cross-region snapshot copy: https://learn.microsoft.com/azure/virtual-machines/disks-copy-incremental-snapshot-across-regions
- App Gateway multi-region pattern: https://learn.microsoft.com/azure/architecture/networking/guide/multi-region-load-balancer
- Azure Backup cross-region restore: https://learn.microsoft.com/azure/backup/backup-azure-arm-restore-vms#cross-region-restore
