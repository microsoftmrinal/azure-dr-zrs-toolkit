<#
.SYNOPSIS
    Performs a DR test (or real failover) by reconstructing VMs in the secondary region
    from the latest copied snapshots.
.DESCRIPTION
    -Mode Test       : Builds recovery VMs in the ISOLATED test subnet (snet-drtest).
                       Does NOT touch Front Door / Traffic Manager. Production keeps serving.
                       This is what you run for a DRP test.
    -Mode Failover   : Builds recovery VMs in the workload subnet (snet-workload),
                       attaches them to the secondary App Gateway backend pool,
                       and bumps the secondary Front Door origin priority.

    Idempotent: existing recovery VMs with the same target name are skipped.
.EXAMPLE
    ./03-Invoke-DRTest.ps1 -ConfigPath ./config/dr-config.json -Mode Test
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigPath,
    [Parameter(Mandatory)] [ValidateSet('Test','Failover')] [string] $Mode
)

Import-Module "$PSScriptRoot/../modules/DRHelpers.psm1" -Force
$cfg = Get-DRConfig -ConfigPath $ConfigPath
$log = Start-DRLog -LogDirectory $cfg.logging.logDirectory -ScriptName "03-DRTest-$Mode"

try {
    Connect-DRSubscription -SubscriptionId $cfg.subscriptionId

    $secLoc       = $cfg.secondary.location
    $secCompRg    = $cfg.secondary.resourceGroups.compute
    $secNetRg     = $cfg.secondary.resourceGroups.network
    $secSnapRg    = $cfg.secondary.resourceGroups.snapshots
    $vnetName     = $cfg.secondary.vnet.name
    $subnetName   = if ($Mode -eq 'Test') { $cfg.secondary.vnet.subnets.drTest.name } else { $cfg.secondary.vnet.subnets.workload.name }

    if (-not (Get-AzResourceGroup -Name $secCompRg -ErrorAction SilentlyContinue)) {
        New-AzResourceGroup -Name $secCompRg -Location $secLoc | Out-Null
    }

    $vnet   = Get-AzVirtualNetwork -ResourceGroupName $secNetRg -Name $vnetName
    $subnet = $vnet.Subnets | Where-Object Name -eq $subnetName
    if (-not $subnet) { throw "Subnet '$subnetName' not found in VNet '$vnetName'." }

    # Snapshot lookup: latest per source disk by drCreatedUtc tag.
    $allSnap = Get-AzSnapshot -ResourceGroupName $secSnapRg | Where-Object { $_.Tags.drSourceDisk }
    $latest  = $allSnap | Group-Object { $_.Tags.drSourceDisk } | ForEach-Object {
        $_.Group | Sort-Object { [datetime]$_.Tags.drCreatedUtc } -Descending | Select-Object -First 1
    }
    $latestByDisk = @{}; foreach ($s in $latest) { $latestByDisk[$s.Tags.drSourceDisk] = $s }

    $namePrefix = if ($Mode -eq 'Test') { $cfg.drTest.vmNamePrefix } else { '' }
    $recoveredVms = New-Object System.Collections.Generic.List[object]

    foreach ($vm in $cfg.vms) {
        $newVmName = "$namePrefix$($vm.name)"
        if ($newVmName.Length -gt 64) { $newVmName = $newVmName.Substring(0,64) }

        if (Get-AzVM -ResourceGroupName $secCompRg -Name $newVmName -ErrorAction SilentlyContinue) {
            Write-DRWarn "Recovery VM '$newVmName' already exists — skipping."
            continue
        }

        Write-DRInfo "==> Recovering VM '$($vm.name)' as '$newVmName'"

        # Recreate disks from snapshots in the secondary region (LRS is fine for DR test).
        $osSnap = $latestByDisk[$vm.osDisk.name]
        if (-not $osSnap) { throw "No copied snapshot found for OS disk '$($vm.osDisk.name)'." }

        $osDiskName = "$newVmName-os"
        $osDiskCfg  = New-AzDiskConfig -Location $secLoc -SourceResourceId $osSnap.Id -CreateOption Copy -SkuName Premium_LRS
        $osDisk     = Invoke-WithRetry -OperationName "create OS disk $osDiskName" -ScriptBlock {
            New-AzDisk -ResourceGroupName $secCompRg -DiskName $osDiskName -Disk $osDiskCfg
        }

        $dataDisks = foreach ($d in $vm.dataDisks) {
            $snap = $latestByDisk[$d.name]
            if (-not $snap) { throw "No copied snapshot for data disk '$($d.name)'." }
            $ddName = "$newVmName-data-lun$($d.lun)"
            $ddCfg  = New-AzDiskConfig -Location $secLoc -SourceResourceId $snap.Id -CreateOption Copy -SkuName Premium_LRS
            $dd     = Invoke-WithRetry -OperationName "create data disk $ddName" -ScriptBlock {
                New-AzDisk -ResourceGroupName $secCompRg -DiskName $ddName -Disk $ddCfg
            }
            [pscustomobject]@{ disk = $dd; lun = $d.lun }
        }

        # NIC
        $nicName = "$newVmName-nic"
        $nic = Invoke-WithRetry -OperationName "create NIC $nicName" -ScriptBlock {
            New-AzNetworkInterface -ResourceGroupName $secCompRg -Name $nicName -Location $secLoc `
                -SubnetId $subnet.Id -EnableAcceleratedNetworking
        }

        # VM
        $vmSize = if ($Mode -eq 'Test') { $cfg.drTest.vmSize } else { $vm.size }
        $vmCfg  = New-AzVMConfig -VMName $newVmName -VMSize $vmSize

        # Resolve OS family: prefer explicit `os` in inventory; otherwise read from
        # the source disk's OsType (set when the disk was created from an OS image).
        $osType = $null
        if ($vm.PSObject.Properties.Name -contains 'os' -and $vm.os) {
            $osType = $vm.os
        } else {
            $srcDisk = Get-AzDisk -ResourceGroupName $vm.resourceGroup -DiskName $vm.osDisk.name -ErrorAction SilentlyContinue
            if ($srcDisk -and $srcDisk.OsType) { $osType = $srcDisk.OsType.ToString() }
        }
        switch -Regex ($osType) {
            '^(?i)windows$' { $vmCfg = Set-AzVMOSDisk -VM $vmCfg -ManagedDiskId $osDisk.Id -CreateOption Attach -Windows }
            '^(?i)linux$'   { $vmCfg = Set-AzVMOSDisk -VM $vmCfg -ManagedDiskId $osDisk.Id -CreateOption Attach -Linux   }
            default         { throw "Cannot determine OS for VM '$($vm.name)'. Set 'os':'Windows'|'Linux' in the inventory." }
        }

        $vmCfg  = Add-AzVMNetworkInterface -VM $vmCfg -Id $nic.Id
        foreach ($dd in $dataDisks) {
            $vmCfg = Add-AzVMDataDisk -VM $vmCfg -Name $dd.disk.Name -ManagedDiskId $dd.disk.Id -Lun $dd.lun -CreateOption Attach
        }

        Invoke-WithRetry -OperationName "create VM $newVmName" -ScriptBlock {
            New-AzVM -ResourceGroupName $secCompRg -Location $secLoc -VM $vmCfg | Out-Null
        }

        $recoveredVms.Add([pscustomobject]@{
            sourceVm    = $vm.name
            recoveryVm  = $newVmName
            nicPrivateIp= (Get-AzNetworkInterface -ResourceGroupName $secCompRg -Name $nicName).IpConfigurations[0].PrivateIpAddress
            backendPool = $vm.appGatewayBackendPool
        })
    }

    # Failover only: wire NICs into App Gateway backend pool + flip Front Door priority.
    if ($Mode -eq 'Failover' -and $recoveredVms.Count -gt 0) {
        $agw = Get-AzApplicationGateway -ResourceGroupName $secNetRg -Name $cfg.secondary.appGateway.name
        foreach ($g in $recoveredVms | Group-Object backendPool) {
            $pool = $agw.BackendAddressPools | Where-Object Name -eq $g.Name
            if (-not $pool) { Write-DRWarn "Backend pool '$($g.Name)' not found on AppGw."; continue }
            $pool.BackendAddresses = @($g.Group | ForEach-Object { @{ IpAddress = $_.nicPrivateIp } })
        }
        Set-AzApplicationGateway -ApplicationGateway $agw | Out-Null
        Write-DRInfo "Updated App Gateway backend pools."

        # Front Door cutover (best-effort — comment out if you use Traffic Manager instead)
        if ($cfg.secondary.frontDoor) {
            try {
                Update-AzFrontDoorCdnOrigin `
                    -ResourceGroupName $secNetRg `
                    -ProfileName       $cfg.secondary.frontDoor.profileName `
                    -OriginGroupName   'og-app' `
                    -OriginName        'origin-secondary' `
                    -Priority          1 `
                    -EnabledState      'Enabled' | Out-Null
                Write-DRInfo "Front Door secondary origin promoted."
            } catch {
                Write-DRWarn "Front Door update skipped/failed: $($_.Exception.Message)"
            }
        }
    }

    [pscustomobject]@{
        mode         = $Mode
        timestampUtc = (Get-Date).ToUniversalTime().ToString('o')
        recovered    = $recoveredVms
        log          = $log
    } | ConvertTo-Json -Depth 6
}
finally {
    Stop-DRLog
}
