# Frontier models on public cloud (Azure API Management + LiteLLM)

This template deploys a self-operated LLM gateway: Azure API Management in front of the open source [LiteLLM](https://github.com/BerriAI/litellm) proxy, with models in Microsoft Foundry. It uses only LiteLLM's MIT edition; no LiteLLM enterprise license is needed.

```
clients ──Entra token──▶ API Management ──per-user key──▶ LiteLLM (+ Headroom) ──managed identity──▶ Foundry
                         (public endpoint)   private VNet   PostgreSQL · Redis · OTel collector      (private endpoint)
```

- **API Management** checks each caller's Microsoft Entra token, gives LiteLLM a virtual key derived from the caller's Entra object ID, and passes only model routes. LiteLLM's admin API and UI are not reachable through it.
- **LiteLLM** owns per-user and per-team budgets, spend tracking and routing. API Management creates each caller's key on their first call: `user_id` is the Entra object ID and the key belongs to team `teamId`.
- **Headroom** runs as a sidecar in every LiteLLM replica and compresses prompts (tool outputs, logs, JSON) before they reach the model. LiteLLM calls it on `localhost`; it is not reachable from the network.
- **Foundry** has local keys disabled and no public network access. Only LiteLLM's managed identity can call it.

## What it deploys

| Resource | Purpose |
|---|---|
| API Management Standard v2 (1 unit), with VNet integration | Public endpoint; Entra token check; per-user LiteLLM key; route allow list; monthly token quota per caller; token metrics |
| Container Apps environment (internal, Consumption) | Hosts LiteLLM and the OpenTelemetry Collector on the private network |
| LiteLLM v1.113.5 (pinned digest), 2–10 replicas | Gateway: keys, budgets, spend logs, routing. Each replica: LiteLLM 1 vCPU / 2 GiB + Headroom 0.28.0 sidecar 1 vCPU / 2 GiB. Scales on 50 concurrent requests per replica |
| OpenTelemetry Collector (contrib 0.167.0) | OTel sink: receives LiteLLM traces and exports them to Application Insights. Add Langfuse, Datadog or Grafana exporters in `otel-collector.yaml` |
| PostgreSQL Flexible Server 16 (D2ds_v5, VNet-integrated) | LiteLLM keys, users, teams, budgets and spend logs; automated backups, 7 days |
| Azure Managed Redis (Balanced B0, high availability, private endpoint) | Shared state across LiteLLM replicas: rate limits, budgets, routing |
| Azure AI Services account (Foundry), private endpoint | Model deployments (Global or Data Zone) |
| Key Vault (RBAC) | LiteLLM master and salt keys, database URL, Redis key, key-derivation secret. Container Apps and API Management read them with managed identities, not LiteLLM's licensed secret manager |
| Log Analytics and Application Insights | Container logs, API Management requests and token metrics, LiteLLM traces, Foundry request logs |
| Cost Management budget | Monthly alerts at 80% actual and 100% forecast spend |

## Call a model

Callers authenticate with a Microsoft Entra token for `entraAudience` (default `https://cognitiveservices.azure.com`), in the `Authorization: Bearer` or `x-api-key` header.

```bash
TOKEN=$(az account get-access-token --resource https://cognitiveservices.azure.com --query accessToken -o tsv)
curl -s "<gatewayUrl>/v1/chat/completions" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"model":"gpt-6.1-sol","messages":[{"role":"user","content":"Hello"}]}'
```

Clients that run a command for their credential get a fresh token for each session:

- **Claude Code:** the `claudeCodeSettings` output: `"apiKeyHelper": "az account get-access-token --resource https://cognitiveservices.azure.com --query accessToken -o tsv"` and `ANTHROPIC_BASE_URL=<gatewayUrl>`.
- **Codex:** a model provider with `base_url = "<gatewayUrl>/v1"` and an `auth` command that runs the same `az` command.

Clients that only accept a static key (Gemini CLI) need a token pasted at launch; it expires after about an hour.

For production, set `entraAudience` to an app registration for this API: see [Microsoft Entra ID app registration](#microsoft-entra-id-app-registration).

## Microsoft Entra ID app registration

API Management accepts a caller only if their Entra token is from this tenant and carries the audience `entraAudience`.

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

## Budgets and limits

| Limit | Default | Where |
|---|---|---|
| Per caller | `userMonthlyBudget` = $50 every 30 days | LiteLLM key budget (stops requests) |
| Per team | `teamMonthlyBudget` = $1,000 every 30 days | LiteLLM team budget (stops requests) |
| Per caller, backstop | `userMonthlyTokens` = 20,000,000 tokens a month | API Management `llm-token-limit` |
| Resource group | `monthlyBudget` = 1,500 | Cost Management (alerts only) |

LiteLLM prices requests with its own price map. The template sets each model's `base_model` to the price entry for its deployment type (`azure/…`, or `azure/us/…` and `azure/eu/…` for Data Zone), so budgets count real prices. Reconcile against the Azure invoice each month.

## Cost

Retail prices, East US 2, December 2026, at the minimum scale (2 LiteLLM replicas). Model usage in Foundry is billed separately.

| Component | Monthly (USD) |
|---|---|
| API Management Standard v2, 1 unit ($0.9589/h; 50M requests included, $2.50/M above) | 700.00 |
| Container Apps: 2 replicas × (2 vCPU, 4 GiB) active ($0.000024/vCPU-s, $0.000003/GiB-s), OTel Collector, less the monthly free grant | 329.67 |
| PostgreSQL Flexible Server D2ds_v5 ($129.94) + 32 GB storage ($3.68) | 133.62 |
| Azure Managed Redis Balanced B0, two nodes ($0.016/h each) | 23.36 |
| Private endpoints (2 × $7.30), private DNS zones (6 × $0.50), Key Vault | 18.10 |
| Log Analytics (about 10 GB a month; first 5 GB free, then $2.76/GB) | 13.80 |
| **Total before model usage** | **≈ 1,219** |

- Each additional active replica adds about $158 a month. Replicas that sit idle at the minimum bill at the idle rate, about $47 each.
- `postgresSku=Standard_B2s` saves about $80 a month for a pilot. `postgresHighAvailability=true` doubles the database cost.
- API Management is 57% of the baseline. It is the price of Entra sign-in for every caller without LiteLLM's enterprise license.

## Before you deploy

- You need **Owner**, or **Contributor** plus **User Access Administrator**, on the resource group: the template creates role assignments.
- Check that nobody holds a Foundry data-plane role (Foundry User, Cognitive Services User, Cognitive Services OpenAI User, Azure AI User) at the **subscription or management group** scope. Inherited roles reach this Foundry account too and let callers bypass the gateway; the template can't remove them.
  `az role assignment list --scope /subscriptions/<id> --query "[?contains(roleDefinitionName,'Foundry') || contains(roleDefinitionName,'Cognitive Services')]"`
- For production, prepare the app registration described above and pass `entraAudience=api://<client-id>`.

## Redeploy

All generated secrets come from `secretSeed`, which the first deployment stores in Key Vault as `secret-seed`. Pass it back when you redeploy (`getSecretSeedCommand` prints it); a new seed changes the LiteLLM salt key and makes stored credentials unreadable.

```bash
az group create -n rg-sovai-litellm -l eastus2
az deployment group create -g rg-sovai-litellm -f main.bicep -p publisherEmail=you@example.com
# later
az deployment group create -g rg-sovai-litellm -f main.bicep -p publisherEmail=you@example.com secretSeed=$(az keyvault secret show --vault-name <keyVaultName> -n secret-seed --query value -o tsv)
```

## Observability and retention

- **End-to-end correlation ID:** API Management preserves a caller's `x-request-id` (up to 128 characters) or generates one from `context.RequestId`, logs it in Application Insights with W3C correlation (`httpCorrelationProtocol: W3C`), echoes `x-request-id` on the response, and sends `x-request-id`, `x-ms-client-request-id`, `x-litellm-call-id`, and `x-litellm-trace-id` to LiteLLM. LiteLLM sets `forward_client_headers_to_llm_api: true` in YAML (rather than the UI, which is affected by an upstream bug) so `x-request-id` and `x-ms-client-request-id` reach Foundry, linking API Management, LiteLLM spend logs/traces, and Foundry request logs.
- **Resource diagnostics:** Azure Monitor diagnostic settings (`allLogs` and `AllMetrics`) are enabled on Foundry, API Management, and Key Vault, sending audit and request logs to Log Analytics.
- **Log retention and central workspace:** Set `logRetentionDays` (30–730, default 30) to configure retention on the Log Analytics workspace created by this template, or pass `logAnalyticsWorkspaceId` to send Application Insights traces, Container Apps logs, and all diagnostic logs to an existing central Log Analytics workspace or SIEM destination.
- **Spend-log retention:** LiteLLM spend logs in PostgreSQL store Entra object IDs and user names. `spendLogRetentionDays` (default 30) sets `general_settings.maximum_spend_logs_retention_period` in YAML (checked daily) so historical spend records age out automatically.

## Administer LiteLLM

LiteLLM's admin UI and API are reachable only from the virtual network (for example, from a jump host or VPN), at the `litellmInternalUrl` output. Sign in with the master key from Key Vault (`litellm-master-key`). Free LiteLLM single sign-on covers up to 5 administrators.

## Known limits

- LiteLLM replicas run database migrations when they start. Prisma serializes them, but roll out a new LiteLLM version with one replica first.
- Headroom 0.28.0 is the newest Headroom release published as a container image. Its compression endpoint only accepts loopback callers, which is why it runs as a sidecar.
- Budgets are per user and per team. Map Entra groups to teams by moving keys between teams in the LiteLLM UI.
- Tested end to end in East US 2 (December 2026): an Entra token for the app registration reaches Foundry through API Management and LiteLLM; tokens for other audiences, missing tokens and LiteLLM admin routes are rejected; spoofed identity headers and injected `api_base` fields are stripped.
