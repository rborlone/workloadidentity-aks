# Azure SQL Database .NET 8 App - Workload Identity en AKS

Aplicación .NET 8 que se conecta de forma segura a **Azure SQL Database** usando **Workload Identity** en AKS (sin credenciales en el código ni en secrets).

## 🔐 Autenticación Segura

- **Workload Identity**: Vinculación segura entre pods K8s y Azure Managed Identity
- **DefaultAzureCredential**: Obtiene tokens automáticamente sin código de autenticación
- **Azure AD Tokens**: SQL Server valida tokens de Azure AD, no contraseñas

## 📋 Requisitos

- **AKS Cluster** con Workload Identity + OIDC Issuer habilitado
- **.NET 8 SDK** (desarrollo local)
- **Docker** (para construir imagen)
- **Azure SQL Database** configurada
- **Azure CLI** (`az login`)
- **kubectl** configurado

## 🚀 Deployment en AKS

### Configuración completa de Workload Identity

Sigue la guía: **[MANAGED-IDENTITY-SETUP.md](./MANAGED-IDENTITY-SETUP.md)**

Resumen rápido:
```bash
# 1. Instalar Workload Identity Webhook
TENANT_ID=$(az account show --query tenantId -o tsv)
helm repo add azure-workload-identity https://azure.github.io/azure-workload-identity/charts
helm install workload-identity-webhook azure-workload-identity/workload-identity-webhook \
    --namespace azure-workload-identity-system --create-namespace \
    --set azureTenantID="$TENANT_ID"

# 2. Crear Managed Identity
az identity create --resource-group "rg-aksrdn-dev-shared" --name "azuredb-app-identity"

# 3. Configurar Federated Credential
OIDC_URL=$(az aks show --resource-group "rg-aksrdn-dev-app" --name "aks-aksrdn-dev-01" \
    --query "oidcIssuerProfile.issuerUrl" -o tsv)
IDENTITY_CLIENT_ID=$(az identity show --resource-group "rg-aksrdn-dev-shared" \
    --name "azuredb-app-identity" --query clientId -o tsv)

az identity federated-credential create \
    --resource-group "rg-aksrdn-dev-shared" \
    --identity-name "azuredb-app-identity" \
    --name "azuredb-app-fed" \
    --issuer "$OIDC_URL" \
    --subject "system:serviceaccount:azuredb-app:azuredb-app-sa"

# 4. Deploy en K8s
kubectl create namespace azuredb-app
kubectl apply -k k8s/

# 5. Crear usuario en SQL Server (IMPORTANTE con tenant ID)
# SQL: CREATE USER [azuredb-app-identity@fdd4e90f-1d54-42e3-acab-3dda1445f241] FROM EXTERNAL PROVIDER;
```

## 🔗 Endpoints

- `GET /health` - Health check
- `GET /db-test` - Test conexión a BD (retorna fecha/hora del servidor)
- `GET /data` - Obtiene información del servidor SQL

```bash
curl http://<SERVICE_IP>:80/health
curl http://<SERVICE_IP>:80/db-test
curl http://<SERVICE_IP>:80/data
```

## 🛠️ Desarrollo Local

### Variables de entorno
```bash
export AZURE_SQL_SERVER="sqldbrednegociosdev.database.windows.net"
export AZURE_SQL_DATABASE="RNDESA"
```

### Ejecutar localmente
```bash
az login  # Autenticarse en Azure
dotnet restore
dotnet run
```

Acceso: `http://localhost:5000`

### Build y push a ACR
```bash
docker build -t acraksrdndev001.azurecr.io/azuredb-app:latest .
az acr login --name acraksrdndev001
docker push acraksrdndev001.azurecr.io/azuredb-app:latest
```

## 📁 Estructura del Proyecto

```
├── Program.cs                      # Entry point, configuración
├── DatabaseService.cs              # Lógica de conexión via DefaultAzureCredential
├── AzureDbApp.csproj              # Dependencias (.NET)
├── Dockerfile                      # Multi-stage build
├── k8s/                            # Manifiestos Kubernetes
│   ├── namespace.yaml              # Namespace azuredb-app
│   ├── configmap.yaml              # AZURE_SQL_SERVER, AZURE_SQL_DATABASE
│   ├── serviceaccount.yaml         # SA con anotación de Workload Identity
│   ├── deployment.yaml             # Deployment con label y env vars
│   ├── service.yaml                # LoadBalancer service
│   ├── hpa.yaml                    # Auto-scaling (opcional)
│   └── kustomization.yaml          # Orquestación
├── MANAGED-IDENTITY-SETUP.md       # Guía detallada de configuración
└── README.md                       # Este archivo
```

## 🔐 Cómo Funciona

1. **Workload Identity Webhook** inyecta variables de entorno en el pod:
   - `AZURE_CLIENT_ID` - Client ID de la Managed Identity
   - `AZURE_FEDERATED_TOKEN_FILE` - Ruta del token JWT
   - `AZURE_AUTHORITY_HOST` - Endpoint de Azure AD
   - `AZURE_TENANT_ID` - Tenant ID

2. **DefaultAzureCredential** (en DatabaseService.cs) automáticamente:
   - Lee las variables inyectadas
   - Obtiene token del archivo JWT
   - Canjea el token de Workload Identity por token de Azure AD
   - Asigna el token a `connection.AccessToken`

3. **SQL Server** valida el token de Azure AD y permite la conexión sin contraseña

## 🐛 Troubleshooting

### Error: `DefaultAzureCredential failed`
- Verificar que el Workload Identity Webhook está instalado: `kubectl get pods -n azure-workload-identity-system`
- Deletear pods para que webhook los inyecte: `kubectl delete pods --all -n azuredb-app`

### Error: `Login failed for user`
- Verificar que el usuario existe en SQL con el tenant ID: 
  ```sql
  SELECT * FROM sys.database_principals WHERE name LIKE '%azuredb-app%'
  ```
- El usuario debe incluir el tenant ID: `[azuredb-app-identity@tenant-id]`

### Error: Network timeout
- Verificar que NetworkPolicy no bloquea Azure AD: `kubectl get networkpolicy -n azuredb-app`
- Si existe, eliminar o permitir egress a `login.microsoftonline.com` puerto 443

### Error: Pod no arranca
- Revisar logs: `kubectl logs -f deployment/azuredb-app -n azuredb-app`
- Verificar eventos del pod: `kubectl describe pod <POD_NAME> -n azuredb-app`

## 📚 Referencias

- [Workload Identity en AKS](https://docs.microsoft.com/azure/aks/workload-identity-deploy-cluster)
- [Azure SQL Database AAD Auth](https://docs.microsoft.com/azure/azure-sql/database/authentication-aad)
- [DefaultAzureCredential](https://docs.microsoft.com/dotnet/api/azure.identity.defaultazurecredential)
- [MANAGED-IDENTITY-SETUP.md](./MANAGED-IDENTITY-SETUP.md) - Guía completa
