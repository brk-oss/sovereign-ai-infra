# Frontier models on public cloud (Azure)

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fbrk-oss%2Fsovereign-ai-infra%2Fmain%2Fprovider-models-public-cloud%2Fazure%2Fazuredeploy.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2Fbrk-oss%2Fsovereign-ai-infra%2Fmain%2Fprovider-models-public-cloud%2Fazure%2FcreateUiDefinition.json)

This template deploys provider-hosted frontier models in Microsoft Foundry behind one Azure AI Gateway endpoint. Applications call all models through the gateway. The gateway controls access and records traces for each call.

Select **Deploy to Azure** to open the Azure portal form. In the form, choose the models to deploy, set the capacity, and configure access options.

## What it deploys

| Resource | Purpose |
|---|---|
| AI Gateway (Standard) | Provides one endpoint for all models, Microsoft Entra ID access control, aliases with failover, and a daily token limit per caller |
| Connector gateway with the same name | Connects the gateway to the [AI Gateway portal](https://ai.gateway.azure.com/ai-gateways) |
| Azure AI Services account (Foundry) | Hosts model deployments (Global or Data Zone) with local keys disabled; only the gateway can call it |
| Application Insights | Records gateway traces |
| Log Analytics workspace | Stores gateway traces and Foundry diagnostic logs (or uses an existing workspace via `logAnalyticsWorkspaceId`; retention set by `logRetentionDays`, default 30 days) |
| Workbook "Start here" | Shows live models, token usage, failures, and resource links in the Azure portal |
| Cost Management budget | Sets a monthly budget with alerts at 80% actual spend and 100% forecast spend |

Default models:

| Provider | Deployments | Route |
|---|---|---|
| OpenAI | `gpt-6.1-sol`, `gpt-6-sol`, `gpt-6-luna`, `gpt-6-astra` | AI Gateway |
| Microsoft | `Microsoft-Decision-1` (preview), deployed as `decision-1` | AI Gateway (`/systemone` passthrough) |

Each gateway model gets an alias with its own name. The `gpt-latest` alias fails over from `gpt-6.1-sol` to `gpt-6-sol`. Decision models use their own protocol, so the gateway passes `/providers/microsoft/v1/systemone` directly to Foundry.

## Use the deployment

Open the **Start here** workbook (the `startHere` output) in the Azure portal. You can find it in the resource group's resource list and under **Workbooks**. It shows live models from the gateway, charts tokens, calls, and failures from Application Insights, and links to access control, traces, cost analysis, Foundry, and the AI Gateway portal.

Check the deployment **Outputs** in the Azure portal for connection values:

| Output | Use |
|---|---|
| `chatCompletionsUrl`, `responsesUrl` | OpenAI Chat Completions and Responses endpoints on the gateway |
| `gatewayModelNames` | Allowed values for the request `model` field |
| `tokenAudience` | Audience for the Microsoft Entra ID access token |
| `tryIt` | Ready-to-run `curl` command with an Entra token |
| `getApiKeyCommand`, `tryItWithKey` | Commands to read the built-in test key and call the gateway with it |
| `decisionUrl`, `decisionModelNames` | Decision model endpoint and model names on the gateway |
| `startHere` | URL of the Start here workbook in the Azure portal |
| `aiGatewayPortalUrl`, `azurePortalUrl` | URLs to manage the gateway |
| `grantAccessCommand` | Command to grant access to another user, group, or app |
| `setCostLimitCommand` | Command that caps each caller's estimated model spend per month (see [Limits](#limits)) |

Call a model with Microsoft Entra ID (recommended):

```bash
TOKEN=$(az account get-access-token --resource https://azure-api.net/aigateway --query accessToken -o tsv)
curl -s "<chatCompletionsUrl>" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"model":"gpt-latest","messages":[{"role":"user","content":"Hello"}]}'
```

Call a decision model:

```bash
curl -s "<decisionUrl>" \
  -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"model":"decision-1","state":"The API returns 500 on every call.",
       "questions":{"team":{"type":"choice","instructions":"Which team should handle this ticket?",
       "criteria":{"billing":"Charges and refunds","engineering":"Bugs and outages","support":"How-to questions"}}}}'
```

The account that ran the deployment gets access automatically. To grant access to others, run `grantAccessCommand` or set the `principalId` parameter.

### Test with an API key

Each AI Gateway includes a built-in `master` key with access to all models. Use this key only for quick tests. Use Microsoft Entra ID for production callers. Run `getApiKeyCommand`, or open **Access > Keys** in the [AI Gateway portal](https://ai.gateway.azure.com/ai-gateways), to read the key. Send the key in the `Api-Key` header.

### Manage the gateway

Open <https://ai.gateway.azure.com/ai-gateways> to view the gateways you can access. Select your gateway once; the portal remembers your selection. Use `azurePortalUrl` to open the gateway resource directly in the Azure portal.

## How access works

- **Inbound:** Callers authenticate with a Microsoft Entra ID token for `https://azure-api.net/aigateway`. They must hold an AI Gateway role (`AI Gateway User`, `AI Gateway Models User`, or `AI Gateway Tools User`).
- **Outbound:** The gateway authenticates to Foundry with its system-assigned managed identity, which holds the Foundry User role. No provider keys are stored.
- **No direct access:** No user gets a role on the Foundry account, and its local keys are disabled. The gateway is the only way to call the models, so every call is authenticated, limited and traced.

## Limits

Each model alias has a token limit: every caller may use `tokensPerCallerPerDay` tokens (prompt plus completion, default 1,000,000) per day through each alias. Callers are counted by identity. A caller over the limit gets `429` until the limit resets. Set `tokensPerCallerPerDay` to `0` to turn it off.

The Cost Management budget only alerts. By default `monthlyBudget` is `0`, which derives the alert budget from the $500/month AI Gateway plus `monthlyModelSpend` (default `$100`) plus 10%, rounded up to the next `$100` (`$700` by default). Set `monthlyBudget` to override it.

To stop spend, run `setCostLimitCommand`: it adds a workspace cost limit that stops new requests once a caller's estimated model spend reaches `perCallerMonthlyCostLimit` US dollars in a month (default `$100`). Edit the amount in the command to change it. The command replaces any existing workspace policies.

## Traces and diagnostics

Each call creates a trace in Application Insights that links the inbound request, the outbound Foundry call, and the managed identity token request by operation ID.

Payload capture is **off by default** (`payloadCapture = false`), so prompt and completion text is not stored in Application Insights (where any resource-group Reader could otherwise query it). With payload capture off, traces still record timing, status, and sizes, and **token counts come from Foundry metrics** (and `AzureMetrics` in Log Analytics). Set `payloadCapture` to `true` only if your data policy allows storing prompt and completion text and you want `gen_ai.usage.input_tokens`, `gen_ai.usage.output_tokens`, and `gen_ai.response.model` on Application Insights trace spans.

Foundry diagnostic settings (`allLogs` and `AllMetrics`) send request logs and metrics to Log Analytics so you can reconcile Foundry request counts against AI Gateway request counts and detect gateway bypass.

Set `logRetentionDays` (30–730, default 30) to control retention on the workspace created by this template, or pass `logAnalyticsWorkspaceId` to send Application Insights traces and Foundry diagnostics to an existing central Log Analytics workspace or SIEM destination.

```kusto
requests
| where name has "/default/models/"
| project timestamp, name, resultCode, duration,
          model = tostring(customDimensions["gen_ai.response.model"]),
          inputTokens = toint(customMeasurements["gen_ai.usage.input_tokens"]),
          outputTokens = toint(customMeasurements["gen_ai.usage.output_tokens"])
| order by timestamp desc
```

## Redeploy

Redeploy into the same resource group to update the stack. Azure cannot change a budget's start date, so pass the original start date (for example, `budgetStartDate=2026-11-01`) when you redeploy in a later month.

## Before you deploy

- Ensure you have the **Owner** role, or **Contributor** plus **User Access Administrator**, on the target resource group. The template creates role assignments.
- Select **East US 2** or **Sweden Central**.
- Choose where requests are processed with `deploymentType`. `GlobalStandard` (the default) can process requests in any Azure region. `DataZoneStandard` keeps processing in the data zone of the region: the United States for East US 2 and the European Union for Sweden Central. Every default model supports both; Claude supports Data Zone in East US 2 only.
- Check that nobody holds a Foundry data-plane role (Foundry User, Cognitive Services User, Cognitive Services OpenAI User, Azure AI User) at the **subscription or management group** scope. Inherited roles reach this Foundry account too and let callers bypass the gateway; the template can't remove them.
  `az role assignment list --scope /subscriptions/<id> --query "[?contains(roleDefinitionName,'Foundry') || contains(roleDefinitionName,'Cognitive Services')]"`
- Check your quota for each model and deployment type in the target region. Lower the capacity or deselect models if quota is insufficient.

## Deploy with the Azure CLI

```bash
az group create -n rg-sovai-provider-cloud -l eastus2
az deployment group create -g rg-sovai-provider-cloud -f main.bicep
```

Optional parameters: `selectedModels` (for example, `["gpt-6.1-sol","decision-1"]`), `deploymentType` (`GlobalStandard` or `DataZoneStandard`), `capacityOverride`, `tokensPerCallerPerDay`, `monthlyBudget`, `monthlyModelSpend`, `perCallerMonthlyCostLimit`, `principalId`, `payloadCapture`, `logRetentionDays`, `logAnalyticsWorkspaceId`, or a custom `models` list.

Compile `azuredeploy.json` from `main.bicep`:

```bash
az bicep build -f main.bicep --outfile azuredeploy.json
```

## Add Claude models

Add entries with `format: Anthropic` to `models`, for example `{ "name": "claude-sonnet-5-5", "format": "Anthropic", "version": "2", "capacity": 20 }`. Set `organizationName` (and `industry` and `countryCode` if the defaults do not apply). Foundry sends these three values to Anthropic.

Your subscription must be enabled for the Anthropic offer in Azure Marketplace. If deployment fails with `MarketplaceSubscriptionCannotBeCompleted`, ask Microsoft to allowlist the subscription. Call Claude models with the Anthropic Messages protocol at `<aiGatewayEndpoint>default/models/anthropic/v1/messages`.

## Pricing

Azure AI Gateway became generally available on 17 November 2026. It is free for up to 10,000 requests a month per subscription. Above that it costs $500 a month per gateway, which includes 10 million requests, plus $20 per additional million. Paid billing starts on 1 January 2027. See the [announcement](https://techcommunity.microsoft.com/blog/integrationsonazureblog/azure-ai-gateway-is-now-generally-available-ship-faster-stay-in-control/4572644). Model usage in Foundry is billed separately.

The template creates the gateway, model registrations and telemetry with the `2025-09-01-preview` API, and the aliases with the GA `2026-11-01` API, which adds inline policies such as the token limit.
