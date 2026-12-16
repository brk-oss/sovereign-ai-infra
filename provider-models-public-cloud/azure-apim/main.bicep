// Sovereign AI reference: provider models in public cloud (Azure), API Management variant.
// Azure API Management Standard v2 in front of Microsoft Foundry model deployments, with the
// managed developer portal as the landing page for consumers. Exposes an OpenAI-compatible
// API (chat completions, responses) and the Microsoft-Decision-1 decision API (/systemone).
targetScope = 'resourceGroup'

@description('Region for API Management, Foundry and monitoring.')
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

@description('Foundry model deployments. Fields: name, format (OpenAI or Microsoft), version, capacity; optional deploymentName (defaults to name), sku (defaults to GlobalStandard) and api (openai or decision; defaults to openai).')
param models array = [
  { name: 'gpt-6.1-sol', format: 'OpenAI', version: '2026-09-29', capacity: 20 }
  { name: 'gpt-6-sol', format: 'OpenAI', version: '2026-09-22', capacity: 20 }
  { name: 'gpt-6-luna', format: 'OpenAI', version: '2026-09-22', capacity: 20 }
  { name: 'gpt-6-astra', format: 'OpenAI', version: '2026-09-03', capacity: 20 }
  { name: 'Microsoft-Decision-1', deploymentName: 'decision-1', format: 'Microsoft', version: '1', capacity: 10, api: 'decision' }
]

@description('Names (deploymentName or name) of the models entries to deploy. Empty deploys every entry in models.')
param selectedModels array = []

@allowed([
  'GlobalStandard'
  'DataZoneStandard'
])
@description('Deployment type for every model entry without its own sku. GlobalStandard can process requests in any Azure region. DataZoneStandard keeps processing inside the data zone of the region (United States for East US 2, European Union for Sweden Central).')
param deploymentType string = 'GlobalStandard'

@minValue(0)
@description('If greater than 0, use this capacity for every selected model.')
param capacityOverride int = 0

@description('Audience that callers\' Microsoft Entra tokens must carry. The default works with az account get-access-token --resource https://cognitiveservices.azure.com. For production, register an app for this API and use its Application ID URI.')
param entraAudience string = 'https://cognitiveservices.azure.com'

@minValue(1)
@description('Tokens each subscription (one developer portal key) may use per month across the OpenAI models.')
param monthlyTokensPerSubscription int = 1000000

@minValue(1)
@description('Decision API calls each subscription may make per minute.')
param decisionCallsPerMinute int = 60

@minValue(0)
@description('Monthly Cost Management budget for this resource group, in the billing currency. 0 derives the budget as ceil((700 + expectedModelSpend) * 1.1, 100) to cover API Management Standard v2 (~$700/month) plus expected OpenAI model spend from monthlySharedTokenQuota and pricePerMillionTokensCents. Alerts fire at 80% of actual spend and 100% of forecast spend.')
param monthlyBudget int = 0

@minValue(1)
@description('Monthly OpenAI token quota shared by all callers across subscriptions, enforced by the gateway on top of each subscription\'s own quota. Decision API calls are rate-limited per minute and excluded from this gateway token quota.')
param monthlySharedTokenQuota int = 10000000

@minValue(1)
@description('Blended price per million tokens, in US cents (for example, 1000 for $10.00/M or 20 for $0.20/M), used to estimate expected monthly model spend from monthlySharedTokenQuota when deriving the default Cost Management budget.')
param pricePerMillionTokensCents int = 1000

@description('Optional email address for Cost Management budget alerts. Resource group owners are always notified.')
param budgetAlertEmail string = ''

@description('First day of the Cost Management budget period. Defaults to the first day of the current month.')
param budgetStartDate string = utcNow('yyyy-MM-01')

@minValue(30)
@maxValue(730)
@description('Days to retain logs in the Log Analytics workspace created by this template. Ignored when logAnalyticsWorkspaceId is set.')
param logRetentionDays int = 30

@description('Optional resource ID of an existing Log Analytics workspace (for example, a central workspace or SIEM destination). Leave empty to create a new workspace in this resource group.')
param logAnalyticsWorkspaceId string = ''


var chosenModels = empty(selectedModels) ? models : filter(models, m => contains(selectedModels, m.?deploymentName ?? m.name))
var effectiveModels = map(chosenModels, m => capacityOverride > 0 ? union(m, { capacity: capacityOverride }) : m)
var openAiModelNames = map(filter(effectiveModels, m => (m.?api ?? 'openai') == 'openai'), m => m.?deploymentName ?? m.name)
var decisionModelNames = map(filter(effectiveModels, m => (m.?api ?? 'openai') == 'decision'), m => m.?deploymentName ?? m.name)
var token = take(toLower(uniqueString(resourceGroup().id, namePrefix)), 6)
var base = '${toLower(namePrefix)}-${token}'
var apimName = 'apim-${base}'
var modelAccountName = 'aimodels-${base}'
var tags = {
  'sovereign-ai-variant': 'provider-models-public-cloud'
  'sovereign-ai-gateway': 'apim-standard-v2'
}
var apimMonthlyUsd = 700
var monthlyTokenQuota = monthlySharedTokenQuota
var expectedModelSpendUsd = (monthlySharedTokenQuota * pricePerMillionTokensCents + 99999999) / 100000000
var effectiveBudget = monthlyBudget > 0 ? monthlyBudget : (((apimMonthlyUsd + expectedModelSpendUsd) * 11 + 999) / 1000) * 100
var cognitiveServicesUserRole = 'a97b65f3-24c7-4388-baec-2e87135dc908'
// Callers need both a subscription key (who they are in the developer portal) and an Entra token
// from this tenant for entraAudience (that they are a signed-in member of the organization).
var validateEntraToken = '<validate-azure-ad-token tenant-id="${tenant().tenantId}" header-name="Authorization" failed-validation-httpcode="401" failed-validation-error-message="Send a Microsoft Entra token for ${entraAudience} in the Authorization header."><audiences><audience>${entraAudience}</audience></audiences></validate-azure-ad-token>'

// ---------------------------------------------------------------------------
// Monitoring: Log Analytics and Application Insights.
// ---------------------------------------------------------------------------
var useExistingLogWorkspace = !empty(logAnalyticsWorkspaceId)

resource logs 'Microsoft.OperationalInsights/workspaces@2023-09-01' = if (!useExistingLogWorkspace) {
  name: '${apimName}-logs'
  location: location
  tags: tags
  properties: {
    retentionInDays: logRetentionDays
    sku: {
      name: 'PerGB2018'
    }
  }
}

var effectiveLogWorkspaceId = useExistingLogWorkspace ? logAnalyticsWorkspaceId : logs.id

resource insights 'Microsoft.Insights/components@2020-02-02' = {
  name: '${apimName}-insights'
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
// Foundry model account and deployments.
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
    publicNetworkAccess: 'Enabled'
    networkAcls: {
      defaultAction: 'Allow'
    }
  }
}

@batchSize(1)
resource deployments 'Microsoft.CognitiveServices/accounts/deployments@2026-09-01' = [for m in effectiveModels: {
  parent: modelAccount
  name: m.?deploymentName ?? m.name
  sku: {
    name: m.?sku ?? deploymentType
    capacity: m.capacity
  }
  properties: {
    model: {
      format: m.format
      name: m.name
      version: m.version
    }
  }
}]

// No role for the deployer on the Foundry account: API Management is the only way in. With local
// keys disabled, only its managed identity can call the models.

// Foundry request logs, to reconcile model calls against gateway calls and detect gateway bypass.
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
// API Management Standard v2 with the developer portal enabled.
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
    type: 'SystemAssigned'
  }
  properties: {
    publisherEmail: publisherEmail
    publisherName: publisherName
    developerPortalStatus: 'Enabled'
  }
}

resource apimFoundryUser 'Microsoft.Authorization/roleAssignments@2022-04-01' = {
  scope: modelAccount
  name: guid(modelAccount.id, apim.id, cognitiveServicesUserRole)
  properties: {
    principalId: apim.identity.principalId
    principalType: 'ServicePrincipal'
    roleDefinitionId: subscriptionResourceId('Microsoft.Authorization/roleDefinitions', cognitiveServicesUserRole)
  }
}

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

// CORS for the developer portal's test console and the gateway-hosted chat playground, plus
// end-to-end correlation ID propagation (x-request-id / x-ms-client-request-id).
resource globalPolicy 'Microsoft.ApiManagement/service/policies@2024-05-01' = {
  parent: apim
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: '<policies><inbound><cors allow-credentials="true" terminate-unmatched-request="false"><allowed-origins><origin>${apim.properties.developerPortalUrl}</origin><origin>${apim.properties.gatewayUrl}</origin></allowed-origins><allowed-methods preflight-result-max-age="300"><method>*</method></allowed-methods><allowed-headers><header>*</header></allowed-headers><expose-headers><header>*</header></expose-headers></cors><set-variable name="requestId" value="@{ var id = context.Request.Headers.GetValueOrDefault(&quot;x-request-id&quot;, &quot;&quot;).Trim(); return !string.IsNullOrEmpty(id) &amp;&amp; id.Length &lt;= 128 ? id : context.RequestId.ToString(); }" /><set-header name="x-request-id" exists-action="override"><value>@((string)context.Variables["requestId"])</value></set-header><set-header name="x-ms-client-request-id" exists-action="override"><value>@((string)context.Variables["requestId"])</value></set-header></inbound><backend><forward-request /></backend><outbound><set-header name="x-request-id" exists-action="override"><value>@((string)context.Variables["requestId"])</value></set-header></outbound><on-error /></policies>'
  }
}

resource openAiBackend 'Microsoft.ApiManagement/service/backends@2024-05-01' = {
  parent: apim
  name: 'foundry-openai'
  properties: {
    protocol: 'http'
    url: 'https://${modelAccountName}.openai.azure.com/openai/v1'
    description: 'Foundry OpenAI v1 endpoint on ${modelAccountName}.'
  }
}

resource decisionBackend 'Microsoft.ApiManagement/service/backends@2024-05-01' = {
  parent: apim
  name: 'foundry-decision'
  properties: {
    protocol: 'http'
    url: '${modelAccount.properties.endpoint}providers/microsoft/v1'
    description: 'Foundry Microsoft decision endpoint on ${modelAccountName}.'
  }
}

// OpenAI-compatible API: the request's model field selects the Foundry deployment.
resource openAiApi 'Microsoft.ApiManagement/service/apis@2024-05-01' = {
  parent: apim
  name: 'openai'
  properties: {
    displayName: 'OpenAI models'
    description: 'OpenAI-compatible Chat Completions and Responses. Set "model" to one of: ${join(openAiModelNames, ', ')}. Send your subscription key in the api-key header and a Microsoft Entra token for ${entraAudience} in the Authorization header. To chat in the browser, open the chat playground at ${apim.properties.gatewayUrl}/playground.'
    path: 'openai/v1'
    protocols: [
      'https'
    ]
    subscriptionRequired: true
    subscriptionKeyParameterNames: {
      header: 'api-key'
      query: 'api-key'
    }
  }
}

resource chatOperation 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = {
  parent: openAiApi
  name: 'chat-completions'
  properties: {
    displayName: 'Create chat completion'
    method: 'POST'
    urlTemplate: '/chat/completions'
    description: 'Send a list of messages; set model to one of: ${join(openAiModelNames, ', ')}.'
    request: {
      representations: [
        {
          contentType: 'application/json'
          examples: {
            default: {
              value: {
                model: empty(openAiModelNames) ? 'gpt-6.1-sol' : openAiModelNames[0]
                messages: [
                  { role: 'system', content: 'You are a helpful assistant.' }
                  { role: 'user', content: 'Explain sovereign AI in one sentence.' }
                ]
              }
            }
          }
        }
      ]
    }
  }
}

resource responsesOperation 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = {
  parent: openAiApi
  name: 'responses'
  properties: {
    displayName: 'Create response'
    method: 'POST'
    urlTemplate: '/responses'
    description: 'Create a response; set model to one of: ${join(openAiModelNames, ', ')}.'
    request: {
      representations: [
        {
          contentType: 'application/json'
          examples: {
            default: {
              value: {
                model: empty(openAiModelNames) ? 'gpt-6.1-sol' : openAiModelNames[0]
                input: 'Explain sovereign AI in one sentence.'
              }
            }
          }
        }
      ]
    }
  }
}

resource openAiApiPolicy 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = {
  parent: openAiApi
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: '<policies><inbound><base />${validateEntraToken}<authentication-managed-identity resource="https://cognitiveservices.azure.com" /><set-backend-service backend-id="${openAiBackend.name}" /><llm-token-limit counter-key="@(&quot;subscription-&quot; + context.Subscription.Id)" token-quota="${monthlyTokensPerSubscription}" token-quota-period="Monthly" estimate-prompt-tokens="false" remaining-quota-tokens-header-name="x-quota-remaining-tokens" tokens-consumed-header-name="x-tokens-consumed" /><llm-token-limit counter-key="sovereign-ai-monthly-budget" token-quota="${monthlyTokenQuota}" token-quota-period="Monthly" estimate-prompt-tokens="false" remaining-quota-tokens-header-name="x-budget-remaining-tokens" /><llm-emit-token-metric namespace="sovereign-ai"><dimension name="API ID" /><dimension name="Subscription ID" /></llm-emit-token-metric></inbound><backend><base /></backend><outbound><base /></outbound><on-error><base /></on-error></policies>'
  }
}

// Decision API for Microsoft-Decision-1 (POST /systemone).
resource decisionApi 'Microsoft.ApiManagement/service/apis@2024-05-01' = {
  parent: apim
  name: 'decision'
  properties: {
    displayName: 'Decision models'
    description: 'Microsoft-Decision-1 typed decisions (noul, choice, score). Set "model" to one of: ${join(decisionModelNames, ', ')}. Send your subscription key in the api-key header and a Microsoft Entra token for ${entraAudience} in the Authorization header.'
    path: 'decision/v1'
    protocols: [
      'https'
    ]
    subscriptionRequired: true
    subscriptionKeyParameterNames: {
      header: 'api-key'
      query: 'api-key'
    }
  }
}

resource systemOneOperation 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = {
  parent: decisionApi
  name: 'systemone'
  properties: {
    displayName: 'Make decisions'
    method: 'POST'
    urlTemplate: '/systemone'
    description: 'Ask typed questions (noul, choice, score) about a text or JSON state; set model to one of: ${join(decisionModelNames, ', ')}.'
    request: {
      representations: [
        {
          contentType: 'application/json'
          examples: {
            default: {
              value: {
                model: empty(decisionModelNames) ? 'decision-1' : decisionModelNames[0]
                state: 'The API returns 500 on every call.'
                questions: {
                  team: {
                    type: 'choice'
                    instructions: 'Which team should handle this ticket?'
                    criteria: {
                      billing: 'Charges, invoices, and refunds'
                      engineering: 'Bugs, errors, and outages'
                      support: 'How-to and account questions'
                    }
                  }
                }
              }
            }
          }
        }
      ]
    }
  }
}

resource decisionApiPolicy 'Microsoft.ApiManagement/service/apis/policies@2024-05-01' = {
  parent: decisionApi
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: '<policies><inbound><base />${validateEntraToken}<rate-limit-by-key calls="${decisionCallsPerMinute}" renewal-period="60" counter-key="@(&quot;decision-&quot; + context.Subscription.Id)" /><authentication-managed-identity resource="https://cognitiveservices.azure.com" /><set-backend-service backend-id="${decisionBackend.name}" /></inbound><backend><base /></backend><outbound><base /></outbound><on-error><base /></on-error></policies>'
  }
}

// Chat playground: a small web app served by the gateway itself (same origin as the APIs).
var playgroundHtml = replace(replace(replace(loadTextContent('playground.html'), '__MODELS__', string(openAiModelNames)), '__PORTAL_URL__', apim.properties.developerPortalUrl), '__AUDIENCE__', entraAudience)

resource playgroundApi 'Microsoft.ApiManagement/service/apis@2024-05-01' = {
  parent: apim
  name: 'playground'
  properties: {
    displayName: 'Chat playground'
    description: 'Browser chat app for the OpenAI models. Open ${apim.properties.gatewayUrl}/playground and paste your subscription key and an Entra token.'
    path: 'playground'
    protocols: [
      'https'
    ]
    subscriptionRequired: false
  }
}

resource playgroundOperation 'Microsoft.ApiManagement/service/apis/operations@2024-05-01' = {
  parent: playgroundApi
  name: 'page'
  properties: {
    displayName: 'Open the chat playground'
    method: 'GET'
    urlTemplate: '/'
  }
}

resource playgroundPolicy 'Microsoft.ApiManagement/service/apis/operations/policies@2024-05-01' = {
  parent: playgroundOperation
  name: 'policy'
  properties: {
    format: 'rawxml'
    value: '<policies><inbound><base /><return-response><set-status code="200" reason="OK" /><set-header name="Content-Type" exists-action="override"><value>text/html; charset=utf-8</value></set-header><set-header name="Cache-Control" exists-action="override"><value>no-store</value></set-header><set-body><![CDATA[${playgroundHtml}]]></set-body></return-response></inbound><backend><base /></backend><outbound><base /></outbound><on-error><base /></on-error></policies>'
  }
}

// Product that developers subscribe to in the developer portal.
resource product 'Microsoft.ApiManagement/service/products@2024-05-01' = {
  parent: apim
  name: 'sovereign-ai-models'
  properties: {
    displayName: 'Sovereign AI models'
    description: 'Provider-hosted models in Microsoft Foundry: OpenAI-compatible models and Microsoft-Decision-1. For OpenAI models, each subscription may use ${monthlyTokensPerSubscription} tokens a month, within a shared monthly quota of ${monthlyTokenQuota} tokens across all callers. Decision API calls are rate-limited to ${decisionCallsPerMinute} calls per subscription per minute and are not counted against or blocked by the monthly token quota. Calls need a Microsoft Entra token for ${entraAudience} as well as the subscription key.'
    subscriptionRequired: true
    approvalRequired: false
    state: 'published'
  }
}

resource productOpenAi 'Microsoft.ApiManagement/service/products/apis@2024-05-01' = {
  parent: product
  name: openAiApi.name
}

resource productDecision 'Microsoft.ApiManagement/service/products/apis@2024-05-01' = {
  parent: product
  name: decisionApi.name
}

resource productDevelopers 'Microsoft.ApiManagement/service/products/groups@2024-05-01' = {
  parent: product
  name: 'developers'
}

resource productGuests 'Microsoft.ApiManagement/service/products/groups@2024-05-01' = {
  parent: product
  name: 'guests'
}

// ---------------------------------------------------------------------------
// Cost Management budget: alerts on actual spend for this resource group.
// ---------------------------------------------------------------------------
var budgetContactEmails = empty(budgetAlertEmail) ? [] : [budgetAlertEmail]

resource budget 'Microsoft.Consumption/budgets@2023-11-01' = {
  name: 'budget-${base}'
  properties: {
    category: 'Cost'
    amount: effectiveBudget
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
// Landing pages: the developer portal and a "Start here" dashboard.
// ---------------------------------------------------------------------------
var developerPortalUrl = apim.properties.developerPortalUrl
var gatewayUrl = apim.properties.gatewayUrl
var portalBase = 'https://portal.azure.com/#@${tenant().tenantId}'
var dashboardName = 'start-${base}'
var dashboardUrl = '${portalBase}/dashboard/arm${resourceGroup().id}/providers/Microsoft.Portal/dashboards/${dashboardName}'
var firstModel = empty(openAiModelNames) ? 'gpt-6.1-sol' : openAiModelNames[0]
var startHereMarkdown = join([
  '## Your models are ready'
  ''
  '**Start in the [developer portal](${developerPortalUrl}).** Sign in or sign up, subscribe to **Sovereign AI models**, copy your key and try the APIs in the test console.'
  ''
  '**Gateway:** ${gatewayUrl}'
  ''
  '**OpenAI models:** ${join(openAiModelNames, ', ')} at `${gatewayUrl}/openai/v1`'
  ''
  '**Decision models:** ${empty(decisionModelNames) ? 'none' : join(decisionModelNames, ', ')} at `${gatewayUrl}/decision/v1/systemone`'
  ''
  '**Limits:** OpenAI API: ${monthlyTokensPerSubscription} tokens per subscription per month, within a shared monthly quota of ${monthlyTokenQuota} tokens across all callers. Decision API: ${decisionCallsPerMinute} calls per subscription per minute (excluded from the monthly token quota). Cost Management budget: ${effectiveBudget} in your billing currency.'
  ''
  '**Sign-in:** every call needs a subscription key (`api-key` header) and a Microsoft Entra token for `${entraAudience}` (`Authorization: Bearer` header).'
  ''
  '### Next steps'
  '1. [Open the developer portal](${developerPortalUrl}) to get a key.'
  '2. Copy a ready-to-run call from the deployment output **tryIt**.'
  '3. Try a call:'
  '```'
  'TOKEN=$(az account get-access-token --resource ${entraAudience} --query accessToken -o tsv)'
  'curl -s ${gatewayUrl}/openai/v1/chat/completions -H "api-key: <your key>" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d \'{"model":"${firstModel}","messages":[{"role":"user","content":"Hello"}]}\''
  '```'
  '4. Review traces and token metrics in [Application Insights](${portalBase}/resource${insights.id}/logs).'
  '5. Track spend in [Cost analysis](${portalBase}/resource${resourceGroup().id}/costanalysis).'
], '\n')

resource startDashboard 'Microsoft.Portal/dashboards@2020-09-01-preview' = {
  name: dashboardName
  location: location
  tags: union(tags, {
    'hidden-title': 'Start here: ${apimName}'
  })
  properties: {
    lenses: [
      {
        order: 0
        parts: [
          {
            position: { x: 0, y: 0, colSpan: 8, rowSpan: 9 }
            metadata: {
              inputs: []
              type: 'Extension/HubsExtension/PartType/MarkdownPart'
              settings: {
                content: {
                  settings: {
                    content: startHereMarkdown
                    title: 'Start here'
                    subtitle: apimName
                  }
                }
              }
            }
          }
          {
            position: { x: 8, y: 0, colSpan: 6, rowSpan: 4 }
            metadata: {
              inputs: [
                {
                  name: 'options'
                  isOptional: true
                  value: {
                    chart: {
                      metrics: [
                        {
                          resourceMetadata: { id: apim.id }
                          name: 'Requests'
                          aggregationType: 1
                          namespace: 'microsoft.apimanagement/service'
                          metricVisualization: { displayName: 'Gateway requests' }
                        }
                      ]
                      title: 'Gateway requests'
                      titleKind: 1
                      visualization: { chartType: 2 }
                      timespan: { relative: { duration: 86400000 }, showUTCTime: false, grain: 1 }
                    }
                  }
                }
                {
                  name: 'sharedTimeRange'
                  isOptional: true
                }
              ]
              #disable-next-line BCP036
              type: 'Extension/HubsExtension/PartType/MonitorChartPart'
              settings: {}
            }
          }
        ]
      }
    ]
    metadata: {
      model: {
        timeRange: {
          value: { relative: { duration: 24, timeUnit: 1 } }
          type: 'MsPortalFx.Composition.Configuration.ValueTypes.TimeRange'
        }
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Outputs.
// ---------------------------------------------------------------------------
@description('Start here: the developer portal, where consumers get a key and try the APIs.')
output developerPortalUrl string = developerPortalUrl
@description('Portal dashboard with next steps and live gateway charts.')
output startHere string = dashboardUrl
output gatewayUrl string = gatewayUrl
output openAiBaseUrl string = '${gatewayUrl}/openai/v1'
output decisionUrl string = '${gatewayUrl}/decision/v1/systemone'
@description('Browser chat playground served by the gateway.')
output playgroundUrl string = '${gatewayUrl}/playground'
output openAiModels array = openAiModelNames
output decisionModels array = decisionModelNames
output monthlyBudgetUsd int = effectiveBudget
output monthlyTokenQuota int = monthlyTokenQuota
output monthlyTokensPerSubscription int = monthlyTokensPerSubscription
output deploymentType string = deploymentType
@description('Audience for the Microsoft Entra token that every call must carry.')
output tokenAudience string = entraAudience
output tryIt string = 'TOKEN=$(az account get-access-token --resource ${entraAudience} --query accessToken -o tsv); curl -s ${gatewayUrl}/openai/v1/chat/completions -H "api-key: <your key>" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" -d \'{"model":"${firstModel}","messages":[{"role":"user","content":"Hello"}]}\''
output apimName string = apim.name
output appInsightsName string = insights.name
