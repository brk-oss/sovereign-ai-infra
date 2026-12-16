// Parameters for every deployment and redeployment of main.bicep:
//   ENTRA_AUDIENCE=api://<client-id> ALERT_EMAIL=you@example.com \
//     az deployment group create -g <rg> -n main -f main.bicep -p main.bicepparam
// The two environment variables keep tenant-specific values out of source control. Edit the other values
// here (not on the command line) so that every redeployment uses the same settings.
using 'main.bicep'

param entraAudience = readEnvironmentVariable('ENTRA_AUDIENCE')
param alertEmail = readEnvironmentVariable('ALERT_EMAIL')

param location = 'eastus2'
param namePrefix = 'sovai'
param deploymentType = 'GlobalStandard'

// Per-caller limits (all models together). scripts/deploy-cluster.sh can override them without a
// redeployment: see "Change limits" in the README.
param userMonthlyTokens = 20000000
param userRequestsPerMinute = 60
param userTokensPerMinute = 10000

param kubernetesVersion = '1.36'
param nodeVmSize = 'Standard_D4s_v5'
param minNodes = 2
param maxNodes = 4
param aksTier = 'Free'
param maintenanceDay = 'Sunday'
param maintenanceStartTime = '02:00'

param monthlyBudget = 600
// Keep the first month you deployed in, or the budget's history restarts.
param budgetStartDate = '2026-12-01'
