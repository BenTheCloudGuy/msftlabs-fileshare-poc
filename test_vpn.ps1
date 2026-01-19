<#
.SYNOPSIS
  Collects Azure VPN/S2S-related configuration in a resource group and writes a single JSON file.

.DESCRIPTION
  Uses Azure CLI ("az") from PowerShell to gather:
    - VPN-related resource inventory (Network resources)
    - Virtual Network Gateways (full)
    - VPN Connections (full + key-field view)
    - Local Network Gateways (full)
    - Public IPs (full)
    - VNets + Subnets (full)
    - Diagnostic settings for vnet gateways + connections (if any)

  Outputs one JSON file you can share for evaluation by support/engineering.

.REQUIREMENTS
  - Azure CLI installed and logged in: az login
  - Permission to read the subscription/RG resources

.USAGE
  .\Get-AzureVpnDump.ps1 -SubscriptionId '' -ResourceGroup 'msftlabs-fileshare-poc'
#>

[CmdletBinding()]
param(
  [Parameter(Mandatory=$false)]
  [string]$SubscriptionId = '',

  [Parameter(Mandatory=$false)]
  [string]$ResourceGroup  = 'msftlabs-fileshare-poc',

  [Parameter(Mandatory=$false)]
  [string]$OutputPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Assert-AzCli {
  if (-not (Get-Command az -ErrorAction SilentlyContinue)) {
    throw "Azure CLI ('az') not found in PATH. Install Azure CLI and retry."
  }
}

function Invoke-AzJson {
  param(
    [Parameter(Mandatory=$true)][string]$CommandLine
  )
  # Runs az ... -o json and converts to PowerShell objects
  $json = Invoke-Expression $CommandLine
  if ([string]::IsNullOrWhiteSpace($json)) { return $null }
  return ($json | ConvertFrom-Json)
}

function Try-Invoke-AzJson {
  param(
    [Parameter(Mandatory=$true)][string]$CommandLine
  )
  try {
    return Invoke-AzJson -CommandLine $CommandLine
  } catch {
    return [pscustomobject]@{
      error   = $_.Exception.Message
      command = $CommandLine
    }
  }
}

Assert-AzCli

# Set subscription context
& az account set --subscription $SubscriptionId | Out-Null

# Default output file path
if (-not $OutputPath) {
  $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
  $OutputPath = Join-Path -Path (Get-Location) -ChildPath ("vpn-dump-$ResourceGroup-$stamp.json")
}

# Gather data
$resources = Invoke-AzJson @"
az resource list -g "$ResourceGroup" --query "[?contains(type,'Microsoft.Network/virtualNetworkGateways') || contains(type,'Microsoft.Network/connections') || contains(type,'Microsoft.Network/localNetworkGateways') || contains(type,'Microsoft.Network/publicIPAddresses') || contains(type,'Microsoft.Network/virtualNetworks')]" -o json
"@

$vnetGateways = Invoke-AzJson @"
az network vnet-gateway list -g "$ResourceGroup" -o json
"@

$vpnConnections = Invoke-AzJson @"
az network vpn-connection list -g "$ResourceGroup" -o json
"@

$vpnConnectionsKeyView = Invoke-AzJson @"
az network vpn-connection list -g "$ResourceGroup" --query "[].{name:name,connectionType:connectionType,status:connectionStatus,enableBgp:enableBgp,dpdTimeoutSeconds:dpdTimeoutSeconds,usePolicyBasedTrafficSelectors:usePolicyBasedTrafficSelectors,ikeProtocol:ikeProtocol,ingressBytes:ingressBytesTransferred,egressBytes:egressBytesTransferred,ipsecPolicies:ipsecPolicies,localNetworkGateway2:localNetworkGateway2.id,virtualNetworkGateway1:virtualNetworkGateway1.id,virtualNetworkGateway2:virtualNetworkGateway2.id}" -o json
"@

$localGateways = Invoke-AzJson @"
az network local-gateway list -g "$ResourceGroup" -o json
"@

$publicIps = Invoke-AzJson @"
az network public-ip list -g "$ResourceGroup" -o json
"@

$vnets = Invoke-AzJson @"
az network vnet list -g "$ResourceGroup" -o json
"@

# Diagnostic settings for VPN gateway + connection resources (best effort)
$diag = @()
$diagIds = @()

if ($resources) {
  $diagIds = @(
    $resources |
      Where-Object { $_.type -in @('Microsoft.Network/virtualNetworkGateways','Microsoft.Network/connections') } |
      Select-Object -ExpandProperty id
  )
}

foreach ($id in $diagIds) {
  $ds = Try-Invoke-AzJson -CommandLine ("az monitor diagnostic-settings list --resource `"$id`" -o json")
  $diag += [pscustomobject]@{
    resourceId         = $id
    diagnosticSettings = $ds
  }
}

# Metadata
$meta = [ordered]@{
  subscriptionId = $SubscriptionId
  resourceGroup  = $ResourceGroup
  collectedAtUtc = (Get-Date).ToUniversalTime().ToString('o')
  azVersion      = (Invoke-AzJson -CommandLine "az version -o json")
}

# Final object
$outObj = [ordered]@{
  meta                  = $meta
  resources             = $resources
  virtualNetworkGateways = $vnetGateways
  vpnConnections        = $vpnConnections
  vpnConnectionsKeyView = $vpnConnectionsKeyView
  localNetworkGateways  = $localGateways
  publicIps             = $publicIps
  vnets                 = $vnets
  diagnosticSettings    = $diag
}

# Write JSON
$outObj | ConvertTo-Json -Depth 100 | Set-Content -Path $OutputPath -Encoding UTF8

Write-Host "Wrote: $OutputPath"
Write-Host "Share that JSON file here for evaluation."
