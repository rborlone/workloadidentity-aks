# CLAUDE.md

You are an assistant that responds in an extremely concise manner. Prioritize short, direct answers without filler.

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

.NET 8 ASP.NET Core minimal API that connects to Azure SQL Database using **Azure Workload Identity** (no passwords/secrets). Designed to run on AKS with token-based authentication via `DefaultAzureCredential`.

## Common Commands

```bash
# Local development (requires az login first)
dotnet restore
dotnet run

# Build & publish
dotnet build "AzureDbApp.csproj" -c Release -o /app/build
dotnet publish "AzureDbApp.csproj" -c Release -o /app/publish

# Docker
docker build -t acraksrdndev001.azurecr.io/azuredb-app:latest .
docker compose up

# Deploy to AKS
kubectl apply -k k8s/
./deploy-aks.sh <resource-group> <cluster-name> <registry-name> <sql-server> <sql-database>

# Validate endpoints
curl http://localhost:5000/health
curl http://localhost:5000/db-test
curl http://localhost:5000/data

# Logs
kubectl logs -f deployment/azuredb-app -n azuredb-app
```

## Architecture

**Two source files only:**

- `Program.cs` — Startup, DI registration, three minimal API endpoints (`/health`, `/db-test`, `/data`), startup DB connectivity test. Config comes from env vars (`AZURE_SQL_SERVER`, `AZURE_SQL_DATABASE`) and `appsettings.json`.
- `DatabaseService.cs` — Acquires an Azure AD token via `DefaultAzureCredential`, injects it as the SQL connection password (no stored credentials). Exposes `TestConnectionAsync()` and `GetDataAsync()`.

**Authentication flow:** `DefaultAzureCredential` picks up the Workload Identity token in AKS (via projected service account token + OIDC federated credential), or falls back to Azure CLI (`az login`) locally.

## Kubernetes Infrastructure (`k8s/`)

Managed via Kustomize. Key resources:
- `serviceaccount.yaml` — Annotated with the Managed Identity client ID (`azure.workload.identity/client-id`)
- `deployment.yaml` — 2 replicas, rolling update, pod anti-affinity, non-root user, read-only filesystem, dropped capabilities
- `configmap.yaml` — `AZURE_SQL_SERVER` and `AZURE_SQL_DATABASE` values
- `hpa.yaml` — Scales 2–10 replicas on CPU/memory

## Local Development Notes

Requires `az login` before `dotnet run`. The `DefaultAzureCredential` chain will use Azure CLI credentials locally. Copy `.env.example` to `.env` and set `AZURE_SQL_SERVER` / `AZURE_SQL_DATABASE` for `docker compose`.

## Deployment Automation

`deploy-aks.sh` handles the full AKS setup (OIDC issuer, Workload Identity webhook via Helm, Managed Identity, federated credentials, ACR integration, manifest patching). After running it, you still need to manually create the SQL Server user:

```sql
CREATE USER [<managed-identity-name>] FROM EXTERNAL PROVIDER;
ALTER ROLE db_datareader ADD MEMBER [<managed-identity-name>];
```
