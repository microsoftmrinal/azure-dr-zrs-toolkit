<#
.SYNOPSIS
    Tears down DR-test artifacts (VMs, NICs, OS+data disks) created by 03-Invoke-DRTest.ps1
    in -Mode Test. Snapshots are preserved.
.NOTES
    Only deletes resources whose name begins with $cfg.drTest.vmNamePrefix to avoid
    touching real recovery resources from a failover.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigPath,
    [switch] $Force
)

Import-Module "$PSScriptRoot/../modules/DRHelpers.psm1" -Force
$cfg = Get-DRConfig -ConfigPath $ConfigPath
$log = Start-DRLog -LogDirectory $cfg.logging.logDirectory -ScriptName '99-Cleanup'

try {
    Connect-DRSubscription -SubscriptionId $cfg.subscriptionId

    $rg     = $cfg.secondary.resourceGroups.compute
    $prefix = $cfg.drTest.vmNamePrefix
    if ([string]::IsNullOrWhiteSpace($prefix)) { throw "drTest.vmNamePrefix is empty — refusing to enumerate." }

    $vms   = Get-AzVM   -ResourceGroupName $rg | Where-Object Name -like "$prefix*"
    $nics  = Get-AzNetworkInterface -ResourceGroupName $rg | Where-Object Name -like "$prefix*"
    $disks = Get-AzDisk -ResourceGroupName $rg | Where-Object Name -like "$prefix*"

    Write-DRInfo "Will delete: $($vms.Count) VMs, $($nics.Count) NICs, $($disks.Count) disks (prefix '$prefix')."
    if (-not $Force) {
        $ans = Read-Host "Type 'yes' to proceed"
        if ($ans -ne 'yes') { Write-DRWarn "Aborted by user."; return }
    }

    foreach ($v in $vms)   { Write-DRInfo "Removing VM   $($v.Name)";   Remove-AzVM   -ResourceGroupName $rg -Name $v.Name   -Force | Out-Null }
    foreach ($n in $nics)  { Write-DRInfo "Removing NIC  $($n.Name)";   Remove-AzNetworkInterface -ResourceGroupName $rg -Name $n.Name -Force | Out-Null }
    foreach ($d in $disks) { Write-DRInfo "Removing Disk $($d.Name)";   Remove-AzDisk -ResourceGroupName $rg -DiskName $d.Name -Force | Out-Null }

    [pscustomobject]@{
        timestampUtc   = (Get-Date).ToUniversalTime().ToString('o')
        deletedVms     = $vms.Count
        deletedNics    = $nics.Count
        deletedDisks   = $disks.Count
        log            = $log
    } | ConvertTo-Json -Depth 4
}
finally {
    Stop-DRLog
}
