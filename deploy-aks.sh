#!/bin/bash

# Script para desplegar en Azure Kubernetes Service (AKS)
# Usa Workload Identity para autenticación segura

set -e

echo "🚀 AKS Deployment Script"
echo "========================"

# Configuración
RESOURCE_GROUP=${1:-"myResourceGroup"}
CLUSTER_NAME=${2:-"myAKSCluster"}
REGISTRY_NAME=${3:-"azuredbappcr"}
SQL_SERVER=${4:-""}
SQL_DATABASE=${5:-""}
LOCATION=${6:-"eastus"}

if [ -z "$SQL_SERVER" ] || [ -z "$SQL_DATABASE" ]; then
    echo "❌ Error: Faltan parámetros"
    echo ""
    echo "Uso: ./deploy-aks.sh <resource-group> <cluster-name> <registry-name> <sql-server> <sql-database> [location]"
    echo ""
    echo "Ejemplo:"
    echo "  ./deploy-aks.sh myRG myCluster azuredbappcr tu-servidor.database.windows.net mydb eastus"
    exit 1
fi

echo "📋 Configuración:"
echo "  Resource Group: $RESOURCE_GROUP"
echo "  Cluster: $CLUSTER_NAME"
echo "  Registry: $REGISTRY_NAME"
echo "  SQL Server: $SQL_SERVER"
echo "  SQL Database: $SQL_DATABASE"
echo "  Location: $LOCATION"
echo ""

# 1. Crear Resource Group (si no existe)
echo "1️⃣  Verificando/creando Resource Group..."
az group create \
    --name "$RESOURCE_GROUP" \
    --location "$LOCATION" 2>/dev/null || true

# 2. Crear AKS Cluster (si no existe)
echo "2️⃣  Verificando/creando AKS Cluster con Workload Identity..."
CLUSTER_EXISTS=$(az aks show \
    --resource-group "$RESOURCE_GROUP" \
    --name "$CLUSTER_NAME" \
    --query "id" -o tsv 2>/dev/null || echo "")

if [ -z "$CLUSTER_EXISTS" ]; then
    az aks create \
        --resource-group "$RESOURCE_GROUP" \
        --name "$CLUSTER_NAME" \
        --enable-workload-identity \
        --enable-oidc-issuer \
        --node-count 2 \
        --vm-set-type VirtualMachineScaleSets \
        --network-plugin azure \
        --service-cidr 10.1.0.0/16 \
        --dns-service-ip 10.1.0.10 \
        --docker-bridge-address 172.17.0.1/16
else
    echo "   ✓ Cluster ya existe"
fi

# 3. Obtener credenciales del cluster
echo "3️⃣  Obteniendo credenciales del cluster..."
az aks get-credentials \
    --resource-group "$RESOURCE_GROUP" \
    --name "$CLUSTER_NAME" \
    --overwrite-existing

# 4. Crear Azure Container Registry
echo "4️⃣  Creando Azure Container Registry..."
az acr create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$REGISTRY_NAME" \
    --sku Basic 2>/dev/null || true

# 5. Buildear e importar imagen
echo "5️⃣  Buildear e importar imagen a ACR..."
az acr build \
    --registry "$REGISTRY_NAME" \
    --image azuredb-app:latest \
    .

REGISTRY_URL=$(az acr show \
    --resource-group "$RESOURCE_GROUP" \
    --name "$REGISTRY_NAME" \
    --query loginServer -o tsv)

echo "   ✓ Imagen: ${REGISTRY_URL}/azuredb-app:latest"
echo ""

# 6. Crear Managed Identity
echo "6️⃣  Creando Managed Identity para Workload Identity..."
IDENTITY_NAME="azuredb-app-identity"
az identity create \
    --resource-group "$RESOURCE_GROUP" \
    --name "$IDENTITY_NAME" 2>/dev/null || true

IDENTITY_CLIENT_ID=$(az identity show \
    --resource-group "$RESOURCE_GROUP" \
    --name "$IDENTITY_NAME" \
    --query clientId -o tsv)

IDENTITY_PRINCIPAL_ID=$(az identity show \
    --resource-group "$RESOURCE_GROUP" \
    --name "$IDENTITY_NAME" \
    --query principalId -o tsv)

echo "   ✓ Client ID: $IDENTITY_CLIENT_ID"
echo ""

# 7. Obtener OIDC Issuer URL
echo "7️⃣  Obteniendo OIDC Issuer URL..."
OIDC_ISSUER_URL=$(az aks show \
    --resource-group "$RESOURCE_GROUP" \
    --name "$CLUSTER_NAME" \
    --query "oidcIssuerProfile.issuerUrl" -o tsv)

echo "   ✓ OIDC URL: $OIDC_ISSUER_URL"
echo ""

# 8. Crear federated credential
echo "8️⃣  Creando federated credential..."
az identity federated-credential create \
    --resource-group "$RESOURCE_GROUP" \
    --identity-name "$IDENTITY_NAME" \
    --name "azuredb-app-fed" \
    --issuer "$OIDC_ISSUER_URL" \
    --subject "system:serviceaccount:azuredb-app:azuredb-app-sa" 2>/dev/null || true

# 9. Dar permisos ACR al cluster
echo "9️⃣  Dando permisos de ACR al cluster..."
CLUSTER_PRINCIPAL_ID=$(az aks show \
    --resource-group "$RESOURCE_GROUP" \
    --name "$CLUSTER_NAME" \
    --query "identity.principalId" -o tsv)

ACR_ID=$(az acr show \
    --resource-group "$RESOURCE_GROUP" \
    --name "$REGISTRY_NAME" \
    --query id -o tsv)

az role assignment create \
    --assignee "$CLUSTER_PRINCIPAL_ID" \
    --role acrpull \
    --scope "$ACR_ID" 2>/dev/null || true

# 10. Actualizar manifiestos de Kubernetes
echo "🔟 Actualizando manifiestos de Kubernetes..."
sed -i.bak "s|AZURE_CLIENT_ID_PLACEHOLDER|$IDENTITY_CLIENT_ID|g" k8s/serviceaccount.yaml
sed -i.bak "s|azuredbappcr.azurecr.io|$REGISTRY_URL|g" k8s/deployment.yaml
sed -i.bak "s|tu-servidor.database.windows.net|$SQL_SERVER|g" k8s/configmap.yaml
sed -i.bak "s|tu-base-datos|$SQL_DATABASE|g" k8s/configmap.yaml

# 11. Aplicar manifiestos
echo "1️⃣1️⃣  Aplicando manifiestos de Kubernetes..."
kubectl apply -k k8s/

# 12. Esperar a que se estabilice
echo "1️⃣2️⃣  Esperando a que los pods se ejecuten..."
kubectl rollout status deployment/azuredb-app -n azuredb-app --timeout=5m

# 13. Obtener IP externa
echo ""
echo "✅ Deployment completado!"
echo ""
echo "📝 Próximos pasos:"
echo ""
echo "1. Dar permisos a la Managed Identity en SQL Server:"
echo ""
echo "   Conectar a SQL Server como admin y ejecutar:"
echo "   CREATE USER [${IDENTITY_NAME}] FROM EXTERNAL PROVIDER;"
echo "   ALTER ROLE db_reader ADD MEMBER [${IDENTITY_NAME}];"
echo "   ALTER ROLE db_writer ADD MEMBER [${IDENTITY_NAME}];"
echo ""
echo "2. Obtener la IP externa del servicio:"
echo "   kubectl get service azuredb-app-svc -n azuredb-app"
echo ""
echo "3. Probar la app:"
echo "   curl http://<EXTERNAL-IP>/health"
echo ""
echo "4. Ver logs:"
echo "   kubectl logs -f -n azuredb-app -l app=azuredb-app"
echo ""
echo "5. Ver estado de los pods:"
echo "   kubectl get pods -n azuredb-app"
