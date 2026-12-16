// Sovereign AI reference: provider models on public cloud (Azure) behind API Management and the open
// source LiteLLM gateway. API Management checks each caller's Microsoft Entra token and hands LiteLLM a
// per-user virtual key; LiteLLM (MIT edition, no enterprise license) owns per-user and per-team
// budgets, spend tracking and routing, and compresses prompts with a Headroom sidecar; Foundry serves
// the models and only LiteLLM's managed identity can call it. Everything except API Management's
// gateway endpoint stays on a private virtual network.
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

@description('Email address shown as the API publisher and used for API Management notifications.')
param publisherEmail string

@description('Publisher name shown in the developer portal.')
param publisherName string = 'Sovereign AI'

@description('Foundry model deployments. Fields: name, format (OpenAI or Anthropic), version, capacity; optional deploymentName (defaults to name). Claude (Anthropic) deployments need a subscription that can buy the Anthropic Marketplace offer, plus organizationName.')
param models array = [
  { name: 'gpt-6.1-sol', format: 'OpenAI', version: '2026-09-29', capacity: 20 }
  { name: 'gpt-6-sol', format: 'OpenAI', version: '2026-09-22', capacity: 20 }
  { name: 'gpt-6-luna', format: 'OpenAI', version: '2026-09-22', capacity: 20 }
  { name: 'gpt-6-astra', format: 'OpenAI', version: '2026-09-03', capacity: 20 }
]

@allowed([
  'GlobalStandard'
  'DataZoneStandard'
])
@description('Deployment type for every model. GlobalStandard can process requests in any Azure region. DataZoneStandard keeps processing inside the data zone of the region (United States for East US 2, European Union for Sweden Central).')
param deploymentType string = 'GlobalStandard'

@description('Organization name sent to Anthropic. Needed only if models includes an Anthropic (Claude) deployment.')
param organizationName string = ''

@description('Audience that callers\' Microsoft Entra tokens must carry. The default works with az account get-access-token --resource https://cognitiveservices.azure.com. For production, register an app for this API and use its Application ID URI.')
param entraAudience string = 'https://cognitiveservices.azure.com'

@description('LiteLLM team that new callers join.')
param teamId string = 'default'

@minValue(1)
@description('Monthly LiteLLM budget for each caller, in US dollars. LiteLLM rejects the caller\'s requests once it is spent.')
param userMonthlyBudget int = 50

@minValue(1)
@description('Monthly LiteLLM budget for the whole team, in US dollars.')
param teamMonthlyBudget int = 1000

@minValue(1)
@description('Tokens each caller may use per month, enforced by API Management as a backstop to the LiteLLM budgets.')
param userMonthlyTokens int = 20000000

@minValue(2)
@maxValue(30)
@description('Most LiteLLM replicas. Each replica runs LiteLLM (1 vCPU, 2 GiB) and a Headroom sidecar (1 vCPU, 2 GiB).')
param maxReplicas int = 10

@allowed([
  'Standard_B2s'
  'Standard_D2ds_v5'
  'Standard_D4ds_v5'
])
@description('PostgreSQL compute. Standard_B2s (burstable) suits a pilot; Standard_D2ds_v5 (general purpose) is the production default.')
param postgresSku string = 'Standard_D2ds_v5'

@description('Zone-redundant standby for PostgreSQL. Doubles the database cost.')
param postgresHighAvailability bool = false

@minValue(1)
@description('Monthly budget for this resource group, in the billing currency. Alerts fire at 80% of actual spend and 100% of forecast spend.')
param monthlyBudget int = 1500

@description('Optional email address for budget alerts. Resource group owners are always notified.')
param budgetAlertEmail string = ''

@description('First day of the budget period. Pass the original start date when you redeploy in a later month.')
param budgetStartDate string = utcNow('yyyy-MM-01')

@minValue(30)
@maxValue(730)
@description('Days to retain logs in the Log Analytics workspace created by this template. Ignored when logAnalyticsWorkspaceId is set.')
param logRetentionDays int = 30

@description('Optional resource ID of an existing Log Analytics workspace (for example, a central workspace or SIEM destination). Leave empty to create a new workspace in this resource group.')
param logAnalyticsWorkspaceId string = ''

@minValue(1)
@description('Days to retain LiteLLM spend logs in PostgreSQL. Spend logs record Entra object IDs and user names, so keep retention aligned with your privacy and audit policy.')
param spendLogRetentionDays int = 30

@secure()
@description('Seed for every generated secret (LiteLLM master and salt keys, database password, key-derivation secret). Generated on first deployment and stored in Key Vault as secret-seed: pass the same value when you redeploy, or the LiteLLM salt key changes and stored credentials become unreadable.')
param secretSeed string = newGuid()

@description('LiteLLM image, pinned by digest (v1.113.5).')
param litellmImage string = 'ghcr.io/berriai/litellm:v1.113.5@sha256:929120feb76d45552a9514f1b22a30a18d1ba1fbd0518a70dae63be5dc956759'

@description('Headroom image, pinned by digest (v0.28.0, non-root).')
param headroomImage string = 'ghcr.io/headroomlabs-ai/headroom:0.28.0-nonroot@sha256:b40127ea06d110f2411f7fe6d007f61dcf17a1dbb2b03a6a54fd75562b15fc5e'

@description('OpenTelemetry Collector image (contrib distribution).')
param otelCollectorImage string = 'otel/opentelemetry-collector-contrib:0.167.0'

var token = take(toLower(uniqueString(resourceGroup().id, namePrefix)), 6)
var base = '${toLower(namePrefix)}-${token}'
var tags = {
  'sovereign-ai-variant': 'provider-models-public-cloud'
  'sovereign-ai-gateway': 'apim-litellm'
}
var apimName = 'apim-${base}'
var modelAccountName = 'aimodels-${base}'
var keyVaultName = 'kv-${replace(base, '-', '')}'
var postgresName = 'pg-${base}'
var redisName = 'redis-${base}'
var environmentName = 'cae-${base}'
var apiPath = 'llm'

// Secrets derived from the seed. guid() hashes its inputs, so each value is stable for a given seed.
var masterKey = 'sk-${replace(guid(secretSeed, 'master-1'), '-', '')}${replace(guid(secretSeed, 'master-2'), '-', '')}'
var saltKey = 'sk-${replace(guid(secretSeed, 'salt-1'), '-', '')}${replace(guid(secretSeed, 'salt-2'), '-', '')}'
var userKeySecret = '${replace(guid(secretSeed, 'user-key-1'), '-', '')}${replace(guid(secretSeed, 'user-key-2'), '-', '')}'
var postgresPassword = 'Pg${replace(guid(secretSeed, 'postgres-1'), '-', '')}!${toUpper(take(replace(guid(secretSeed, 'postgres-2'), '-', ''), 8))}'
var postgresUser = 'litellm'

// Role definition IDs.
var cognitiveServicesUserRole = 'a97b65f3-24c7-4388-baec-2e87135dc908'
var vaultReaderRole = '4633458b-17de-408a-b874-0445c86b69e6'

// ---------------------------------------------------------------------------
// Network: one virtual network; private DNS for every private endpoint.
// ---------------------------------------------------------------------------
// API Management's integration subnet needs a network security group; Key Vault is a dependency.
resource apimNsg 'Microsoft.Network/networkSecurityGroups@2024-05-01' = {
  name: 'nsg-apim-${base}'
  location: location
  tags: tags
  properties: {
    securityRules: [
      {
        name: 'allow-key-vault-outbound'
        properties: {
          priority: 100
          direction: 'Outbound'
          access: 'Allow'
          protocol: 'Tcp'
          sourceAddressPrefix: 'VirtualNetwork'
          sourcePortRange: '*'
          destinationAddressPrefix: 'AzureKeyVault'
          destinationPortRange: '443'
        }
      }
    ]
  }
}

resource vnet 'Microsoft.Network/virtualNetworks@2024-05-01' = {
  name: 'vnet-${base}'
  location: location
  tags: tags
  properties: {
    addressSpace: {
      addressPrefixes: [
        '10.40.0.0/16'
      ]
    }
    subnets: [
      {
        name: 'snet-apps'
        properties: {
          addressPrefix: '10.40.0.0/23'
          delegations: [
            { name: 'apps', properties: { serviceName: 'Microsoft.App/environments' } }
          ]
        }
      }
      {
        name: 'snet-apim'
        properties: {
          addressPrefix: '10.40.2.0/24'
          networkSecurityGroup: {
            id: apimNsg.id
          }
          delegations: [
            { name: 'apim', properties: { serviceName: 'Microsoft.Web/serverFarms' } }
          ]
        }
      }
      {
        name: 'snet-endpoints'
        properties: {
          addressPrefix: '10.40.3.0/24'
        }
      }
      {
        name: 'snet-postgres'
        properties: {
          addressPrefix: '10.40.4.0/24'
          delegations: [
            { name: 'postgres', properties: { serviceName: 'Microsoft.DBforPostgreSQL/flexibleServers' } }
          ]
        }
      }
    ]
  }
}

var appsSubnetId = vnet.properties.subnets[0].id
var apimSubnetId = vnet.properties.subnets[1].id
var endpointsSubnetId = vnet.properties.subnets[2].id
var postgresSubnetId = vnet.properties.subnets[3].id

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

resource redisDns 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: 'privatelink.redis.azure.net'
  location: 'global'
  tags: tags
}

resource redisDnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: redisDns
  name: 'link-${base}'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: vnet.id
    }
  }
}

resource postgresDns 'Microsoft.Network/privateDnsZones@2024-06-01' = {
  name: '${postgresName}.private.postgres.database.azure.com'
  location: 'global'
  tags: tags
}

resource postgresDnsLink 'Microsoft.Network/privateDnsZones/virtualNetworkLinks@2024-06-01' = {
  parent: postgresDns
  name: 'link-${base}'
  location: 'global'
  properties: {
    registrationEnabled: false
    virtualNetwork: {
      id: vnet.id
    }
  }
}

// ---------------------------------------------------------------------------
// Monitoring: Log Analytics, Application Insights (OpenTelemetry sink).
// ---------------------------------------------------------------------------
var useExistingLogWorkspace = !empty(logAnalyticsWorkspaceId)
// Always split a full 9-segment resource ID so eager ARM evaluation of [2] and [4] never throws when logAnalyticsWorkspaceId is empty.
var existingLogWorkspaceSegments = split(useExistingLogWorkspace ? logAnalyticsWorkspaceId : '/subscriptions/00000000-0000-0000-0000-000000000000/resourceGroups/rg/providers/Microsoft.OperationalInsights/workspaces/log', '/')

resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = if (!useExistingLogWorkspace) {
  name: 'log-${base}'
  location: location
  tags: tags
  properties: {
    retentionInDays: logRetentionDays
    sku: {
      name: 'PerGB2018'
    }
  }
}

resource existingLogs 'Microsoft.OperationalInsights/workspaces@2023-09-01' existing = if (useExistingLogWorkspace) {
  scope: resourceGroup(
    useExistingLogWorkspace ? existingLogWorkspaceSegments[2] : subscription().subscriptionId,
    useExistingLogWorkspace ? existingLogWorkspaceSegments[4] : resourceGroup().name
  )
  name: useExistingLogWorkspace ? last(existingLogWorkspaceSegments) : 'log-${base}'
}

var effectiveLogWorkspaceId = useExistingLogWorkspace ? logAnalyticsWorkspaceId : logs.id

resource insights 'Microsoft.Insights/components@2020-02-02' = {
  name: 'appi-${base}'
  location: location
  kind: 'web'
  tags: tags
  properties: {
    Application_Type: 'web'
    IngestionMode: 'LogAnalytics'
    WorkspaceResourceId: effectiveLogWorkspaceId
  }
}

// ---------------------------------------------------------------------------
// Foundry: private endpoint only, local keys disabled; only LiteLLM's identity has a data-plane role.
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
  properties: union({
    model: {
      format: m.format
      name: m.name
      version: m.version
    }
  }, m.format == 'Anthropic' ? {
    modelProviderData: {
      organizationName: organizationName
      industry: 'Financial Services'
      countryCode: 'US'
    }
  } : {})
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
    workspaceId: effectiveLogWorkspaceId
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
// Identity and secrets.
// ---------------------------------------------------------------------------
resource litellmIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-litellm-${base}'
  location: location
  tags: tags
}

// API Management reads Key Vault with its own user-assigned identity. Granting the role up front gives it
// time to take effect while API Management provisions; a system-assigned identity is created with the
// service, and its new role often hasn't propagated when the named values are written.
resource apimIdentity 'Microsoft.ManagedIdentity/userAssignedIdentities@2023-01-31' = {
  name: 'id-apim-${base}'
  location: location
  tags: tags
}

resource apimSecretsUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: vault
  name: guid(vault.id, apimIdentity.id, vaultReaderRole)
  properties: {
    principalId: apimIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', vaultReaderRole)
  }
}

resource litellmFoundryUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: modelAccount
  name: guid(modelAccount.id, litellmIdentity.id, cognitiveServicesUserRole)
  properties: {
    principalId: litellmIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', cognitiveServicesUserRole)
  }
}

resource vault 'Microsoft.KeyVault/vaults@2023-07-01' = {
  name: keyVaultName
  location: location
  tags: tags
  properties: {
    tenantId: tenant().tenantId
    sku: {
      family: 'A'
      name: 'standard'
    }
    enableRbacAuthorization: true
    enableSoftDelete: true
    softDeleteRetentionInDays: 30
    enablePurgeProtection: true
  }
}

resource vaultDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  scope: vault
  name: 'to-log-analytics'
  properties: {
    workspaceId: effectiveLogWorkspaceId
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

var secretValues = {
  'secret-seed': secretSeed
  'litellm-master-key': masterKey
  'litellm-salt-key': saltKey
  'litellm-user-key-secret': userKeySecret
  'database-url': 'postgresql://${postgresUser}:${postgresPassword}@${postgresName}.postgres.database.azure.com:5432/litellm?sslmode=require'
}

resource secrets 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = [for s in items(secretValues): {
  parent: vault
  name: s.key
  properties: {
    value: s.value
  }
}]

resource redisPasswordSecret 'Microsoft.KeyVault/vaults/secrets@2023-07-01' = {
  parent: vault
  name: 'redis-password'
  properties: {
    value: redisDatabase.listKeys().primaryKey
  }
}

// The deploying administrator can read the vault, for example the secret seed needed to redeploy.
resource deployerSecretsUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: vault
  name: guid(vault.id, deployer().objectId, vaultReaderRole)
  properties: {
    principalId: deployer().objectId
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', vaultReaderRole)
  }
}

resource litellmSecretsUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: vault
  name: guid(vault.id, litellmIdentity.id, vaultReaderRole)
  properties: {
    principalId: litellmIdentity.properties.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', vaultReaderRole)
  }
}

// ---------------------------------------------------------------------------
// PostgreSQL Flexible Server: LiteLLM keys, users, teams, budgets and spend logs.
// ---------------------------------------------------------------------------
resource postgres 'Microsoft.DBforPostgreSQL/flexibleServers@2024-08-01' = {
  name: postgresName
  location: location
  tags: tags
  sku: {
    name: postgresSku
    tier: startsWith(postgresSku, 'Standard_B') ? 'Burstable' : 'GeneralPurpose'
  }
  properties: {
    version: '16'
    administratorLogin: postgresUser
    // Derived from the @secure secretSeed parameter; never written to outputs.
    #disable-next-line use-secure-value-for-secure-inputs
    administratorLoginPassword: postgresPassword
    storage: {
      storageSizeGB: 32
      autoGrow: 'Enabled'
    }
    backup: {
      backupRetentionDays: 7
      geoRedundantBackup: 'Disabled'
    }
    highAvailability: {
      mode: postgresHighAvailability ? 'ZoneRedundant' : 'Disabled'
    }
    network: {
      delegatedSubnetResourceId: postgresSubnetId
      privateDnsZoneArmResourceId: postgresDns.id
      publicNetworkAccess: 'Disabled'
    }
    authConfig: {
      activeDirectoryAuth: 'Disabled'
      passwordAuth: 'Enabled'
    }
  }
  dependsOn: [
    postgresDnsLink
  ]
}

resource postgresDatabase 'Microsoft.DBforPostgreSQL/flexibleServers/databases@2024-08-01' = {
  parent: postgres
  name: 'litellm'
  properties: {
    charset: 'UTF8'
    collation: 'en_US.utf8'
  }
}

// ---------------------------------------------------------------------------
// Azure Managed Redis: shared state for LiteLLM replicas (rate limits, budgets, routing).
// ---------------------------------------------------------------------------
resource redis 'Microsoft.Cache/redisEnterprise@2025-07-01' = {
  name: redisName
  location: location
  tags: tags
  sku: {
    name: 'Balanced_B0'
  }
  properties: {
    highAvailability: 'Enabled'
    minimumTlsVersion: '1.2'
    publicNetworkAccess: 'Disabled'
  }
}

resource redisDatabase 'Microsoft.Cache/redisEnterprise/databases@2025-07-01' = {
  parent: redis
  name: 'default'
  properties: {
    clientProtocol: 'Encrypted'
    port: 10000
    clusteringPolicy: 'EnterpriseCluster'
    evictionPolicy: 'VolatileLRU'
    accessKeysAuthentication: 'Enabled'
  }
}

resource redisEndpoint 'Microsoft.Network/privateEndpoints@2024-05-01' = {
  name: 'pe-${redisName}'
  location: location
  tags: tags
  properties: {
    subnet: {
      id: endpointsSubnetId
    }
    privateLinkServiceConnections: [
      {
        name: 'redis'
        properties: {
          privateLinkServiceId: redis.id
          groupIds: [
            'redisEnterprise'
          ]
        }
      }
    ]
  }
  dependsOn: [
    redisDatabase
  ]
}

resource redisEndpointDns 'Microsoft.Network/privateEndpoints/privateDnsZoneGroups@2024-05-01' = {
  parent: redisEndpoint
  name: 'default'
  properties: {
    privateDnsZoneConfigs: [
      {
        name: 'redis'
        properties: {
          privateDnsZoneId: redisDns.id
        }
      }
    ]
  }
}

// ---------------------------------------------------------------------------
// Container Apps: an internal environment (reachable only from the virtual network).
// ---------------------------------------------------------------------------
resource appEnvironment 'Microsoft.App/managedEnvironments@2025-01-01' = {
  name: environmentName
  location: location
  tags: tags
  properties: {
    vnetConfiguration: {
      infrastructureSubnetId: appsSubnetId
      internal: true
    }
    workloadProfiles: [
      {
        name: 'Consumption'
        workloadProfileType: 'Consumption'
      }
    ]
    appLogsConfiguration: {
      destination: 'log-analytics'
      logAnalyticsConfiguration: {
        // Exactly one of existingLogs / logs is deployed based on useExistingLogWorkspace.
        #disable-next-line BCP318
        customerId: useExistingLogWorkspace ? existingLogs.properties.customerId : logs.properties.customerId
        #disable-next-line BCP422
        sharedKey: useExistingLogWorkspace ? existingLogs.listKeys().primarySharedKey : logs.listKeys().primarySharedKey
      }
    }
  }
}

// API Management and the apps resolve <app>.<environment domain> to the environment's internal IP.
module environmentDns 'environment-dns.bicep' = {
  name: 'environment-dns'
  params: {
    defaultDomain: appEnvironment.properties.defaultDomain
    staticIp: appEnvironment.properties.staticIp
    vnetId: vnet.id
    linkName: 'link-${base}'
    tags: tags
  }
}

// OpenTelemetry sink: LiteLLM sends traces here; the collector exports them to Application Insights.
resource otelCollector 'Microsoft.App/containerApps@2025-01-01' = {
  name: 'otel-collector'
  location: location
  tags: tags
  properties: {
    environmentId: appEnvironment.id
    workloadProfileName: 'Consumption'
    configuration: {
      ingress: {
        external: false
        targetPort: 4318
        transport: 'http'
      }
      secrets: [
        {
          name: 'collector-config'
          // Not a secret: Container Apps mounts files from secrets, so the collector config is one.
          #disable-next-line use-secure-value-for-secure-inputs
          value: loadTextContent('otel-collector.yaml')
        }
        {
          name: 'appinsights-connection-string'
          // An ingestion connection string, stored as a Container Apps secret rather than plain env.
          #disable-next-line use-secure-value-for-secure-inputs
          value: insights.properties.ConnectionString
        }
      ]
    }
    template: {
      containers: [
        {
          name: 'otel-collector'
          image: otelCollectorImage
          args: [
            '--config=/etc/otelcol/config.yaml'
          ]
          env: [
            {
              name: 'APPLICATIONINSIGHTS_CONNECTION_STRING'
              secretRef: 'appinsights-connection-string'
            }
          ]
          resources: {
            cpu: json('0.25')
            memory: '0.5Gi'
          }
          volumeMounts: [
            {
              volumeName: 'config'
              mountPath: '/etc/otelcol'
            }
          ]
          probes: [
            {
              type: 'Readiness'
              httpGet: {
                path: '/'
                port: 13133
              }
              periodSeconds: 15
            }
          ]
        }
      ]
      volumes: [
        {
          name: 'config'
          storageType: 'Secret'
          secrets: [
            {
              secretRef: 'collector-config'
              path: 'config.yaml'
            }
          ]
        }
      ]
      scale: {
        minReplicas: 1
        maxReplicas: 2
      }
    }
  }
}

// LiteLLM configuration. JSON is valid YAML, so the object below is written as config.yaml.
var openAiBase = 'https://${modelAccountName}.openai.azure.com'
var anthropicBase = 'https://${modelAccountName}.services.ai.azure.com/anthropic'
// Price lookups: LiteLLM's price map lists Data Zone prices under azure/us/ and azure/eu/.
var pricePrefix = deploymentType == 'DataZoneStandard' ? (location == 'swedencentral' ? 'azure/eu/' : 'azure/us/') : 'azure/'
var modelList = [for m in models: m.format == 'Anthropic' ? {
  model_name: m.?deploymentName ?? m.name
  litellm_params: {
    model: 'azure_ai/${m.?deploymentName ?? m.name}'
    api_base: anthropicBase
  }
  model_info: {
    base_model: m.name
  }
} : {
  model_name: m.?deploymentName ?? m.name
  litellm_params: {
    model: 'azure/${m.?deploymentName ?? m.name}'
    api_base: openAiBase
    api_version: 'v1'
  }
  model_info: {
    base_model: '${pricePrefix}${m.name}'
  }
}]
var litellmConfig = {
  model_list: modelList
  litellm_settings: {
    drop_params: true
    request_timeout: 600
    json_logs: true
    turn_off_message_logging: true
    enable_azure_ad_token_refresh: true
    callbacks: [
      'otel'
    ]
  }
  router_settings: {
    routing_strategy: 'simple-shuffle'
    redis_host: 'os.environ/REDIS_HOST'
    redis_port: 'os.environ/REDIS_PORT'
    redis_password: 'os.environ/REDIS_PASSWORD'
  }
  general_settings: {
    master_key: 'os.environ/LITELLM_MASTER_KEY'
    database_url: 'os.environ/DATABASE_URL'
    database_connection_pool_limit: 10
    proxy_batch_write_at: 60
    use_spend_logs_ledger: true
    // Forward client correlation headers (x-request-id, x-ms-client-request-id) to Foundry.
    // Configured in YAML because the UI toggle is affected by an upstream bug.
    forward_client_headers_to_llm_api: true
    // Bound retention of PostgreSQL spend logs, which store Entra object IDs and user names.
    maximum_spend_logs_retention_period: '${spendLogRetentionDays}d'
    maximum_spend_logs_retention_interval: '1d'
  }
  guardrails: [
    {
      guardrail_name: 'headroom-compression'
      litellm_params: {
        guardrail: 'headroom'
        mode: 'pre_call'
        api_base: 'http://localhost:8787'
        default_on: true
        unreachable_fallback: 'fail_open'
      }
    }
  ]
}

var vaultUri = 'https://${keyVaultName}${az.environment().suffixes.keyvaultDns}/'
var litellmSecrets = [
  'litellm-master-key'
  'litellm-salt-key'
  'database-url'
  'redis-password'
]
// Container Apps reads these from Key Vault with LiteLLM's identity (not LiteLLM's licensed secret manager).
var litellmVaultSecrets = [for s in litellmSecrets: {
  name: s
  keyVaultUrl: '${vaultUri}secrets/${s}'
  identity: litellmIdentity.id
}]

resource litellm 'Microsoft.App/containerApps@2025-01-01' = {
  name: 'litellm'
  location: location
  tags: tags
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${litellmIdentity.id}': {}
    }
  }
  properties: {
    environmentId: appEnvironment.id
    workloadProfileName: 'Consumption'
    configuration: {
      // Visible on the virtual network only (the environment is internal); API Management is the way in.
      ingress: {
        external: true
        targetPort: 4000
        transport: 'auto'
        allowInsecure: false
      }
      secrets: concat(litellmVaultSecrets, [
        {
          name: 'litellm-config'
          value: string(litellmConfig)
        }
      ])
    }
    template: {
      containers: [
        {
          name: 'litellm'
          image: litellmImage
          args: [
            '--config'
            '/etc/litellm/config.yaml'
            '--port'
            '4000'
            '--num_workers'
            '1'
          ]
          env: [
            { name: 'LITELLM_MASTER_KEY', secretRef: 'litellm-master-key' }
            { name: 'LITELLM_SALT_KEY', secretRef: 'litellm-salt-key' }
            { name: 'DATABASE_URL', secretRef: 'database-url' }
            { name: 'REDIS_HOST', value: redis.properties.hostName }
            { name: 'REDIS_PORT', value: '10000' }
            { name: 'REDIS_PASSWORD', secretRef: 'redis-password' }
            { name: 'REDIS_SSL', value: 'true' }
            { name: 'AZURE_CLIENT_ID', value: litellmIdentity.properties.clientId }
            { name: 'LITELLM_MODE', value: 'PRODUCTION' }
            { name: 'LITELLM_LOG', value: 'ERROR' }
            { name: 'OTEL_EXPORTER', value: 'otlp_http' }
            { name: 'OTEL_ENDPOINT', value: 'http://otel-collector/v1/traces' }
            { name: 'OTEL_SERVICE_NAME', value: 'litellm' }
          ]
          resources: {
            cpu: json('1.0')
            memory: '2Gi'
          }
          volumeMounts: [
            {
              volumeName: 'config'
              mountPath: '/etc/litellm'
            }
          ]
          probes: [
            {
              type: 'Startup'
              httpGet: {
                path: '/health/readiness'
                port: 4000
              }
              initialDelaySeconds: 20
              periodSeconds: 10
              failureThreshold: 30
            }
            {
              type: 'Readiness'
              httpGet: {
                path: '/health/readiness'
                port: 4000
              }
              periodSeconds: 15
            }
            {
              type: 'Liveness'
              httpGet: {
                path: '/health/liveliness'
                port: 4000
              }
              periodSeconds: 30
            }
          ]
        }
        {
          // Headroom sidecar: compresses prompts for LiteLLM on localhost, unreachable from the network.
          name: 'headroom'
          image: headroomImage
          args: [
            '--host'
            '127.0.0.1'
            '--port'
            '8787'
          ]
          env: [
            { name: 'HEADROOM_TELEMETRY', value: 'off' }
          ]
          resources: {
            cpu: json('1.0')
            memory: '2Gi'
          }
          probes: [
            {
              type: 'Startup'
              tcpSocket: {
                port: 8787
              }
              periodSeconds: 10
              failureThreshold: 30
            }
            {
              type: 'Readiness'
              tcpSocket: {
                port: 8787
              }
              periodSeconds: 15
            }
          ]
        }
      ]
      volumes: [
        {
          name: 'config'
          storageType: 'Secret'
          secrets: [
            {
              secretRef: 'litellm-config'
              path: 'config.yaml'
            }
          ]
        }
      ]
      scale: {
        minReplicas: 2
        maxReplicas: maxReplicas
        rules: [
          {
            name: 'http-concurrency'
            http: {
              metadata: {
                concurrentRequests: '50'
              }
            }
          }
        ]
      }
    }
  }
  dependsOn: [
    litellmSecretsUser
    litellmFoundryUser
    secrets
    redisPasswordSecret
    postgresDatabase
    redisEndpointDns
    modelEndpointDns
    deployments
    otelCollector
    environmentDns
  ]
}

var litellmUrl = 'https://litellm.${appEnvironment.properties.defaultDomain}'

// ---------------------------------------------------------------------------
// API Management Standard v2: Entra check, per-user key, route allow list; reaches LiteLLM privately.
// ---------------------------------------------------------------------------
resource apim 'Microsoft.ApiManagement/service@2024-05-01' = {
  name: apimName
  location: location
  tags: tags
  sku: {
    name: 'StandardV2'
    capacity: 1
  }
  identity: {
    type: 'UserAssigned'
    userAssignedIdentities: {
      '${apimIdentity.id}': {}
    }
  }
  properties: {
    publisherEmail: publisherEmail
    publisherName: publisherName
    virtualNetworkType: 'External'
    virtualNetworkConfiguration: {
      subnetResourceId: apimSubnetId
    }
  }
}

// API Management reads these Key Vault secrets: the master key to create callers' LiteLLM keys, and the
// secret it derives each caller's key from.
var apimSecrets = [
  'litellm-master-key'
  'litellm-user-key-secret'
]

resource namedValues 'Microsoft.ApiManagement/service/namedValues@2024-05-01' = [for s in apimSecrets: {
  parent: apim
  name: s
  properties: {
    displayName: s
    secret: true
    keyVault: {
      secretIdentifier: '${vaultUri}secrets/${s}'
      identityClientId: apimIdentity.properties.clientId
    }
  }
  dependsOn: [
    apimSecretsUser
    secrets
  ]
}]

resource apimLogger 'Microsoft.ApiManagement/service/loggers@2024-05-01' = {
  parent: apim
  name: 'appinsights'
  properties: {
    loggerType: 'applicationInsights'
    resourceId: insights.id
    credentials: {
      connectionString: insights.properties.ConnectionString
    }
  }
}

resource apimDiagnostics 'Microsoft.ApiManagement/service/diagnostics@2024-05-01' = {
  parent: apim
  name: 'applicationinsights'
  properties: {
    loggerId: apimLogger.id
    alwaysLog: 'allErrors'
    httpCorrelationProtocol: 'W3C'
    metrics: true
    verbosity: 'information'
    sampling: {
      samplingType: 'fixed'
      percentage: 100
    }
    frontend: {
      request: {
        headers: [
          'x-request-id'
        ]
      }
      response: {
        headers: [
          'x-request-id'
        ]
      }
    }
    backend: {
      request: {
        headers: [
          'x-request-id'
        ]
      }
    }
  }
}

resource apimMonitorDiagnostics 'Microsoft.Insights/diagnosticSettings@2021-05-01-preview' = {
  scope: apim
  name: 'to-log-analytics'
  properties: {
    workspaceId: effectiveLogWorkspaceId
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

resource llmApi 'Microsoft.ApiManagement/service/apis@2024-05-01' = {
  parent: apim
  name: 'llm'
  properties: {
    displayName: 'LLM gateway'
    description: 'OpenAI-compatible and Anthropic Messages APIs served by LiteLLM. Send a Microsoft Entra token for ${entraAudience} in the Authorization header (or x-api-key). Models: ${join(map(models, m => m.?deploymentName ?? m.name), ', ')}.'
    path: apiPath
    protocols: [
      'https'
    ]
    serviceUrl: litellmUrl
    subscriptionRequired: false
  }
}

resource llmGet 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = {
  parent: llmApi
  name: 'get'
  properties: {
    displayName: 'GET'
    method: 'GET'
    urlTemplate: '/*'
  }
}

resource llmPost 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = {
  parent: llmApi
  name: 'post'
  properties: {
    displayName: 'POST'
    method: 'POST'
    urlTemplate: '/*'
  }
}

var policyReplacements = {
  __API_PATH__: apiPath
  __TENANT_ID__: tenant().tenantId
  __AUDIENCE__: entraAudience
  __LITELLM_URL__: litellmUrl
  __TEAM_ID__: teamId
  __TEAM_MAX_BUDGET__: string(teamMonthlyBudget)
  __USER_MAX_BUDGET__: string(userMonthlyBudget)
  __BUDGET_DURATION__: '30d'
  __USER_TOKEN_QUOTA__: string(userMonthlyTokens)
}
var policyXml = reduce(items(policyReplacements), loadTextContent('apim-policy.xml'), (xml, r) => replace(xml, r.key, r.value))

resource llmPolicy 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = {
  parent: llmApi
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: policyXml
  }
  dependsOn: [
    namedValues
    litellm
  ]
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
// Outputs.
// ---------------------------------------------------------------------------
var gatewayUrl = '${apim.properties.gatewayUrl}/${apiPath}'
var tokenCommand = 'az account get-access-token --resource ${entraAudience} --query accessToken -o tsv'

@description('Base URL for clients. OpenAI clients use <gatewayUrl>/v1; Anthropic clients use <gatewayUrl>.')
output gatewayUrl string = gatewayUrl
output tokenAudience string = entraAudience
output models array = map(models, m => m.?deploymentName ?? m.name)
output tryIt string = 'TOKEN=$(${tokenCommand}); curl -s ${gatewayUrl}/v1/chat/completions -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d \'{"model":"${models[0].?deploymentName ?? models[0].name}","messages":[{"role":"user","content":"Hello"}]}\''
@description('Claude Code settings: the apiKeyHelper fetches a fresh Entra token for each session.')
output claudeCodeSettings object = {
  apiKeyHelper: tokenCommand
  env: {
    ANTHROPIC_BASE_URL: gatewayUrl
  }
}
output keyVaultName string = vault.name
@description('Command that prints the secret seed; pass it as secretSeed when you redeploy.')
output getSecretSeedCommand string = 'az keyvault secret show --vault-name ${vault.name} -n secret-seed --query value -o tsv'
output litellmInternalUrl string = litellmUrl
output appInsightsName string = insights.name
output userMonthlyBudget int = userMonthlyBudget
output teamMonthlyBudget int = teamMonthlyBudget
