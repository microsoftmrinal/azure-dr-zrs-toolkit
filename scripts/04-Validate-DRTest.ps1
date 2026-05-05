<#
.SYNOPSIS
    Validates a DR test: confirms recovery VMs are running and reachable,
    runs an optional HTTP smoke test against the secondary App Gateway public IP.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigPath,
    [string] $SmokeTestPath = '/healthz',
    [int]    $TimeoutSec    = 10
)

Import-Module "$PSScriptRoot/../modules/DRHelpers.psm1" -Force
$cfg = Get-DRConfig -ConfigPath $ConfigPath
$log = Start-DRLog -LogDirectory $cfg.logging.logDirectory -ScriptName '04-Validate'

try {
    Connect-DRSubscription -SubscriptionId $cfg.subscriptionId

    $secCompRg = $cfg.secondary.resourceGroups.compute
    $prefix    = $cfg.drTest.vmNamePrefix
    $vms = Get-AzVM -ResourceGroupName $secCompRg -Status | Where-Object { $_.Name -like "$prefix*" }

    $vmReport = foreach ($vm in $vms) {
        $power = ($vm.Statuses | Where-Object Code -like 'PowerState/*').Code
        [pscustomobject]@{ name = $vm.Name; power = $power; provisioning = $vm.ProvisioningState }
    }

    # Smoke test against secondary App Gateway public IP, if it exists.
    $smoke = $null
    $pip = Get-AzPublicIpAddress -ResourceGroupName $cfg.secondary.resourceGroups.network `
              -Name $cfg.secondary.appGateway.publicIpName -ErrorAction SilentlyContinue
    if ($pip -and $pip.IpAddress) {
        $url = "http://$($pip.IpAddress)$SmokeTestPath"
        try {
            $resp = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec $TimeoutSec
            $smoke = [pscustomobject]@{ url = $url; status = $resp.StatusCode; ok = $true }
        } catch {
            $smoke = [pscustomobject]@{ url = $url; status = $null; ok = $false; error = $_.Exception.Message }
        }
    }

    [pscustomobject]@{
        timestampUtc = (Get-Date).ToUniversalTime().ToString('o')
        vmCount      = $vmReport.Count
        vms          = $vmReport
        smokeTest    = $smoke
        log          = $log
    } | ConvertTo-Json -Depth 6
}
finally {
    Stop-DRLog
}
