<#
.SYNOPSIS
    Idempotently deploys (or updates) the secondary-region App Gateway and its VNet
    using bicep/appgw.bicep, parameterized from the DR config.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $ConfigPath
)

Import-Module "$PSScriptRoot/../modules/DRHelpers.psm1" -Force
$cfg = Get-DRConfig -ConfigPath $ConfigPath
$log = Start-DRLog -LogDirectory $cfg.logging.logDirectory -ScriptName '02-DeployAppGw'

try {
    Connect-DRSubscription -SubscriptionId $cfg.subscriptionId

    $rg  = $cfg.secondary.resourceGroups.network
    $loc = $cfg.secondary.location
    if (-not (Get-AzResourceGroup -Name $rg -ErrorAction SilentlyContinue)) {
        Write-DRInfo "Creating RG '$rg' in $loc"
        New-AzResourceGroup -Name $rg -Location $loc | Out-Null
    }

    $bicep = Resolve-Path "$PSScriptRoot/../bicep/appgw.bicep"
    $vnet  = $cfg.secondary.vnet
    $agw   = $cfg.secondary.appGateway

    $params = @{
        location              = $loc
        appGwName             = $agw.name
        vnetName              = $vnet.name
        vnetAddressPrefix     = $vnet.addressSpace
        appGwSubnetName       = $vnet.subnets.appgw.name
        appGwSubnetPrefix     = $vnet.subnets.appgw.prefix
        workloadSubnetName    = $vnet.subnets.workload.name
        workloadSubnetPrefix  = $vnet.subnets.workload.prefix
        drTestSubnetName      = $vnet.subnets.drTest.name
        drTestSubnetPrefix    = $vnet.subnets.drTest.prefix
        publicIpName          = $agw.publicIpName
        sku                   = $agw.sku
        minCapacity           = [int]$agw.minCapacity
        maxCapacity           = [int]$agw.maxCapacity
        tags                  = @{ workload = 'dr-landing-zone'; managedBy = 'dr-toolkit' }
    }

    Write-DRInfo "Deploying $bicep into RG $rg ..."
    $deployment = New-AzResourceGroupDeployment `
        -ResourceGroupName $rg `
        -Name "dr-appgw-$(Get-Date -Format 'yyyyMMddHHmm')" `
        -TemplateFile $bicep `
        -TemplateParameterObject $params `
        -Mode Incremental

    [pscustomobject]@{
        status         = $deployment.ProvisioningState
        appGatewayId   = $deployment.Outputs.appGatewayId.Value
        appGatewayName = $deployment.Outputs.appGatewayName.Value
        publicIp       = $deployment.Outputs.publicIp.Value
        log            = $log
    } | ConvertTo-Json -Depth 4
}
finally {
    Stop-DRLog
}
