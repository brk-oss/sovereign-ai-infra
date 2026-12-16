# Open weight models on public cloud (Azure)

[![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fbrk-oss%2Fsovereign-ai-infra%2Fmain%2Fopen-weight-models-public-cloud%2Fazure%2Fazuredeploy.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2Fbrk-oss%2Fsovereign-ai-infra%2Fmain%2Fopen-weight-models-public-cloud%2Fazure%2FcreateUiDefinition.json)

This template deploys one open-weight model on dedicated accelerators in Microsoft Foundry managed compute. Applications call the model through an Azure AI Gateway. The gateway controls access and records traces for each call.

Select **Deploy to Azure** to open the Azure portal form. Choose a model and its hardware. The form shows the estimated hourly and monthly cost before you deploy.

> **Global deployment:** Inference can run in any Azure region, including outside the United States, until Data Zone US is available.

## What it deploys

| Resource | Purpose |
|---|---|
| Azure AI Services account (Foundry), with one project | Hosts the model; local keys disabled |
| Managed compute deployment (Global, preview) | The model on dedicated accelerators, billed every hour it runs |
| AI Gateway (Standard, preview) | The only endpoint for the model, with Entra ID access control |
| Connector gateway with the same name | Pairs the gateway with the [AI Gateway portal](https://ai.gateway.azure.com/ai-gateways) |
| Application Insights | Gateway traces |
| Log Analytics workspace | Stores gateway traces and Foundry diagnostic logs (or uses an existing workspace via `logAnalyticsWorkspaceId`; retention set by `logRetentionDays`, default 30 days) |
| Workbook "Start here" | Landing page in the Azure portal: model, cost, calls, failures and links |
| Cost Management budget | Monthly budget with alerts at 80% actual and 100% forecast spend |

The managed compute deployment needs a Foundry project when it is created. Without one it
reports success but returns 404 on every call, so the template creates the project first.

## Models

One model per deployment. The model and its hardware options come from
[`catalog.json`](catalog.json), which also generates the portal form.

| Model | Publisher | License | Hugging Face weights | Registry model |
|---|---|---|---|---|
| gpt-oss-20b | OpenAI | [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0) | [`openai/gpt-oss-20b`](https://huggingface.co/openai/gpt-oss-20b) | `openai--gpt-oss-20b` version 7 |
| Nemotron 3.5 Lightning 30B (NVFP4) | NVIDIA | [OpenMDW-1.1](https://openmdw.ai/license/1-1/) | [`nvidia/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-NVFP4`](https://huggingface.co/nvidia/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-NVFP4) | `nvidia--nvidia-nemotron-3.5-lightning-30b-a3b-nvfp4` version 3 |
| Muse Glimmer 30B | Meta | [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0) | [`meta-models/Muse-Glimmer-30B`](https://huggingface.co/meta-models/Muse-Glimmer-30B) | `meta-models--muse-glimmer-30b` version 2 |
| Gemma 4 31B | Google | [Apache 2.0](https://www.apache.org/licenses/LICENSE-2.0) | [`google/gemma-4-31B-it`](https://huggingface.co/google/gemma-4-31B-it) | `google--gemma-4-31b-it` version 7 |

## Cost

Managed compute bills every hour the deployment runs, whether or not it gets calls. The
rates are the Global per-accelerator-hour prices from the Azure retail prices API
(Foundry Models, Managed Compute, 2026-11-04): A100 80 GB 3.95 USD, H100 80 GB 7.91 USD,
MI300X 192 GB 7.91 USD. A month is 730 hours.

Azure AI Gateway (Standard) costs 500 USD a month per gateway (includes 10 million
requests, plus 20 USD per additional million; free up to 10,000 requests a month per
subscription, with paid billing starting 1 January 2027). Monitoring adds minimal cost
compared to compute and the gateway. For one instance:

| Model | `optionKey` | Hardware | Compute USD/hr | Compute USD/mo | AI Gateway USD/mo | Total USD/mo | Default budget (USD) |
|---|---|---|---|---|---|---|---|
| gpt-oss-20b | `a100` | 1 × NVIDIA A100 80 GB, 128K context | 3.95 | 2,884 | 500 | 3,384 | 3,800 |
| gpt-oss-20b | `h100` | 1 × NVIDIA H100 80 GB, 128K context | 7.91 | 5,775 | 500 | 6,275 | 7,000 |
| gpt-oss-20b | `mi300x` | 1 × AMD MI300X 192 GB, 128K context | 7.91 | 5,775 | 500 | 6,275 | 7,000 |
| Nemotron 3.5 Lightning 30B (NVFP4) | `a100` | 1 × NVIDIA A100 80 GB, 256K context | 3.95 | 2,884 | 500 | 3,384 | 3,800 |
| Nemotron 3.5 Lightning 30B (NVFP4) | `h100` | 1 × NVIDIA H100 80 GB, 256K context | 7.91 | 5,775 | 500 | 6,275 | 7,000 |
| Nemotron 3.5 Lightning 30B (NVFP4) | `2xa100` | 2 × NVIDIA A100 80 GB, 256K context | 7.90 | 5,767 | 500 | 6,267 | 6,900 |
| Nemotron 3.5 Lightning 30B (NVFP4) | `2xh100` | 2 × NVIDIA H100 80 GB, 256K context | 15.82 | 11,549 | 500 | 12,049 | 13,300 |
| Muse Glimmer 30B | `a100` | 1 × NVIDIA A100 80 GB, 64K context | 3.95 | 2,884 | 500 | 3,384 | 3,800 |
| Muse Glimmer 30B | `h100` | 1 × NVIDIA H100 80 GB, 64K context | 7.91 | 5,775 | 500 | 6,275 | 7,000 |
| Muse Glimmer 30B | `2xa100` | 2 × NVIDIA A100 80 GB, 128K context | 7.90 | 5,767 | 500 | 6,267 | 6,900 |
| Muse Glimmer 30B | `2xh100` | 2 × NVIDIA H100 80 GB, 128K context | 15.82 | 11,549 | 500 | 12,049 | 13,300 |
| Muse Glimmer 30B | `mi300x` | 1 × AMD MI300X 192 GB, 128K context | 7.91 | 5,775 | 500 | 6,275 | 7,000 |
| Gemma 4 31B | `a100` | 1 × NVIDIA A100 80 GB, 16K context | 3.95 | 2,884 | 500 | 3,384 | 3,800 |
| Gemma 4 31B | `h100` | 1 × NVIDIA H100 80 GB, 16K context | 7.91 | 5,775 | 500 | 6,275 | 7,000 |
| Gemma 4 31B | `2xa100` | 2 × NVIDIA A100 80 GB, 256K context | 7.90 | 5,767 | 500 | 6,267 | 6,900 |
| Gemma 4 31B | `2xh100` | 2 × NVIDIA H100 80 GB, 256K context | 15.82 | 11,549 | 500 | 12,049 | 13,300 |
| Gemma 4 31B | `mi300x` | 1 × AMD MI300X 192 GB, 256K context | 7.91 | 5,775 | 500 | 6,275 | 7,000 |

More instances multiply the compute cost; the 500 USD/month AI Gateway is per deployment. The budget defaults to `0`, which derives the monthly Cost Management budget as the estimated monthly total (compute + gateway) plus 10%, rounded up to the next 100. Set `monthlyBudget` to override it.

## Observability

- **Payload capture off by default:** `payloadCapture` defaults to `false`, so prompt and completion text is not stored in Application Insights. Traces keep timing, status, and sizes, and token counts come from Foundry metrics.
- **Foundry diagnostics:** Diagnostic settings (`allLogs` and `AllMetrics`) on the Foundry account send request logs and metrics to Log Analytics so Foundry request counts can be reconciled against AI Gateway counts to detect gateway bypass.
- **Log retention and central workspace:** Set `logRetentionDays` (30–730, default 30) to control retention on the workspace created by this template, or pass `logAnalyticsWorkspaceId` to send Application Insights traces and Foundry diagnostics to an existing central Log Analytics workspace or SIEM destination.
