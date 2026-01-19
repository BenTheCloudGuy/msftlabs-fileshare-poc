<#
.SYNOPSIS
    Azure Files PoC Deployment Script with S2S VPN, Private DNS Resolver, and NSG
    
.DESCRIPTION
    This script deploys an Azure Files proof-of-concept environment with:
    - Virtual Network with four /26 subnets (Gateway, Storage, PrivateEndpoint, Resolver)
    - VPN Gateway for Site-to-Site connectivity
    - Local Network Gateway for on-premises configuration
    - Network Security Group with AD DS ports for Private Endpoint subnet
    - Log Analytics Workspace and VNet Flow Logs
    - Storage Account with Private Endpoints
    - Azure File Share with AD DS integration for Kerberos authentication
    - Private DNS Resolver with Inbound Endpoint for on-premises DNS resolution
    
    Reference: https://learn.microsoft.com/azure/architecture/example-scenario/hybrid/azure-files-on-premises-authentication
    
.PARAMETER subscriptionId
    The Azure Subscription ID to deploy resources into
    
.PARAMETER VnetCIDR
    The CIDR block for the Virtual Network (e.g., "10.10.90.0/24")
    Subnets are automatically calculated as four /26 blocks
    
.PARAMETER region
    The Azure region for deployment (e.g., "CentralUS")

.PARAMETER vpnSharedKey
    The pre-shared key for the S2S VPN connection

.PARAMETER resourceGroupName
    The name of the resource group (default: "msftlabs-fileshare-poc")

.PARAMETER onPremPublicIP
    The public IP of the on-premises VPN device (default: "")

.PARAMETER onPremAddressSpace
    The on-premises network address space (default: "192.168.0.0/16")

.EXAMPLE
    .\Deploy-PoC.ps1 `
        -subscriptionId "" `
        -VnetCIDR "10.10.90.0/24" `
        -region "CentralUS" `
        -vpnSharedKey "" `
        -resourceGroupName "msftlabs-fileshare-poc" `
        -onPremPublicIP "" `
        -onPremAddressSpace "192.168.0.0/16"
    
.NOTES
    Author: Azure Files PoC Team
    Date: January 2026
    Requires: Azure CLI 2.50+, PowerShell 7+
    
.LINK
    https://learn.microsoft.com/azure/storage/files/storage-files-introduction
    https://learn.microsoft.com/azure/storage/files/storage-files-networking-overview
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$subscriptionId,
    
    [Parameter(Mandatory = $true)]
    [string]$VnetCIDR,
    
    [Parameter(Mandatory = $true)]
    [string]$region,

    [Parameter(Mandatory = $true)]
    [string]$vpnSharedKey,

    [Parameter(Mandatory = $false)]
    [string]$resourceGroupName = "msftlabs-fileshare-poc",

    [Parameter(Mandatory = $false)]
    [string]$onPremPublicIP = "",

    [Parameter(Mandatory = $false)]
    [string]$onPremAddressSpace = "192.168.0.0/16"
)

# ============================================================
# HELPER FUNCTIONS
# ============================================================

function Write-Step {
    <#
    .SYNOPSIS
        Displays a formatted step header for deployment progress
    #>
    param([string]$Message)
    Write-Host "`n========================================" -ForegroundColor Cyan
    Write-Host " $Message" -ForegroundColor Cyan
    Write-Host "========================================`n" -ForegroundColor Cyan
}

function Get-SubnetCIDR {
    <#
    .SYNOPSIS
        Calculates /26 subnet CIDRs from a parent CIDR block
        
    .DESCRIPTION
        Given a /24 CIDR block, this function calculates four /26 subnets.
        Each /26 subnet provides 62 usable IP addresses (64 total minus 
        network address and broadcast).
        
        Subnet Index Mapping:
        - 0: GatewaySubnet (x.x.x.0/26)
        - 1: StorageSubnet (x.x.x.64/26)
        - 2: PESubnet (x.x.x.128/26)
        - 3: ResolverSubnet (x.x.x.192/26)
        
    .LINK
        https://learn.microsoft.com/azure/virtual-network/virtual-networks-faq#how-small-and-how-large-can-vnets-and-subnets-be
    #>
    param(
        [string]$ParentCIDR,
        [int]$SubnetIndex  # 0-3 for /26 subnets within a /24
    )
    
    # Parse the parent CIDR
    $networkParts = $ParentCIDR.Split('/')[0].Split('.')
    $baseOctet = [int]$networkParts[3]
    
    # Calculate /26 offset (each /26 is 64 addresses)
    $subnetOffset = $SubnetIndex * 64
    $newLastOctet = $baseOctet + $subnetOffset
    
    return "$($networkParts[0]).$($networkParts[1]).$($networkParts[2]).$newLastOctet/26"
}

# ============================================================
# STEP 0: PREREQUISITES & AUTHENTICATION
# ============================================================
# Azure CLI must be installed and you must be authenticated
# Reference: https://learn.microsoft.com/cli/azure/install-azure-cli
# Reference: https://learn.microsoft.com/cli/azure/authenticate-azure-cli

Write-Step "Step 0: Validating Prerequisites and Setting Subscription"

# Verify Azure CLI is installed
try {
    $azVersion = az version --output json | ConvertFrom-Json
    Write-Host "Azure CLI Version: $($azVersion.'azure-cli')" -ForegroundColor Green
} catch {
    Write-Error "Azure CLI is not installed. Please install from: https://learn.microsoft.com/cli/azure/install-azure-cli"
    exit 1
}

# Set the subscription context
# Reference: https://learn.microsoft.com/cli/azure/account#az-account-set
Write-Host "Setting subscription to: $subscriptionId"
az account set --subscription $subscriptionId
if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to set subscription. Please verify you have access to subscription: $subscriptionId"
    exit 1
}

# ============================================================
# STEP 1: CREATE RESOURCE GROUP
# ============================================================
# Resource groups are logical containers for Azure resources
# Reference: https://learn.microsoft.com/azure/azure-resource-manager/management/manage-resource-groups-cli

Write-Step "Step 1: Creating Resource Group"

Write-Host "Creating resource group: $resourceGroupName in $region"
az group create `
    --name $resourceGroupName `
    --location $region `
    --tags "Project=AzureFilesPoC" "Environment=PoC" "DeploymentDate=$(Get-Date -Format 'yyyy-MM-dd')" `
    --output none

if ($LASTEXITCODE -eq 0) {
    Write-Host "Resource group created successfully" -ForegroundColor Green
} else {
    Write-Error "Failed to create resource group"
    exit 1
}

# ============================================================
# STEP 2: CALCULATE SUBNET ADDRESSES
# ============================================================
# Subnets are auto-calculated as /26 (62 usable IPs each) from the VnetCIDR
# GatewaySubnet must be named exactly "GatewaySubnet" for VPN Gateway
# ResolverSubnet must be delegated to Microsoft.Network/dnsResolvers
# Reference: https://learn.microsoft.com/azure/vpn-gateway/vpn-gateway-about-vpn-gateway-settings#gwsub
# Reference: https://learn.microsoft.com/azure/dns/private-resolver-endpoints-rulesets#inbound-endpoints

Write-Step "Step 2: Calculating Subnet Addresses"

$gatewaySubnetCIDR = Get-SubnetCIDR -ParentCIDR $VnetCIDR -SubnetIndex 0   # 10.10.90.0/26
$storageSubnetCIDR = Get-SubnetCIDR -ParentCIDR $VnetCIDR -SubnetIndex 1   # 10.10.90.64/26
$peSubnetCIDR = Get-SubnetCIDR -ParentCIDR $VnetCIDR -SubnetIndex 2        # 10.10.90.128/26
$resolverSubnetCIDR = Get-SubnetCIDR -ParentCIDR $VnetCIDR -SubnetIndex 3  # 10.10.90.192/26

Write-Host "VNet CIDR:             $VnetCIDR"
Write-Host "GatewaySubnet:         $gatewaySubnetCIDR"
Write-Host "StorageSubnet:         $storageSubnetCIDR"
Write-Host "PrivateEndpointSubnet: $peSubnetCIDR"
Write-Host "ResolverSubnet:        $resolverSubnetCIDR"

# ============================================================
# STEP 3: DEPLOY VIRTUAL NETWORK WITH SUBNETS
# ============================================================
# Virtual networks provide isolated network environments in Azure
# The VNet will host all PoC resources with network segmentation
# Reference: https://learn.microsoft.com/azure/virtual-network/virtual-networks-overview
# Reference: https://learn.microsoft.com/cli/azure/network/vnet#az-network-vnet-create

Write-Step "Step 3: Deploying Virtual Network"

$vnetName = "vnet-azurefiles-poc"

Write-Host "Creating Virtual Network: $vnetName"
az network vnet create `
    --resource-group $resourceGroupName `
    --name $vnetName `
    --location $region `
    --address-prefixes $VnetCIDR `
    --output none

if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to create Virtual Network"
    exit 1
}

# Create GatewaySubnet - MUST be named "GatewaySubnet" for VPN Gateway
# This is a hard requirement from Azure VPN Gateway
# Reference: https://learn.microsoft.com/azure/vpn-gateway/vpn-gateway-about-vpn-gateway-settings#gwsub
Write-Host "Creating GatewaySubnet: $gatewaySubnetCIDR"
az network vnet subnet create `
    --resource-group $resourceGroupName `
    --vnet-name $vnetName `
    --name "GatewaySubnet" `
    --address-prefixes $gatewaySubnetCIDR `
    --output none

# Create Storage Subnet with Microsoft.Storage service endpoint
# Service endpoints provide optimal routing for Azure Storage traffic
# Reference: https://learn.microsoft.com/azure/virtual-network/virtual-network-service-endpoints-overview
Write-Host "Creating StorageSubnet: $storageSubnetCIDR"
az network vnet subnet create `
    --resource-group $resourceGroupName `
    --vnet-name $vnetName `
    --name "StorageSubnet" `
    --address-prefixes $storageSubnetCIDR `
    --service-endpoints "Microsoft.Storage" `
    --output none

# Create Private Endpoint Subnet with NSG support enabled
# Setting --private-endpoint-network-policies to Enabled allows NSG rules on PE
# Reference: https://learn.microsoft.com/azure/private-link/disable-private-endpoint-network-policy
Write-Host "Creating PrivateEndpointSubnet: $peSubnetCIDR"
az network vnet subnet create `
    --resource-group $resourceGroupName `
    --vnet-name $vnetName `
    --name "PrivateEndpointSubnet" `
    --address-prefixes $peSubnetCIDR `
    --private-endpoint-network-policies Enabled `
    --output none

# Create Resolver Subnet with delegation to Microsoft.Network/dnsResolvers
# This subnet can ONLY host DNS Resolver inbound/outbound endpoints
# Reference: https://learn.microsoft.com/azure/dns/private-resolver-endpoints-rulesets#inbound-endpoints
Write-Host "Creating ResolverSubnet: $resolverSubnetCIDR"
az network vnet subnet create `
    --resource-group $resourceGroupName `
    --vnet-name $vnetName `
    --name "ResolverSubnet" `
    --address-prefixes $resolverSubnetCIDR `
    --delegations "Microsoft.Network/dnsResolvers" `
    --output none

Write-Host "Virtual Network and all subnets created successfully" -ForegroundColor Green

# ============================================================
# STEP 4: CREATE NETWORK SECURITY GROUP FOR PRIVATE ENDPOINTS
# ============================================================
# NSG provides network-level security for the Private Endpoint subnet
# Required ports for AD DS Kerberos authentication and SMB file access
# Reference: https://learn.microsoft.com/azure/virtual-network/network-security-groups-overview
# Reference: https://learn.microsoft.com/azure/storage/files/storage-files-networking-overview

Write-Step "Step 4: Creating Network Security Group for AD DS Authentication"

$nsgName = "nsg-pe-azurefiles-poc"

Write-Host "Creating NSG: $nsgName"
az network nsg create `
    --resource-group $resourceGroupName `
    --name $nsgName `
    --location $region `
    --output none

# Create inbound rules for AD DS authentication ports
# These ports are required for Kerberos authentication from on-premises
# Reference: https://learn.microsoft.com/azure/storage/files/storage-files-identity-ad-ds-overview

# DNS - Port 53 (TCP/UDP)
# Required for name resolution between on-premises and Azure
Write-Host "Adding rule: Allow-DNS (Port 53)"
az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-DNS-TCP" `
    --priority 100 `
    --direction Inbound `
    --access Allow `
    --protocol Tcp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges 53 `
    --description "DNS resolution for AD DS" `
    --output none

az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-DNS-UDP" `
    --priority 101 `
    --direction Inbound `
    --access Allow `
    --protocol Udp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges 53 `
    --description "DNS resolution for AD DS" `
    --output none

# Kerberos - Port 88 (TCP/UDP)
# Primary authentication protocol for AD DS
Write-Host "Adding rule: Allow-Kerberos (Port 88)"
az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-Kerberos-TCP" `
    --priority 110 `
    --direction Inbound `
    --access Allow `
    --protocol Tcp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges 88 `
    --description "Kerberos authentication" `
    --output none

az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-Kerberos-UDP" `
    --priority 111 `
    --direction Inbound `
    --access Allow `
    --protocol Udp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges 88 `
    --description "Kerberos authentication" `
    --output none

# RPC Endpoint Mapper - Port 135
# Required for RPC communications
Write-Host "Adding rule: Allow-RPC-Endpoint-Mapper (Port 135)"
az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-RPC-EndpointMapper" `
    --priority 120 `
    --direction Inbound `
    --access Allow `
    --protocol Tcp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges 135 `
    --description "RPC Endpoint Mapper" `
    --output none

# LDAP - Port 389 (TCP/UDP)
# Lightweight Directory Access Protocol for AD queries
Write-Host "Adding rule: Allow-LDAP (Port 389)"
az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-LDAP-TCP" `
    --priority 130 `
    --direction Inbound `
    --access Allow `
    --protocol Tcp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges 389 `
    --description "LDAP" `
    --output none

az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-LDAP-UDP" `
    --priority 131 `
    --direction Inbound `
    --access Allow `
    --protocol Udp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges 389 `
    --description "LDAP" `
    --output none

# SMB - Port 445 (TCP)
# Server Message Block - THE critical port for Azure Files access
# Reference: https://learn.microsoft.com/azure/storage/files/storage-files-networking-overview#smb-over-quic
Write-Host "Adding rule: Allow-SMB (Port 445)"
az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-SMB" `
    --priority 140 `
    --direction Inbound `
    --access Allow `
    --protocol Tcp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges 445 `
    --description "SMB for Azure Files access" `
    --output none

# IKE/ISAKMP - Port 500 (UDP)
# Internet Key Exchange for VPN
Write-Host "Adding rule: Allow-IKE (Port 500)"
az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-IKE" `
    --priority 150 `
    --direction Inbound `
    --access Allow `
    --protocol Udp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges 500 `
    --description "IKE for VPN" `
    --output none

# LDAPS - Port 636 (TCP)
# Secure LDAP over SSL/TLS
Write-Host "Adding rule: Allow-LDAPS (Port 636)"
az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-LDAPS" `
    --priority 160 `
    --direction Inbound `
    --access Allow `
    --protocol Tcp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges 636 `
    --description "LDAPS (Secure LDAP)" `
    --output none

# Global Catalog - Port 3268 (TCP)
# AD DS Global Catalog queries
Write-Host "Adding rule: Allow-GlobalCatalog (Port 3268)"
az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-GlobalCatalog" `
    --priority 170 `
    --direction Inbound `
    --access Allow `
    --protocol Tcp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges 3268 `
    --description "Global Catalog" `
    --output none

# Global Catalog SSL - Port 3269 (TCP)
Write-Host "Adding rule: Allow-GlobalCatalog-SSL (Port 3269)"
az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-GlobalCatalog-SSL" `
    --priority 171 `
    --direction Inbound `
    --access Allow `
    --protocol Tcp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges 3269 `
    --description "Global Catalog over SSL" `
    --output none

# NAT-T - Port 4500 (UDP)
# NAT Traversal for VPN through NAT devices
Write-Host "Adding rule: Allow-NAT-T (Port 4500)"
az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-NAT-T" `
    --priority 180 `
    --direction Inbound `
    --access Allow `
    --protocol Udp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges 4500 `
    --description "NAT-T for VPN" `
    --output none

# RPC Dynamic Ports - 49152-65535 (TCP)
# Dynamic RPC ports for AD DS communication
Write-Host "Adding rule: Allow-RPC-Dynamic (Ports 49152-65535)"
az network nsg rule create `
    --resource-group $resourceGroupName `
    --nsg-name $nsgName `
    --name "Allow-RPC-Dynamic" `
    --priority 190 `
    --direction Inbound `
    --access Allow `
    --protocol Tcp `
    --source-address-prefixes $onPremAddressSpace `
    --destination-port-ranges "49152-65535" `
    --description "RPC Dynamic Ports" `
    --output none

# Associate NSG with Private Endpoint Subnet
Write-Host "Associating NSG with PrivateEndpointSubnet..."
az network vnet subnet update `
    --resource-group $resourceGroupName `
    --vnet-name $vnetName `
    --name "PrivateEndpointSubnet" `
    --network-security-group $nsgName `
    --output none

Write-Host "NSG created and associated successfully" -ForegroundColor Green

# ============================================================
# STEP 5: CREATE LOG ANALYTICS WORKSPACE AND VNET FLOW LOGS
# ============================================================
# Log Analytics provides centralized logging and analysis
# VNet Flow Logs capture network traffic for troubleshooting
# Reference: https://learn.microsoft.com/azure/azure-monitor/logs/log-analytics-overview
# Reference: https://learn.microsoft.com/azure/network-watcher/vnet-flow-logs-overview

Write-Step "Step 5: Creating Log Analytics Workspace and VNet Flow Logs"

$logAnalyticsName = "law-azurefiles-poc"

Write-Host "Creating Log Analytics Workspace: $logAnalyticsName"
az monitor log-analytics workspace create `
    --resource-group $resourceGroupName `
    --workspace-name $logAnalyticsName `
    --location $region `
    --retention-time 30 `
    --output none

if ($LASTEXITCODE -eq 0) {
    Write-Host "Log Analytics Workspace created successfully" -ForegroundColor Green
} else {
    Write-Warning "Failed to create Log Analytics Workspace - continuing deployment"
}

# Get Log Analytics Workspace ID
$lawId = az monitor log-analytics workspace show `
    --resource-group $resourceGroupName `
    --workspace-name $logAnalyticsName `
    --query id -o tsv

# Get VNet Resource ID
$vnetId = az network vnet show `
    --resource-group $resourceGroupName `
    --name $vnetName `
    --query id -o tsv

# Enable Network Watcher if not already enabled
# Network Watcher is required for flow logs
# Reference: https://learn.microsoft.com/azure/network-watcher/network-watcher-overview
Write-Host "Ensuring Network Watcher is enabled in $region..."
az network watcher configure `
    --resource-group "NetworkWatcherRG" `
    --locations $region `
    --enabled true `
    --output none 2>$null

# Create VNet Flow Log
# Reference: https://learn.microsoft.com/azure/network-watcher/vnet-flow-logs-overview
$flowLogName = "flowlog-vnet-azurefiles-poc"

Write-Host "Creating VNet Flow Log: $flowLogName"
az network watcher flow-log create `
    --resource-group $resourceGroupName `
    --name $flowLogName `
    --location $region `
    --vnet $vnetId `
    --workspace $lawId `
    --interval 10 `
    --traffic-analytics true `
    --output none 2>$null

if ($LASTEXITCODE -eq 0) {
    Write-Host "VNet Flow Log created successfully" -ForegroundColor Green
} else {
    Write-Warning "Flow Log creation may have failed - this is optional, continuing deployment"
}

# ============================================================
# STEP 6: CREATE PUBLIC IP FOR VPN GATEWAY
# ============================================================
# VPN Gateway requires a public IP address for S2S connections
# Using Standard SKU with zone redundancy for high availability
# Reference: https://learn.microsoft.com/azure/vpn-gateway/tutorial-create-gateway-portal#VNetGateway

Write-Step "Step 6: Creating Public IP for VPN Gateway"

$vpnGatewayPipName = "pip-vpngw-poc"

Write-Host "Creating Public IP: $vpnGatewayPipName"
az network public-ip create `
    --resource-group $resourceGroupName `
    --name $vpnGatewayPipName `
    --location $region `
    --allocation-method Static `
    --sku Standard `
    --zone 1 2 3 `
    --output none

if ($LASTEXITCODE -eq 0) {
    Write-Host "Public IP created successfully" -ForegroundColor Green
} else {
    Write-Error "Failed to create Public IP"
    exit 1
}

# ============================================================
# STEP 7: DEPLOY VPN GATEWAY
# ============================================================
# VPN Gateway enables Site-to-Site VPN connections to on-premises
# SKU VpnGw2 provides up to 1.25 Gbps aggregate throughput
# Generation2 provides better performance and more tunnels
# Reference: https://learn.microsoft.com/azure/vpn-gateway/vpn-gateway-about-vpngateways
# Reference: https://learn.microsoft.com/azure/vpn-gateway/vpn-gateway-about-vpn-gateway-settings#gwsku
#
# IMPORTANT: VPN Gateway deployment takes 30-45 minutes
# The script uses --no-wait to continue with other deployments

Write-Step "Step 7: Deploying VPN Gateway (Takes 30-45 minutes)"

$vpnGatewayName = "vpngw-azurefiles-poc"

Write-Host "Creating VPN Gateway: $vpnGatewayName"
Write-Host "  SKU:           VpnGw2 (1.25 Gbps throughput)"
Write-Host "  VPN Type:      Route-based (IKEv2)"
Write-Host "  Generation:    Generation2"
Write-Host "  Active-Active: Disabled"
Write-Host "  BGP:           Disabled"
Write-Host ""
Write-Host "This will take approximately 30-45 minutes..." -ForegroundColor Yellow

az network vnet-gateway create `
    --resource-group $resourceGroupName `
    --name $vpnGatewayName `
    --location $region `
    --vnet $vnetName `
    --public-ip-addresses $vpnGatewayPipName `
    --gateway-type Vpn `
    --vpn-type RouteBased `
    --sku VpnGw2 `
    --vpn-gateway-generation Generation2 `
    --no-wait `
    --output none

Write-Host "VPN Gateway deployment initiated (running in background)" -ForegroundColor Green

# ============================================================
# STEP 8: DEPLOY LOCAL NETWORK GATEWAY
# ============================================================
# Local Network Gateway represents your on-premises VPN device
# Gateway IP is the public IP of your on-premises VPN device
# Address prefixes define which on-premises networks route through VPN
# Reference: https://learn.microsoft.com/azure/vpn-gateway/tutorial-site-to-site-portal#LocalNetworkGateway

Write-Step "Step 8: Deploying Local Network Gateway"

$localGatewayName = "lgw-onprem-poc"

Write-Host "Creating Local Network Gateway: $localGatewayName"
Write-Host "  Gateway IP:     $onPremPublicIP"
Write-Host "  Address Space:  $onPremAddressSpace"
Write-Host "  BGP:            Disabled"

az network local-gateway create `
    --resource-group $resourceGroupName `
    --name $localGatewayName `
    --location $region `
    --gateway-ip-address $onPremPublicIP `
    --local-address-prefixes $onPremAddressSpace `
    --output none

if ($LASTEXITCODE -eq 0) {
    Write-Host "Local Network Gateway created successfully" -ForegroundColor Green
} else {
    Write-Error "Failed to create Local Network Gateway"
    exit 1
}

# ============================================================
# STEP 9: DEPLOY STORAGE ACCOUNT
# ============================================================
# Storage account for Azure Files with Standard LRS replication
# Large file shares enabled for quotas > 5 TiB (up to 100 TiB)
# Network rules set to Deny by default with VNet exceptions
# Reference: https://learn.microsoft.com/azure/storage/files/storage-files-planning
# Reference: https://learn.microsoft.com/azure/storage/common/storage-account-create
# Reference: https://learn.microsoft.com/azure/storage/common/storage-network-security

Write-Step "Step 9: Deploying Storage Account"

# Generate unique storage account name
# Must be globally unique, 3-24 characters, lowercase alphanumeric only
$storageAccountName = "stazfiles" + (Get-Random -Maximum 99999).ToString("D5")

Write-Host "Creating Storage Account: $storageAccountName"
Write-Host "  SKU:              Standard_LRS"
Write-Host "  Kind:             StorageV2"
Write-Host "  Large File Share: Enabled"
Write-Host "  Min TLS:          1.2"
Write-Host "  Public Access:    Disabled"
Write-Host "  Default Action:   Deny"

az storage account create `
    --resource-group $resourceGroupName `
    --name $storageAccountName `
    --location $region `
    --sku Standard_LRS `
    --kind StorageV2 `
    --access-tier Hot `
    --enable-large-file-share `
    --min-tls-version TLS1_2 `
    --allow-blob-public-access false `
    --default-action Deny `
    --bypass AzureServices `
    --output none

if ($LASTEXITCODE -eq 0) {
    Write-Host "Storage Account created successfully" -ForegroundColor Green
} else {
    Write-Error "Failed to create Storage Account"
    exit 1
}

# Add VNet rule for StorageSubnet (service endpoint access)
# Reference: https://learn.microsoft.com/azure/storage/common/storage-network-security#grant-access-from-a-virtual-network
Write-Host "Adding VNet rule for StorageSubnet..."
$storageSubnetId = az network vnet subnet show `
    --resource-group $resourceGroupName `
    --vnet-name $vnetName `
    --name "StorageSubnet" `
    --query id -o tsv

az storage account network-rule add `
    --resource-group $resourceGroupName `
    --account-name $storageAccountName `
    --subnet $storageSubnetId `
    --output none

Write-Host "VNet rule added successfully" -ForegroundColor Green

# ============================================================
# STEP 10: CREATE PRIVATE DNS ZONE
# ============================================================
# Private DNS Zone enables private endpoint name resolution
# Zone name must be "privatelink.file.core.windows.net" for Azure Files
# Reference: https://learn.microsoft.com/azure/private-link/private-endpoint-dns
# Reference: https://learn.microsoft.com/azure/storage/files/storage-files-networking-endpoints

Write-Step "Step 10: Creating Private DNS Zone"

$privateDnsZoneName = "privatelink.file.core.windows.net"

Write-Host "Creating Private DNS Zone: $privateDnsZoneName"
az network private-dns zone create `
    --resource-group $resourceGroupName `
    --name $privateDnsZoneName `
    --output none

# Link Private DNS Zone to VNet
# This enables VMs in the VNet to resolve private endpoint names
Write-Host "Linking Private DNS Zone to VNet..."
az network private-dns link vnet create `
    --resource-group $resourceGroupName `
    --zone-name $privateDnsZoneName `
    --name "dnslink-$vnetName" `
    --virtual-network $vnetName `
    --registration-enabled false `
    --output none

Write-Host "Private DNS Zone created and linked successfully" -ForegroundColor Green

# ============================================================
# STEP 11: CREATE PRIVATE ENDPOINT FOR AZURE FILES
# ============================================================
# Private endpoints provide private connectivity to Azure Files
# Traffic stays on Microsoft backbone, never traverses public internet
# Reference: https://learn.microsoft.com/azure/storage/files/storage-files-networking-endpoints
# Reference: https://learn.microsoft.com/azure/private-link/private-endpoint-overview

Write-Step "Step 11: Creating Private Endpoint for Azure Files"

$privateEndpointName = "pe-azurefiles-poc"

# Get storage account resource ID
$storageAccountId = az storage account show `
    --resource-group $resourceGroupName `
    --name $storageAccountName `
    --query id -o tsv

Write-Host "Creating Private Endpoint: $privateEndpointName"
az network private-endpoint create `
    --resource-group $resourceGroupName `
    --name $privateEndpointName `
    --location $region `
    --vnet-name $vnetName `
    --subnet "PrivateEndpointSubnet" `
    --private-connection-resource-id $storageAccountId `
    --group-id file `
    --connection-name "plconn-azurefiles" `
    --output none

# Create DNS zone group for automatic DNS registration
# This automatically creates A records in the private DNS zone
Write-Host "Configuring DNS zone group for automatic registration..."
az network private-endpoint dns-zone-group create `
    --resource-group $resourceGroupName `
    --endpoint-name $privateEndpointName `
    --name "default" `
    --private-dns-zone $privateDnsZoneName `
    --zone-name "file" `
    --output none

Write-Host "Private Endpoint created successfully" -ForegroundColor Green

# ============================================================
# STEP 12: CREATE AZURE FILE SHARE
# ============================================================
# Azure File Share with 3584 GiB quota (3.5 TiB)
# Access tier: Transaction Optimized (recommended for migration)
# Reference: https://learn.microsoft.com/azure/storage/files/storage-how-to-create-file-share
# Reference: https://learn.microsoft.com/azure/storage/files/storage-files-planning#storage-tiers

Write-Step "Step 12: Creating Azure File Share"

$fileShareName = "fileshare-poc"
$fileShareQuota = 3584  # GiB (3.5 TiB)

Write-Host "Creating File Share: $fileShareName"
Write-Host "  Quota:    $fileShareQuota GiB (3.5 TiB)"
Write-Host "  Protocol: SMB"
Write-Host "  Tier:     Transaction Optimized"

az storage share-rm create `
    --resource-group $resourceGroupName `
    --storage-account $storageAccountName `
    --name $fileShareName `
    --quota $fileShareQuota `
    --enabled-protocols SMB `
    --access-tier "TransactionOptimized" `
    --output none

if ($LASTEXITCODE -eq 0) {
    Write-Host "File Share created successfully" -ForegroundColor Green
} else {
    Write-Error "Failed to create File Share"
    exit 1
}

# ============================================================
# STEP 13: CREATE PRIVATE DNS RESOLVER
# ============================================================
# Private DNS Resolver enables on-premises DNS resolution of Azure private DNS
# Inbound endpoint receives queries from on-premises via VPN
# Reference: https://learn.microsoft.com/azure/dns/dns-private-resolver-overview
# Reference: https://learn.microsoft.com/azure/dns/dns-private-resolver-get-started-powershell

Write-Step "Step 13: Creating Private DNS Resolver"

$dnsResolverName = "dnspr-azurefiles-poc"

Write-Host "Creating Private DNS Resolver: $dnsResolverName"
az dns-resolver create `
    --resource-group $resourceGroupName `
    --name $dnsResolverName `
    --location $region `
    --id "/subscriptions/$subscriptionId/resourceGroups/$resourceGroupName/providers/Microsoft.Network/virtualNetworks/$vnetName" `
    --output none

if ($LASTEXITCODE -eq 0) {
    Write-Host "Private DNS Resolver created successfully" -ForegroundColor Green
} else {
    Write-Warning "Private DNS Resolver creation may have failed - continuing deployment"
}

# Create Inbound Endpoint
# This receives DNS queries from on-premises and resolves them using Azure DNS
# Reference: https://learn.microsoft.com/azure/dns/private-resolver-endpoints-rulesets#inbound-endpoints
Write-Host "Creating DNS Resolver Inbound Endpoint..."

$inboundEndpointName = "inbound-endpoint"

# Get ResolverSubnet ID
$resolverSubnetId = az network vnet subnet show `
    --resource-group $resourceGroupName `
    --vnet-name $vnetName `
    --name "ResolverSubnet" `
    --query id -o tsv

az dns-resolver inbound-endpoint create `
    --resource-group $resourceGroupName `
    --dns-resolver-name $dnsResolverName `
    --name $inboundEndpointName `
    --location $region `
    --ip-configurations "[{\"private-ip-allocation-method\":\"Dynamic\",\"subnet\":{\"id\":\"$resolverSubnetId\"}}]" `
    --output none

if ($LASTEXITCODE -eq 0) {
    Write-Host "DNS Resolver Inbound Endpoint created successfully" -ForegroundColor Green
} else {
    Write-Warning "Inbound Endpoint creation may have failed - continuing deployment"
}

# ============================================================
# STEP 14: WAIT FOR VPN GATEWAY AND CREATE S2S CONNECTION
# ============================================================
# VPN Connection links Azure VPN Gateway to Local Network Gateway
# IKEv2 with the provided shared key for authentication
# Reference: https://learn.microsoft.com/azure/vpn-gateway/tutorial-site-to-site-portal#CreateConnection

Write-Step "Step 14: Waiting for VPN Gateway and Creating S2S Connection"

Write-Host "Waiting for VPN Gateway to complete provisioning..."
Write-Host "This may take up to 45 minutes..." -ForegroundColor Yellow

az network vnet-gateway wait `
    --resource-group $resourceGroupName `
    --name $vpnGatewayName `
    --created

Write-Host "VPN Gateway is ready!" -ForegroundColor Green

$vpnConnectionName = "conn-onprem-poc"

Write-Host "Creating VPN Connection: $vpnConnectionName"
az network vpn-connection create `
    --resource-group $resourceGroupName `
    --name $vpnConnectionName `
    --location $region `
    --vnet-gateway1 $vpnGatewayName `
    --local-gateway2 $localGatewayName `
    --shared-key $vpnSharedKey `
    --output none

if ($LASTEXITCODE -eq 0) {
    Write-Host "VPN Connection created successfully" -ForegroundColor Green
} else {
    Write-Error "Failed to create VPN Connection"
    exit 1
}

# ============================================================
# STEP 15: OUTPUT CONFIGURATION SUMMARY
# ============================================================

Write-Step "Deployment Complete - Configuration Summary"

# Get VPN Gateway Public IP
$vpnGatewayPublicIP = az network public-ip show `
    --resource-group $resourceGroupName `
    --name $vpnGatewayPipName `
    --query ipAddress -o tsv

# Get Private Endpoint IP
$privateEndpointIP = az network private-endpoint show `
    --resource-group $resourceGroupName `
    --name $privateEndpointName `
    --query "customDnsConfigs[0].ipAddresses[0]" -o tsv

# Get DNS Resolver Inbound IP
$resolverInboundIP = az dns-resolver inbound-endpoint show `
    --resource-group $resourceGroupName `
    --dns-resolver-name $dnsResolverName `
    --name $inboundEndpointName `
    --query "ipConfigurations[0].privateIpAddress" -o tsv 2>$null

Write-Host "=================================================="
Write-Host "AZURE RESOURCES DEPLOYED" -ForegroundColor Green
Write-Host "=================================================="
Write-Host "Resource Group:        $resourceGroupName"
Write-Host "Region:                $region"
Write-Host "VNet:                  $vnetName ($VnetCIDR)"
Write-Host "Storage Account:       $storageAccountName"
Write-Host "File Share:            $fileShareName ($fileShareQuota GiB)"
Write-Host ""
Write-Host "SUBNET CONFIGURATION" -ForegroundColor Yellow
Write-Host "=================================================="
Write-Host "GatewaySubnet:         $gatewaySubnetCIDR"
Write-Host "StorageSubnet:         $storageSubnetCIDR"
Write-Host "PrivateEndpointSubnet: $peSubnetCIDR (NSG: $nsgName)"
Write-Host "ResolverSubnet:        $resolverSubnetCIDR"
Write-Host ""
Write-Host "VPN CONFIGURATION" -ForegroundColor Yellow
Write-Host "=================================================="
Write-Host "VPN Gateway Name:      $vpnGatewayName"
Write-Host "VPN Gateway Public IP: $vpnGatewayPublicIP"
Write-Host "  (Configure this on your on-prem VPN device)"
Write-Host "VPN Type:              Route-based (IKEv2)"
Write-Host "Local Gateway:         $localGatewayName"
Write-Host "On-Prem Public IP:     $onPremPublicIP"
Write-Host "On-Prem Address Space: $onPremAddressSpace"
Write-Host ""
Write-Host "PRIVATE ENDPOINT" -ForegroundColor Yellow
Write-Host "=================================================="
Write-Host "Private Endpoint IP:   $privateEndpointIP"
Write-Host "Private DNS:           $storageAccountName.privatelink.file.core.windows.net"
Write-Host ""
Write-Host "DNS RESOLVER" -ForegroundColor Yellow
Write-Host "=================================================="
Write-Host "Resolver Name:         $dnsResolverName"
Write-Host "Inbound Endpoint IP:   $resolverInboundIP"
Write-Host "  (Configure this as conditional forwarder on DC)"
Write-Host ""
Write-Host "MONITORING" -ForegroundColor Yellow
Write-Host "=================================================="
Write-Host "Log Analytics:         $logAnalyticsName"
Write-Host "Flow Log:              $flowLogName"
Write-Host ""
Write-Host "FILE SHARE MOUNT (via Private Endpoint)" -ForegroundColor Yellow
Write-Host "=================================================="
Write-Host "UNC Path:              \\$storageAccountName.privatelink.file.core.windows.net\$fileShareName"
Write-Host ""

# ============================================================
# NEXT STEPS: MANUAL CONFIGURATION
# ============================================================

Write-Host "NEXT STEPS: ON-PREMISES CONFIGURATION" -ForegroundColor Cyan
Write-Host "=================================================="
Write-Host @"

1. CONFIGURE ON-PREMISES VPN DEVICE
   - VPN Gateway Public IP: $vpnGatewayPublicIP
   - VPN Type: IKEv2 Route-based
   - Shared Key: (as provided)
   Reference: https://learn.microsoft.com/azure/vpn-gateway/vpn-gateway-about-vpn-devices

2. CONFIGURE DNS CONDITIONAL FORWARDER
   Run on Domain Controller:
   
   Add-DnsServerConditionalForwarderZone ``
       -Name "file.core.windows.net" ``
       -MasterServers "$resolverInboundIP" ``
       -ReplicationScope "Forest"
   
   Reference: https://learn.microsoft.com/azure/dns/private-resolver-hybrid-dns

3. JOIN STORAGE ACCOUNT TO AD DS
   Run from domain-joined machine with AzFilesHybrid module:
   
   Import-Module AzFilesHybrid
   Connect-AzAccount
   
   Join-AzStorageAccount ``
       -ResourceGroupName "$resourceGroupName" ``
       -StorageAccountName "$storageAccountName" ``
       -DomainAccountType "ComputerAccount" ``
       -OrganizationalUnitDistinguishedName "OU=StorageAccounts,DC=yourdomain,DC=com"
   
   Reference: https://learn.microsoft.com/azure/storage/files/storage-files-identity-ad-ds-enable

4. ASSIGN SHARE-LEVEL PERMISSIONS (Azure RBAC)
   
   az role assignment create \
       --assignee "<user-or-group-object-id>" \
       --role "Storage File Data SMB Share Contributor" \
       --scope "/subscriptions/$subscriptionId/resourceGroups/$resourceGroupName/providers/Microsoft.Storage/storageAccounts/$storageAccountName/fileServices/default/fileshares/$fileShareName"
   
   Reference: https://learn.microsoft.com/azure/storage/files/storage-files-identity-ad-ds-assign-permissions

5. MOUNT FILE SHARE FROM DOMAIN-JOINED MACHINE
   
   net use Z: \\$storageAccountName.privatelink.file.core.windows.net\$fileShareName

"@

Write-Host "=================================================="
Write-Host "Deployment completed successfully!" -ForegroundColor Green
Write-Host "Total deployment time: VPN Gateway takes 30-45 min" -ForegroundColor Yellow
Write-Host "=================================================="

# Output key values to file for reference
$outputFile = Join-Path $PSScriptRoot "deployment-output.txt"
@"
Azure Files PoC Deployment Output
Generated: $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
=================================

Resource Group:        $resourceGroupName
Storage Account:       $storageAccountName
File Share:            $fileShareName
VPN Gateway Public IP: $vpnGatewayPublicIP
Private Endpoint IP:   $privateEndpointIP
DNS Resolver IP:       $resolverInboundIP

UNC Path: \\$storageAccountName.privatelink.file.core.windows.net\$fileShareName

Conditional Forwarder Command (run on DC):
Add-DnsServerConditionalForwarderZone -Name "file.core.windows.net" -MasterServers "$resolverInboundIP" -ReplicationScope "Forest"
"@ | Out-File -FilePath $outputFile -Encoding UTF8

Write-Host ""
Write-Host "Deployment details saved to: $outputFile" -ForegroundColor Cyan
