# Azure Files PoC #

## Resources List ##

- **Resource Group** Contains all resources for PoC
- **Virtual Network** Core network compornent with /24 Address space. 
    - Subnets:
        - GatewaySubnet: Dedicated to Azure VPN
        - StoragePESubnet: Dedicated to PrivateEndpoints
        - ResolverDNSSubnet: Dedicated to Azure Private Resolver Inbound Endpoint.
- **Site-to-Site VPN** for secure hybrid connectivity from Onprem to Azure Files over IPSec
    - Virtual Network Gateway: This is the Azure VPN
    - Local Network Gateway: Tells Azure about onprem infra.
    - Connection: Connects VNG and LNG and sets things like Pre-Shared Key. 
- **Azure Storage Account** with Private Endpoints
    - Azure Files: File Share for PoC -  (3.5 TiB) 
    - Identity: AD DS / Kerberos authentication to onPrem Domain
    - Private Endpoints: Used to give Azure Storage Accounts access to PrivateIP
- **Azure DNS Resources** Used to manage DNS at scale for OnPrem to Azure. 
    - Azure DNS Resolver: Used to forward OnPrem to Azure DNS for Private Endpoints
    - Azure Private DNS Zone: used to register PrivateLink (PrivateEndpoint) DNS Entries. 
- **Log Analytics Workspace** for storing metrics/logs. **(Optional)**
    - Configure Diagnostic Settings and FlowLogs to send telemetry here.

### PoC Environment (Monthly) - Estimated Pricing ###

This is an estimate pulled via the Azure Calculator and transactional load can have in impact on this. 

| Resource | SKU | Estimated Cost |
|----------|-----|----------------|
| VPN Gateway | VpnGw2 | ~$350/month |
| Storage Account (3.5 TiB) | Standard LRS, Transaction Optimized | ~$175/month |
| Private Endpoint | File | ~$7.50/month |
| Private DNS Zone | 1 zone | ~$0.50/month |
| Private DNS Resolver | Inbound endpoint | ~$180/month |
| Log Analytics | 5 GB ingestion | ~$12/month |
| **Total PoC** | === | **~$725/month** |
 
 > Did I mention this is an Estimate Only!! 

## Step One: Resource Group ##

Deploy Resource Group that will contain all our resources. Open portal and search for Resource Groups. Resource groups are always placed under a Subscription, and tied to a specific Region. You can add create resources under the Resource Group in a different region than it is in.. This is not recommended - but is something that is allowed. 

**Always Tag your resources!**

![alt text](img/image.png)

```powershell
az group create `
    --name $resourceGroupName `
    --location $region `
    --tags "Project=AzureFilesPoC" "Environment=PoC" "DeploymentDate=$(Get-Date -Format 'yyyy-MM-dd')" `
    --output none
```

## Step Two: Networking ##

Once Resource Group is created, we can create our Virtual Network. The Virtual Network (VNet) defines an isolated Layer 3 address space with automatic routing between all its subnets. Azure's SDN fabric handles the underlying Layer 2 overlay transparently - you only work at Layer 3 and above. Think of subnets as L3 segments within a single routing domain, where Azure acts as the implicit router.

### Create Virtual Network ###

From the portal search for Virtual Network and Create. 
![alt text](img/image-1.png)

```powershell
az network vnet create `
    --resource-group $resourceGroupName `
    --name $vnetName `
    --location $region `
    --address-prefixes $VnetCIDR `
    --output none
```

Carve out Subnets
- GatewaySubnet: Dedicated to Azure VPN and ***MUST be called this.***
- StorageSubnet: Dedicated to Azure Private Resolver Inbound Endpoint (so PrivateLink works)
- PESubnet: Dedicated to PrivateEndpoints for StorageAccount

```powershell
az network vnet subnet create `
    --resource-group $resourceGroupName `
    --vnet-name $vnetName `
    --name "GatewaySubnet" `
    --address-prefixes $gatewaySubnetCIDR `
    --output none
```

You'll need to provide a Name, Region, Security Settings, IP address space (CIDR), subnets (carved out of CIDR), and tags. 
![alt text](img/image-3.png) 

### Azure Network Security Group ### 

 Network Security Groups are associated with Subnets and/or NICs and manages North/South AND East/West Traffic as it Ingress's/Egress's into the subnet or vNIC. 

 ![alt text](img/image-4.png)

Once the NSG is created - we can associate it with Subnet. SomeSubnets should NEVER have NSGs on them or deployments will fail - such as GatewaySubnet. W will associate with PESubnet so that we can control access to Share. 

```powershell
az network nsg create `
    --resource-group $resourceGroupName `
    --name $nsgName `
    --location $region `
    --output none
```

// ...existing code...
### Azure VPN ###

Next we setup the Azure VPN. A Site-to-Site (S2S) VPN creates an encrypted IPSec/IKE tunnel between Azure and your on-premises network. This requires three Azure resources working together:

| Component | Purpose |
|-----------|---------|
| **Public IP Address** | Static IP that your on-prem VPN device connects to |
| **Virtual Network Gateway (VNG)** | Azure's VPN endpoint - lives in GatewaySubnet |
| **Local Network Gateway (LNG)** | Represents your on-prem VPN device and network |
| **Connection** | Links VNG ↔ LNG with shared key and IPSec policies |

#### VPN Gateway SKU Selection ####

For this PoC we'll use **VpnGw2** - good balance of cost and performance:

| SKU | Max S2S Tunnels | Throughput | Cost/Month | Use Case |
|-----|-----------------|------------|------------|----------|
| VpnGw1 | 30 | 650 Mbps | ~$140 | Dev/Test |
| **VpnGw2** | 30 | **1.25 Gbps** | **~$280** | **PoC/Small Prod** |
| VpnGw3 | 30 | 2.5 Gbps | ~$560 | Production |
| VpnGw4 | 100 | 5 Gbps | ~$1,120 | High-throughput |
| VpnGw5 | 100 | 10 Gbps | ~$2,240 | Enterprise |

> **Reference**: [VPN Gateway SKUs](https://learn.microsoft.com/azure/vpn-gateway/vpn-gateway-about-vpn-gateway-settings#gwsku)

![alt text](img/image-5.png)


#### Step 1: Create Public IP ####

The VPN Gateway needs a static public IP for the on-prem device to connect to:

```powershell
az network public-ip create `
    --resource-group $resourceGroupName `
    --name "$vnetName-vpn-pip" `
    --location $region `
    --sku Standard `
    --allocation-method Static `
    --zone 1 2 3 `
    --output none
```

#### Step 2: Create Virtual Network Gateway ####

This is the Azure side of the VPN tunnel. **Deployment takes 30-45 minutes.**

![alt text](img/image-7.png)

```powershell
az network vnet-gateway create `
    --resource-group $resourceGroupName `
    --name "$vnetName-vpn-gw" `
    --location $region `
    --vnet $vnetName `
    --gateway-type Vpn `
    --vpn-type RouteBased `
    --sku VpnGw2 `
    --generation Generation2 `
    --public-ip-addresses "$vnetName-vpn-pip" `
    --no-wait `
    --output none
```

| Setting | Value | Why |
|---------|-------|-----|
| `gateway-type` | Vpn | S2S VPN (vs ExpressRoute) |
| `vpn-type` | RouteBased | Required for IKEv2, P2S, and multi-site |
| `generation` | Generation2 | Better performance, required for some SKUs |
| `--no-wait` | - | Don't block terminal during 30-45 min deployment |

> **Reference**: [Create a VPN Gateway](https://learn.microsoft.com/azure/vpn-gateway/tutorial-create-gateway-portal)

#### Step 3: Create Local Network Gateway ####

This tells Azure about your on-premises VPN device and network:

![alt text](img/image-6.png)


```powershell
az network local-gateway create `
    --resource-group $resourceGroupName `
    --name "onprem-lng" `
    --location $region `
    --gateway-ip-address $onPremPublicIP `
    --local-address-prefixes $onPremAddressSpace `
    --output none
```

| Setting | Value | Description |
|---------|-------|-------------|
| `gateway-ip-address` | <YOUR_ONPREM_VPN_IP> | Your on-prem VPN device's public IP |
| `local-address-prefixes` | 192.168.0.0/16 | On-prem networks to route through tunnel |

> **Reference**: [Create a Local Network Gateway](https://learn.microsoft.com/azure/vpn-gateway/tutorial-site-to-site-portal#LocalNetworkGateway)

#### Step 4: Create VPN Connection ####

Wait for VNG deployment to complete, then create the connection:

![alt text](img/image-8.png)

```powershell
# Wait for VPN Gateway to finish deploying
az network vnet-gateway wait `
    --resource-group $resourceGroupName `
    --name "$vnetName-vpn-gw" `
    --created

# Create the S2S connection
az network vpn-connection create `
    --resource-group $resourceGroupName `
    --name "azure-to-onprem" `
    --location $region `
    --vnet-gateway1 "$vnetName-vpn-gw" `
    --local-gateway2 "onprem-lng" `
    --shared-key $vpnSharedKey `
    --output none
```

> **Important**: The `--shared-key` must match exactly on both Azure and your on-prem VPN device.

> **Reference**: [Create S2S Connection](https://learn.microsoft.com/azure/vpn-gateway/tutorial-site-to-site-portal#CreateConnection)

#### On-Premises VPN Device Configuration ####

Configure your on-prem VPN device with these settings:

| Setting | Value |
|---------|-------|
| Azure VPN Public IP | *(from Public IP resource)* |
| Pre-Shared Key | *(matches $vpnSharedKey)* |
| IKE Version | IKEv2 |
| IPSec Encryption | AES256 |
| IPSec Integrity | SHA256 |
| DH Group | DHGroup14 (2048-bit) |
| Remote Networks | 10.10.90.0/24 (VNet CIDR) |

> **Reference**: [Download VPN Device Config Scripts](https://learn.microsoft.com/azure/vpn-gateway/vpn-gateway-download-vpndevicescript)


// ...existing code...
### Private DNS Zone ###

Azure Private DNS Zones provide name resolution for resources within your VNet without exposing DNS queries to the public internet. For Private Endpoints, Azure automatically creates DNS records in a special `privatelink` zone that resolves the storage account FQDN to its private IP.

#### How Private Endpoint DNS Works ####

When you access `mystorageaccount.file.core.windows.net`:

| Without Private DNS Zone | With Private DNS Zone |
|--------------------------|----------------------|
| Resolves to public IP (52.x.x.x) | Resolves to private IP (10.10.90.132) |
| Traffic goes over internet | Traffic stays on private network |
| Blocked by storage firewall | Allowed via Private Endpoint |

The DNS resolution chain:
```
mystorageaccount.file.core.windows.net
    --> CNAME --> mystorageaccount.privatelink.file.core.windows.net
        --> A Record --> 10.10.90.132 (Private Endpoint IP)
```

#### Step 1: Create Private DNS Zone ####

Create the zone for Azure Files Private Endpoints:

![alt text](img/image-12.png)

```powershell
az network private-dns zone create `
    --resource-group $resourceGroupName `
    --name "privatelink.file.core.windows.net" `
    --output none
```

> **Reference**: [Azure Private DNS Overview](https://learn.microsoft.com/azure/dns/private-dns-overview)

#### Step 2: Link DNS Zone to VNet ####

The zone must be linked to your VNet for resolution to work:

![alt text](img/image-13.png)


```powershell
az network private-dns link vnet create `
    --resource-group $resourceGroupName `
    --zone-name "privatelink.file.core.windows.net" `
    --name "$vnetName-dns-link" `
    --virtual-network $vnetName `
    --registration-enabled false `
    --output none
```

| Setting | Value | Why |
|---------|-------|-----|
| `registration-enabled` | false | Only Private Endpoints register records, not VMs |

> **Reference**: [Virtual Network Links](https://learn.microsoft.com/azure/dns/private-dns-virtual-network-links)

#### Step 3: Create DNS Zone Group for Private Endpoint ####

When creating the Private Endpoint, associate it with the private DNS Zone to auto-register records:

```powershell
az network private-endpoint dns-zone-group create `
    --resource-group $resourceGroupName `
    --endpoint-name "$storageAccountName-pe" `
    --name "default" `
    --private-dns-zone "privatelink.file.core.windows.net" `
    --zone-name "privatelink.file.core.windows.net" `
    --output none
```

This automatically creates an A record: `<storageaccount>.privatelink.file.core.windows.net --> 10.10.90.x`

> **Reference**: [Private Endpoint DNS Configuration](https://learn.microsoft.com/azure/private-link/private-endpoint-dns)

---

### Azure Private Resolver ###

The Private DNS Zone works for resources **inside** the VNet, but on-premises clients cannot query Azure Private DNS directly. The **Azure DNS Private Resolver** bridges this gap by providing an IP address that on-prem DNS servers can forward queries to.

#### Why You Need Private Resolver ####

| Scenario | Without Resolver | With Resolver |
|----------|-----------------|---------------|
| On-prem client queries `storage.file.core.windows.net` | Gets public IP | Gets private IP |
| Kerberos authentication | Fails (wrong IP) | Works |
| SMB traffic path | Over internet | Over VPN tunnel |

#### Architecture ####

```
On-Prem Client
    | DNS Query: mystorageaccount.file.core.windows.net
    v
On-Prem DNS Server (192.168.1.10)
    | Conditional Forwarder: *.file.core.windows.net --> 10.10.90.196
    v
Azure Private Resolver Inbound Endpoint (10.10.90.196)
    | Queries Azure Private DNS
    v
Private DNS Zone: privatelink.file.core.windows.net
    | Returns A Record
    v
10.10.90.132 (Private Endpoint IP)
```

#### Step 1: Create Private DNS Resolver ####

The Private Resolver requires a **dedicated subnet** with delegation. For this we'll use our StorageSubnet created above for this purpose with Storage Delegation configured. 

> **Important**: This subnet can ONLY contain DNS Resolver endpoints - no VMs or other resources.


![alt text](img/image-9.png)


```powershell
az dns-resolver create `
    --resource-group $resourceGroupName `
    --name "$vnetName-dns-resolver" `
    --location $region `
    --id "/subscriptions/$subscriptionId/resourceGroups/$resourceGroupName/providers/Microsoft.Network/virtualNetworks/$vnetName" `
    --output none
```

> **Reference**: [What is Azure DNS Private Resolver?](https://learn.microsoft.com/azure/dns/dns-private-resolver-overview)

#### Step 3: Create Inbound Endpoint ####

The inbound endpoint provides the IP address for on-prem DNS forwarding:

![alt text](img/image-10.png)

```powershell
az dns-resolver inbound-endpoint create `
    --resource-group $resourceGroupName `
    --resolver-name "$vnetName-dns-resolver" `
    --name "inbound-endpoint" `
    --location $region `
    --ip-configurations "[{\"private-ip-allocation-method\":\"Dynamic\",\"subnet\":{\"id\":\"/subscriptions/$subscriptionId/resourceGroups/$resourceGroupName/providers/Microsoft.Network/virtualNetworks/$vnetName/subnets/ResolverSubnet\"}}]" `
    --output none
```

> **Reference**: [Create DNS Private Resolver Endpoints](https://learn.microsoft.com/azure/dns/dns-private-resolver-endpoints-rulesets#inbound-endpoints)

#### Step 4: Configure On-Premises DNS Conditional Forwarder ####

On your domain controller, create conditional forwarders:

![alt text](img/image-11.png)


**PowerShell (run on Domain Controller):**

```powershell
# Add conditional forwarder for Azure Files private endpoints
Add-DnsServerConditionalForwarderZone `
    -Name "file.core.windows.net" `
    -MasterServers "10.10.90.196" `
    -ReplicationScope "Forest"

# Verify the forwarder
Get-DnsServerZone | Where-Object { $_.ZoneType -eq 'Forwarder' }
```

**Or via DNS Manager GUI:**
1. Open **DNS Manager** on the domain controller
2. Right-click **Conditional Forwarders** --> **New Conditional Forwarder**
3. DNS Domain: `file.core.windows.net`
4. IP Address: `10.10.90.196` (Resolver inbound IP)
5. Check **Store in Active Directory** and select replication scope

> **Reference**: [Configure DNS Forwarders for Azure Private Endpoints](https://learn.microsoft.com/azure/private-link/private-endpoint-dns#on-premises-workloads-using-a-dns-forwarder)

#### Verify DNS Resolution ####

From an on-premises workstation:

```powershell
# Should return the Private Endpoint IP (10.10.90.x), NOT a public IP
nslookup mystorageaccount.file.core.windows.net

# Verify the CNAME chain
Resolve-DnsName mystorageaccount.file.core.windows.net | Format-Table Name, Type, IPAddress
```

Expected output:
```
Name                                                Type  IPAddress
----                                                ----  ---------
mystorageaccount.file.core.windows.net              CNAME
mystorageaccount.privatelink.file.core.windows.net  A     10.10.90.132
```


## Step Three: Storage Account/Share ##

Azure Files provides fully managed file shares in the cloud accessible via SMB (445) or NFS protocols. For hybrid scenarios with AD DS authentication, we need to configure the storage account with specific settings and enable Kerberos authentication. 

> For this POC we are going to use Standard Sku with Transaction Optimized for initial Copy then we can flip to "Hot" for day to day testing. 

### Setup Storage Account with Azure Files ###

#### Storage Account Configuration ####

| Setting | Value | Why |
|---------|-------|-----|
| Performance | Standard | Cost-effective for general file shares |
| Redundancy | LRS | Locally redundant - sufficient for PoC |
| Account Kind | StorageV2 | Required for Azure Files features |
| Large File Shares | Enabled | Supports up to 100 TiB per share |
| Secure Transfer | Required | Forces HTTPS/SMB encryption |
| Minimum TLS | 1.2 | Security best practice |

#### Step 1: Create Storage Account ####

Storage account names must be globally unique (3-24 lowercase letters/numbers):

![alt text](img/image-14.png)


```powershell
# Generate unique storage account name
az storage account create `
    --resource-group $resourceGroupName `
    --name $storageAccountName `
    --location $region `
    --sku Standard_LRS `
    --kind StorageV2 `
    --enable-large-file-share `
    --min-tls-version TLS1_2 `
    --allow-blob-public-access false `
    --https-only true `
    --default-action Deny `
    --output none
```

| Setting | Value | Description |
|---------|-------|-------------|
| `--enable-large-file-share` | - | Enables 100 TiB shares (required for >5 TiB) |
| `--default-action Deny` | - | Blocks public access, forces Private Endpoint |
| `--allow-blob-public-access false` | - | Prevents anonymous blob access |

> **Reference**: [Create a Storage Account](https://learn.microsoft.com/azure/storage/common/storage-account-create)

#### Step 2: Create Azure File Share ####

Create the file share with Transaction Optimized tier (recommended during migration):

![alt text](img/image-15.png)

```powershell
az storage share-rm create `
    --resource-group $resourceGroupName `
    --storage-account $storageAccountName `
    --name "fileshare01" `
    --quota 3584 `
    --access-tier "TransactionOptimized" `
    --output none
```

| Setting | Value | Description |
|---------|-------|-------------|
| `--quota` | 3584 | Size in GiB (3.5 TiB) |
| `--access-tier` | TransactionOptimized | Best for high transaction workloads/migration |

**Access Tier Comparison:**

| Tier | Use Case | Storage Cost | Transaction Cost |
|------|----------|--------------|------------------|
| **TransactionOptimized** | Migration, high IOPS | Higher | Lower |
| Hot | Active data, frequent access | Medium | Medium |
| Cool | Infrequent access, archival | Lower | Higher |

> **Reference**: [Azure Files Access Tiers](https://learn.microsoft.com/azure/storage/files/storage-files-planning#storage-tiers)

---

### Configure Private Endpoint ###

Private Endpoints bring Azure Files into your VNet with a private IP, eliminating public internet exposure.  

#### Step 1: Create Private Endpoint ####

This can be done by going to Networking -> Private Endpoints -> Create Private Endpoint

![alt text](img/image-17.png)

![alt text](img/image-16.png)

```powershell
az network private-endpoint create `
    --resource-group $resourceGroupName `
    --name "$storageAccountName-pe" `
    --location $region `
    --vnet-name $vnetName `
    --subnet "PESubnet" `
    --private-connection-resource-id "/subscriptions/$subscriptionId/resourceGroups/$resourceGroupName/providers/Microsoft.Storage/storageAccounts/$storageAccountName" `
    --group-id "file" `
    --connection-name "$storageAccountName-connection" `
    --output none
```

| Setting | Value | Description |
|---------|-------|-------------|
| `--group-id` | file | Target sub-resource (file, blob, queue, table) |
| `--subnet` | PESubnet | Subnet for Private Endpoint NIC |

> **Reference**: [Create Private Endpoint for Storage](https://learn.microsoft.com/azure/storage/common/storage-private-endpoints)

#### Step 2: Link to Private DNS Zone ####

Associate the Private Endpoint with the DNS zone for automatic A record creation:

![alt text](img/image-18.png)

```powershell
az network private-endpoint dns-zone-group create `
    --resource-group $resourceGroupName `
    --endpoint-name "$storageAccountName-pe" `
    --name "default" `
    --private-dns-zone "privatelink.file.core.windows.net" `
    --zone-name "file" `
    --output none
```

#### Step 3: Verify Private Endpoint ####

```powershell
# Get Private Endpoint IP
$peIP = az network private-endpoint show `
    --resource-group $resourceGroupName `
    --name "$storageAccountName-pe" `
    --query "customDnsConfigs[0].ipAddresses[0]" `
    --output tsv

Write-Host "Private Endpoint IP: $peIP"

# Verify DNS resolution (from Azure or after conditional forwarder setup)
Resolve-DnsName "$storageAccountName.file.core.windows.net"
```

---

### Configure Identity-Based Access (AD DS for Kerberos) ###

Azure Files supports Kerberos authentication using on-premises AD DS. This enables users to access file shares with their existing domain credentials using single sign-on (SSO).

#### Prerequisites ####

Before configuring AD DS authentication:

| Requirement | Description |
|-------------|-------------|
| Microsoft Entra Connect | AD DS synced to Entra ID |
| Domain-joined machine | For running configuration scripts |
| AD DS permissions | Ability to create computer accounts |
| Hybrid identity | Users must exist in both AD DS and Entra ID |

> **Reference**: [AD DS Authentication Prerequisites](https://learn.microsoft.com/azure/storage/files/storage-files-identity-auth-active-directory-enable#prerequisites)

#### Step 1: Download AzFilesHybrid Module ####

Run these commands from a **domain-joined Windows machine**:

```powershell
# Download and extract AzFilesHybrid module
$downloadUrl = "https://github.com/Azure-Samples/azure-files-samples/releases/latest/download/AzFilesHybrid.zip"
$extractPath = "$env:TEMP\AzFilesHybrid"

Invoke-WebRequest -Uri $downloadUrl -OutFile "$env:TEMP\AzFilesHybrid.zip"
Expand-Archive -Path "$env:TEMP\AzFilesHybrid.zip" -DestinationPath $extractPath -Force

# Import the module
Set-Location $extractPath
.\CopyToPSPath.ps1
Import-Module -Name AzFilesHybrid
```

> **Reference**: [Download AzFilesHybrid](https://github.com/Azure-Samples/azure-files-samples/releases)

#### Step 2: Connect to Azure ####

```powershell
# Connect with an account that has Storage Account Contributor rights
Connect-AzAccount

# Set subscription context
Set-AzContext -SubscriptionId $subscriptionId
```

#### Step 3: Enable AD DS Authentication ####

This creates a computer account (or service logon account) in AD DS representing the storage account:

![alt text](img/image-19.png)

```powershell
Join-AzStorageAccountForAuth `
    -ResourceGroupName $resourceGroupName `
    -StorageAccountName $storageAccountName `
    -DomainAccountType "ComputerAccount" `
    -OrganizationalUnitDistinguishedName "OU=AzureStorage,DC=yourdomain,DC=com"
```

| Parameter | Description |
|-----------|-------------|
| `DomainAccountType` | ComputerAccount (recommended) or ServiceLogonAccount |
| `OrganizationalUnitDistinguishedName` | OU where computer account is created |

**Alternative: Service Logon Account**

If you prefer a service account instead of computer account:

```powershell
Join-AzStorageAccountForAuth `
    -ResourceGroupName $resourceGroupName `
    -StorageAccountName $storageAccountName `
    -DomainAccountType "ServiceLogonAccount" `
    -OrganizationalUnitDistinguishedName "OU=ServiceAccounts,DC=yourdomain,DC=com"
```

> **Reference**: [Enable AD DS Authentication](https://learn.microsoft.com/azure/storage/files/storage-files-identity-ad-ds-enable)

#### Step 4: Verify AD DS Configuration ####

```powershell
# Verify storage account is domain-joined
$storageAccount = Get-AzStorageAccount -ResourceGroupName $resourceGroupName -Name $storageAccountName
$storageAccount.AzureFilesIdentityBasedAuth.DirectoryServiceOptions
$storageAccount.AzureFilesIdentityBasedAuth.ActiveDirectoryProperties

# Expected output:
# DirectoryServiceOptions: AD
# DomainName: yourdomain.com
# DomainGuid: <guid>
```

#### Step 5: Configure Share-Level Permissions (RBAC) ####

Share-level permissions use Azure RBAC. Assign one of these built-in roles:

| Role | Permissions |
|------|-------------|
| Storage File Data SMB Share Reader | Read access |
| Storage File Data SMB Share Contributor | Read, write, delete |
| Storage File Data SMB Share Elevated Contributor | Read, write, delete, modify NTFS |

```powershell
# Get the share resource ID
$shareId = "/subscriptions/$subscriptionId/resourceGroups/$resourceGroupName/providers/Microsoft.Storage/storageAccounts/$storageAccountName/fileServices/default/fileshares/fileshare01"

# Assign Contributor role to a group (replace with your group Object ID)
$groupObjectId = "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"

az role assignment create `
    --role "Storage File Data SMB Share Contributor" `
    --assignee-object-id $groupObjectId `
    --assignee-principal-type Group `
    --scope $shareId `
    --output none
```

> **Reference**: [Assign Share-Level Permissions](https://learn.microsoft.com/azure/storage/files/storage-files-identity-ad-ds-assign-permissions)

#### Step 6: Configure NTFS Permissions ####

After share-level RBAC, configure NTFS permissions by mounting the share with the storage account key (one-time admin setup):

```powershell
# Get storage account key
$storageKey = az storage account keys list `
    --resource-group $resourceGroupName `
    --account-name $storageAccountName `
    --query "[0].value" `
    --output tsv

# Mount share using storage key (admin/setup only)
$connectTestResult = Test-NetConnection -ComputerName "$storageAccountName.file.core.windows.net" -Port 445
if ($connectTestResult.TcpTestSucceeded) {
    cmd.exe /C "net use Z: \\$storageAccountName.file.core.windows.net\fileshare01 /user:Azure\$storageAccountName $storageKey /persistent:yes"
}

# Now configure NTFS permissions using Windows Explorer or icacls
# Example: Grant Domain Users Modify access
icacls Z:\ /grant "YOURDOMAIN\Domain Users:(OI)(CI)M"
```

> **Reference**: [Configure NTFS Permissions](https://learn.microsoft.com/azure/storage/files/storage-files-identity-ad-ds-configure-permissions)

#### Step 7: Test Kerberos Authentication ####

From a domain-joined client (without using storage key):

```powershell
# Mount using Kerberos (no password needed - uses logged-in user's ticket)
net use Z: \\$storageAccountName.file.core.windows.net\fileshare01

# Verify Kerberos ticket was used
klist

# Test file operations
New-Item -Path "Z:\TestFile.txt" -ItemType File
Get-ChildItem Z:\
```

---

### Configure Backup Vault ###

Azure Backup for Azure Files provides snapshot-based backups with point-in-time recovery.


#### Step 1: Create Recovery Services Vault ####

```powershell
az backup vault create `
    --resource-group $resourceGroupName `
    --name "$resourceGroupName-rsv" `
    --location $region `
    --output none
```

> **Reference**: [Create Recovery Services Vault](https://learn.microsoft.com/azure/backup/backup-create-recovery-services-vault)

#### Step 2: Create Backup Policy ####

Define retention settings for your backups:

![alt text](img/image-20.png)

> It will take sometime as the initial back up takes place.. 

```powershell
# Create policy JSON file
$policyJson = @"
{
    "properties": {
        "backupManagementType": "AzureStorage",
        "workloadType": "AzureFileShare",
        "schedulePolicy": {
            "schedulePolicyType": "SimpleSchedulePolicy",
            "scheduleRunFrequency": "Daily",
            "scheduleRunTimes": ["2026-01-19T02:00:00Z"]
        },
        "retentionPolicy": {
            "retentionPolicyType": "LongTermRetentionPolicy",
            "dailySchedule": {
                "retentionDuration": {
                    "count": 30,
                    "durationType": "Days"
                }
            },
            "weeklySchedule": {
                "daysOfTheWeek": ["Sunday"],
                "retentionDuration": {
                    "count": 12,
                    "durationType": "Weeks"
                }
            }
        }
    }
}
"@

$policyJson | Out-File -FilePath "$env:TEMP\backup-policy.json" -Encoding UTF8

az backup policy create `
    --resource-group $resourceGroupName `
    --vault-name "$resourceGroupName-rsv" `
    --name "DailyBackupPolicy" `
    --backup-management-type AzureStorage `
    --policy "$env:TEMP\backup-policy.json" `
    --output none
```

| Setting | Value | Description |
|---------|-------|-------------|
| Schedule | Daily at 2:00 AM UTC | Off-hours backup window |
| Daily Retention | 30 days | Point-in-time recovery |
| Weekly Retention | 12 weeks | Sunday backups kept longer |

#### Step 3: Enable Backup for File Share ####

```powershell
# Register storage account with vault
az backup container register `
    --resource-group $resourceGroupName `
    --vault-name "$resourceGroupName-rsv" `
    --backup-management-type AzureStorage `
    --storage-account $storageAccountName `
    --output none

# Enable backup protection
az backup protection enable-for-azurefileshare `
    --resource-group $resourceGroupName `
    --vault-name "$resourceGroupName-rsv" `
    --storage-account $storageAccountName `
    --azure-file-share "fileshare01" `
    --policy-name "DailyBackupPolicy" `
    --output none
```

> **Reference**: [Backup Azure File Shares](https://learn.microsoft.com/azure/backup/backup-azure-files)

#### Step 4: Verify Backup Configuration ####

```powershell
# List protected items
az backup item list `
    --resource-group $resourceGroupName `
    --vault-name "$resourceGroupName-rsv" `
    --backup-management-type AzureStorage `
    --output table

# Trigger on-demand backup
az backup protection backup-now `
    --resource-group $resourceGroupName `
    --vault-name "$resourceGroupName-rsv" `
    --container-name "StorageContainer;storage;$resourceGroupName;$storageAccountName" `
    --item-name "AzureFileShare;fileshare01" `
    --backup-management-type AzureStorage `
    --output none
```

#### Restore Options ####

| Restore Type | Description |
|--------------|-------------|
| Full Share Restore | Restore entire share to original or alternate location |
| Item-Level Restore | Restore specific files/folders |
| Alternate Location | Restore to different storage account |

```powershell
# List recovery points
az backup recoverypoint list `
    --resource-group $resourceGroupName `
    --vault-name "$resourceGroupName-rsv" `
    --container-name "StorageContainer;storage;$resourceGroupName;$storageAccountName" `
    --item-name "AzureFileShare;fileshare01" `
    --backup-management-type AzureStorage `
    --output table
```

> **Reference**: [Restore Azure File Shares](https://learn.microsoft.com/azure/backup/restore-afs)



## References ##

- [Install Guide AzCLI](https://learn.microsoft.com/cli/azure/install-azure-cli)
- [Install Guide Az Powershell](https://learn.microsoft.com/powershell/scripting/install/installing-powershell)
- [What is Microsoft Entra Connect?](https://learn.microsoft.com/entra/identity/hybrid/connect/whatis-azure-ad-connect)
- [Virtual Network FAQ](https://learn.microsoft.com/azure/virtual-network/virtual-networks-faq#how-small-and-how-large-can-vnets-and-subnets-be)
- [Virtual Networks Overview](https://learn.microsoft.com/azure/virtual-network/virtual-networks-overview)
- [VPN Gateway Settings - Gateway Subnet](https://learn.microsoft.com/azure/vpn-gateway/vpn-gateway-about-vpn-gateway-settings#gwsub)
- [What is VPN Gateway?](https://learn.microsoft.com/azure/vpn-gateway/vpn-gateway-about-vpngateways)
- [VPN Gateway SKUs](https://learn.microsoft.com/azure/vpn-gateway/vpn-gateway-about-vpn-gateway-settings#gwsku)
- [Create a VPN Gateway](https://learn.microsoft.com/azure/vpn-gateway/tutorial-create-gateway-portal)
- [Create Local Network Gateway](https://learn.microsoft.com/azure/vpn-gateway/tutorial-site-to-site-portal#LocalNetworkGateway)
- [Create S2S Connection](https://learn.microsoft.com/azure/vpn-gateway/tutorial-site-to-site-portal#CreateConnection)
- [VPN Device Configuration](https://learn.microsoft.com/azure/vpn-gateway/vpn-gateway-about-vpn-devices)
- [Network Security Groups](https://learn.microsoft.com/azure/virtual-network/network-security-groups-overview)
- [NSG for Private Endpoints](https://learn.microsoft.com/azure/private-link/disable-private-endpoint-network-policy)
- [Log Analytics Overview](https://learn.microsoft.com/azure/azure-monitor/logs/log-analytics-overview)
- [VNet Flow Logs](https://learn.microsoft.com/azure/network-watcher/vnet-flow-logs-overview)
- [Network Watcher Overview](https://learn.microsoft.com/azure/network-watcher/network-watcher-overview)
- [Azure Files Planning](https://learn.microsoft.com/azure/storage/files/storage-files-planning)
- [Storage Account Overview](https://learn.microsoft.com/azure/storage/common/storage-account-overview)
- [Storage Firewalls and VNets](https://learn.microsoft.com/azure/storage/common/storage-network-security)
- [Azure Files Private Endpoints](https://learn.microsoft.com/azure/storage/files/storage-files-networking-endpoints)
- [Private Link Overview](https://learn.microsoft.com/azure/private-link/private-link-overview)
- [Private Endpoint DNS](https://learn.microsoft.com/azure/private-link/private-endpoint-dns)
- [Create Azure File Share](https://learn.microsoft.com/azure/storage/files/storage-how-to-create-file-share)
- [Azure Files Performance Tiers](https://learn.microsoft.com/azure/storage/files/storage-files-planning#storage-tiers)
- [What is Azure DNS Private Resolver?](https://learn.microsoft.com/azure/dns/dns-private-resolver-overview)
- [Create Private Resolver - PowerShell](https://learn.microsoft.com/azure/dns/dns-private-resolver-get-started-powershell)
- [Inbound Endpoints](https://learn.microsoft.com/azure/dns/private-resolver-endpoints-rulesets#inbound-endpoints)
- [Hybrid DNS Resolution](https://learn.microsoft.com/azure/dns/private-resolver-hybrid-dns)
- [Enable AD DS Authentication](https://learn.microsoft.com/azure/storage/files/storage-files-identity-ad-ds-enable)
- [AD DS Overview for Azure Files](https://learn.microsoft.com/azure/storage/files/storage-files-identity-ad-ds-overview)
- [AzFilesHybrid Module](https://github.com/Azure-Samples/azure-files-samples/releases)
- [Assign Share-Level Permissions](https://learn.microsoft.com/azure/storage/files/storage-files-identity-ad-ds-assign-permissions)
- [Azure RBAC for Azure Files](https://learn.microsoft.com/azure/storage/files/storage-files-identity-auth-active-directory-enable)
- [On-premises DNS Forwarding](https://learn.microsoft.com/azure/private-link/private-endpoint-dns#on-premises-workloads-using-a-dns-forwarder)
- [Configure DNS Forwarding for Azure Files](https://learn.microsoft.com/azure/storage/files/storage-files-networking-dns)
- [Hybrid DNS with Private Resolver](https://learn.microsoft.com/azure/dns/private-resolver-hybrid-dns)
- [What is Azure Files?](https://learn.microsoft.com/azure/storage/files/storage-files-introduction)
- [Azure Files Networking Overview](https://learn.microsoft.com/azure/storage/files/storage-files-networking-overview)
- [Azure Files Identity-Based Authentication](https://learn.microsoft.com/azure/storage/files/storage-files-active-directory-overview)
- [Azure Files from On-Premises with AD DS](https://learn.microsoft.com/azure/architecture/example-scenario/hybrid/azure-files-on-premises-authentication)
- [Azure File Shares in Hybrid Environment](https://learn.microsoft.com/azure/architecture/hybrid/azure-file-share)
- [Configure S2S VPN for Azure Files](https://learn.microsoft.com/azure/storage/files/storage-files-configure-s2s-vpn)
- [Private Endpoint DNS Integration](https://learn.microsoft.com/azure/private-link/private-endpoint-dns-integration)

