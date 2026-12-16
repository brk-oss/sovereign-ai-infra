// Sovereign AI reference (prototype): provider models on public cloud (Azure) behind the open source
// Agent Router (Envoy AI Gateway lineage) on AKS. Envoy Gateway checks each caller's Microsoft Entra token
// and enforces a monthly token limit per caller; Agent Router routes by model and counts tokens; Foundry
// serves the models on a private endpoint. Foundry has local keys disabled: a CronJob running under a
// workload identity mints short-lived Entra tokens for Agent Router to send.
//
// This template creates the Azure resources. scripts/deploy-cluster.sh then installs the gateway software
// on the cluster (Envoy Gateway, Agent Router, cert-manager, Redis, OpenTelemetry Collector) with
// az aks command invoke.
targetScope = 'resourceGroup'

@description('Region for every resource.')
@allowed([
  'eastus2'
  'swedencentral'
])
param location string = 'eastus2'

@minLength(3)
@maxLength(8)
@description('Short lowercase prefix for resource names.')
param namePrefix string = 'sovai'

@description('Foundry model deployments. Fields: name, version, capacity; optional deploymentName (defaults to name). OpenAI-format models only: Agent Router calls Foundry\'s OpenAI v1 API.')
param models array = [
  { name: 'gpt-6.1-sol', version: '2026-09-29', capacity: 20 }
  { name: 'gpt-6-sol', version: '2026-09-22', capacity: 20 }
  { name: 'gpt-6-luna', version: '2026-09-22', capacity: 20 }
  { name: 'gpt-6-astra', version: '2026-09-03', capacity: 20 }
]

@allowed([
  'GlobalStandard'
  'DataZoneStandard'
])
@description('Deployment type for every model. GlobalStandard can process requests in any Azure region. DataZoneStandard keeps processing inside the data zone of the region (United States for East US 2, European Union for Sweden Central).')
param deploymentType string = 'GlobalStandard'

@description('Audience that callers\' Microsoft Entra tokens must carry: the Application ID URI of the app registration that represents this API (api://<client-id>). The Azure CLI requests v1 tokens, whose audience is the Application ID URI.')
param entraAudience string

@minValue(1)
@description('Tokens (input plus output) each caller may use per month, enforced by Envoy Gateway\'s global rate limit keyed on the caller\'s Entra object ID.')
param userMonthlyTokens int = 20000000

@description('Kubernetes version for AKS.')
param kubernetesVersion string = '1.36'

@description('VM size for the AKS system node pool, which also runs the gateway.')
param nodeVmSize string = 'Standard_D4s_v5'

@minValue(2)
@maxValue(10)
@description('Fewest nodes in the pool (the autoscaler minimum).')
param minNodes int = 2

@minValue(2)
@maxValue(20)
@description('Most nodes in the pool (the autoscaler maximum).')
param maxNodes int = 4

@allowed([
  'Free'
  'Standard'
])
@description('AKS control plane tier. Free has no uptime SLA and suits a prototype; Standard ($0.10 an hour) adds the SLA.')
param aksTier string = 'Free'

@description('DNS label for the gateway\'s public IP. The gateway is served at https://<label>.<region>.cloudapp.azure.com. Defaults to a unique label.')
param gatewayDnsLabel string = ''

@minValue(1)
@description('Monthly budget for this resource group, in the billing currency. Alerts fire at 80% of actual spend and 100% of forecast spend.')
param monthlyBudget int = 600

@description('Optional email address for budget alerts. Resource group owners are always notified.')
param budgetAlertEmail string = ''

@description('First day of the budget period. Pass the original start date when you redeploy in a later month.')
param budgetStartDate string = utcNow('yyyy-MM-01')

var token = take(toLower(uniqueString(resourceGroup().id, namePrefix)), 6)
var base = '${toLower(namePrefix)}-${token}'
var tags = {
  'sovereign-ai-variant': 'provider-models-public-cloud'
  'sovereign-ai-gateway': 'agent-router'
}
var modelAccountName = 'aimodels-${base}'
var clusterName = 'aks-${base}'
var dnsLabel = empty(gatewayDnsLabel) ? 'agentrouter-${base}' : gatewayDnsLabel

// Kubernetes namespace and service account whose pods may mint Foundry tokens (see scripts/install.sh).
var gatewayNamespace = 'agent-router'
var tokenMinterServiceAccount = 'foundry-token-minter'

// Role definition IDs.
var cognitiveServicesUserRole = 'a97b65f3-24c7-4388-baec-2e87135dc908'
var networkContributorRole = '4d97b98b-1d4f-4787-a291-c67834d212e7'
var aksRbacClusterAdminRole = 'b1ff04bb-8a4e-4dc4-8eb5-8693973ce19b'

// ---------------------------------------------------------------------------
// Network: one virtual network; private DNS for Foundry's private endpoint.
// ---------------------------------------------------------------------------
resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'vnet-${base}'
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [
        '10.41.0.0/16'
      ]
    }
    subnets: [
      {
        name: 'snet-aks'
        properties: {
          addressPrefix: '10.41.0.0/22'
        }
      }
      {
        name: 'snet-endpoints'
        properties: {
          addressPrefix: '10.41.4.0/24'
        }
      }
    ]
  }
}

var aksSubnetId = vnet.properties.subnets[0].id
var endpointsSubnetId = vnet.properties.subnets[1].id

var foundryZones = [
  'privatelink.cognitiveservices.azure.com'
  'privatelink.openai.azure.com'
  'privatelink.services.ai.azure.com'
]

resource foundryDns 'Microsoft.Network/privateDnsZones@2024-06-01' = [for zone in foundryZones: {
  name: zone
  location: 'global'
  tags: tags
}]

resource foundryDnsLinks 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = [for (zone, i) in foundryZones: {
  parent: foundryDns[i]
  name: 'link-${base}'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: vnet.id
    }
  }
}]

// The gateway's public address. Envoy Gateway's load balancer service binds to it by name.
resource gatewayIp 'Microsoft.Network/publicIPAddresses@2024-05-01' = {
  name: 'pip-gateway-${base}'
  location: location
  tags: tags
  sku: {
    name: 'Standard'
  }
  properties: {
    publicIPAllocationMethod: 'Static'
    publicIPAddressVersion: 'IPv4'
    dnsSettings: {
      domainNameLabel: dnsLabel
    }
  }
}

// ---------------------------------------------------------------------------
// Monitoring: Log Analytics, Application Insights (OpenTelemetry sink).
// ---------------------------------------------------------------------------
resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = {
  name: 'log-${base}'
  location: location
  tags: tags
  properties: {
    retentionInDays: 30
    sku: {
      name: 'PerGB2018'
    }
  }
}

resource insights 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-${base}'
  location: location
  kind: 'web'
  tags: tags
  properties: {
    Application_Type: 'web'
    IngestionMode: 'LogAnalytics'
    WorkspaceResourceId: logs.id
  }
}

// ---------------------------------------------------------------------------
// Foundry: private endpoint only, local keys disabled; only the token minter's identity has a data-plane role.
// ---------------------------------------------------------------------------
resource modelAccount 'Microsoft.CognitiveServices/accounts@2026-09-01' = {
  name: modelAccountName
  location: location
  tags: tags
  kind: 'AIServices'
  sku: {
    name: 'S0'
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    allowProjectManagement: false
    customSubDomainName: modelAccountName
    disableLocalAuth: true
    publicNetworkAccess: 'Disabled'
    networkAcls: {
      defaultAction: 'Deny'
    }
  }
}

@batchSize(1)
resource deployments 'Microsoft.CognitiveServices/accounts/deployments@2026-09-01' = [for m in models: {
  parent: modelAccount
  name: m.?deploymentName ?? m.name
  sku: {
    name: deploymentType
    capacity: m.capacity
  }
  properties: {
    model: {
      format: 'OpenAI'
      name: m.name
      version: m.version
    }
  }
}]

resource modelEndpoint 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: 'pe-${modelAccountName}'
  location: location
  tags: tags
  properties: {
    subnet: {
      id: endpointsSubnetId
    }
    privateLinkServiceConnections: [
      {
        name: 'foundry'
        properties: {
          privateLinkServiceId: modelAccount.id
          groupIds: [
            'account'
          ]
        }
      }
    ]
  }
}

resource modelEndpointDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = {
  parent: modelEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [for (zone, i) in foundryZones: {
      name: replace(zone, '.', '-')
      properties: {
        privateDnsZoneId: foundryDns[i].id
      }
    }]
  }
}

// Foundry request logs, to reconcile model calls against gateway calls.
resource modelDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  scope: modelAccount
  name: 'to-log-analytics'
  properties: {
    workspaceId: logs.id
    logs: [
      {
        categoryGroup: 'allLogs'
        enabled: true
      }
    ]
    metrics: [
      {
        category: 'AllMetrics'
        enabled: true
      }
    ]
  }
}

// ---------------------------------------------------------------------------
// AKS: Entra-only access with Azure RBAC, workload identity, Azure CNI overlay.
// ---------------------------------------------------------------------------
resource cluster 'Microsoft.ContainerService/managedClusters@2026-06-01' = {
  name: clusterName
  location: location
  tags: tags
  sku: {
    name: 'Base'
    tier: aksTier
  }
  identity: {
    type: 'SystemAssigned'
  }
  properties: {
    kubernetesVersion: kubernetesVersion
    dnsPrefix: clusterName
    enableRBAC: true
    disableLocalAccounts: true
    aadProfile: {
      managed: true
      enableAzureRBAC: true
      tenantID: tenant().tenantId
    }
    oidcIssuerProfile: {
      enabled: true
    }
    securityProfile: {
      workloadIdentity: {
        enabled: true
      }
    }
    autoUpgradeProfile: {
      upgradeChannel: 'patch'
      nodeOSUpgradeChannel: 'NodeImage'
    }
    agentPoolProfiles: [
      {
        name: 'system'
        mode: 'System'
        vmSize: nodeVmSize
        osType: 'Linux'
        osSKU: 'AzureLinux'
        osDiskSizeGB: 128
        osDiskType: 'Managed'
        count: minNodes
        minCount: minNodes
        maxCount: maxNodes
        enableAutoScaling: true
        vnetSubnetID: aksSubnetId
        type: 'VirtualMachineScaleSets'
        upgradeSettings: {
          maxSurge: '1'
        }
      }
    ]
    networkProfile: {
      networkPlugin: 'azure'
      networkPluginMode: 'overlay'
      podCidr: '192.168.0.0/16'
      serviceCidr: '10.0.0.0/16'
      dnsServiceIP: '10.0.0.10'
      loadBalancerSku: 'standard'
      outboundType: 'loadBalancer'
    }
  }
}

// The cluster's identity attaches the gateway's public IP to its load balancer.
resource clusterIpUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: gatewayIp
  name: guid(gatewayIp.id, cluster.id, networkContributorRole)
  properties: {
    principalId: cluster.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', networkContributorRole)
  }
}

// The cluster joins its nodes to the subnet.
resource clusterSubnetUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: vnet
  name: guid(vnet.id, cluster.id, networkContributorRole)
  properties: {
    principalId: cluster.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', networkContributorRole)
  }
}

// The deploying administrator can run kubectl and helm (scripts/deploy-cluster.sh uses az aks command invoke).
resource deployerClusterAdmin 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: cluster
  name: guid(cluster.id, deployer().objectId, aksRbacClusterAdminRole)
  properties: {
    principalId: deployer().objectId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', aksRbacClusterAdminRole)
  }
}

// ---------------------------------------------------------------------------
// Foundry credential: a user-assigned identity that a Kubernetes service account can act as (workload
// identity federation). The token minter CronJob uses it to get Entra tokens for Foundry.
// ---------------------------------------------------------------------------
resource minterIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-foundry-minter-${base}'
  location: location
  tags: tags
}

resource minterFederation 'Microsoft.ManagedIdentity/userAssignedIdentities/federatedIdentityCredentials@2023-01-31' = {
  parent: minterIdentity
  name: 'aks-${tokenMinterServiceAccount}'
  properties: {
    issuer: cluster.properties.oidcIssuerProfile.issuerURL
    subject: 'system:serviceaccount:${gatewayNamespace}:${tokenMinterServiceAccount}'
    audiences: [
      'api://AzureADTokenExchange'
    ]
  }
}

resource minterFoundryUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: modelAccount
  name: guid(modelAccount.id, minterIdentity.id, cognitiveServicesUserRole)
  properties: {
    principalId: minterIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', cognitiveServicesUserRole)
  }
}

// ---------------------------------------------------------------------------
// Budget: monthly cost alerts for the resource group.
// ---------------------------------------------------------------------------
var budgetContactEmails = empty(budgetAlertEmail) ? [] : [budgetAlertEmail]

resource budget 'Microsoft.Consumption/budgets@2023-11-01' = {
  name: 'budget-${base}'
  properties: {
    category: 'Cost'
    amount: monthlyBudget
    timeGrain: 'Monthly'
    timePeriod: {
      startDate: budgetStartDate
    }
    notifications: {
      actual80: {
        enabled: true
        operator: 'GreaterThanOrEqualTo'
        threshold: 80
        thresholdType: 'Actual'
        contactRoles: [
          'Owner'
        ]
        contactEmails: budgetContactEmails
      }
      forecast100: {
        enabled: true
        operator: 'GreaterThanOrEqualTo'
        threshold: 100
        thresholdType: 'Forecasted'
        contactRoles: [
          'Owner'
        ]
        contactEmails: budgetContactEmails
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Outputs. clusterSettings is what scripts/deploy-cluster.sh passes to scripts/install.sh.
// ---------------------------------------------------------------------------
var gatewayHost = gatewayIp.properties.dnsSettings.fqdn
var gatewayUrl = 'https://${gatewayHost}'
var tokenCommand = 'az account get-access-token --resource ${entraAudience} --query accessToken -o tsv'

output clusterName string = cluster.name
@description('Base URL for clients. OpenAI clients use <gatewayUrl>/v1.')
output gatewayUrl string = gatewayUrl
output tokenAudience string = entraAudience
output models array = map(models, m => m.?deploymentName ?? m.name)
output tryIt string = 'TOKEN=$(${tokenCommand}); curl -s ${gatewayUrl}/v1/chat/completions -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d \'{"model":"${models[0].?deploymentName ?? models[0].name}","messages":[{"role":"user","content":"Hello"}]}\''
output appInsightsName string = insights.name
output foundryAccountName string = modelAccount.name
@description('Settings for scripts/install.sh. None of them is a secret; the script reads the Application Insights connection string itself.')
output clusterSettings object = {
  GATEWAY_NAMESPACE: gatewayNamespace
  GATEWAY_HOST: gatewayHost
  GATEWAY_PUBLIC_IP_NAME: gatewayIp.name
  GATEWAY_PUBLIC_IP_RESOURCE_GROUP: resourceGroup().name
  FOUNDRY_HOST: '${modelAccountName}.openai.azure.com'
  MODELS: join(map(models, m => m.?deploymentName ?? m.name), ',')
  ENTRA_TENANT_ID: tenant().tenantId
  ENTRA_AUDIENCE: entraAudience
  USER_MONTHLY_TOKENS: string(userMonthlyTokens)
  TOKEN_MINTER_SERVICE_ACCOUNT: tokenMinterServiceAccount
  TOKEN_MINTER_CLIENT_ID: minterIdentity.properties.clientId
}
