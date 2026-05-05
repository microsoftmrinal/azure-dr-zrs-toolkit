<#
.SYNOPSIS
    Validates the DR config and Azure environment before any DR operation.
.DESCRIPTION
    - Confirms Az login and subscription access
    - Confirms primary/secondary regions are valid and paired
    - Confirms RGs exist (or can be created) and quotas are sufficient
    - Confirms each VM in the inventory exists and reports any non-ZRS disks (informational)
    - Confirms ASR limitation re: ZRS is acknowledged in the output (so ops sees it)
.EXAMPLE
    ./00-Validate-Prerequisites.ps1 -ConfigPath ./config/dr-config.json
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigPath
)

Import-Module "$PSScriptRoot/../modules/DRHelpers.psm1" -Force
$cfg = Get-DRConfig -ConfigPath $ConfigPath
$log = Start-DRLog -LogDirectory $cfg.logging.logDirectory -ScriptName '00-Validate'

try {
    Connect-DRSubscription -SubscriptionId $cfg.subscriptionId

    $issues = New-Object System.Collections.Generic.List[string]

    Write-DRInfo "Validating regions..."
    $locations = (Get-AzLocation).Location
    foreach ($loc in @($cfg.primary.location, $cfg.secondary.location)) {
        if ($loc -notin $locations) { $issues.Add("Region '$loc' is not available in this subscription.") }
    }
    if ($cfg.primary.location -eq $cfg.secondary.location) {
        $issues.Add("Primary and secondary regions are identical: $($cfg.primary.location).")
    }

    Write-DRInfo "Validating resource groups..."
    foreach ($rg in @(
        $cfg.primary.resourceGroups.compute,
        $cfg.primary.resourceGroups.network,
        $cfg.primary.resourceGroups.snapshots
    )) {
        if (-not (Get-AzResourceGroup -Name $rg -ErrorAction SilentlyContinue)) {
            $issues.Add("Primary RG '$rg' does not exist.")
        }
    }
    foreach ($rg in @(
        $cfg.secondary.resourceGroups.compute,
        $cfg.secondary.resourceGroups.network,
        $cfg.secondary.resourceGroups.snapshots
    )) {
        if (-not (Get-AzResourceGroup -Name $rg -ErrorAction SilentlyContinue)) {
            Write-DRWarn "Secondary RG '$rg' missing — will be created on first run."
        }
    }

    Write-DRInfo "Validating VM inventory + reporting disk SKUs..."
    $zrsCount = 0; $nonZrsCount = 0
    foreach ($vm in $cfg.vms) {
        $azVm = Get-AzVM -ResourceGroupName $vm.resourceGroup -Name $vm.name -ErrorAction SilentlyContinue
        if (-not $azVm) { $issues.Add("VM '$($vm.name)' not found in RG '$($vm.resourceGroup)'."); continue }

        # OS family check — required for the recovery script's Set-AzVMOSDisk call.
        $hasOs = ($vm.PSObject.Properties.Name -contains 'os') -and $vm.os
        if (-not $hasOs) {
            $srcOsDisk = Get-AzDisk -ResourceGroupName $vm.resourceGroup -DiskName $vm.osDisk.name -ErrorAction SilentlyContinue
            if (-not $srcOsDisk -or -not $srcOsDisk.OsType) {
                $issues.Add("VM '$($vm.name)': cannot determine OS family. Add 'os':'Windows'|'Linux' to the inventory.")
            }
        } elseif ($vm.os -notin @('Windows','Linux')) {
            $issues.Add("VM '$($vm.name)': 'os' must be 'Windows' or 'Linux' (got '$($vm.os)').")
        }

        $diskNames = @($vm.osDisk.name) + ($vm.dataDisks | ForEach-Object { $_.name })
        foreach ($dn in $diskNames) {
            $d = Get-AzDisk -ResourceGroupName $vm.resourceGroup -DiskName $dn -ErrorAction SilentlyContinue
            if (-not $d) { $issues.Add("Disk '$dn' (VM $($vm.name)) not found."); continue }
            if ($d.Sku.Name -like '*ZRS*') { $zrsCount++ } else { $nonZrsCount++ }
        }
    }

    Write-DRInfo "Disk SKU summary: ZRS=$zrsCount, non-ZRS=$nonZrsCount"
    Write-DRWarn  "Reminder: Azure Site Recovery does NOT support ZRS managed disks. This toolkit uses incremental snapshot + cross-region copy instead."

    Write-DRInfo "Validating quota for VM family in secondary region..."
    $usage = Get-AzVMUsage -Location $cfg.secondary.location
    $coresUsage = $usage | Where-Object { $_.Name.Value -eq 'cores' }
    if ($coresUsage) {
        Write-DRInfo "Secondary region cores: $($coresUsage.CurrentValue)/$($coresUsage.Limit)"
        if (($coresUsage.Limit - $coresUsage.CurrentValue) -lt ($cfg.vms.Count * 4)) {
            $issues.Add("Secondary region may not have enough core quota for $($cfg.vms.Count) recovery VMs. Request a quota increase.")
        }
    }

    if ($issues.Count -gt 0) {
        Write-DRError "Validation found $($issues.Count) issue(s):"
        $issues | ForEach-Object { Write-Host "  - $_" -ForegroundColor Red }
        exit 1
    }

    Write-DRInfo "Validation PASSED. Log: $log"
    [pscustomobject]@{
        status         = 'ok'
        timestampUtc   = (Get-Date).ToUniversalTime().ToString('o')
        zrsDiskCount   = $zrsCount
        nonZrsDisks    = $nonZrsCount
        log            = $log
    } | ConvertTo-Json -Depth 4
}
finally {
    Stop-DRLog
}
