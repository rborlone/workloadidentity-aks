# Configuración Detallada de Managed Identity

Guía paso a paso sobre cómo crear y configurar Managed Identity para la app en AKS.

## 🔍 ¿Qué es Managed Identity?

**Managed Identity** es la forma segura de autenticar en Azure sin usar credenciales:

```
┌─────────────────────────────────────────────────────────┐
│ Pod en AKS                                              │
│ ┌──────────────────────────────────────────────────┐   │
│ │ DefaultAzureCredential                           │   │
│ │ 1. Lee variables de entorno                      │   │
│ │ 2. Obtiene token vía Workload Identity           │   │
│ │ 3. Envía token a SQL Server                      │   │
│ └──────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────┘
                           ↓
┌─────────────────────────────────────────────────────────┐
│ Workload Identity (OpenID Connect)                      │
│ Pod ServiceAccount ←→ Managed Identity                  │
└─────────────────────────────────────────────────────────┘
                           ↓
┌─────────────────────────────────────────────────────────┐
│ Azure SQL Database                                      │
│ ✅ Token validado                                       │
│ ✅ Usuario creado desde Managed Identity               │
└─────────────────────────────────────────────────────────┘
```

## 📋 Requisitos previos

Antes de empezar, asegúrate de tener:

```bash
# 1. Azure CLI
az --version

# 2. kubectl
kubectl version --client

# 3. AKS Cluster con Workload Identity HABILITADO
az aks show --resource-group myRG --name myCluster \
    --query "oidcIssuerProfile.issuerUrl" -o tsv
```

Si tu cluster NO tiene Workload Identity:
```bash
az aks update --resource-group myRG --name myCluster \
    --enable-workload-identity \
    --enable-oidc-issuer
```

## 🔧 Pasos detallados

### ⚠️ Paso 0: Instalar Workload Identity Webhook (CRÍTICO)

**Sin este webhook, las variables de Workload Identity NO se inyectarán en los pods.**

```bash
# 1. Agregar repositorio Helm
helm repo add azure-workload-identity https://azure.github.io/azure-workload-identity/charts
helm repo update

# 2. Obtener el Tenant ID
TENANT_ID=$(az account show --query tenantId -o tsv)
echo "Tenant ID: $TENANT_ID"

# 3. Instalar el webhook
helm install workload-identity-webhook azure-workload-identity/workload-identity-webhook \
    --namespace azure-workload-identity-system \
    --create-namespace \
    --set azureTenantID="$TENANT_ID"

# 4. Verificar que está corriendo
kubectl get pods -n azure-workload-identity-system
```

**Output esperado:**
```
NAME                                                  READY   STATUS    RESTARTS   AGE
azure-wi-webhook-controller-manager-xxxxxxx-xxxxx   1/1     Running   0          10s
azure-wi-webhook-controller-manager-xxxxxxx-xxxxx   1/1     Running   0          10s
```

⏳ **Esperar ~30 segundos** antes de continuar con los siguientes pasos.

---

### Paso 1: Crear la Managed Identity

```bash
# Variables
RESOURCE_GROUP="myResourceGroup"
IDENTITY_NAME="azuredb-app-identity"

# Crear
az identity create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$IDENTITY_NAME"

# Verificar
az identity show \
    --resource-group "$RESOURCE_GROUP" \
    --name "$IDENTITY_NAME"
```

**Output esperado:**
```json
{
  "clientId": "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx",
  "id": "/subscriptions/.../resourcegroups/myRG/providers/Microsoft.ManagedIdentity/userAssignedIdentities/azuredb-app-identity",
  "location": "eastus",
  "name": "azuredb-app-identity",
  "principalId": "yyyyyyyy-yyyy-yyyy-yyyy-yyyyyyyyyyyy",
  "resourceGroup": "myRG",
  "systemData": null,
  "tags": {},
  "tenantId": "zzzzzzzz-zzzz-zzzz-zzzz-zzzzzzzzzzzz",
  "type": "Microsoft.ManagedIdentity/userAssignedIdentities"
}
```

**Guarda estos valores:**
```bash
export IDENTITY_CLIENT_ID="xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
export IDENTITY_PRINCIPAL_ID="yyyyyyyy-yyyy-yyyy-yyyy-yyyyyyyyyyyy"
```

### Paso 2: Obtener el OIDC Issuer URL

⚠️ **El nombre del cluster puede no ser exactamente como lo creas.** Verifica primero:

```bash
# Listar clusters para obtener el nombre real
az aks list --query "[].{name:name, resourceGroup:resourceGroup}" -o table
```

Luego obtén la URL:

```bash
CLUSTER_NAME="aks-aksrdn-dev-01"  # ← Reemplaza con el nombre real de tu cluster
RESOURCE_GROUP="rg-aksrdn-dev-app"  # ← Reemplaza con el RG real

OIDC_ISSUER_URL=$(az aks show \
    --resource-group "$RESOURCE_GROUP" \
    --name "$CLUSTER_NAME" \
    --query "oidcIssuerProfile.issuerUrl" -o tsv)

echo "OIDC URL: $OIDC_ISSUER_URL"
```

**Output esperado:**
```
OIDC URL: https://eastus.oic.prod-aks.azure.com/xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx/
```

### Paso 3: Crear Federated Credential

El federated credential vincula:
- **Pod ServiceAccount** en Kubernetes → **Managed Identity** en Azure

```bash
IDENTITY_NAME="azuredb-app-identity"
RESOURCE_GROUP="myResourceGroup"

az identity federated-credential create \
    --resource-group "$RESOURCE_GROUP" \
    --identity-name "$IDENTITY_NAME" \
    --name "azuredb-app-fed" \
    --issuer "$OIDC_ISSUER_URL" \
    --subject "system:serviceaccount:azuredb-app:azuredb-app-sa"
```

**El `--subject` significa:**
```
system:serviceaccount:<NAMESPACE>:<SERVICE_ACCOUNT_NAME>
                     └────┬─────┘ └──────┬────────┘
                          │             │
                    azuredb-app      azuredb-app-sa
```

**Verificar:**
```bash
az identity federated-credential show \
    --resource-group "$RESOURCE_GROUP" \
    --identity-name "$IDENTITY_NAME" \
    --name "azuredb-app-fed"
```

### Paso 4: Crear ServiceAccount en Kubernetes

El ServiceAccount debe tener una anotación con el Client ID real (no placeholder):

```bash
# Obtener el Client ID de la Managed Identity
IDENTITY_CLIENT_ID=$(az identity show \
    --resource-group "$RESOURCE_GROUP" \
    --name "$IDENTITY_NAME" \
    --query clientId -o tsv)

echo "Client ID: $IDENTITY_CLIENT_ID"

# Opción A: Editar serviceaccount.yaml con el valor real y aplicar
# (Reemplaza "IDENTITY_CLIENT_ID_AQUI" con el valor de $IDENTITY_CLIENT_ID)

# Opción B: Aplicar y luego anotar (sin editar archivos)
kubectl create namespace azuredb-app --dry-run=client -o yaml | kubectl apply -f -

kubectl create serviceaccount azuredb-app-sa -n azuredb-app --dry-run=client -o yaml | kubectl apply -f -

kubectl annotate serviceaccount azuredb-app-sa \
    azure.workload.identity/client-id="$IDENTITY_CLIENT_ID" \
    -n azuredb-app --overwrite
```

**Verificar:**
```bash
kubectl get serviceaccount azuredb-app-sa -n azuredb-app -o yaml
# Debe mostrar la anotación con el Client ID correcto
```

### Paso 5: Habilitar Workload Identity en el Pod

El Deployment debe tener:
1. El label `azure.workload.identity/use: "true"`
2. El ServiceAccount correcto
3. Las variables de entorno configuradas via ConfigMaps

⚠️ **IMPORTANTE**: `AZURE_TENANT_ID` NO debe obtenerse de una anotación inexistente. Usar un ConfigMap en su lugar.

**Crear el ConfigMap con AZURE_TENANT_ID:**
```bash
TENANT_ID=$(az account show --query tenantId -o tsv)

kubectl create configmap azure-identity-config \
    --from-literal=AZURE_TENANT_ID="$TENANT_ID" \
    -n azuredb-app --dry-run=client -o yaml | kubectl apply -f -
```

**Configuración correcta del Deployment:**
```yaml
spec:
  template:
    metadata:
      labels:
        azure.workload.identity/use: "true"  # ← Importante
    spec:
      serviceAccountName: azuredb-app-sa      # ← Importante
      containers:
      - name: azuredb-app
        image: acraksrdndev001.azurecr.io/azuredb-app:latest
        envFrom:
        - configMapRef:
            name: azuredb-app-config      # ← Tiene AZURE_SQL_SERVER, AZURE_SQL_DATABASE, etc.
        - configMapRef:
            name: azure-identity-config   # ← Tiene AZURE_TENANT_ID
        env: {}  # No agregar AZURE_TENANT_ID con fieldRef — eso causa que quede vacío
```

**Aplicar:**
```bash
kubectl apply -f k8s/deployment.yaml

# Si los pods no se actualizan después de 10 segundos, forzar delete:
kubectl delete pods --all -n azuredb-app
```

### Paso 6: Verificar la vinculación

```bash
# Ver pods
kubectl get pods -n azuredb-app

# Ver logs para confirmar que obtuvo el token
kubectl logs -f <POD_NAME> -n azuredb-app

# Buscar algo como:
# "✓ Database connection test successful"
```

### Paso 7: Crear el usuario en SQL Server

Ahora configura SQL Server para aceptar la Managed Identity.

**Opción A: Usando Azure Portal**

1. Ir a Azure Portal → SQL Server
2. Seleccionar "Azure Active Directory admin"
3. Establecer un usuario AD (puede ser tu usuario o un grupo)
4. Guardar

**Opción B: Usando SSMS o SQL Editor**

Conectar con credenciales de admin (Azure AD o SQL) y ejecutar:

```sql
-- Crear usuario desde Managed Identity
CREATE USER [azuredb-app-identity] FROM EXTERNAL PROVIDER;

-- Opción 1: Dar roles predefinidos
ALTER ROLE db_reader ADD MEMBER [azuredb-app-identity];
ALTER ROLE db_writer ADD MEMBER [azuredb-app-identity];

-- Opción 2: Dar permisos específicos
GRANT SELECT ON dbo.YourTable TO [azuredb-app-identity];
GRANT INSERT, UPDATE, DELETE ON dbo.YourTable TO [azuredb-app-identity];
```

**Verificar el usuario fue creado:**
```sql
SELECT * FROM sys.database_principals 
WHERE name = 'azuredb-app-identity';
```

## 🌐 Paso 8: Configurar Firewall de Azure SQL Server

⚠️ **CRÍTICO**: Aunque la autenticación funcione, SQL Server tiene un firewall de red que bloquea conexiones desde AKS por defecto.

**Verificar el error actual:**
```bash
kubectl logs <POD_NAME> -n azuredb-app | grep -i "network\|connection"
# Si ves: "A network-related or instance-specific error occurred"
# Entonces es un problema de firewall, no de autenticación
```

### Opción A: Permitir IPs del AKS (más simple, para desarrollo)

```bash
# 1. Obtener las IPs de salida (outbound IPs) del cluster
AKS_RESOURCE_GROUP="rg-aksrdn-dev-app"
CLUSTER_NAME="aks-aksrdn-dev-01"

# Obtener los IDs de las IPs públicas
OUTBOUND_IPS=$(az aks show \
    --resource-group "$AKS_RESOURCE_GROUP" \
    --name "$CLUSTER_NAME" \
    --query "networkProfile.loadBalancerProfile.effectiveOutboundIPs[].id" -o tsv)

# Convertir IDs a direcciones IP
for IP_ID in $OUTBOUND_IPS; do
  OUTBOUND_IP=$(az network public-ip show --ids "$IP_ID" --query ipAddress -o tsv)
  echo "IP Outbound: $OUTBOUND_IP"
done

# 2. Agregar regla de firewall en SQL Server
SQL_RESOURCE_GROUP="rg-aksrdn-dev-shared"  # ← Reemplaza con RG real
SQL_SERVER_NAME="sqldbrednegociosdev"       # ← Reemplaza con nombre real del servidor

# Agregar cada IP a las reglas de firewall
for IP_ID in $OUTBOUND_IPS; do
  OUTBOUND_IP=$(az network public-ip show --ids "$IP_ID" --query ipAddress -o tsv)
  
  # Obtener el nombre de la IP pública
  IP_NAME=$(az network public-ip show --ids "$IP_ID" --query name -o tsv)
  
  az sql server firewall-rule create \
      --resource-group "$SQL_RESOURCE_GROUP" \
      --server "$SQL_SERVER_NAME" \
      --name "AllowAKS-$IP_NAME" \
      --start-ip-address "$OUTBOUND_IP" \
      --end-ip-address "$OUTBOUND_IP"
done

# 3. Verificar que las reglas fueron creadas
az sql server firewall-rule list \
    --resource-group "$SQL_RESOURCE_GROUP" \
    --server "$SQL_SERVER_NAME"
```

### Opción B: Usar Private Endpoint (recomendado para producción)

Private Endpoint elimina IPs públicas y es más seguro:
- Requiere una **Private DNS Zone** vinculada a la VNet del AKS
- No requiere reglas de firewall (solo control de acceso via VNet)
- Se configura en Azure Portal o via CLI

⏳ **Si usas Opción A**: Esperar ~1 minuto para que el firewall se aplique, luego eliminar y recrear los pods.

---

## 🔐 Permisos necesarios en Azure

Para que la Managed Identity funcione, necesita permisos en:

### 1. SQL Server (ya configurado en Paso 7)

```sql
CREATE USER [azuredb-app-identity] FROM EXTERNAL PROVIDER;
ALTER ROLE db_reader ADD MEMBER [azuredb-app-identity];
-- O si necesitas write: ALTER ROLE db_writer ADD MEMBER [azuredb-app-identity];
-- O si necesitas permisos totales: ALTER ROLE db_owner ADD MEMBER [azuredb-app-identity];
```

### 2. ACR (Azure Container Registry) - Opcional

Si el AKS no está vinculado al ACR:

```bash
ACR_ID=$(az acr show \
    --resource-group "$RESOURCE_GROUP" \
    --name "$REGISTRY_NAME" \
    --query id -o tsv)

az role assignment create \
    --assignee "$IDENTITY_PRINCIPAL_ID" \
    --role acrpull \
    --scope "$ACR_ID"
```

## 🧪 Pruebas

### Test 1: Verificar que el pod obtiene el token

```bash
# Entrar en el pod
kubectl exec -it <POD_NAME> -n azuredb-app -- /bin/bash

# Dentro del pod, ejecutar:
curl -s http://localhost:8080/db-test

# Debería responder:
# {"message":"Database connection successful","data":"2026-04-20 15:30:45.123"}
```

### Test 2: Ver variables de entorno

```bash
kubectl exec -it <POD_NAME> -n azuredb-app -- env | grep AZURE
```

**Esperado:**
```
AZURE_FEDERATED_TOKEN_FILE=/var/run/secrets/workload.azure.com/token
AZURE_AUTHORITY_HOST=https://login.microsoftonline.com/
AZURE_CLIENT_ID=xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
```

### Test 3: Verificar token en el pod

```bash
kubectl exec -it <POD_NAME> -n azuredb-app -- cat /var/run/secrets/workload.azure.com/token | head -c 100
```

Debería mostrar un token JWT (algo como `eyJhbGciOiJS...`)

## 🐛 Troubleshooting

### Error: "DefaultAzureCredential failed to obtain a token" + "WorkloadIdentityCredential authentication unavailable"

**Causa más frecuente:** El Workload Identity Webhook no está instalado.

**Solución:**
```bash
# Verificar que el webhook está corriendo
kubectl get pods -n azure-workload-identity-system

# Si no hay pods, instalar el webhook (ver Paso 0)
# Si hay pods, los pasos anteriores tienen que ser revisados

# Recrear los pods para que el webhook los inyecte:
kubectl delete pods --all -n azuredb-app
```

---

### Error: "The workload options are not fully configured"

**Causa:** Las variables de Workload Identity (`AZURE_CLIENT_ID`, `AZURE_FEDERATED_TOKEN_FILE`) no se están inyectando.

**Razones:**
1. Webhook no está instalado (ver arriba)
2. Pod fue creado antes de instalar el webhook
3. El pod no tiene el label `azure.workload.identity/use: "true"`
4. El ServiceAccount no tiene la anotación `azure.workload.identity/client-id`

**Verificar:**
```bash
POD=<POD_NAME>

# 1. ¿Pod tiene el label?
kubectl get pod $POD -n azuredb-app -o jsonpath='{.metadata.labels.azure\.workload\.identity/use}'
# Debería mostrar: true

# 2. ¿ServiceAccount tiene la anotación?
kubectl get sa azuredb-app-sa -n azuredb-app -o jsonpath='{.metadata.annotations.azure\.workload\.identity/client-id}'
# Debería mostrar un UUID

# 3. ¿Las variables están en el pod?
kubectl exec -it $POD -n azuredb-app -- env | grep -E "AZURE_CLIENT_ID|AZURE_FEDERATED_TOKEN_FILE"
# Debería mostrar ambas variables

# Si faltan: Deletear el pod para que el webhook lo inyecte
kubectl delete pod $POD -n azuredb-app
```

---

### Error: "AZURE_TENANT_ID not configured"

**Causa:** El ConfigMap `azure-identity-config` no existe o el pod no lo está recibiendo.

**Solución:**
```bash
# 1. Crear el ConfigMap
TENANT_ID=$(az account show --query tenantId -o tsv)
kubectl create configmap azure-identity-config \
    --from-literal=AZURE_TENANT_ID="$TENANT_ID" \
    -n azuredb-app --dry-run=client -o yaml | kubectl apply -f -

# 2. Verificar que existe
kubectl get configmap azure-identity-config -n azuredb-app -o yaml

# 3. Asegurarse de que el deployment lo referencia:
kubectl get deployment azuredb-app -n azuredb-app -o yaml | grep -A5 "envFrom:"

# 4. Si falta, editar el deployment:
kubectl edit deployment azuredb-app -n azuredb-app
# Agregar en spec.template.spec.containers[0]:
# envFrom:
# - configMapRef:
#     name: azure-identity-config

# 5. Forzar recreación de pods
kubectl delete pods --all -n azuredb-app
```

---

### Error: "AZURE_SQL_SERVER not configured"

**Causa:** El ConfigMap `azuredb-app-config` no está siendo inyectado.

**Razón frecuente:** El YAML del deployment tiene dos `envFrom` con duplicados o estructura mal formada.

**Verificar y arreglar:**
```bash
# Ver el deployment actual
kubectl get deployment azuredb-app -n azuredb-app -o yaml | grep -A10 "envFrom:"

# Estructura correcta debe ser:
# envFrom:
# - configMapRef:
#     name: azuredb-app-config
# - configMapRef:
#     name: azure-identity-config

# Si hay duplicados o está mal, editar:
kubectl edit deployment azuredb-app -n azuredb-app

# Luego forzar delete de pods:
kubectl delete pods --all -n azuredb-app
```

---

### Error: "Identity not found" + "A network-related or instance-specific error occurred"

Este es un error compuesto. Significa:
- Autenticación con Workload Identity: **FALLIDA** (no llegó a SQL)
- Causa: Falta configuración de red (firewall)

**Solución:** Seguir Paso 8 (Configurar Firewall de Azure SQL Server)

---

### Error: "A network-related or instance-specific error occurred while establishing a connection to SQL Server"

**Causa:** La conexión de red nunca se estableció. El pod NO puede alcanzar `sqldbrednegociosdev.database.windows.net:1433`.

**Razones:**
1. **Firewall de Azure SQL Server** bloquea el tráfico desde AKS (más común)
2. **NetworkPolicy de Kubernetes** bloquea egress
3. **DNS** no resuelve el hostname
4. **Problema de red VNet/peering**

**Diagnóstico:**
```bash
POD=<POD_NAME>

# 1. ¿Resuelve DNS?
kubectl exec -it $POD -n azuredb-app -- nslookup sqldbrednegociosdev.database.windows.net
# Debería mostrar una IP

# 2. ¿Puede conectar al puerto?
kubectl exec -it $POD -n azuredb-app -- nc -zv sqldbrednegociosdev.database.windows.net 1433
# Si sale "Connection refused" o timeout → es firewall de SQL

# 3. ¿La NetworkPolicy permite egress?
kubectl get networkpolicy -n azuredb-app azuredb-app-netpolicy -o yaml | grep -A20 "egress:"
# Debe permitir TCP 1433 a 0.0.0.0/0
```

**Solución:**
- Seguir Paso 8 (Configurar Firewall de Azure SQL Server)

---

### Error: "Workload Identity not fully configured" después de recrear pods

**Causa:** El webhook se acaba de instalar pero necesita tiempo para sincronizarse.

**Solución:**
```bash
# Esperar 30-60 segundos después de instalar el webhook
sleep 30

# Luego forzar delete de pods
kubectl delete pods --all -n azuredb-app

# Verificar que los nuevos pods tienen las variables
POD=$(kubectl get pod -n azuredb-app -o jsonpath='{.items[0].metadata.name}')
kubectl exec -it $POD -n azuredb-app -- env | grep AZURE_CLIENT_ID
```

---

### Checklist rápido de validación

Si nada de lo anterior funciona, ejecutar esto:

```bash
echo "1. ¿Webhook está corriendo?"
kubectl get pods -n azure-workload-identity-system | grep webhook && echo "✅" || echo "❌ INSTALAR WEBHOOK"

echo ""
echo "2. ¿Pod tiene las 4 variables AZURE?"
POD=$(kubectl get pod -n azuredb-app -o jsonpath='{.items[0].metadata.name}')
COUNT=$(kubectl exec -it $POD -n azuredb-app -- env | grep -c "^AZURE_")
[[ $COUNT -ge 4 ]] && echo "✅ ($COUNT vars)" || echo "❌ Faltan variables"

echo ""
echo "3. ¿Firewall de SQL permite AKS?"
az sql server firewall-rule list --resource-group "rg-aksrdn-dev-shared" --server "sqldbrednegociosdev" | grep -i "aks" && echo "✅" || echo "❌ AGREGAR REGLA"

echo ""
echo "4. ¿Usuario creado en SQL?"
# Verificar manualmente en SQL Server

echo ""
echo "5. ¿Logs muestran conexión exitosa?"
kubectl logs $POD -n azuredb-app | head -5 | grep -i "successful\|✓" && echo "✅" || echo "❌"
```
```

2. Verificar que el ServiceAccount tiene la anotación:
```bash
kubectl get sa azuredb-app-sa -n azuredb-app -o jsonpath='{.metadata.annotations.azure\.workload\.identity/client-id}'
# Debería mostrar el Client ID
```

3. Verificar que existe el federated credential:
```bash
az identity federated-credential show \
    --resource-group "$RESOURCE_GROUP" \
    --identity-name "$IDENTITY_NAME" \
    --name "azuredb-app-fed"
```

4. Verificar el formato del subject:
```bash
# Debe ser EXACTO:
# system:serviceaccount:azuredb-app:azuredb-app-sa

# Si no coincide, recrear:
az identity federated-credential delete \
    --resource-group "$RESOURCE_GROUP" \
    --identity-name "$IDENTITY_NAME" \
    --name "azuredb-app-fed"

az identity federated-credential create \
    --resource-group "$RESOURCE_GROUP" \
    --identity-name "$IDENTITY_NAME" \
    --name "azuredb-app-fed" \
    --issuer "$OIDC_ISSUER_URL" \
    --subject "system:serviceaccount:azuredb-app:azuredb-app-sa"
```

### Error: "User does not have permission"

**Causa:** El usuario en SQL no tiene permisos.

**Solución:**

```sql
-- Ver permisos actuales
SELECT permission_name, state_desc 
FROM sys.database_permissions 
WHERE grantee_principal_id = (
    SELECT principal_id FROM sys.database_principals 
    WHERE name = 'azuredb-app-identity'
);

-- Dar permisos necesarios
ALTER ROLE db_reader ADD MEMBER [azuredb-app-identity];
ALTER ROLE db_writer ADD MEMBER [azuredb-app-identity];
```

### Error: "Connection timeout"

**Causa:** SQL Server no acepta conexiones desde AKS.

**Soluciones:**

1. Verificar firewall en Azure Portal:
```bash
# Ver reglas de firewall
az sql server firewall-rule list \
    --resource-group "$RESOURCE_GROUP" \
    --server "$SQL_SERVER"
```

2. Permitir acceso de servicios Azure:
```bash
az sql server firewall-rule create \
    --resource-group "$RESOURCE_GROUP" \
    --server "$SQL_SERVER" \
    --name "AllowAzureServices" \
    --start-ip-address 0.0.0.0 \
    --end-ip-address 0.0.0.0
```

3. O permitir rango de IPs del AKS:
```bash
# Obtener IP del cluster
CLUSTER_IP=$(kubectl get service azuredb-app-svc -n azuredb-app \
    -o jsonpath='{.status.loadBalancer.ingress[0].ip}')

az sql server firewall-rule create \
    --resource-group "$RESOURCE_GROUP" \
    --server "$SQL_SERVER" \
    --name "AllowAKSCluster" \
    --start-ip-address "$CLUSTER_IP" \
    --end-ip-address "$CLUSTER_IP"
```

## ✅ Checklist de verificación

Usar esto para confirmar que todo está bien:

```bash
#!/bin/bash

echo "1. ¿Existe la Managed Identity?"
az identity show --resource-group myRG --name azuredb-app-identity && echo "✅" || echo "❌"

echo ""
echo "2. ¿Existe el federated credential?"
az identity federated-credential show \
    --resource-group myRG \
    --identity-name azuredb-app-identity \
    --name azuredb-app-fed && echo "✅" || echo "❌"

echo ""
echo "3. ¿Existe el ServiceAccount con anotación?"
kubectl get sa azuredb-app-sa -n azuredb-app -o yaml | grep -A1 "client-id" && echo "✅" || echo "❌"

echo ""
echo "4. ¿El pod tiene el label?"
kubectl get pod -n azuredb-app -o jsonpath='{.items[0].metadata.labels.azure\.workload\.identity/use}' && echo "✅" || echo "❌"

echo ""
echo "5. ¿El pod usa el ServiceAccount?"
kubectl get pod -n azuredb-app -o jsonpath='{.items[0].spec.serviceAccountName}' && echo "✅" || echo "❌"

echo ""
echo "6. ¿Existe el usuario en SQL Server?"
# Conectar a SQL y ejecutar: SELECT * FROM sys.database_principals WHERE name = 'azuredb-app-identity';
echo "❓ Verificar manualmente en SQL Server"

echo ""
echo "7. ¿Los pods están running?"
kubectl get pods -n azuredb-app && echo "✅" || echo "❌"

echo ""
echo "8. ¿Funcionan los endpoints?"
EXTERNAL_IP=$(kubectl get service azuredb-app-svc -n azuredb-app -o jsonpath='{.status.loadBalancer.ingress[0].ip}')
curl "http://$EXTERNAL_IP/health" && echo "✅" || echo "❌"
```

## 📚 Referencias

- [Workload Identity](https://docs.microsoft.com/azure/aks/workload-identity-deploy-cluster)
- [SQL Server AAD Auth](https://docs.microsoft.com/azure/azure-sql/database/authentication-aad)
- [DefaultAzureCredential](https://docs.microsoft.com/dotnet/api/azure.identity.defaultazurecredential)
- [Managed Identity Perms](https://docs.microsoft.com/azure/active-directory/managed-identities-azure-resources/how-to-manage-ua-identity-portal)
