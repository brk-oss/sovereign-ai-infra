# Frontier models on public cloud (Azure API Management)

This template deploys provider-hosted models in Microsoft Foundry behind Azure API Management Standard v2. Teams sign up in the API Management developer portal, subscribe to the **Sovereign AI models** product and get a key. Every call needs that key and a Microsoft Entra token.

Use the [Azure AI Gateway template](../azure/README.md) unless you need what only API Management provides; see [When to use this template](#when-to-use-this-template).

## What it deploys

| Resource | Purpose |
|---|---|
| API Management Standard v2 (1 unit) | OpenAI-compatible API, decision API, developer portal, product, token quotas and token metrics |
| Azure AI Services account (Foundry) | Hosts model deployments (Global or Data Zone) with local keys disabled; only API Management can call it |
| Application Insights and Log Analytics | Gateway requests, errors and token metrics |
| Chat playground | A browser chat page served by the gateway at `/playground` |
| Portal dashboard "Start here" | Next steps, the developer portal link and a live request chart |
| Cost Management budget | Monthly budget with alerts at 80% actual spend and 100% forecast spend |

## How access works

- **Inbound:** callers send a subscription key in the `api-key` header and a Microsoft Entra token from this tenant for `entraAudience` in the `Authorization: Bearer` header. API Management rejects calls without both (`validate-azure-ad-token`). The default audience, `https://cognitiveservices.azure.com`, works with `az account get-access-token`. For production, register an app for this API and set `entraAudience` to its Application ID URI.
- **Outbound:** API Management authenticates to Foundry with its managed identity, which holds the Cognitive Services User role. No user gets a role on the Foundry account, so the gateway is the only way in.

```bash
TOKEN=$(az account get-access-token --resource https://cognitiveservices.azure.com --query accessToken -o tsv)
curl -s "<gatewayUrl>/openai/v1/chat/completions" \
  -H "api-key: <your key>" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"model":"gpt-6.1-sol","messages":[{"role":"user","content":"Hello"}]}'
```

## Limits

| Limit | Default | Policy |
|---|---|---|
| Tokens per subscription per month (OpenAI API) | `monthlyTokensPerSubscription` = 1,000,000 | `llm-token-limit`, keyed by subscription |
| Tokens per month across all callers | `monthlyBudget` / `pricePerMillionTokens` (10,000,000) | `llm-token-limit`, one shared key |
| Decision API calls per subscription per minute | `decisionCallsPerMinute` = 60 | `rate-limit-by-key` |

A caller over a token quota gets `403` until the next month. Responses carry `x-quota-remaining-tokens` and `x-budget-remaining-tokens`. The Cost Management budget only alerts.

## Before you deploy

- You need **Owner**, or **Contributor** plus **User Access Administrator**, on the resource group.
- Select **East US 2** or **Sweden Central**. Set `deploymentType` to `DataZoneStandard` to keep processing in the region's data zone (United States or European Union); the default `GlobalStandard` can process requests in any Azure region.
- `publisherEmail` is required.

```bash
az group create -n rg-sovai-apim -l eastus2
az deployment group create -g rg-sovai-apim -f main.bicep -p publisherEmail=you@example.com
```

## Cost

API Management Standard v2 costs $0.9589 an hour for one unit, about $700 a month (East US 2 retail), and includes 50 million requests a month; above that it is $2.50 per million. Model usage in Foundry is billed separately.

## When to use this template

Azure AI Gateway is generally available and covers model access with Entra ID, aliases with failover, token and cost limits per caller, content safety and OpenTelemetry export. It costs $500 a month per gateway, including 10 million requests. Choose API Management instead when you need:

- a developer portal where teams subscribe, get keys and try APIs;
- products, approval workflows and per-subscription quotas;
- custom XML policies, such as claims-based routing or semantic caching;
- non-AI APIs behind the same gateway;
- API Management networking or multi-region deployment.
