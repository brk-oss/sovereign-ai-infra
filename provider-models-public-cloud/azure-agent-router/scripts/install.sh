#!/usr/bin/env bash
# Installs the gateway software on the AKS cluster: Redis (rate limit counters), Envoy Gateway, Agent
# Router, cert-manager, the OpenTelemetry Collector, the Foundry token minter, and the gateway, route and
# policies. Idempotent: run it again to apply changes.
#
# Runs inside the cluster through az aks command invoke. scripts/deploy-cluster.sh stages this file, the
# files in cluster/, otel-collector.yaml (as otel-collector-config.yaml) and settings.env (the template's
# clusterSettings output plus the Application Insights connection string) in one folder.
set -euo pipefail
cd "$(dirname "$0")"

set -a
# shellcheck disable=SC1091
. ./settings.env
set +a

EG_VERSION=v1.10.1
AGENT_ROUTER_VERSION=v1.3.0
CERT_MANAGER_VERSION=v1.21.3
NS=$GATEWAY_NAMESPACE

# Replaces the __PLACEHOLDERS__ in a manifest. Pure bash: the command invoke image has no sed.
render() {
  local m
  m=$(<"$1")
  m=${m//__NAMESPACE__/$NS}
  m=${m//__GATEWAY_HOST__/$GATEWAY_HOST}
  m=${m//__PIP_NAME__/$GATEWAY_PUBLIC_IP_NAME}
  m=${m//__PIP_RESOURCE_GROUP__/$GATEWAY_PUBLIC_IP_RESOURCE_GROUP}
  m=${m//__FOUNDRY_HOST__/$FOUNDRY_HOST}
  m=${m//__TENANT_ID__/$ENTRA_TENANT_ID}
  m=${m//__AUDIENCE__/$ENTRA_AUDIENCE}
  m=${m//__USER_MONTHLY_TOKENS__/$USER_MONTHLY_TOKENS}
  m=${m//__USER_REQUESTS_PER_MINUTE__/$USER_REQUESTS_PER_MINUTE}
  m=${m//__USER_TOKENS_PER_MINUTE__/$USER_TOKENS_PER_MINUTE}
  m=${m//__SERVICE_ACCOUNT__/$TOKEN_MINTER_SERVICE_ACCOUNT}
  m=${m//__CLIENT_ID__/$TOKEN_MINTER_CLIENT_ID}
  printf '%s\n' "$m"
}

# Namespaces this script owns run only pods that meet the "restricted" Pod Security Standard.
ensure_namespace() {
  kubectl create namespace "$1" --dry-run=client -o yaml | kubectl apply -f -
  kubectl label namespace "$1" pod-security.kubernetes.io/enforce=restricted --overwrite
}

# Waits for a Job; exits as soon as one of its pods fails, printing the logs, rather than waiting out
# the timeout.
wait_job() {
  local ns=$1 job=$2 i succeeded failed
  for ((i = 0; i < 100; i++)); do
    succeeded=$(kubectl -n "$ns" get job "$job" -o jsonpath='{.status.succeeded}')
    failed=$(kubectl -n "$ns" get job "$job" -o jsonpath='{.status.failed}')
    if [[ ${succeeded:-0} -ge 1 ]]; then
      kubectl -n "$ns" logs "job/$job"
      return 0
    fi
    if [[ ${failed:-0} -ge 1 ]]; then
      echo "Job $job failed:" >&2
      kubectl -n "$ns" logs "job/$job" >&2 || true
      kubectl -n "$ns" delete job "$job" >&2
      return 1
    fi
    sleep 3
  done
  echo "Job $job did not finish in 5 minutes" >&2
  return 1
}

step() { printf '\n==> %s\n' "$*"; }

step "Redis for rate limit counters (proof of concept)"
kubectl apply -f redis.yaml
kubectl -n redis-system rollout status statefulset/redis --timeout=300s

step "Envoy Gateway ${EG_VERSION}"
eg_config() { kubectl -n envoy-gateway-system get configmap envoy-gateway-config -o jsonpath='{.data}' 2>/dev/null || true; }
eg_config_before=$(eg_config)
helm upgrade -i eg oci://docker.io/envoyproxy/gateway-helm --version "$EG_VERSION" \
  -n envoy-gateway-system --create-namespace -f envoy-gateway-values.yaml --wait --timeout 10m
# Envoy Gateway reads its configuration (rate limit image, replicas, failClosed) only at startup.
if [[ -n $eg_config_before && $(eg_config) != "$eg_config_before" ]]; then
  echo "Envoy Gateway configuration changed; restarting the controller"
  kubectl -n envoy-gateway-system rollout restart deployment/envoy-gateway
  kubectl -n envoy-gateway-system rollout status deployment/envoy-gateway --timeout=300s
fi

step "Agent Router ${AGENT_ROUTER_VERSION}"
helm upgrade -i aieg-crd oci://docker.io/envoyproxy/ai-gateway-crds-helm --version "$AGENT_ROUTER_VERSION" \
  -n envoy-ai-gateway-system --create-namespace --wait
helm upgrade -i aieg oci://docker.io/envoyproxy/ai-gateway-helm --version "$AGENT_ROUTER_VERSION" \
  -n envoy-ai-gateway-system -f ai-gateway-values.yaml --wait --timeout 10m

step "cert-manager ${CERT_MANAGER_VERSION} (Gateway API support on)"
helm upgrade -i cert-manager oci://quay.io/jetstack/charts/cert-manager --version "$CERT_MANAGER_VERSION" \
  -n cert-manager --create-namespace --set crds.enabled=true \
  --set config.apiVersion=controller.config.cert-manager.io/v1alpha1 \
  --set config.kind=ControllerConfiguration --set config.enableGatewayAPI=true --wait --timeout 10m

step "OpenTelemetry Collector -> Application Insights"
ensure_namespace observability
kubectl -n observability create configmap otel-collector-config --from-file=config.yaml=otel-collector-config.yaml \
  --dry-run=client -o yaml | kubectl apply -f -
conn_file=$(mktemp)
printf '%s' "$APPLICATIONINSIGHTS_CONNECTION_STRING" >"$conn_file"
kubectl -n observability create secret generic appinsights --from-file=connectionString="$conn_file" \
  --dry-run=client -o yaml | kubectl apply -f -
rm -f "$conn_file"
kubectl apply -f otel-collector-deployment.yaml
kubectl -n observability rollout restart deployment/otel-collector >/dev/null
kubectl -n observability rollout status deployment/otel-collector --timeout=300s

step "Foundry token minter (workload identity)"
ensure_namespace "$NS"
# Created once with a placeholder; the minter replaces apiKey. Not re-created on later runs.
kubectl -n "$NS" get secret foundry-token >/dev/null 2>&1 ||
  kubectl -n "$NS" create secret generic foundry-token --from-literal=apiKey=pending
kubectl -n "$NS" create configmap token-minter --from-file=token_minter.py --dry-run=client -o yaml | kubectl apply -f -
render token-minter.yaml | kubectl apply -f -
kubectl -n "$NS" delete job foundry-token-minter-install --ignore-not-found
kubectl -n "$NS" create job foundry-token-minter-install --from=cronjob/foundry-token-minter
wait_job "$NS" foundry-token-minter-install

step "Gateway, policies, Foundry backend and route"
render gateway.yaml | kubectl apply -f -
# Policies first: the route must never exist without sign-in and limits.
render policies.yaml | kubectl apply -f -
render foundry-backend.yaml | kubectl apply -f -
{
  cat <<EOF
apiVersion: aigateway.envoyproxy.io/v1beta1
kind: AIGatewayRoute
metadata:
  name: foundry
  namespace: ${NS}
spec:
  parentRefs:
    - name: agent-router
      kind: Gateway
      group: gateway.networking.k8s.io
      sectionName: https
  # The request body's "model" field is copied to x-ai-eg-model; each model has its own rule.
  rules:
EOF
  IFS=',' read -r -a model_names <<<"$MODELS"
  for m in "${model_names[@]}"; do
    cat <<EOF
    - matches:
        - headers:
            - type: Exact
              name: x-ai-eg-model
              value: ${m}
      backendRefs:
        - name: foundry
EOF
  done
  cat <<EOF
  # Token counts per request, written to dynamic metadata io.envoy.ai_gateway (used by the rate limit
  # and the access log).
  llmRequestCosts:
    - metadataKey: llm_input_token
      type: InputToken
    - metadataKey: llm_output_token
      type: OutputToken
    - metadataKey: llm_total_token
      type: TotalToken
EOF
} | kubectl apply -f -

step "Waiting for the gateway and its certificate"
kubectl -n "$NS" wait gateway/agent-router --for=condition=Programmed --timeout=600s
kubectl -n "$NS" wait certificate/gateway-tls --for=condition=Ready --timeout=600s

step "Status"
kubectl -n "$NS" get gateway,aigatewayroute,aiservicebackend,backendsecuritypolicy,securitypolicy,backendtrafficpolicy,clienttrafficpolicy,envoyextensionpolicy,certificate
kubectl -n envoy-gateway-system get pods -o wide
echo "Gateway: https://${GATEWAY_HOST}/v1"
