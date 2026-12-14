# Sovereign AI reference infrastructure

Deployable reference infrastructure templates for Sovereign AI deployments. Each folder contains one deployment pattern on one cloud.

| Pattern | Cloud | Template | Deploy |
|---|---|---|---|
| Frontier models on public cloud | Azure | [provider-models-public-cloud/azure](provider-models-public-cloud/azure/README.md) | [![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fbrk-oss%2Fsovereign-ai-infra%2Fmain%2Fprovider-models-public-cloud%2Fazure%2Fazuredeploy.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2Fbrk-oss%2Fsovereign-ai-infra%2Fmain%2Fprovider-models-public-cloud%2Fazure%2FcreateUiDefinition.json) |
| Open weight models on public cloud | Azure | [open-weight-models-public-cloud/azure](open-weight-models-public-cloud/azure/README.md) | [![Deploy to Azure](https://aka.ms/deploytoazurebutton)](https://portal.azure.com/#create/Microsoft.Template/uri/https%3A%2F%2Fraw.githubusercontent.com%2Fbrk-oss%2Fsovereign-ai-infra%2Fmain%2Fopen-weight-models-public-cloud%2Fazure%2Fazuredeploy.json/createUIDefinitionUri/https%3A%2F%2Fraw.githubusercontent.com%2Fbrk-oss%2Fsovereign-ai-infra%2Fmain%2Fopen-weight-models-public-cloud%2Fazure%2FcreateUiDefinition.json) |

## Templates

- **Frontier models on public cloud (Azure)** — Provider-hosted frontier models in Microsoft Foundry behind a single AI Gateway endpoint with Entra ID access control, Application Insights traces, a Start here workbook, and a monthly budget. See [provider-models-public-cloud/azure/README.md](provider-models-public-cloud/azure/README.md).
- **Open weight models on public cloud (Azure)** — A pinned open-weight model (`gpt-oss-20b`, Nemotron 3.5 Lightning 30B, Muse Glimmer 30B, or Gemma 4 31B) on dedicated accelerators in Microsoft Foundry managed compute behind an AI Gateway, with cost-aware portal selection and stop-billing cleanup. See [open-weight-models-public-cloud/azure/README.md](open-weight-models-public-cloud/azure/README.md).

These templates contain no secrets. Credentials are created inside your subscription at deploy time.

## License

This repository is licensed under the [MIT License](LICENSE).
