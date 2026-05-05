<#
.SYNOPSIS
    For each disk in the inventory: take an incremental snapshot in the primary region,
    copy it to the secondary region (LRS), and prune old copies.
.DESCRIPTION
    This is the heart of the DR pipeline for ZRS-backed VMs. It is safe to run on a
    schedule (e.g., every 30 minutes) and is fully idempotent.

    For each disk:
      1. Create incremental snapshot in primary RG (ZRS storage in primary, if supported).
      2. Grant SAS, copy snapshot bits to secondary region as a new incremental snapshot
         using Copy-Snapshot (CopyStart) — Azure performs this asynchronously server-side.
      3. Track snapshot lineage via a tag ('drSourceDisk') and prune older copies beyond
         the retention count defined in the config.

    Parallelism is controlled by snapshotPolicy.parallelism.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigPath
)

Import-Module "$PSScriptRoot/../modules/DRHelpers.psm1" -Force
$cfg = Get-DRConfig -ConfigPath $ConfigPath
$log = Start-DRLog -LogDirectory $cfg.logging.logDirectory -ScriptName '01-Snapshot'

try {
    Connect-DRSubscription -SubscriptionId $cfg.subscriptionId

    # Ensure secondary snapshot RG exists.
    $secRg = $cfg.secondary.resourceGroups.snapshots
    if (-not (Get-AzResourceGroup -Name $secRg -ErrorAction SilentlyContinue)) {
        Write-DRInfo "Creating secondary snapshot RG '$secRg' in $($cfg.secondary.location)"
        New-AzResourceGroup -Name $secRg -Location $cfg.secondary.location | Out-Null
    }

    # Build flat list of disks to process.
    $disks = foreach ($vm in $cfg.vms) {
        [pscustomobject]@{ vmName = $vm.name; rg = $vm.resourceGroup; diskName = $vm.osDisk.name; role = 'os' }
        foreach ($d in $vm.dataDisks) {
            [pscustomobject]@{ vmName = $vm.name; rg = $vm.resourceGroup; diskName = $d.name; role = "data-lun$($d.lun)" }
        }
    }

    Write-DRInfo "Processing $($disks.Count) disks with parallelism=$($cfg.snapshotPolicy.parallelism)"

    $primaryLoc   = $cfg.primary.location
    $secondaryLoc = $cfg.secondary.location
    $secSku       = $cfg.snapshotPolicy.secondarySnapshotSku
    $retain       = [int]$cfg.snapshotPolicy.retainCopiesInSecondary

    $results = $disks | ForEach-Object -ThrottleLimit $cfg.snapshotPolicy.parallelism -Parallel {
        Import-Module "$using:PSScriptRoot/../modules/DRHelpers.psm1" -Force
        $d = $_
        try {
            $disk = Get-AzDisk -ResourceGroupName $d.rg -DiskName $d.diskName
            $snapName = Get-DRSnapshotName -DiskName $d.diskName

            # 1. Primary incremental snapshot
            $snapCfg = New-AzSnapshotConfig `
                -SourceUri  $disk.Id `
                -Location   $using:primaryLoc `
                -CreateOption Copy `
                -Incremental
            $primarySnap = Invoke-WithRetry -OperationName "primary snapshot $snapName" -ScriptBlock {
                New-AzSnapshot -ResourceGroupName $d.rg -SnapshotName $snapName -Snapshot $snapCfg
            }

            # 2. Cross-region incremental copy (CopyStart)
            $copyCfg = New-AzSnapshotConfig `
                -SourceResourceId $primarySnap.Id `
                -Location         $using:secondaryLoc `
                -CreateOption     CopyStart `
                -Incremental `
                -SkuName          $using:secSku
            $secondarySnap = Invoke-WithRetry -OperationName "secondary copy $snapName" -ScriptBlock {
                New-AzSnapshot -ResourceGroupName $using:secRg -SnapshotName $snapName -Snapshot $copyCfg
            }

            # Tag for lineage / pruning
            Update-AzTag -ResourceId $secondarySnap.Id -Operation Merge -Tag @{
                drSourceDisk = $d.diskName
                drVm         = $d.vmName
                drRole       = $d.role
                drCreatedUtc = (Get-Date).ToUniversalTime().ToString('o')
            } | Out-Null

            [pscustomobject]@{
                disk         = $d.diskName
                vm           = $d.vmName
                primarySnap  = $primarySnap.Name
                secondarySnap= $secondarySnap.Name
                status       = 'ok'
            }
        } catch {
            [pscustomobject]@{
                disk   = $d.diskName
                vm     = $d.vmName
                status = 'failed'
                error  = $_.Exception.Message
            }
        }
    }

    # Prune older copies in secondary, per source disk.
    Write-DRInfo "Pruning secondary snapshots, keeping last $retain per disk..."
    $allSec = Get-AzSnapshot -ResourceGroupName $secRg
    $byDisk = $allSec | Where-Object { $_.Tags.drSourceDisk } | Group-Object { $_.Tags.drSourceDisk }
    foreach ($g in $byDisk) {
        $sorted = $g.Group | Sort-Object { [datetime]$_.Tags.drCreatedUtc } -Descending
        $stale  = $sorted | Select-Object -Skip $retain
        foreach ($s in $stale) {
            Write-DRInfo "Pruning stale snapshot $($s.Name)"
            try { Remove-AzSnapshot -ResourceGroupName $secRg -SnapshotName $s.Name -Force | Out-Null }
            catch { Write-DRWarn "Failed to delete $($s.Name): $($_.Exception.Message)" }
        }
    }

    $summary = [pscustomobject]@{
        timestampUtc = (Get-Date).ToUniversalTime().ToString('o')
        total        = $results.Count
        succeeded    = ($results | Where-Object status -eq 'ok').Count
        failed       = ($results | Where-Object status -eq 'failed').Count
        results      = $results
    }
    $summary | ConvertTo-Json -Depth 6
    if ($summary.failed -gt 0) { exit 2 }
}
finally {
    Stop-DRLog
}
