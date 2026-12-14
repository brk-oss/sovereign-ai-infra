# Frontier models on public cloud (Azure)

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fbrk-oss%2Fsovereign-ai-infra%2Fmain%2Fprovider-models-public-cloud%2Fazure%2Fazuredeploy.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2Fbrk-oss%2Fsovereign-ai-infra%2Fmain%2Fprovider-models-public-cloud%2Fazure%2FcreateUiDefinition.json)

This template deploys provider-hosted frontier models in Microsoft Foundry behind one Azure AI Gateway endpoint. Applications call all models through the gateway. The gateway controls access and records traces for each call.

Select **Deploy to Azure** to open the Azure portal form. In the form, choose the models to deploy, set the capacity, and configure access options.

## What it deploys

| Resource | Purpose |
|---|---|
| AI Gateway (Standard, preview) | Provides one endpoint for all models, Microsoft Entra ID access control, and aliases with failover |
| Connector gateway with the same name | Connects the gateway to the [AI Gateway portal](https://ai.gateway.azure.com/ai-gateways) |
| Azure AI Services account (Foundry) | Hosts model deployments with local keys disabled |
| Application Insights | Records gateway traces |
| Log Analytics workspace | Stores trace data |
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

## Traces

Each call creates a trace in Application Insights that links the inbound request, the outbound Foundry call, and the managed identity token request by operation ID.

Payload capture is on by default so the gateway can record token usage (`gen_ai.usage.input_tokens`, `gen_ai.usage.output_tokens`) and the serving model (`gen_ai.response.model`). When payload capture is on, Application Insights stores prompt and completion text. Set `payloadCapture` to `false` if your data policy does not allow this; traces then keep timing, status, and sizes, but report zero tokens.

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
- Select **East US 2** or **Sweden Central**, where AI Gateway is in preview.
- Check your Global Standard quota for each model in the target region. Lower the capacity or deselect models if quota is insufficient.

## Deploy with the Azure CLI

```bash
az group create -n rg-sovai-provider-cloud -l eastus2
az deployment group create -g rg-sovai-provider-cloud -f main.bicep
```

Optional parameters: `selectedModels` (for example, `["gpt-6.1-sol","decision-1"]`), `capacityOverride`, `principalId`, `payloadCapture`, or a custom `models` list.

Compile `azuredeploy.json` from `main.bicep`:

```bash
az bicep build -f main.bicep --outfile azuredeploy.json
```

## Add Claude models

Add entries with `format: Anthropic` to `models`, for example `{ "name": "claude-sonnet-5-5", "format": "Anthropic", "version": "2", "capacity": 20 }`. Set `organizationName` (and `industry` and `countryCode` if the defaults do not apply). Foundry sends these three values to Anthropic.

Your subscription must be enabled for the Anthropic offer in Azure Marketplace. If deployment fails with `MarketplaceSubscriptionCannotBeCompleted`, ask Microsoft to allowlist the subscription. Call Claude models with the Anthropic Messages protocol at `<aiGatewayEndpoint>default/models/anthropic/v1/messages`.

## Preview status

AI Gateway is in public preview. Preview services have no SLA, and their APIs and pricing can change. Review the preview terms before production use.
