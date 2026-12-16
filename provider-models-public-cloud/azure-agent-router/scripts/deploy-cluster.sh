#!/usr/bin/env bash
# Installs the gateway software on the template's AKS cluster with az aks command invoke, so you need no
# kubeconfig and no network path to the cluster API.
#
# Usage: [USER_MONTHLY_TOKENS=n] [USER_REQUESTS_PER_MINUTE=n] [USER_TOKENS_PER_MINUTE=n] \
#          scripts/deploy-cluster.sh <resource-group> [deployment-name]
#   deployment-name: the az deployment that created the resources (default: main, the name az gives a
#   deployment of main.bicep).
#
# Needs: az, jq, and Azure Kubernetes Service RBAC Cluster Admin on the cluster (the template grants it to
# the account that deployed it).
set -euo pipefail

rg=${1:?usage: deploy-cluster.sh <resource-group> [deployment-name]}
deployment=${2:-main}
here=$(cd "$(dirname "$0")/.." && pwd)

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
umask 077

cp "$here"/cluster/* "$stage/"
cp "$here/otel-collector.yaml" "$stage/otel-collector-config.yaml"
cp "$here/scripts/install.sh" "$stage/install.sh"

outputs=$(az deployment group show -g "$rg" -n "$deployment" --query properties.outputs -o json)
cluster=$(jq -r .clusterName.value <<<"$outputs")
insights=$(jq -r .appInsightsName.value <<<"$outputs")
jq -r '.clusterSettings.value | to_entries[] | "\(.key)=\(.value | @sh)"' <<<"$outputs" >"$stage/settings.env"

# Per-caller limits can be changed here without redeploying the template, for example
#   USER_MONTHLY_TOKENS=5000000 scripts/deploy-cluster.sh <rg>
# Later lines win when install.sh reads settings.env. Put lasting values in main.bicepparam as well, or the
# next run without the variable restores the template's value.
for v in USER_MONTHLY_TOKENS USER_REQUESTS_PER_MINUTE USER_TOKENS_PER_MINUTE; do
  if [[ -n ${!v:-} ]]; then
    [[ ${!v} =~ ^[1-9][0-9]*$ ]] || { echo "$v must be a positive integer" >&2; exit 1; }
    echo "${v}=${!v}" >>"$stage/settings.env"
    echo "Override: ${v}=${!v}"
  fi
done

# The connection string goes to the cluster in the staged file, never on a command line or in output.
conn=$(az resource show -g "$rg" -n "$insights" --resource-type Microsoft.Insights/components \
  --query properties.ConnectionString -o tsv)
printf "APPLICATIONINSIGHTS_CONNECTION_STRING='%s'\n" "$conn" >>"$stage/settings.env"
unset conn

echo "Installing on ${cluster} (resource group ${rg}); this takes about 5 minutes."
cd "$stage"
result=$(az aks command invoke -g "$rg" -n "$cluster" --command "bash install.sh" --file . -o json)
jq -r .logs <<<"$result"
code=$(jq -r .exitCode <<<"$result")
echo "install.sh exited with ${code}"
exit "$code"
