# Frontier models on public cloud (AKS + Agent Router) — prototype

This template deploys a self-operated LLM gateway built only from open source: [Envoy Gateway](https://gateway.envoyproxy.io) v1.10.1 and [Agent Router](https://github.com/theagentrouter/agent-router) v1.3.0 (formerly Envoy AI Gateway) on Azure Kubernetes Service, with models in Microsoft Foundry. There is no API Management and no license.

**Status: prototype.** It works end to end (see [Tested](#tested)), but it has gaps a production gateway must close first: see [Known limits](#known-limits).

```
clients ──Entra token──▶ Envoy (Envoy Gateway + Agent Router ext_proc) ──Entra token (minted)──▶ Foundry
                         public IP, HTTPS       │ AKS, private VNet                               (private endpoint)
                         JWT check, per-user    ├── rate limit service + Redis (token counters)
                         monthly token limit    ├── token minter CronJob (workload identity)
                                                └── OpenTelemetry Collector ──▶ Application Insights
```

- **Envoy Gateway** terminates HTTPS on a public IP (Let's Encrypt certificate from cert-manager), checks each caller's Microsoft Entra token, writes the caller's object ID to `x-user-oid`, and counts every caller's tokens against a monthly limit.
- **Agent Router** reads the `model` field, routes to the Foundry deployment of that name, counts input and output tokens, and emits OpenTelemetry traces without prompt or completion text.
- **Foundry** has local keys disabled and no public network access. Only the token minter's identity has a data-plane role.

## What it deploys

`main.bicep` creates the Azure resources; `scripts/deploy-cluster.sh` installs the software on the cluster.

| Resource | Purpose |
|---|---|
| AKS (Free tier, Kubernetes 1.36), system pool 2–4 × Standard_D4s_v5, Azure CNI overlay | Runs the gateway. Entra-only access with Azure RBAC (local accounts off), OIDC issuer and workload identity on, patch and node-image auto-upgrade |
| Public IP (Standard, static) with a DNS label | The gateway's address: `https://<label>.<region>.cloudapp.azure.com` |
| Azure AI Services account (Foundry), private endpoint, three private DNS zones | Model deployments (Global or Data Zone); reachable only from the virtual network |
| User-assigned identity with a federated credential and **Cognitive Services User** on Foundry | The token minter's identity (Kubernetes service account `agent-router/foundry-token-minter`) |
| Log Analytics and Application Insights | Gateway traces, metrics and access logs (through the collector); Foundry request logs |
| Cost Management budget | Monthly alerts at 80% actual and 100% forecast spend |

On the cluster (`cluster/`, installed by `scripts/install.sh`):

| Component | Version | Purpose |
|---|---|---|
| Envoy Gateway (`envoy-gateway-system`) | v1.10.1 | Gateway API controller, Envoy proxies (2 replicas), global rate limit service (`envoyproxy/ratelimit:63c7e9cc`), JWT check |
| Agent Router (`envoy-ai-gateway-system`) | v1.3.0 | Controller and the external processor injected beside each Envoy: model routing, token counting, upstream credential, tracing |
| Redis (`redis-system`) | 8.2.4 | Rate limit counters. **Proof of concept**: one replica, no password, no TLS |
| cert-manager (`cert-manager`) | v1.21.3 | Let's Encrypt certificate for the gateway's DNS name (HTTP-01 through the Gateway API) |
| OpenTelemetry Collector (`observability`) | contrib 0.167.0 | Receives traces, metrics and access logs; exports to Application Insights (`otel-collector.yaml`) |
| Token minter CronJob (`agent-router`) | python:3.13-alpine | Every 30 minutes, gets an Entra token for Foundry and writes it to Secret `foundry-token` |

## Call a model

Callers send a Microsoft Entra token for `entraAudience` in the `Authorization: Bearer` header. The gateway speaks the OpenAI API at `<gatewayUrl>/v1` (`/v1/chat/completions`, `/v1/responses`, `/v1/embeddings`).

```bash
TOKEN=$(az account get-access-token --resource api://<client-id> --query accessToken -o tsv)
curl -s "<gatewayUrl>/v1/chat/completions" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"model":"gpt-6-luna","messages":[{"role":"user","content":"Hello"}]}'
```

- **Codex** and other OpenAI clients: `base_url = "<gatewayUrl>/v1"` and an auth command that runs the same `az` command.
- There is no Anthropic Messages endpoint: the template deploys OpenAI-format models only, so Claude Code can't use it as is.

## How access works

| Hop | Credential | Enforced by |
|---|---|---|
| Client → gateway | Entra access token for `entraAudience`, issuer `https://sts.windows.net/<tenant>/` (v1 tokens) | Envoy Gateway `SecurityPolicy` (`cluster/policies.yaml`): JWT signature, issuer and audience; then an authorization rule that allows only tokens whose `tid` is this tenant (default deny). Missing, expired or badly signed token: 401. Token for another audience: 403 (Envoy's JWT filter answers audience mismatches with 403). Valid token that no rule allows: 403 |
| Caller identity | The token's `oid` claim, copied to `x-user-oid` | The JWT filter overwrites any `x-user-oid` the client sends |
| Gateway → Foundry | Entra token for `https://cognitiveservices.azure.com`, minted by the CronJob | Agent Router `BackendSecurityPolicy` type `APIKey` sends it as `Authorization: Bearer`. Foundry accepts it because the minter identity has Cognitive Services User |
| Network | Foundry: private endpoint only. Cluster API: public endpoint with Entra and Azure RBAC | `publicNetworkAccess: Disabled` on Foundry |

### Keyless Foundry credential (workaround)

Agent Router v1.3.0 can't use a managed or workload identity for Azure backends: `AzureCredentials` needs a client secret or an OIDC provider (agent-router issue #2375; PR #2378 is unmerged). Rather than enable Foundry's local keys, the template runs a CronJob (`cluster/token-minter.yaml`, `cluster/token_minter.py`) under the Kubernetes service account `foundry-token-minter`, which is federated with a user-assigned identity. Every 30 minutes it exchanges its service account token for an Entra token for Foundry and patches the `apiKey` field of Secret `foundry-token`; Agent Router's controller notices the change and pushes it to the external processors within seconds. The minter's Role allows `get` and `patch` on that one Secret only.

The tokens Entra issues to the user-assigned identity are valid for about 24 hours (measured), so the CronJob has a day of failed runs before traffic stops (Foundry then returns 401, which the gateway passes on). Changes to the Secret reach the gateway in seconds: in testing, an invalid value broke calls within 12 seconds and a fresh token restored them within 6. Watch the CronJob's failed jobs. Replace the workaround with `AzureCredentials` and workload identity when Agent Router supports it.

## Microsoft Entra ID app registration

The gateway accepts a caller only if their Entra token is from this tenant and carries the audience `entraAudience`. There is no default: use an app registration that represents this API. You can reuse an existing one.

### What the app registration needs

| Setting | Value | Why |
|---|---|---|
| Supported account types | This organization only | Tokens must come from your tenant |
| Application ID URI (Expose an API) | `api://<client-id>` | Becomes `entraAudience` |
| Scope (Expose an API → Add a scope) | `user_impersonation`, who can consent: admins and users | Lets clients request delegated tokens for the API. An app with no scope fails with `AADSTS65001` for every command-line client |
| Authorized client applications | Microsoft Azure CLI, `04b07795-8ddb-461a-bbee-02f9e1bf7b46`, for that scope | `az account get-access-token --resource api://<client-id>` works without a consent prompt |
| Enterprise application → Properties → Assignment required | Yes (recommended) | Only assigned users and groups can get a token, so access is granted by assignment |
| App roles (optional) | For example `llm.user` for users; a role allowing *Applications* for workloads | Grant service principals and managed identities access; add a `roles` claim rule to the SecurityPolicy to require it |

The Azure CLI requests v1 tokens, whose issuer is `https://sts.windows.net/<tenant>/` and whose audience is the Application ID URI; `cluster/policies.yaml` expects exactly that. If your clients request v2 tokens (`requestedAccessTokenVersion: 2`), change the issuer to `https://login.microsoftonline.com/<tenant>/v2.0` and the audience to the client ID.

### Permissions needed to set this up

| Task | Entra role (or ownership) |
|---|---|
| Create the app registration | Application Developer, or any user if the tenant allows users to register applications |
| Expose an API, add the scope and pre-authorize the Azure CLI | Owner of the app registration, or Application Administrator / Cloud Application Administrator |
| Require assignment; assign users and groups | Owner of the enterprise application, or Cloud Application Administrator. Assigning groups needs Microsoft Entra ID P1 or P2 |
| Deploy the template | Owner, or Contributor plus User Access Administrator, on the resource group (the template creates role assignments). The app registration itself needs no Azure role |

### Check it

```bash
az account get-access-token --resource api://<client-id> --query accessToken -o tsv   # AADSTS65001 = scope or pre-authorization missing
```

## Budgets and limits

| Limit | Default | Where |
|---|---|---|
| Per caller | `userMonthlyTokens` = 20,000,000 tokens (input + output) a calendar month, UTC | Envoy Gateway global rate limit keyed on `x-user-oid` (`cluster/policies.yaml`); 429 once exceeded |
| Resource group | `monthlyBudget` = 600 | Cost Management (alerts only) |

How the per-caller limit counts:

- Each response's total tokens, as counted by Agent Router, are added to the caller's counter after the response. A request is admitted while the counter is at or under the limit, so the request that crosses the limit completes and the next one gets 429.
- One counter per caller across all models (`shared: true`). Without it, Envoy Gateway keeps one counter per route rule, which here means one per model.
- The window is a calendar month in UTC (`USE_CALENDAR_MONTH_RATE_LIMIT=true` on the rate limit service, image `63c7e9cc`). Older rate limit images have no MONTH unit.
- The limit is in tokens, not dollars, and is the same for every model. There are no per-team limits: Envoy Gateway can key a limit on any header, so a team limit needs a team claim (for example an app role or group) copied to a header.
- **Fails closed**: `failClosed: true` in `cluster/envoy-gateway-values.yaml`. If the rate limit service or Redis is down, requests get 500 rather than going through unmetered. Envoy Gateway's default is to fail open.
- Agent Router's own `QuotaPolicy` is not used for per-caller limits: in shared mode it admits a request if any bucket has room.

To change `userMonthlyTokens` or `entraAudience`, redeploy the template and run `scripts/deploy-cluster.sh` again.

## Cost

Retail prices, East US 2, December 2026, at the minimum scale (2 nodes), 730 hours a month. Model usage in Foundry is billed separately.

| Component | Monthly (USD) |
|---|---|
| AKS nodes: 2 × Standard_D4s_v5 ($0.192/h × 730) | 280.32 |
| Node OS disks: 2 × 128 GiB Premium SSD P10 ($17.92) | 35.84 |
| Standard Load Balancer, up to 5 rules ($0.025/h; data processed $0.005/GB extra) | 18.25 |
| Public IPs: gateway + cluster outbound, 2 × Standard static ($0.005/h) | 7.30 |
| Foundry private endpoint ($0.01/h) and 3 private DNS zones ($0.50 each) | 8.80 |
| Log Analytics (about 10 GB a month; first 5 GB free, then $2.76/GB) | 13.80 |
| Redis disk: 4 GiB Standard SSD E1 | 0.30 |
| AKS control plane, Free tier | 0.00 |
| **Total before model usage** | **≈ 365** |

- Each extra node (autoscaler, up to `maxNodes`) adds about $158 ($140.16 VM + $17.92 disk).
- `aksTier=Standard` (uptime SLA, $0.10/h) adds $73. The retail price list also shows an AKS meter `FreeTierInfrastructureCost` at $0.05/h effective October 2026 that the AKS pricing page doesn't mention; if it applies to Free tier clusters, add $36.50.
- Compared with the API Management + LiteLLM template (≈ $1,219), this saves about $850 a month, and pays for it in operations: see Known limits.

## Before you deploy

- You need **Owner**, or **Contributor** plus **User Access Administrator**, on the resource group: the template creates role assignments, including **Azure Kubernetes Service RBAC Cluster Admin** for you on the cluster.
- Check that nobody holds a Foundry data-plane role (Foundry User, Cognitive Services User, Cognitive Services OpenAI User, Azure AI User) at the **subscription or management group** scope. Inherited roles reach this Foundry account too. With public network access disabled they can't call it from the internet, but they can from any network with a path to the private endpoint.
  `az role assignment list --scope /subscriptions/<id> --query "[?contains(roleDefinitionName,'Foundry') || contains(roleDefinitionName,'Cognitive Services')]"`
- Prepare the app registration described above.
- You need `az` and `jq`. No kubeconfig or `kubectl` is needed: the install runs inside the cluster with `az aks command invoke`.
- Check quota for 4 × D4s_v5 (16 vCPUs of the DSv5 family) in the region, for the autoscaler maximum.

## Deploy

```bash
az group create -n rg-sovai-agentrouter -l eastus2
az deployment group create -g rg-sovai-agentrouter -f main.bicep -p entraAudience=api://<client-id>
scripts/deploy-cluster.sh rg-sovai-agentrouter          # about 4 minutes; idempotent
az deployment group show -g rg-sovai-agentrouter -n main --query properties.outputs.tryIt.value -o tsv
```

The template takes about 5 minutes (AKS is most of it). `deploy-cluster.sh` reads the deployment's `clusterSettings` output, stages `cluster/`, `otel-collector.yaml` and `scripts/install.sh` with the settings and the Application Insights connection string in a temporary folder, and runs `install.sh` in the cluster. Run it again after you change a manifest or redeploy the template.

## Operate

```bash
# Any kubectl command, without a kubeconfig:
az aks command invoke -g <rg> -n <cluster> --command "kubectl -n agent-router get cronjob,jobs,secret foundry-token -o wide"
# Rotate the Foundry token now:
az aks command invoke -g <rg> -n <cluster> --command "kubectl -n agent-router create job rotate-now --from=cronjob/foundry-token-minter"
# Access logs (caller object ID, model, token counts per request):
az aks command invoke -g <rg> -n <cluster> --command "kubectl -n envoy-gateway-system logs -l gateway.envoyproxy.io/owning-gateway-name=agent-router -c envoy --tail 20"
```

In Application Insights, gateway spans are in `dependencies`/`requests` with `cloud_RoleName == "agent-router"` and access logs in `traces` with `cloud_RoleName == "agent-router-envoy"`.

## Tested

East US 2, 16 December 2026, Kubernetes 1.36.6. The template deployed in 5 minutes and the cluster install in about 4 (the Let's Encrypt certificate was issued in 30 seconds).

| Test | Result |
|---|---|
| Chat completion, `gpt-6-luna`, token for the app registration | 200 |
| No token | 401 (`Jwt is missing`) |
| Token for another audience (`https://cognitiveservices.azure.com`) | 403 (`Audiences in Jwt are not allowed`) |
| Spoofed `x-user-oid` header | Ignored: the counter and access log use the token's `oid` |
| Per-caller limit set to 50 tokens, caller at 34 | Next call 200 (counter 51), then 429 on every model with `retry-after` until 1 January UTC; limit restored, calls 200 |
| Two models, one caller | One shared counter (17 + 17 = 34) |
| Redis stopped | 500 (fails closed); counter kept across the restart (append-only file) |
| Foundry from the internet, valid token with an inherited Foundry User role | 403 `Public access is disabled` |
| Token rotation: Secret set to an invalid value, then the CronJob run | 401 from Foundry within 12 s; 200 within 6 s of the new token. The scheduled run every 30 minutes succeeds |
| Traces and access logs in Application Insights | `chat <model>` spans with model, token counts and `enduser.id`; access logs with object ID, model and tokens. No prompt or completion text in either |
| Latency, 5 identical small `gpt-6-luna` calls from a laptop | Median 1.43 s cold, 1.05 s warm; direct calls to Foundry from inside the virtual network: median 0.98 s |

## Known limits

- **Prototype.** Tested once in East US 2 (see Tested); not load tested; one cluster, no zones, no disaster recovery.
- **Keyless workaround.** Foundry credentials come from a CronJob, not from Agent Router. If it fails for about a day, every request fails with 401 from Foundry. The Secret holds a live bearer token for Foundry: anyone who can read Secrets in `agent-router` (cluster admins, the Agent Router controller) can use it for up to 24 hours, from anywhere with a path to the private endpoint.
- **Redis is a proof of concept.** One replica on a 4 GiB disk, no password, no TLS, reachable from every pod (the cluster has no network policy engine). Losing the disk resets every caller's monthly counter. Use Azure Managed Redis with a private endpoint for production.
- **Fail closed, single point of failure.** With `failClosed: true`, an outage of the rate limit service or Redis stops all traffic with 500. Setting it to `false` keeps traffic flowing unmetered instead. Choose deliberately.
- **Counting is per response.** The request that crosses the monthly limit completes; parallel requests from one caller can overshoot by their combined size. Streaming responses are counted at the end.
- **AKS is yours to run.** Kubernetes minor upgrades (about every 4 months, 12 months of support each), node image updates, Envoy Gateway, Agent Router, cert-manager and collector upgrades, certificate renewal monitoring, and capacity are all operator work that API Management does for you. Envoy Gateway v1.10 and Agent Router v1.3 must be upgraded together (Agent Router pins the Envoy Gateway minor).
- **Public cluster API.** The AKS API server has a public endpoint (Entra and Azure RBAC only, local accounts off). Add authorized IP ranges or a private cluster for production.
- **Let's Encrypt on a cloudapp.azure.com name.** For production, use your own domain and certificate (for example from Key Vault).
- **No Anthropic models, no admin UI, no spend in dollars.** Limits are tokens per caller; there is no per-team budget and no price map.
- Container Insights and managed Prometheus are not enabled; container logs stay on the nodes.
