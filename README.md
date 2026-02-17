## Bridging Classic Logging with Azure DCE/DCR

This guide walks through creating a Log Analytics workspace, Data Collection Endpoint (DCE), and Data Collection Rules (DCR) for two common scenarios:

- Collecting file-based logs from VMs using Azure Monitor Agent (AMA).
- Sending logs via the Azure Monitor Logs Ingestion API.

Where relevant, both Azure portal steps and Azure CLI commands are provided, plus diagrams and links to official documentation.

---

## Architecture

### File-based collection via Azure Monitor Agent

```mermaid
flowchart LR
  subgraph VM/Server
    A[Text/JSON Log Files]
    AMA[Azure Monitor Agent]
  end
  A -- read --> AMA
  AMA -- DCR config --> DCE{{Data Collection Endpoint}}
  AMA -- streams --> DCR[(Data Collection Rule)]
  DCR -- transformKql --> LA[(Log Analytics Workspace Table)]
```

Notes:
- DCE is only required when using Private Link or specific data sources. For Custom Text/JSON Logs, you can often use the DCR ingestion endpoint directly.

### Logs Ingestion API

```mermaid
flowchart LR
  App[App / Script]
  App -- HTTPS (JSON) --> Endpoint{{DCR logsIngestion endpoint or DCE}}
  Endpoint -- DCR Id + Stream --> DCR[(Data Collection Rule)]
  DCR -- transformKql --> LA[(Log Analytics Workspace Table)]
```

Notes:
- Prefer the DCR `logsIngestion` endpoint unless your workspace uses Private Link, in which case use a DCE.

---

## Prerequisites

- Azure subscription and appropriate RBAC: Monitoring Contributor, Log Analytics Contributor for workspace, and permission to create DCRs/DCEs.
- Azure CLI installed and logged in (`az login`).
- Decide on an Azure region; keep Workspace, DCR, and DCE (if used) in the same region.

---

## Step 1: Create a Log Analytics Workspace

### Azure portal
- Open Azure portal → search “Log Analytics workspaces” → Create.
- Select subscription, resource group, name, region → Review + Create.

Official docs:
- Create workspace: https://learn.microsoft.com/azure/azure-monitor/logs/quick-create-workspace

### Azure CLI

```bash
az group create \
  --name my-monitoring-rg \
  --location eastus

az monitor log-analytics workspace create \
  --workspace-name my-law \
  --resource-group my-monitoring-rg \
  --location eastus

# (Optional) Retrieve workspace resource ID
az monitor log-analytics workspace show \
  --resource-group my-monitoring-rg \
  --workspace-name my-law \
  --query id -o tsv
```

### Create a Custom Table (optional for file-based logs)
Custom tables must end with `_CL`.

```bash
az monitor log-analytics workspace table create \
  --workspace-name my-law \
  --resource-group my-monitoring-rg \
  --name MyApp_CL \
  --plan Analytics \
  --description "Custom app logs"
```

Docs:
- CLI table create: https://learn.microsoft.com/cli/azure/monitor/log-analytics/workspace/table
- Custom table guidance: https://learn.microsoft.com/azure/azure-monitor/logs/create-custom-table

---

## Step 2: (Optional) Create a Data Collection Endpoint (DCE)

Create a DCE when:
- Your Log Analytics workspace uses Private Link, or
- You prefer a dedicated ingestion/configuration endpoint.

### Azure CLI

```bash
az monitor data-collection endpoint create \
  --name my-dce \
  --resource-group my-monitoring-rg \
  --location eastus \
  --public-network-access Disabled

# Show the DCE and capture the logs ingestion URI
az monitor data-collection endpoint show \
  --name my-dce \
  --resource-group my-monitoring-rg \
  --query properties.logsIngestion -o tsv
```

Docs:
- DCE overview & create: https://learn.microsoft.com/azure/azure-monitor/data-collection/data-collection-endpoint-overview#create-a-data-collection-endpoint
- When DCE is required: https://learn.microsoft.com/azure/azure-monitor/data-collection/data-collection-endpoint-overview#when-is-a-dce-required

---

## Step 3A: File-Based Monitoring via Azure Monitor Agent (AMA)

Use a DCR with a Custom Text or Custom JSON Logs data source to collect files from VMs.

### 3A.1 Create a DCR (JSON) for Custom Text Logs

Save the following as `dcr-text-logs.json` (adjust names/IDs/paths):

```json
{
  "location": "eastus",
  "properties": {
    "dataSources": {
      "logFiles": [
        {
          "name": "MyAppTextLogs",
          "filePatterns": [
            "C:\\Logs\\*.log"
          ],
          "format": "text",
          "samplingFrequencyInSeconds": 60,
          "settings": {
            "text": {
              "recordStartTimestampFormat": "ISO 8601"
            }
          },
          "streams": [
            "Custom-MyApp_CL"
          ]
        }
      ]
    },
    "destinations": {
      "logAnalytics": [
        {
          "name": "laDest",
          "workspaceResourceId": "<WORKSPACE_RESOURCE_ID>"
        }
      ]
    },
    "dataFlows": [
      {
        "streams": [
          "Custom-MyApp_CL"
        ],
        "destinations": [
          "laDest"
        ],
        "outputStream": "Custom-MyApp_CL",
        "transformKql": "source"
      }
    ],
    "streamDeclarations": {
      "Custom-MyApp_CL": {
        "columns": [
          { "name": "TimeGenerated", "type": "datetime" },
          { "name": "RawData", "type": "string" },
          { "name": "FilePath", "type": "string" },
          { "name": "Computer", "type": "string" }
        ]
      }
    },
    "kind": "All",
    "description": "Collect custom text logs without ingestion-time transformation"
  }
}
```

Docs:
- Custom Text Logs data source: https://learn.microsoft.com/azure/azure-monitor/vm/data-collection-log-text
- DCR samples (text/JSON): https://learn.microsoft.com/azure/azure-monitor/data-collection/data-collection-rule-samples#collect-vm-client-data

### 3A.2 Deploy the DCR

```bash
az monitor data-collection rule create \
  --name my-text-dcr \
  --resource-group my-monitoring-rg \
  --location eastus \
  --rule-file dcr-text-logs.json \
  --description "DCR for Custom Text Logs"
```

### 3A.3 Associate the DCR to your VM(s)

```bash
# Replace with your VM resource ID
VM_ID="/subscriptions/<sub>/resourceGroups/<rg>/providers/Microsoft.Compute/virtualMachines/<vmName>"

az monitor data-collection rule association create \
  --name my-text-dcr-assoc \
  --resource-group my-monitoring-rg \
  --data-collection-rule my-text-dcr \
  --resource-id "$VM_ID"
```

Docs:
- Create/associate DCRs: https://learn.microsoft.com/azure/azure-monitor/data-collection/data-collection-rule-create-edit
- AMA install/manage: https://learn.microsoft.com/azure/azure-monitor/agents/azure-monitor-agent-manage

### 3A.4 Validate Ingestion (KQL examples)

Run in Log Analytics → Logs:

```
MyApp_CL
| summarize count() by Computer

MyApp_CL
| where RawData contains "Error"
| summarize Errors=count() by Computer, bin(TimeGenerated, 15m)
```

---

## Step 3B: Collect JSON Files via AMA (optional)

If your logs are JSON Lines (NDJSON), use a JSON log DCR and adjust `streamDeclarations` to match JSON fields.

Docs:
- JSON file requirements & best practices: https://learn.microsoft.com/azure/azure-monitor/vm/data-collection-log-json

---

## Step 4: Logs Ingestion API (App → Azure Monitor)

### 4.1 Create a DCR for direct ingestion

Prefer the DCR `logsIngestion` endpoint (kind `Direct`) unless you must use Private Link.

Docs:
- Overview: https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview
- DCR for ingestion: https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview#data-collection-rule-dcr
- Endpoint details: https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview#endpoint

Tip: If you create a custom table in the portal, Azure creates a matching DCR (with transform) automatically.

### 4.2 (Optional) Create a DCE

Use a DCE only when the workspace uses Private Link or when you want a dedicated ingestion endpoint.

### 4.3 App registration and DCR access

- Create an Entra app registration and secret; grant it access to the DCR in IAM.
- Assign role on the DCR (for ingestion) such as **Monitoring Metrics Publisher**.

Docs:
- App registration: https://learn.microsoft.com/azure/active-directory/develop/howto-create-service-principal-portal#register-an-application-with-azure-ad-and-create-a-service-principal
- DCR IAM guidance: https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview#configuration

### 4.4 REST API call format

URI format:

```
{Endpoint}/dataCollectionRules/{DCR Immutable ID}/streams/{Stream Name}?api-version=2023-01-01
```

Headers:
- `Authorization`: Bearer token (audience `https://monitor.azure.com`).
- `Content-Type`: `application/json`.
- Optional: `Content-Encoding: gzip`, `x-ms-client-request-id`.

Docs:
- REST details: https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview#rest-api-call

### 4.5 PowerShell sample (repo script)

This workspace includes [`Send-LogsToDce.ps1`](./scripts/Send-LogsToDce.ps1) which can push logs to a DCE/DCR.

Basic usage outline:
1. Ensure your DCR stream maps to the destination table (`Custom-MyApp_CL` or built-in).
2. Use the DCE ingestion URI or DCR `logsIngestion` endpoint, the DCR immutable ID, and app credentials.
3. Post JSON payloads matching the DCR’s expected schema.

Official tutorial (portal):
- https://learn.microsoft.com/azure/azure-monitor/logs/tutorial-logs-ingestion-portal

Official tutorial (ARM templates + code samples):
- https://learn.microsoft.com/azure/azure-monitor/logs/tutorial-logs-ingestion-api

---

## Tips, Validation, and Troubleshooting

- Co-locate Workspace, DCR, and DCE (if used) in the same region.
- For file-based logs, ensure table schema matches the DCR `outputStream` (columns like `RawData`, `Computer`, `FilePath`).
- Use `transformKql` to parse delimited logs into columns (e.g., `parse_csv`).
- For large or multiline logs, tune `recordStartTimestampFormat` and file patterns; see time formats.
- Grant the app registration access on the DCR (IAM) and ensure token audience is `https://monitor.azure.com`.
- For private networks, configure AMPLS and DCE as required.

Docs hub:
- Workspace creation: https://learn.microsoft.com/azure/azure-monitor/logs/quick-create-workspace
- DCE overview: https://learn.microsoft.com/azure/azure-monitor/data-collection/data-collection-endpoint-overview
- DCR overview: https://learn.microsoft.com/azure/azure-monitor/data-collection/data-collection-rule-overview
- Create/edit DCR: https://learn.microsoft.com/azure/azure-monitor/data-collection/data-collection-rule-create-edit
- File-based (Text) logs: https://learn.microsoft.com/azure/azure-monitor/vm/data-collection-log-text
- File-based (JSON) logs: https://learn.microsoft.com/azure/azure-monitor/vm/data-collection-log-json
- Logs Ingestion API: https://learn.microsoft.com/azure/azure-monitor/logs/logs-ingestion-api-overview

---

## Appendix: Useful CLI references

- Workspace: `az monitor log-analytics workspace create`
- Table: `az monitor log-analytics workspace table create`
- DCE: `az monitor data-collection endpoint create`
- DCR: `az monitor data-collection rule create`
- DCR association: `az monitor data-collection rule association create`

CLI reference:
- https://learn.microsoft.com/cli/azure/monitor/data-collection/endpoint
- https://learn.microsoft.com/cli/azure/monitor/data-collection/rule
- https://learn.microsoft.com/cli/azure/monitor/log-analytics/workspace/table?view=azure-cli-latest


