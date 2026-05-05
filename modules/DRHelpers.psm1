<#
.SYNOPSIS
    Shared helpers for the DR toolkit: logging, retry, config loading, Az wrappers.
.NOTES
    Imported by every script via:  Import-Module "$PSScriptRoot/../modules/DRHelpers.psm1" -Force
#>

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-DRConfig {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $ConfigPath
    )
    if (-not (Test-Path $ConfigPath)) {
        throw "Config file not found: $ConfigPath"
    }
    $cfg = Get-Content -Raw -Path $ConfigPath | ConvertFrom-Json -Depth 20
    foreach ($required in 'subscriptionId','primary','secondary','vms') {
        if (-not $cfg.PSObject.Properties.Name -contains $required) {
            throw "Config is missing required property: $required"
        }
    }
    return $cfg
}

function Start-DRLog {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $LogDirectory,
        [Parameter(Mandatory)] [string] $ScriptName
    )
    if (-not (Test-Path $LogDirectory)) {
        New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
    }
    $ts   = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $file = Join-Path $LogDirectory "$ScriptName-$ts.log"
    Start-Transcript -Path $file -Append | Out-Null
    return $file
}

function Stop-DRLog {
    try { Stop-Transcript | Out-Null } catch { }
}

function Write-DRInfo  { param([string]$Message) Write-Host "[INFO ] $(Get-Date -Format o) $Message" -ForegroundColor Cyan }
function Write-DRWarn  { param([string]$Message) Write-Warning "[WARN ] $Message" }
function Write-DRError { param([string]$Message) Write-Error  "[ERROR] $Message" }

function Invoke-WithRetry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [scriptblock] $ScriptBlock,
        [int]    $MaxAttempts  = 5,
        [int]    $DelaySeconds = 5,
        [string] $OperationName = 'operation'
    )
    for ($i = 1; $i -le $MaxAttempts; $i++) {
        try {
            return & $ScriptBlock
        } catch {
            if ($i -eq $MaxAttempts) { throw }
            Write-DRWarn "$OperationName attempt $i/$MaxAttempts failed: $($_.Exception.Message). Retrying in ${DelaySeconds}s..."
            Start-Sleep -Seconds ($DelaySeconds * $i)
        }
    }
}

function Connect-DRSubscription {
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string] $SubscriptionId)
    $ctx = Get-AzContext -ErrorAction SilentlyContinue
    if (-not $ctx -or $ctx.Subscription.Id -ne $SubscriptionId) {
        Write-DRInfo "Setting Az context to subscription $SubscriptionId"
        Set-AzContext -SubscriptionId $SubscriptionId | Out-Null
    }
}

function Get-DRSnapshotName {
    param(
        [Parameter(Mandatory)] [string] $DiskName,
        [string] $Suffix = (Get-Date -Format 'yyyyMMddHHmm')
    )
    # Snapshot names: 1-80 chars, alphanumeric, dash, underscore.
    $name = "$DiskName-snap-$Suffix"
    if ($name.Length -gt 80) { $name = $name.Substring(0,80) }
    return $name
}

Export-ModuleMember -Function *
