# Frontier models on public cloud (Azure API Management)

This template deploys provider-hosted models in Microsoft Foundry behind Azure API Management Standard v2. Teams sign up in the API Management developer portal, subscribe to the **Sovereign AI models** product and get a key. Every call needs that key and a Microsoft Entra token.

Use the [Azure AI Gateway template](../azure/README.md) unless you need what only API Management provides; see [When to use this template](#when-to-use-this-template).

## What it deploys

| Resource | Purpose |
|---|---|
| API Management Standard v2 (1 unit) | OpenAI-compatible API, decision API, developer portal, product, token quotas and token metrics |
| Azure AI Services account (Foundry) | Hosts model deployments (Global or Data Zone) with local keys disabled; only API Management can call it |
| Application Insights and Log Analytics | Gateway requests, errors, token metrics, and Foundry and API Management diagnostic logs (or an existing workspace via `logAnalyticsWorkspaceId`; retention set by `logRetentionDays`, default 30 days) |
| Chat playground | A browser chat page served by the gateway at `/playground` |
| Portal dashboard "Start here" | Next steps, the developer portal link and a live request chart |
| Cost Management budget | Monthly budget with alerts at 80% actual spend and 100% forecast spend |

## How access works

- **Inbound:** callers send a subscription key in the `api-key` header and a Microsoft Entra token from this tenant for `entraAudience` in the `Authorization: Bearer` header. API Management rejects calls without both (`validate-azure-ad-token`). The default audience, `https://cognitiveservices.azure.com`, works with `az account get-access-token`. For production, set `entraAudience` to an app registration for this API: see [Microsoft Entra ID app registration](#microsoft-entra-id-app-registration).
- **Outbound:** API Management authenticates to Foundry with its managed identity, which holds the Cognitive Services User role. No user gets a role on the Foundry account, so the gateway is the only way in.

```bash
TOKEN=$(az account get-access-token --resource https://cognitiveservices.azure.com --query accessToken -o tsv)
curl -s "<gatewayUrl>/openai/v1/chat/completions" \
  -H "api-key: <your key>" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"model":"gpt-6.1-sol","messages":[{"role":"user","content":"Hello"}]}'
```

## Microsoft Entra ID app registration

API Management accepts a caller only if, as well as a subscription key, they send an Entra token from this tenant that carries the audience `entraAudience`.

The default audience, `https://cognitiveservices.azure.com`, works without setup: any user, service principal or managed identity in the tenant can get a token for it. Use it only for tests. For production, use an app registration that represents this API. You can reuse an existing one, such as the app behind an approved LiteLLM sign-in.

### What the app registration needs

| Setting | Value | Why |
|---|---|---|
| Supported account types | This organization only | Tokens must come from your tenant |
| Application ID URI (Expose an API) | `api://<client-id>` | Becomes `entraAudience` |
| Scope (Expose an API → Add a scope) | `user_impersonation`, who can consent: admins and users | Lets clients request delegated tokens for the API. An app with no scope fails with `AADSTS65001` for every command-line client |
| Authorized client applications | Microsoft Azure CLI, `04b07795-8ddb-461a-bbee-02f9e1bf7b46`, for that scope | `az account get-access-token --resource api://<client-id>`, which Claude Code's `apiKeyHelper` and Codex's auth command run, works without a consent prompt |
| Enterprise application → Properties → Assignment required | Yes (recommended) | Only assigned users and groups can get a token, so access is granted by assignment |
| App roles (optional) | For example `llm.user` for users; a role allowing *Applications* for workloads | Grant service principals and managed identities access, and filter callers by role later |

Then deploy with `entraAudience=api://<client-id>`. The Azure CLI requests v1 tokens, whose audience is the Application ID URI. If your clients request v2 tokens (`requestedAccessTokenVersion: 2`), the audience is the client ID itself, so use that instead.

### Permissions needed to set this up

| Task | Entra role (or ownership) |
|---|---|
| Create the app registration | Application Developer, or any user if the tenant allows users to register applications |
| Expose an API, add the scope and pre-authorize the Azure CLI | Owner of the app registration, or Application Administrator / Cloud Application Administrator |
| Require assignment; assign users and groups | Owner of the enterprise application, or Cloud Application Administrator. Assigning groups needs Microsoft Entra ID P1 or P2 |
| Grant tenant-wide admin consent (only if you don't pre-authorize clients) | Cloud Application Administrator, Application Administrator, or Privileged Role Administrator |
| Deploy the template | Owner, or Contributor plus User Access Administrator, on the resource group (the template creates role assignments). The app registration itself needs no Azure role |

Changes to an app that another service uses, such as adding a scope or pre-authorized client, are additive. They don't affect that service's existing sign-in.

### Check it

```bash
az account get-access-token --resource api://<client-id> --query accessToken -o tsv   # AADSTS65001 = scope or pre-authorization missing
```

## Limits

| Limit | Default | Policy |
|---|---|---|
| Tokens per subscription per month (OpenAI API) | `monthlyTokensPerSubscription` = 1,000,000 | `llm-token-limit`, keyed by subscription |
| Tokens per month across all callers (OpenAI API) | `monthlySharedTokenQuota` = 10,000,000 | `llm-token-limit`, one shared key |
| Decision API calls per subscription per minute | `decisionCallsPerMinute` = 60 | `rate-limit-by-key` |

A caller over an OpenAI token quota gets `403` until the next month. Responses carry `x-quota-remaining-tokens` and `x-budget-remaining-tokens`. Decision API calls only use the per-minute rate limit—they do not consume or stop at the shared monthly token quota.

The Cost Management budget alerts on actual (80%) and forecast (100%) spend across all resources and is decoupled from the gateway token quota. By default `monthlyBudget` is `0`, which derives the alert budget from API Management Standard v2 (~$700/month) plus expected model spend (`monthlySharedTokenQuota` × `pricePerMillionTokensCents`, default `1000` cents = `$10.00/M`, supporting fractional dollar prices such as `20` for `$0.20/M`) plus 10%, rounded up to the next `$100` (`$900` by default). Set `monthlyBudget` to override it.

## Observability

- **Correlation ID:** The global API Management policy preserves a caller's `x-request-id` (up to 128 characters) or assigns `context.RequestId`, forwards it as `x-request-id` and `x-ms-client-request-id` to Foundry, echoes `x-request-id` on the response, and records it in Application Insights traces with W3C correlation (`httpCorrelationProtocol: W3C`). Request and response bodies are not logged.
- **Diagnostics and bypass reconciliation:** Diagnostic settings (`allLogs` and `AllMetrics`) are enabled on both the Foundry account and API Management so Foundry request counts can be reconciled against API Management gateway counts.
- **Log retention and central workspace:** Set `logRetentionDays` (30–730, default 30) to control retention on the Log Analytics workspace created by this template, or pass `logAnalyticsWorkspaceId` to send Application Insights traces and resource diagnostic logs to an existing central Log Analytics workspace or SIEM destination.

## Before you deploy

- You need **Owner**, or **Contributor** plus **User Access Administrator**, on the resource group.
- Select **East US 2** or **Sweden Central**. Set `deploymentType` to `DataZoneStandard` to keep processing in the region's data zone (United States or European Union); the default `GlobalStandard` can process requests in any Azure region.
- `publisherEmail` is required.
- Check that nobody holds a Foundry data-plane role (Foundry User, Cognitive Services User, Cognitive Services OpenAI User, Azure AI User) at the **subscription or management group** scope. Inherited roles reach this Foundry account too and let callers bypass the gateway; the template can't remove them.
  `az role assignment list --scope /subscriptions/<id> --query "[?contains(roleDefinitionName,'Foundry') || contains(roleDefinitionName,'Cognitive Services')]"`

```bash
az group create -n rg-sovai-apim -l eastus2
az deployment group create -g rg-sovai-apim -f main.bicep -p publisherEmail=you@example.com
```

### Publish the developer portal

Enabling the managed developer portal in the template does not publish it automatically. Before directing teams to sign up and get keys, an administrator must open the API Management instance in the Azure portal, select **Developer portal → Portal overview**, and click **Publish** (opening the portal administrative interface first if it has not yet been initialized).

## Cost

API Management Standard v2 costs $0.9589 an hour for one unit, about $700 a month (East US 2 retail), and includes 50 million requests a month; above that it is $2.50 per million. Model usage in Foundry is billed separately.

## When to use this template

Azure AI Gateway is generally available and covers model access with Entra ID, aliases with failover, token and cost limits per caller, content safety and OpenTelemetry export. It costs $500 a month per gateway, including 10 million requests. Choose API Management instead when you need:

- a developer portal where teams subscribe, get keys and try APIs;
- products, approval workflows and per-subscription quotas;
- custom XML policies, such as claims-based routing or semantic caching;
- non-AI APIs behind the same gateway;
- API Management networking or multi-region deployment.
