# Frontier models on public cloud (AKS + Agent Router) — prototype

This template deploys a self-operated LLM gateway built only from open source: [Envoy Gateway](https://gateway.envoyproxy.io) v1.10.1 and [Agent Router](https://github.com/theagentrouter/agent-router) v1.3.0 (formerly Envoy AI Gateway) on Azure Kubernetes Service, with models in Microsoft Foundry. There is no API Management and no license.

**Status: prototype.** It works end to end (see [Tested](#tested)), but it has gaps a production gateway must close first: see [Known limits](#known-limits).

```
clients ──Entra token──▶ Envoy (Envoy Gateway + Agent Router ext_proc) ──Entra token (minted)──▶ Foundry
                         public IP, HTTPS       │ AKS, private VNet                               (private endpoint)
                         JWT + scope/role check ├── rate limit service ×2 + Redis (per-caller counters)
                         per-caller limits      ├── token minter CronJob (workload identity)
                                                └── OpenTelemetry Collector ──▶ Application Insights ──▶ alerts
```

- **Envoy Gateway** terminates HTTPS on a public IP (Let's Encrypt certificate from cert-manager), checks each caller's Microsoft Entra token and its scope or app role, writes the caller's object ID to `x-user-oid`, and enforces per-caller limits: tokens per month, requests per minute and tokens per minute.
- **Agent Router** reads the `model` field, routes to the Foundry deployment of that name, counts input and output tokens, and emits OpenTelemetry traces without prompt, completion or embedding text.
- **Foundry** has local keys disabled and no public network access. Only the token minter's identity has a data-plane role, and only for OpenAI inference.

## What it deploys

`main.bicep` (with `main.bicepparam`) creates the Azure resources; `scripts/deploy-cluster.sh` installs the software on the cluster.

| Resource | Purpose |
|---|---|
| AKS (Free tier, Kubernetes 1.36), system pool 2–4 × Standard_D4s_v5, Azure CNI overlay | Runs the gateway. Entra-only access with Azure RBAC (local accounts off), OIDC issuer and workload identity on. Patch and node-image auto-upgrade, both inside a weekly 4-hour maintenance window (`maintenanceDay`, `maintenanceStartTime`, UTC) |
| Public IP (Standard, static) with a DNS label | The gateway's address: `https://<label>.<region>.cloudapp.azure.com` |
| Azure AI Services account (Foundry), private endpoint, three private DNS zones | Model deployments (Global or Data Zone); reachable only from the virtual network |
| User-assigned identity with a federated credential and **Cognitive Services OpenAI User** on Foundry | The token minter's identity (Kubernetes service account `agent-router/foundry-token-minter`) |
| Log Analytics and Application Insights | Gateway traces, metrics and access logs (through the collector); Foundry request logs. Application Insights tables keep 90 days |
| Action group (`alertEmail`), availability test, two alert rules | See [Monitoring and alerts](#monitoring-and-alerts) |
| Cost Management budget | Monthly alerts at 80% actual and 100% forecast spend |

On the cluster (`cluster/`, installed by `scripts/install.sh`):

| Component | Version | Purpose |
|---|---|---|
| Envoy Gateway (`envoy-gateway-system`) | v1.10.1 | Gateway API controller; Envoy proxies (2 replicas, one per node, disruption budget of 1); global rate limit service, 2 replicas (`envoyproxy/ratelimit:a7a61514`, the image the Envoy Gateway v1.10.1 release ships); JWT check; Lua filter |
| Agent Router (`envoy-ai-gateway-system`) | v1.3.0 | Controller and the external processor injected beside each Envoy: model routing, token counting, upstream credential, tracing |
| Redis (`redis-system`) | 8.2.4 | Rate limit counters on a 4 GiB disk. **Proof of concept**: one replica, no password, no TLS |
| cert-manager (`cert-manager`) | v1.21.3 | Let's Encrypt certificate for the gateway's DNS name (HTTP-01 through the Gateway API) |
| OpenTelemetry Collector (`observability`) | contrib 0.167.0 | Receives traces, metrics and access logs; deletes content attributes; exports to Application Insights (`otel-collector.yaml`) |
| Token minter CronJob (`agent-router`) | python:3.13-alpine | Every 30 minutes, gets an Entra token for Foundry and writes it to Secret `foundry-token` |

Every image the template adds is pinned by digest (`@sha256:…`). The `agent-router`, `observability` and `redis-system` namespaces enforce the Kubernetes **restricted** Pod Security Standard.

## Call a model

Callers send a Microsoft Entra token for `entraAudience` in the `Authorization: Bearer` header. The gateway speaks the OpenAI API at `<gatewayUrl>/v1` (`/v1/chat/completions`, `/v1/responses`, `/v1/embeddings`).

```bash
TOKEN=$(az account get-access-token --resource api://<client-id> --query accessToken -o tsv)
curl -s "<gatewayUrl>/v1/chat/completions" -H "Authorization: Bearer $TOKEN" -H "Content-Type: application/json" \
  -d '{"model":"gpt-6-luna","messages":[{"role":"user","content":"Hello"}]}'
```

- **Codex** and other OpenAI clients: `base_url = "<gatewayUrl>/v1"` and an auth command that runs the same `az` command.
- Responses API requests with `"background": true` are refused (400): the gateway can't count their tokens. See [Budgets and limits](#budgets-and-limits).
- There is no Anthropic Messages endpoint: the template deploys OpenAI-format models only, so Claude Code can't use it as is. The fit review found this is a configuration gap rather than a product limit: it needs an `AIServiceBackend` with the `Anthropic` schema pointing at `<account>.services.ai.azure.com/anthropic/v1`, Claude deployments in Foundry, and a second minter for the `https://ai.azure.com` scope. Out of scope for this prototype.

## How access works

| Hop | Credential | Enforced by |
|---|---|---|
| Client → gateway | Entra access token for `entraAudience`, issuer `https://sts.windows.net/<tenant>/` (v1 tokens) | Envoy Gateway `SecurityPolicy` (`cluster/policies.yaml`): JWT signature, issuer and audience, then default-deny authorization. Allowed: tokens from this tenant with the delegated scope `user_impersonation` (people) **or** at least one app role in `roles` (workloads). App-only tokens from apps with no role carry neither and get 403 |
| Status codes | | Missing, expired or badly signed token: 401. Token for another audience: 403 (Envoy's JWT filter answers audience mismatches with 403). Valid token without the scope or a role: 403 `RBAC: access denied` |
| Caller identity | The token's `oid` claim, copied to `x-user-oid` | A `ClientTrafficPolicy` removes any client `x-user-oid` before anything else runs; the JWT filter then sets it from the validated token |
| Gateway → Foundry | Entra token for `https://cognitiveservices.azure.com`, minted by the CronJob | Agent Router `BackendSecurityPolicy` type `APIKey` replaces `Authorization` with `Bearer <minted token>` (Envoy Gateway forwards the caller's JWT, so this replacement matters). Foundry accepts it because the minter identity has Cognitive Services OpenAI User |
| Network | Foundry: private endpoint only. Cluster API: public endpoint with Entra and Azure RBAC | `publicNetworkAccess: Disabled` on Foundry |

### Keyless Foundry credential (workaround)

Agent Router v1.3.0 can't use a managed or workload identity for Azure backends: `AzureCredentials` needs a client secret or an OIDC provider (agent-router issue #2375; PR #2378 is unmerged). Rather than enable Foundry's local keys, the template runs a CronJob (`cluster/token-minter.yaml`, `cluster/token_minter.py`) under the Kubernetes service account `foundry-token-minter`, which is federated with a user-assigned identity. Every 30 minutes it exchanges its service account token for an Entra token for Foundry and merge-patches the `apiKey` field of Secret `foundry-token`; Agent Router's controller notices the change and pushes it to the external processors within seconds. The minter's Role allows only `patch` on that one Secret (no read).

The tokens Entra issues to the user-assigned identity are valid for about 24 hours (measured), so the CronJob has a day of failed runs before traffic stops (Foundry then returns 401, which the gateway passes on and the log alert reports). In testing, an invalid value broke calls within 12 seconds and a fresh token restored them within 6.

What the workaround exposes:

- **The Secret is a Foundry credential.** Anyone who can read Secrets in `agent-router` (cluster admins, the Agent Router controller) can call Foundry with it for up to 24 hours, from anywhere with a path to the private endpoint.
- **Write access to the namespace is Foundry access.** The minter runs the code in ConfigMap `token-minter` under the federated identity. Anyone who can change that ConfigMap, the CronJob, or create pods with the `foundry-token-minter` service account in `agent-router` can get Foundry tokens. Keep `agent-router` admin-only.

Replace the workaround with `AzureCredentials` and workload identity when Agent Router supports it.

## Microsoft Entra ID app registration

The gateway accepts a caller only if their Entra token is from this tenant, carries the audience `entraAudience`, and carries either the `user_impersonation` scope or an app role. There is no default: use an app registration that represents this API. You can reuse an existing one.

### What the app registration needs

| Setting | Value | Why |
|---|---|---|
| Supported account types | This organization only | Tokens must come from your tenant |
| Application ID URI (Expose an API) | `api://<client-id>` | Becomes `entraAudience` |
| Scope (Expose an API → Add a scope) | `user_impersonation`, who can consent: admins and users | People's delegated tokens must carry it (the gateway checks `scp`). An app with no scope fails with `AADSTS65001` for every command-line client |
| Authorized client applications | Microsoft Azure CLI, `04b07795-8ddb-461a-bbee-02f9e1bf7b46`, for that scope | `az account get-access-token --resource api://<client-id>` works without a consent prompt |
| Enterprise application → Properties → Assignment required | **Yes (required)** | Only assigned users, groups and workloads get a token at all. Without it, any user in the tenant gets a token with `user_impersonation` and the gateway lets them in |
| App roles | At least one role allowed for *Applications*, for example `Gateway.Invoke` | Workloads (service principals, managed identities) are let in only with a role assigned; the gateway accepts any role |

The Azure CLI requests v1 tokens, whose issuer is `https://sts.windows.net/<tenant>/` and whose audience is the Application ID URI; `cluster/policies.yaml` expects exactly that. If your clients request v2 tokens (`requestedAccessTokenVersion: 2`), change the issuer to `https://login.microsoftonline.com/<tenant>/v2.0` and the audience to the client ID.

### Permissions needed to set this up

| Task | Entra role (or ownership) |
|---|---|
| Create the app registration | Application Developer, or any user if the tenant allows users to register applications |
| Expose an API, add the scope and app role, pre-authorize the Azure CLI | Owner of the app registration, or Application Administrator / Cloud Application Administrator |
| Require assignment; assign users, groups and workloads | Owner of the enterprise application, or Cloud Application Administrator. Assigning groups needs Microsoft Entra ID P1 or P2 |
| Deploy the template | Owner, or Contributor plus User Access Administrator, on the resource group (the template creates role assignments). The app registration itself needs no Azure role |

### Check it

```bash
az account get-access-token --resource api://<client-id> --query accessToken -o tsv   # AADSTS65001 = scope or pre-authorization missing
```

## Budgets and limits

| Limit | Default (parameter) | Where |
|---|---|---|
| Tokens per caller per calendar month (UTC) | 20,000,000 (`userMonthlyTokens`) | Envoy Gateway global rate limit keyed on `x-user-oid` (`cluster/policies.yaml`); 429 once exceeded |
| Requests per caller per minute | 60 (`userRequestsPerMinute`) | Same policy |
| Tokens per caller per minute | 10,000 (`userTokensPerMinute`) | Same policy. Each default Foundry deployment has 20,000 tokens per minute, so one caller can use at most half of one |
| Resource group | `monthlyBudget` = 600 | Cost Management (alerts only) |

How the per-caller limits count:

- One set of counters per caller across all models (`shared: true`). Without it Envoy Gateway keeps one counter per route rule, which here means one per model.
- Token counts come from Agent Router after each response. A request is admitted while the caller is at or under the limit, so the request that crosses a token limit completes and the next one gets 429. The 429 carries `x-ratelimit-limit` (which limit) and `retry-after`.
- **Streaming**: Agent Router adds `stream_options.include_usage` to every streaming chat request (tested: a stream without it was counted). **A stream the client abandons before the final usage chunk is not counted** (tested: 0 tokens). See Known limits.
- **Background responses are refused.** Foundry runs a `"background": true` Responses request after the HTTP response ends, so the gateway never sees its usage (tested: 0 tokens). A Lua filter (`EnvoyExtensionPolicy` in `cluster/policies.yaml`) returns 400 for `background` values other than `false` or `null` on `/v1/responses`, and for bodies that spell letters as `\u00XX` escapes, which could otherwise hide the key.
- The monthly window is a calendar month in UTC (`USE_CALENDAR_MONTH_RATE_LIMIT=true` on the rate limit service). It is not the Azure billing period.
- Limits are in tokens, not dollars, and the same for every model. There are no per-team limits: Envoy Gateway can key a limit on any header, so a team limit needs a team claim copied to a header.
- **Fails closed**: `failClosed: true` in `cluster/envoy-gateway-values.yaml`. If the rate limit service or Redis is down, requests get 500 (response flag `RLSE`) rather than going through unmetered. Envoy Gateway's default is to fail open.
- Agent Router's own `QuotaPolicy` is not used for per-caller limits: in shared mode it admits a request if any bucket has room.

### Change limits

Without redeploying the template (takes effect in about 2 minutes):

```bash
USER_MONTHLY_TOKENS=5000000 USER_REQUESTS_PER_MINUTE=30 USER_TOKENS_PER_MINUTE=8000 scripts/deploy-cluster.sh <rg>
```

Then put the same values in `main.bicepparam`, or the next run of `deploy-cluster.sh` without the variables restores the template's values.

## Monitoring and alerts

All alerts go to the action group's email (`alertEmail`).

| Alert | Fires when |
|---|---|
| Availability test (standard, 3 US locations, every 15 minutes) | `GET <gatewayUrl>/v1/models` without a token doesn't answer 401, or the TLS certificate has fewer than 14 days left, in 2 of 3 locations |
| Log alert on the access logs (every 5 minutes) | Any Foundry 401, any 500 with response flag `RLSE`, or any Foundry 429. Dimension `cause` says which |

Application Insights tables (`AppTraces`, `AppDependencies`, `AppRequests`, `AppMetrics`, `AppExceptions`, `AppAvailabilityResults`) keep 90 days, which Log Analytics doesn't charge for; the workspace default stays 30 days.

### Triage

Access logs are in `AppTraces` (`AppRoleName == "agent-router-envoy"`) and on stdout of the Envoy pods. Empty fields are logged as `-`; a response with an `upstream_host` came from Foundry.

| status | response_flags | upstream_host | Cause | Do |
|---|---|---|---|---|
| 401 | `-` | `-` | Caller's token missing, expired or badly signed (body: `Jwt is missing`, `Jwt is expired`, …) | Client gets a new token |
| 403 | `-` | `-` | Token for another audience (`Audiences in Jwt are not allowed`), or no `user_impersonation` scope and no app role (`RBAC: access denied`) | Check the client's resource and the caller's assignment |
| 401 | `-` | set | Foundry rejected the minted token (expired: CronJob failing; or the role assignment is gone) | `kubectl -n agent-router get jobs`; run the minter now (see [Operate](#operate)); check the role on Foundry |
| 429 | `RL` | `-` | Per-caller limit; `x-ratelimit-limit` shows which (`…;w=2592000` monthly, `…;w=60` per minute) | Wait for `retry-after`, or raise the limit |
| 429 | `-` | set | Foundry deployment quota (tokens or requests per minute) exhausted | Raise the deployment's capacity, or lower per-caller limits |
| 500 | `RLSE` | `-` | Rate limit service or Redis unreachable; failing closed | `kubectl -n redis-system get pods`; `kubectl -n envoy-gateway-system get pods -l app.kubernetes.io/component=ratelimit` |
| 500 | `-` | `-` | Envoy Gateway answers 500 on every route a rejected policy targets (for example an `EnvoyExtensionPolicy` with Lua disabled) | `kubectl -n agent-router get securitypolicy,backendtrafficpolicy,clienttrafficpolicy,envoyextensionpolicy -o yaml` and read `status` |
| 503 | `UF`, `URX` or `UH` | set or `-` | Foundry unreachable: private endpoint, private DNS, or Foundry outage | `nslookup <account>.openai.azure.com` from a pod must return 10.x |
| 200 | `DC` | set | Client disconnected during a stream; **tokens not counted** | Watch with the query below |
| 400 | `-` | `-` | Background Responses request refused by the Lua filter, or malformed body | Expected |
| 0 | `NR` | `-` | No route: internet scanners on unknown paths | Ignore |

### Queries

Tokens per caller this month (the gateway's view; reconcile with Foundry's metrics):

```kusto
AppTraces
| where AppRoleName == "agent-router-envoy" and TimeGenerated >= startofmonth(now())
| extend user = tostring(Properties.user_oid), tokens = toint(Properties.total_tokens)
| where user !in ("", "-")
| summarize total_tokens = sum(tokens), requests = count() by user
| order by total_tokens desc
```

429s: the gateway's own limits versus Foundry's quota:

```kusto
AppTraces
| where AppRoleName == "agent-router-envoy" and toint(Properties.status) == 429
| extend source = iff(tostring(Properties.upstream_host) in ("", "-"), "gateway per-caller limit", "Foundry deployment quota")
| summarize count() by source, user = tostring(Properties.user_oid), model = tostring(Properties.model), bin(TimeGenerated, 1h)
```

Streams abandoned before the usage chunk (uncounted), by caller:

```kusto
AppTraces
| where AppRoleName == "agent-router-envoy" and tostring(Properties.response_flags) has "DC" and tostring(Properties.upstream_host) !in ("", "-")
| summarize uncounted_streams = count() by user = tostring(Properties.user_oid), bin(TimeGenerated, 1d)
```

## Cost

Retail prices, East US 2, December 2026, at the minimum scale (2 nodes), 730 hours a month. Model usage in Foundry is billed separately.

| Component | Monthly (USD) |
|---|---|
| AKS nodes: 2 × Standard_D4s_v5 ($0.192/h × 730) | 280.32 |
| Node OS disks: 2 × 128 GiB Premium SSD P10 ($17.92) | 35.84 |
| Standard Load Balancer, up to 5 rules ($0.025/h; data processed $0.005/GB extra) | 18.25 |
| Public IPs: gateway + cluster outbound, 2 × Standard static ($0.005/h) | 7.30 |
| Foundry private endpoint ($0.01/h) and 3 private DNS zones ($0.50 each) | 8.80 |
| Log Analytics (about 10 GB a month; first 5 GB free, then $2.76/GB); 90-day retention of Application Insights tables is free | 13.80 |
| Availability test: 3 locations × 4 runs/h × 730 h = 8,760 runs × $0.0012 (Microsoft's published rate; not in the retail price API) | 10.51 |
| Alerts: log alert at 5 minutes ($1.50) + metric alert ($0.10); email notifications free | 1.60 |
| Redis disk: 4 GiB Standard SSD E1 | 0.30 |
| AKS control plane, Free tier | 0.00 |
| **Total before model usage** | **≈ 377** |

- Each extra node (autoscaler, up to `maxNodes`) adds about $158 ($140.16 VM + $17.92 disk).
- `aksTier=Standard` (uptime SLA, $0.10/h) adds $73. The retail price list also shows an AKS meter `FreeTierInfrastructureCost` at $0.05/h effective October 2026 that the AKS pricing page doesn't mention; if it applies to Free tier clusters, add $36.50.

### Staff effort

The infrastructure is cheap; running it is not. Estimates from the ops review, for one environment:

| | Hours |
|---|---|
| One-off: harden, integrate, write runbooks, rehearse upgrades and restore | 100–160 |
| Monthly, small (a pilot team) | 12–16 |
| Monthly, about 10,000 people | 30–40 |

The monthly hours cover Kubernetes minor upgrades (about every 4 months), Envoy Gateway and Agent Router upgrades (released together), node image and certificate checks, alert triage, limit changes and Redis care.

**Break-even, honestly.** The API Management + LiteLLM template costs about $1,219 a month before model usage, so this one saves about $842 a month in infrastructure. At a loaded staff cost of $100–150 an hour, 12–16 hours a month costs $1,200–2,400, more than the saving, and the one-off 100–160 hours ($10,000–24,000) never pays back at small scale. This template is cheaper overall only if a team already runs AKS and absorbs the work at little marginal cost, or at a scale where API Management would need several units (each Standard v2 unit is $700 a month). Choose it for control and open source, not to save money.

## Before you deploy

- You need **Owner**, or **Contributor** plus **User Access Administrator**, on the resource group: the template creates role assignments, including **Azure Kubernetes Service RBAC Cluster Admin** for you on the cluster.
- Check that nobody holds a Foundry data-plane role (Foundry User, Cognitive Services User, Cognitive Services OpenAI User, Azure AI User) at the **subscription or management group** scope. Inherited roles reach this Foundry account too. With public network access disabled they can't call it from the internet, but they can from any network with a path to the private endpoint.
  `az role assignment list --scope /subscriptions/<id> --query "[?contains(roleDefinitionName,'Foundry') || contains(roleDefinitionName,'Cognitive Services')]"`
- Prepare the app registration described above, with **Assignment required = Yes**.
- You need `az` and `jq`. No kubeconfig or `kubectl` is needed for the install: it runs inside the cluster with `az aks command invoke`.
- Check quota for 4 × D4s_v5 (16 vCPUs of the DSv5 family) in the region, for the autoscaler maximum.

## Deploy

Every deployment and redeployment uses `main.bicepparam`; the two tenant-specific values come from environment variables.

```bash
export ENTRA_AUDIENCE=api://<client-id> ALERT_EMAIL=you@example.com
az group create -n rg-sovai-agentrouter -l eastus2
az deployment group create -g rg-sovai-agentrouter -n main -f main.bicep -p main.bicepparam   # about 5 minutes
scripts/deploy-cluster.sh rg-sovai-agentrouter                                                 # about 4 minutes; idempotent
az deployment group show -g rg-sovai-agentrouter -n main --query properties.outputs.tryIt.value -o tsv
```

`deploy-cluster.sh` reads the deployment's `clusterSettings` output, stages `cluster/`, `otel-collector.yaml` and `scripts/install.sh` with the settings and the Application Insights connection string in a temporary folder, and runs `install.sh` in the cluster. `install.sh` applies the policies before the route, restarts Envoy Gateway when its configuration changes (it reads it only at startup), and stops at once if the first minter run fails. Run it again after you change a manifest, a limit or the template. The availability alert fires until the first install finishes.

To redeploy after changing `main.bicepparam` or the template, run the same two commands with the same deployment name (`-n main`).

## Operate

On-call access with kubectl (Entra sign-in through the Azure CLI; needs Azure Kubernetes Service RBAC Cluster Admin or Reader on the cluster):

```bash
az aks install-cli                      # kubectl and kubelogin, once
az aks get-credentials -g <rg> -n <cluster>
kubelogin convert-kubeconfig -l azurecli
kubectl get nodes
```

Without a kubeconfig, any command works through `az aks command invoke -g <rg> -n <cluster> --command "<kubectl …>"`.

```bash
# Rotate the Foundry token now
kubectl -n agent-router create job rotate-now --from=cronjob/foundry-token-minter
# Access logs (caller object ID, model, token counts per request)
kubectl -n envoy-gateway-system logs -l gateway.envoyproxy.io/owning-gateway-name=agent-router -c envoy --tail 20
# Read one caller's counters (rule/0 monthly tokens, rule/1 requests this minute, rule/2 tokens this minute)
kubectl -n redis-system exec redis-0 -- redis-cli --scan --pattern '*per-user-monthly-tokens/rule/0*<object-id>*'
kubectl -n redis-system exec redis-0 -- redis-cli get '<key from the line above>'
# Reset one caller's monthly counter
kubectl -n redis-system exec redis-0 -- redis-cli del '<key>'
```

- **After a node is lost**, Redis's pod can stay `Terminating` on the dead node and the StatefulSet won't start a replacement, so every request fails closed with 500. Once the node is confirmed gone: `kubectl -n redis-system delete pod redis-0 --force --grace-period=0`. Its disk reattaches to the new pod (counters kept).
- In Application Insights, gateway spans are in `AppDependencies` (`AppRoleName == "agent-router"`, names like `chat gpt-6-luna`).

## Upgrade

Envoy Gateway and Agent Router are released in pairs (Agent Router v1.3 needs Envoy Gateway v1.10). Upgrade in a maintenance window, in this order, and check traffic after each step:

1. **Read the release notes** of both, and the Agent Router upgrade guidance (it names the Envoy Gateway version and any rate limit image change).
2. **Envoy Gateway CRDs**, before the controller (Helm doesn't upgrade CRDs reliably). Both CRD sets are off by default in that chart, so enable them; without the `--set` flags the command renders nothing:
   ```bash
   helm template eg-crds oci://docker.io/envoyproxy/gateway-crds-helm --version $EG_VERSION \
     --set crds.gatewayAPI.enabled=true --set crds.envoyGateway.enabled=true \
     | kubectl apply --server-side --force-conflicts -f -
   ```
3. **Envoy Gateway controller**: set `EG_VERSION` in `scripts/install.sh` (and the rate limit image in `cluster/envoy-gateway-values.yaml` if the notes say so).
4. **Agent Router**: set `AGENT_ROUTER_VERSION`; `install.sh` upgrades the CRD chart before the controller.
5. Run `scripts/deploy-cluster.sh <rg>`, then the checks in [Tested](#tested): 200, 401, 403, a 429 with a tiny limit, and a trace in Application Insights.

Rollback: `helm -n envoy-ai-gateway-system rollback aieg` and `helm -n envoy-gateway-system rollback eg`, newest first, then restart `deployment/envoy-gateway`. CRDs stay at the newer version; new CRD versions usually only add fields, which older controllers ignore, but check the release notes for removals. Restore the version variables in `install.sh` before the next run.

cert-manager and the collector upgrade independently (`CERT_MANAGER_VERSION`, the collector image). Kubernetes patches and node images upgrade themselves in the maintenance window; minor versions need `az aks upgrade` (check Envoy Gateway's supported Kubernetes versions first).

## Teardown and recreate

```bash
az group delete -n <rg>
az cognitiveservices account purge -l eastus2 -g <rg> -n <foundry-account>   # deleted Foundry accounts are kept 48 hours otherwise and block reuse of the name
```

- **Counters are lost** with the Redis disk: every caller starts the month again from 0.
- **Let's Encrypt** issues at most 5 certificates a week for the same DNS name. Recreating the resource group with the same name gives the same DNS label and the same name. Several recreations in a week exhaust it: back up the `agent-router/gateway-tls` Secret and restore it before running `deploy-cluster.sh`, or set `gatewayDnsLabel` to a new label.
- The role assignment for you on the cluster and the minter's federated credential are recreated by the template.

## Tested

East US 2, 16 December 2026, Kubernetes 1.36.6. The first deployment took 5 minutes (template) and about 4 (cluster install); the hardened redeployment took 3 minutes 20 seconds and about 2.

| Test | Result |
|---|---|
| Chat completion, `gpt-6-luna`, user token for the app registration | 200 |
| No token | 401 (`Jwt is missing`) |
| Token for another audience (`https://cognitiveservices.azure.com`) | 403 (`Audiences in Jwt are not allowed`) |
| App-only token for the test app registration from an unassigned managed identity | Refused by Entra (`AADSTS501051`, assignment required): never reaches the gateway |
| App-only token with no `scp` and no `roles`, with a second audience allowed for the test | 403 `RBAC: access denied`; a user token for the same audience: 200 |
| CEL path the app-role rule reads (`metadata…jwt_authn…entra`), checked with `scp` | Matching scope: 200; non-matching scope: 403. A token with `roles` was not available without changing the app registration |
| Spoofed `x-user-oid` header | Ignored: counters and access logs use the token's `oid` |
| Requests per minute set to 3 (`deploy-cluster.sh` override, no ARM redeployment) | 3 × 200, then 429 |
| Tokens per minute set to 40 | 3 × 200 (17 tokens each), then 429 on every model; `x-ratelimit-limit: 40, 20000000;w=2592000, 60;w=60, 40;w=60` |
| Monthly limit set to 50, caller at 34 | Next call 200 (counter 51), then 429 on every model until 1 January UTC; limit restored, calls 200 |
| Streaming chat without `stream_options` | 200; Agent Router added `include_usage`; counted (+17 tokens) |
| Streaming chat, client disconnects after 21 chunks | Not counted (0 tokens); access log response flag `DC` |
| Responses API `"background": true`, before the Lua filter | 200 `queued`, no usage; not counted (0 tokens) |
| Same, with the Lua filter | 400 `background_not_allowed`; `"background": false`, a foreground request and the phrase inside input text: 200; the key with one letter written as a `\u00XX` escape: 400; `"background": "true"` (a string): 400 from Agent Router |
| Redis stopped | 500 with flag `RLSE` (fails closed); counters kept across the restart |
| Foundry from the internet, valid token with an inherited Foundry User role | 403 `Public access is disabled` |
| Foundry role narrowed to Cognitive Services OpenAI User; minter Role `patch` only | Chat, Responses and embeddings 200; rotation works |
| Token rotation: Secret set to an invalid value, then the CronJob run | 401 from Foundry within 12 s; 200 within 6 s of the new token; scheduled runs succeed |
| Log alert | Fired 3 minutes after a Foundry 401 and two `RLSE` 500s (one alert per cause) |
| Availability test | Passing from 3 locations (401 and certificate check) |
| Telemetry redaction: chat, Responses and embeddings requests with a unique marker in system, user and input text | Marker in none of 916 rows across `AppDependencies`, `AppTraces`, `AppRequests`, `AppExceptions`, `AppMetrics`. Embeddings spans carry model, dimensions and token counts only |
| Restricted Pod Security | All pods in the three namespaces comply; cert-manager's HTTP-01 solver spec admitted by server-side dry run; a non-compliant pod refused |
| Envoy Gateway CRD step (upgrade runbook) at the installed version | 21 CRDs server-side applied; Helm upgrade dry run passes |
| On-call access: `get-credentials` + `kubelogin convert-kubeconfig -l azurecli` | `kubectl get nodes` works |
| Latency, 5 identical small `gpt-6-luna` calls | Through the gateway from a laptop over the internet: median 1.43 s cold, 1.05 s warm; after hardening 1.14 s. Direct to Foundry from a pod inside the virtual network: median 0.98 s, later 1.07 s |

The latency figures are not a measure of gateway overhead: gateway calls include the internet round trip and TLS handshake from a laptop; direct calls ran inside the virtual network. One gateway call took 28.6 s, all of it waiting for the upstream response (Agent Router's processor plus Foundry); 10 direct calls had no such outlier, so it can't be attributed from these samples.

## Known limits

- **Prototype.** Tested once in East US 2 (see Tested); not load tested; one cluster, no zones, no disaster recovery.
- **Abandoned streams are not counted.** If a client disconnects before the final usage chunk, the gateway records 0 tokens for that request, but Foundry bills what it generated. A client could read a whole answer and disconnect just before the usage chunk. The per-minute request limit bounds the rate; the `DC` query above finds who does it. Agent Router v1.3.0 has no setting to estimate usage from the streamed chunks.
- **Keyless workaround.** Foundry credentials come from a CronJob, not from Agent Router. See [the workaround](#keyless-foundry-credential-workaround) for what it exposes.
- **Redis is a proof of concept.** One replica on a 4 GiB disk, no password, no TLS, reachable from every pod (the cluster has no network policy engine). Losing the disk resets every caller's counters. Use Azure Managed Redis with a private endpoint for production.
- **Fail closed, single point of failure.** With `failClosed: true`, an outage of Redis stops all traffic with 500. Setting it to `false` keeps traffic flowing unmetered instead. Choose deliberately.
- **A rejected policy is an outage.** Envoy Gateway answers 500 on every route a policy it can't apply targets (seen in testing when Lua was off). Check policy `status` after every change.
- **Counting is per response.** The request that crosses a limit completes; parallel requests from one caller can overshoot by their combined size.
- **The background block is a text check.** It refuses `"background"` with any value but `false`/`null`, and `\u00XX`-escaped letters, on `/v1/responses` only. Agent Router parses requests properly afterwards, but a JSON parser that accepted some other spelling of the key would get past it.
- **AKS is yours to run.** See [Staff effort](#staff-effort) and [Upgrade](#upgrade).
- **Public cluster API.** The AKS API server has a public endpoint (Entra and Azure RBAC only, local accounts off). Add authorized IP ranges or a private cluster for production.
- **Let's Encrypt on a cloudapp.azure.com name.** For production, use your own domain and certificate (for example from Key Vault).
- **OpenAI models only, no admin UI, no spend in dollars.** Limits are tokens per caller; there is no per-team budget and no price map. Claude needs the Anthropic backend described in [Call a model](#call-a-model).
- **Images come from Docker Hub and Quay.** Pinned by digest, but not mirrored; a registry outage blocks new pods. Mirror to Azure Container Registry for production.
- Container Insights and managed Prometheus are not enabled; container logs stay on the nodes (access logs also go to Application Insights).
