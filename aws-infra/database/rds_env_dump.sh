#!/usr/bin/env bash
# rds_env_dump.sh — SOLO LEE y escupe variables .env para RDS (DB Cluster + DB Instances)
set -Eeuo pipefail

REGION="${1:-}"
IDENT="${2:-}"   # DB Cluster identifier o ARN, o DB Instance identifier
[[ -z "$REGION" || -z "$IDENT" ]] && { echo "Uso: $0 <region> <db-cluster-id|cluster-arn|db-instance-id>"; exit 1; }

need(){ command -v "$1" >/dev/null || { echo "Falta $1"; exit 2; }; }
need aws; need jq

# -- Si es ARN de cluster, extrae el identifier
if [[ "$IDENT" == arn:aws:rds:*:cluster:* ]]; then
  IDENT="${IDENT##*:cluster:}"
fi

# ========= Intento como DB CLUSTER =========
CL_JSON="$(aws rds describe-db-clusters --region "$REGION" --db-cluster-identifier "$IDENT" 2>/dev/null || true)"
if [[ "$(echo "$CL_JSON" | jq -r '.DBClusters|length')" -gt 0 ]]; then
  CL='.DBClusters[0]'
  CL_ID="$(echo "$CL_JSON" | jq -r "$CL.DBClusterIdentifier")"
  CL_ARN="$(echo "$CL_JSON" | jq -r "$CL.DBClusterArn")"
  CL_ENGINE="$(echo "$CL_JSON" | jq -r "$CL.Engine")"
  CL_ENGINE_VER="$(echo "$CL_JSON" | jq -r "$CL.EngineVersion")"
  CL_ENGINE_MODE="$(echo "$CL_JSON" | jq -r "$CL.EngineMode // \"provisioned\"")"
  CL_DATABASE_NAME="$(echo "$CL_JSON" | jq -r "$CL.DatabaseName // empty")"
  CL_PORT="$(echo "$CL_JSON" | jq -r "$CL.Port // empty")"
  CL_MASTER_USER="$(echo "$CL_JSON" | jq -r "$CL.MasterUsername // empty")"
  CL_AZS_CSV="$(echo "$CL_JSON" | jq -r "$CL.AvailabilityZones | join(\",\")")"
  CL_SG_IDS_CSV="$(echo "$CL_JSON" | jq -r "$CL.VpcSecurityGroups | map(.VpcSecurityGroupId) | join(\",\")")"
  CL_SUBNET_GRP="$(echo "$CL_JSON" | jq -r "$CL.DBSubnetGroup // empty")"
  CL_BACKUP_WIN="$(echo "$CL_JSON" | jq -r "$CL.PreferredBackupWindow // empty")"
  CL_BACKUP_RET_DAYS="$(echo "$CL_JSON" | jq -r "$CL.BackupRetentionPeriod // empty")"
  CL_MAINT_WIN="$(echo "$CL_JSON" | jq -r "$CL.PreferredMaintenanceWindow // empty")"
  CL_PARAM_GRP="$(echo "$CL_JSON" | jq -r "$CL.DBClusterParameterGroup")"
  CL_DELETION_PROTECTION="$(echo "$CL_JSON" | jq -r "$CL.DeletionProtection // false")"
  CL_STORAGE_ENCRYPTED="$(echo "$CL_JSON" | jq -r "$CL.StorageEncrypted // false")"
  CL_KMS_KEY_ID="$(echo "$CL_JSON" | jq -r "$CL.KmsKeyId // empty")"
  CL_IAM_AUTH="$(echo "$CL_JSON" | jq -r "$CL.IamDatabaseAuthenticationEnabled // false")"
  CL_LOGS_EXPORTS_CSV="$(echo "$CL_JSON" | jq -r "$CL.EnabledCloudwatchLogsExports // [] | join(\",\")")"
  CL_COPY_TAGS_TO_SNAP="$(echo "$CL_JSON" | jq -r "$CL.CopyTagsToSnapshot // false")"
  CL_ENDPOINT="$(echo "$CL_JSON" | jq -r "$CL.Endpoint // empty")"
  CL_READER_ENDPOINT="$(echo "$CL_JSON" | jq -r "$CL.ReaderEndpoint // empty")"
  CL_BACKTRACK="$(echo "$CL_JSON" | jq -r "$CL.BacktrackWindow // empty")"
  CL_GLOBAL_ID="$(echo "$CL_JSON" | jq -r "$CL.GlobalClusterIdentifier // empty")"

  # Serverless v1/v2 (si existen)
  CL_SCALE_V1_JSON="$(echo "$CL_JSON" | jq -c "$CL.ScalingConfigurationInfo // {}")"
  CL_SCALE_V2_JSON="$(echo "$CL_JSON" | jq -c "$CL.ServerlessV2ScalingConfiguration // {}")"

  # Tags del cluster
  CL_TAGS_JSON="$(aws rds list-tags-for-resource --region "$REGION" --resource-name "$CL_ARN" 2>/dev/null || echo '{"TagList": []}')"
  CL_TAGS_CSV="$(echo "$CL_TAGS_JSON" | jq -r '.TagList // [] | map("\(.Key)=\(.Value)") | join(",")')"

  # DB Subnet Group (VPC/Subnets)
  SUBNET_VPC_ID=""; SUBNET_IDS_CSV=""; SUBNET_AZS_CSV=""
  if [[ -n "$CL_SUBNET_GRP" ]]; then
    SNG="$(aws rds describe-db-subnet-groups --region "$REGION" --db-subnet-group-name "$CL_SUBNET_GRP" 2>/dev/null || echo '{}')"
    SUBNET_VPC_ID="$(echo "$SNG" | jq -r '.DBSubnetGroups[0].VpcId // empty')"
    SUBNET_IDS_CSV="$(echo "$SNG" | jq -r '.DBSubnetGroups[0].Subnets // [] | map(.SubnetIdentifier) | join(",")')"
    SUBNET_AZS_CSV="$(echo "$SNG" | jq -r '.DBSubnetGroups[0].Subnets // [] | map(.SubnetAvailabilityZone.Name) | join(",")')"
  fi

  # Param group family
  CL_PARAM_FAMILY="$(aws rds describe-db-cluster-parameter-groups --region "$REGION" \
    --db-cluster-parameter-group-name "$CL_PARAM_GRP" \
    --query 'DBClusterParameterGroups[0].DBParameterGroupFamily' --output text 2>/dev/null || echo "")"

  # Custom cluster endpoints (no incluye los default)
  CEP_JSON="$(aws rds describe-db-cluster-endpoints --region "$REGION" --db-cluster-identifier "$CL_ID" 2>/dev/null || echo '{"DBClusterEndpoints": []}')"
  CEP_COUNT="$(echo "$CEP_JSON" | jq -r '.DBClusterEndpoints | length')"

  # DB Instances (miembros del cluster)
  INST_JSON="$(aws rds describe-db-instances --region "$REGION" \
               --filters "Name=db-cluster-id,Values=$CL_ID" 2>/dev/null || echo '{"DBInstances": []}')"
  INST_COUNT="$(echo "$INST_JSON" | jq -r '.DBInstances | length')"

  # ----------- Salida .env (Cluster) -----------
  cat <<ENV
# --- RDS DB Cluster ---
RDS_REGION=${REGION}
RDS_CLUSTER_ID=${CL_ID}
RDS_CLUSTER_ARN=${CL_ARN}
RDS_ENGINE=${CL_ENGINE}
RDS_ENGINE_VERSION=${CL_ENGINE_VER}
RDS_ENGINE_MODE=${CL_ENGINE_MODE}
RDS_DATABASE_NAME=${CL_DATABASE_NAME}
RDS_MASTER_USERNAME=${CL_MASTER_USER}
RDS_PORT=${CL_PORT}
RDS_AVAILABILITY_ZONES=${CL_AZS_CSV}
RDS_VPC_SECURITY_GROUP_IDS=${CL_SG_IDS_CSV}

# Subnet group
RDS_DB_SUBNET_GROUP_NAME=${CL_SUBNET_GRP}
RDS_DB_SUBNET_GROUP_VPC_ID=${SUBNET_VPC_ID}
RDS_DB_SUBNET_GROUP_SUBNET_IDS=${SUBNET_IDS_CSV}
RDS_DB_SUBNET_GROUP_AZS=${SUBNET_AZS_CSV}

# Ventanas / backups
RDS_PREFERRED_BACKUP_WINDOW=${CL_BACKUP_WIN}
RDS_BACKUP_RETENTION_DAYS=${CL_BACKUP_RET_DAYS}
RDS_PREFERRED_MAINTENANCE_WINDOW=${CL_MAINT_WIN}

# Parámetros / cifrado / IAM
RDS_CLUSTER_PARAMETER_GROUP_NAME=${CL_PARAM_GRP}
RDS_CLUSTER_PARAMETER_GROUP_FAMILY=${CL_PARAM_FAMILY}
RDS_DELETION_PROTECTION=${CL_DELETION_PROTECTION}
RDS_STORAGE_ENCRYPTED=${CL_STORAGE_ENCRYPTED}
RDS_KMS_KEY_ID=${CL_KMS_KEY_ID}
RDS_IAM_DB_AUTH_ENABLED=${CL_IAM_AUTH}
RDS_COPY_TAGS_TO_SNAPSHOT=${CL_COPY_TAGS_TO_SNAP}
RDS_ENABLED_CW_LOGS_EXPORTS=${CL_LOGS_EXPORTS_CSV}

# Endpoints
RDS_ENDPOINT=${CL_ENDPOINT}
RDS_READER_ENDPOINT=${CL_READER_ENDPOINT}
RDS_BACKTRACK_WINDOW_SECONDS=${CL_BACKTRACK}
RDS_GLOBAL_CLUSTER_ID=${CL_GLOBAL_ID}

# Serverless configs (JSON minificado; puede estar vacío {})
RDS_SCALING_CONFIGURATION_JSON=${CL_SCALE_V1_JSON}
RDS_SERVERLESSV2_SCALING_JSON=${CL_SCALE_V2_JSON}

# Tags del cluster
RDS_CLUSTER_TAGS=${CL_TAGS_CSV}

# --- Custom Cluster Endpoints ---
RDS_CUSTOM_ENDPOINT_COUNT=${CEP_COUNT}
ENV

  # custom endpoints indexados
  for ((i=0; i<${CEP_COUNT:-0}; i++)); do
    NAME="$(echo "$CEP_JSON" | jq -r --argjson i "$i" '.DBClusterEndpoints[$i].DBClusterEndpointIdentifier')"
    TYPE="$(echo "$CEP_JSON" | jq -r --argjson i "$i" '.DBClusterEndpoints[$i].EndpointType')"
    STATUS="$(echo "$CEP_JSON" | jq -r --argjson i "$i" '.DBClusterEndpoints[$i].Status')"
    ENDPT="$(echo "$CEP_JSON" | jq -r --argjson i "$i" '.DBClusterEndpoints[$i].Endpoint')"
    MEMBERS="$(echo "$CEP_JSON" | jq -r --argjson i "$i" '.DBClusterEndpoints[$i].StaticMembers // [] | join(",")')"
    idx=$((i+1))
    echo "RDS_CUSTOM_ENDPOINT_${idx}_NAME=${NAME}"
    echo "RDS_CUSTOM_ENDPOINT_${idx}_TYPE=${TYPE}"
    echo "RDS_CUSTOM_ENDPOINT_${idx}_STATUS=${STATUS}"
    echo "RDS_CUSTOM_ENDPOINT_${idx}_ENDPOINT=${ENDPT}"
    echo "RDS_CUSTOM_ENDPOINT_${idx}_STATIC_MEMBERS=${MEMBERS}"
  done

  # Tags del cluster como variables individuales
  echo "$CL_TAGS_JSON" | jq -r '.TagList[]? | "\(.Key)|\(.Value)"' | \
  while IFS="|" read -r k v; do
    key="RDS_CLUSTER_TAG_$(echo "$k" | tr '[:lower:]' '[:upper:]' | sed -E 's/[^A-Z0-9]+/_/g')"
    echo "${key}=${v}"
  done

  # ----------- DB Instances miembros -----------
  echo "RDS_INSTANCE_COUNT=${INST_COUNT}"

  # Mapa de roles (writer/reader) desde DBClusterMembers
  # (para promotion tier y writer flag)
  MEMBERS_JSON="$(echo "$CL_JSON" | jq -c "$CL.DBClusterMembers")"

  for ((i=0; i<${INST_COUNT:-0}; i++)); do
    ID="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].DBInstanceIdentifier')"
    ARN="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].DBInstanceArn')"
    CLASS="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].DBInstanceClass')"
    ENG="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].Engine')"
    ENGV="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].EngineVersion')"
    AZ="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].AvailabilityZone')"
    ENDPOINT_ADDR="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].Endpoint.Address // empty')"
    ENDPOINT_PORT="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].Endpoint.Port // empty')"
    PUBACC="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].PubliclyAccessible // false')"
    AMVU="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].AutoMinorVersionUpgrade // false')"
    MON_INT="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].MonitoringInterval // 0')"
    MON_ROLE="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].MonitoringRoleArn // empty')"
    PI_EN="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].PerformanceInsightsEnabled // false')"
    PI_KMS="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].PerformanceInsightsKMSKeyId // empty')"
    PI_RET="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].PerformanceInsightsRetentionPeriod // empty')"
    LOGS_CSV="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].EnabledCloudwatchLogsExports // [] | join(",")')"
    PARAM_GRP_CSV="$(echo "$INST_JSON" | jq -r --argjson i "$i" '[.DBInstances[$i].DBParameterGroups[]?.DBParameterGroupName] | join(",")')"
    SNG_NAME="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].DBSubnetGroup.DBSubnetGroupName // empty')"

    # Storage (para engines no-Aurora)
    STORAGE_TYPE="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].StorageType // empty')"
    ALLOC_STORAGE="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].AllocatedStorage // empty')"
    MAX_ALLOC_STORAGE="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].MaxAllocatedStorage // empty')"
    IOPS="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].Iops // empty')"
    ST_THROUGHPUT="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].StorageThroughput // empty')"
    MULTIAZ="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].MultiAZ // false')"
    DEL_PROT="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].DeletionProtection // false')"
    LICENSE="$(echo "$INST_JSON" | jq -r --argjson i "$i" '.DBInstances[$i].LicenseModel // empty')"

    # Writer/Promotion tier desde miembros del cluster
    ROLE="$(echo "$MEMBERS_JSON" | jq -r --arg id "$ID" '[.[] | select(.DBInstanceIdentifier==$id)][0].IsClusterWriter // false')"
    PROM_TIER="$(echo "$MEMBERS_JSON" | jq -r --arg id "$ID" '[.[] | select(.DBInstanceIdentifier==$id)][0].PromotionTier // empty')"
    ROLE_TXT="READER"; [[ "$ROLE" == "true" ]] && ROLE_TXT="WRITER"

    idx=$((i+1))
    cat <<ENV
# --- DB Instance ${idx} ---
RDS_DBI_${idx}_ID=${ID}
RDS_DBI_${idx}_ARN=${ARN}
RDS_DBI_${idx}_ROLE=${ROLE_TXT}
RDS_DBI_${idx}_PROMOTION_TIER=${PROM_TIER}
RDS_DBI_${idx}_CLASS=${CLASS}
RDS_DBI_${idx}_ENGINE=${ENG}
RDS_DBI_${idx}_ENGINE_VERSION=${ENGV}
RDS_DBI_${idx}_ENDPOINT=${ENDPOINT_ADDR}
RDS_DBI_${idx}_PORT=${ENDPOINT_PORT}
RDS_DBI_${idx}_AZ=${AZ}
RDS_DBI_${idx}_PUBLICLY_ACCESSIBLE=${PUBACC}
RDS_DBI_${idx}_AUTO_MINOR_VERSION_UPGRADE=${AMVU}
RDS_DBI_${idx}_ENHANCED_MONITORING_INTERVAL=${MON_INT}
RDS_DBI_${idx}_ENHANCED_MONITORING_ROLE_ARN=${MON_ROLE}
RDS_DBI_${idx}_PERF_INSIGHTS_ENABLED=${PI_EN}
RDS_DBI_${idx}_PERF_INSIGHTS_KMS_KEY_ID=${PI_KMS}
RDS_DBI_${idx}_PERF_INSIGHTS_RETENTION_DAYS=${PI_RET}
RDS_DBI_${idx}_ENABLED_CW_LOGS_EXPORTS=${LOGS_CSV}
RDS_DBI_${idx}_DB_PARAMETER_GROUPS=${PARAM_GRP_CSV}
RDS_DBI_${idx}_DB_SUBNET_GROUP_NAME=${SNG_NAME}
RDS_DBI_${idx}_STORAGE_TYPE=${STORAGE_TYPE}
RDS_DBI_${idx}_ALLOCATED_STORAGE_GB=${ALLOC_STORAGE}
RDS_DBI_${idx}_MAX_ALLOCATED_STORAGE_GB=${MAX_ALLOC_STORAGE}
RDS_DBI_${idx}_IOPS=${IOPS}
RDS_DBI_${idx}_STORAGE_THROUGHPUT=${ST_THROUGHPUT}
RDS_DBI_${idx}_MULTI_AZ=${MULTIAZ}
RDS_DBI_${idx}_DELETION_PROTECTION=${DEL_PROT}
RDS_DBI_${idx}_LICENSE_MODEL=${LICENSE}
ENV

    # Tags por instancia (CSV + variables)
    DBI_TAGS_JSON="$(aws rds list-tags-for-resource --region "$REGION" --resource-name "$ARN" 2>/dev/null || echo '{"TagList": []}')"
    DBI_TAGS_CSV="$(echo "$DBI_TAGS_JSON" | jq -r '.TagList // [] | map("\(.Key)=\(.Value)") | join(",")')"
    echo "RDS_DBI_${idx}_TAGS=${DBI_TAGS_CSV}"
    echo "$DBI_TAGS_JSON" | jq -r '.TagList[]? | "\(.Key)|\(.Value)"' | \
    while IFS="|" read -r k v; do
      key="RDS_DBI_${idx}_TAG_$(echo "$k" | tr '[:lower:]' '[:upper:]' | sed -E 's/[^A-Z0-9]+/_/g')"
      echo "${key}=${v}"
    done
  done

  exit 0
fi

# ========= Fallback: DB INSTANCE standalone =========
INST_JSON="$(aws rds describe-db-instances --region "$REGION" --db-instance-identifier "$IDENT" 2>/dev/null || true)"
if [[ "$(echo "$INST_JSON" | jq -r '.DBInstances|length')" -eq 0 ]]; then
  echo "No se encontró ni cluster ni instancia con identificador: $IDENT"
  exit 5
fi

I='.DBInstances[0]'
ID="$(echo "$INST_JSON" | jq -r "$I.DBInstanceIdentifier")"
ARN="$(echo "$INST_JSON" | jq -r "$I.DBInstanceArn")"
ENG="$(echo "$INST_JSON" | jq -r "$I.Engine")"
ENGV="$(echo "$INST_JSON" | jq -r "$I.EngineVersion")"
CLASS="$(echo "$INST_JSON" | jq -r "$I.DBInstanceClass")"
AZ="$(echo "$INST_JSON" | jq -r "$I.AvailabilityZone")"
ENDPOINT_ADDR="$(echo "$INST_JSON" | jq -r "$I.Endpoint.Address // empty")"
ENDPOINT_PORT="$(echo "$INST_JSON" | jq -r "$I.Endpoint.Port // empty")"
PORT="$(echo "$INST_JSON" | jq -r "$I.DBInstancePort // empty")"
PUBACC="$(echo "$INST_JSON" | jq -r "$I.PubliclyAccessible // false")"
AMVU="$(echo "$INST_JSON" | jq -r "$I.AutoMinorVersionUpgrade // false")"
MON_INT="$(echo "$INST_JSON" | jq -r "$I.MonitoringInterval // 0")"
MON_ROLE="$(echo "$INST_JSON" | jq -r "$I.MonitoringRoleArn // empty")"
PI_EN="$(echo "$INST_JSON" | jq -r "$I.PerformanceInsightsEnabled // false")"
PI_KMS="$(echo "$INST_JSON" | jq -r "$I.PerformanceInsightsKMSKeyId // empty")"
PI_RET="$(echo "$INST_JSON" | jq -r "$I.PerformanceInsightsRetentionPeriod // empty")"
LOGS_CSV="$(echo "$INST_JSON" | jq -r "$I.EnabledCloudwatchLogsExports // [] | join(\",\")")"
SNG_NAME="$(echo "$INST_JSON" | jq -r "$I.DBSubnetGroup.DBSubnetGroupName // empty")"
SNG_VPC="$(echo "$INST_JSON" | jq -r "$I.DBSubnetGroup.VpcId // empty")"
SNG_SUBNETS_CSV="$(echo "$INST_JSON" | jq -r "$I.DBSubnetGroup.Subnets // [] | map(.SubnetIdentifier) | join(\",\")")"
SNG_AZS_CSV="$(echo "$INST_JSON" | jq -r "$I.DBSubnetGroup.Subnets // [] | map(.SubnetAvailabilityZone.Name) | join(\",\")")"
SG_IDS_CSV="$(echo "$INST_JSON" | jq -r "$I.VpcSecurityGroups // [] | map(.VpcSecurityGroupId) | join(\",\")")"
PARAM_GRP_CSV="$(echo "$INST_JSON" | jq -r "$I.DBParameterGroups // [] | map(.DBParameterGroupName) | join(\",\")")"
OPT_GRP_CSV="$(echo "$INST_JSON" | jq -r "$I.OptionGroupMemberships // [] | map(.OptionGroupName) | join(\",\")")"
STORAGE_TYPE="$(echo "$INST_JSON" | jq -r "$I.StorageType // empty")"
ALLOC_STORAGE="$(echo "$INST_JSON" | jq -r "$I.AllocatedStorage // empty")"
MAX_ALLOC_STORAGE="$(echo "$INST_JSON" | jq -r "$I.MaxAllocatedStorage // empty")"
IOPS="$(echo "$INST_JSON" | jq -r "$I.Iops // empty")"
ST_THROUGHPUT="$(echo "$INST_JSON" | jq -r "$I.StorageThroughput // empty")"
MULTIAZ="$(echo "$INST_JSON" | jq -r "$I.MultiAZ // false")"
DEL_PROT="$(echo "$INST_JSON" | jq -r "$I.DeletionProtection // false")"
LIC="$(echo "$INST_JSON" | jq -r "$I.LicenseModel // empty")"
KMS="$(echo "$INST_JSON" | jq -r "$I.KmsKeyId // empty")"
ENC="$(echo "$INST_JSON" | jq -r "$I.StorageEncrypted // false")"

# Tags instancia standalone
DBI_TAGS_JSON="$(aws rds list-tags-for-resource --region "$REGION" --resource-name "$ARN" 2>/dev/null || echo '{"TagList": []}')"
DBI_TAGS_CSV="$(echo "$DBI_TAGS_JSON" | jq -r '.TagList // [] | map("\(.Key)=\(.Value)") | join(",")')"

# ----------- Salida .env (Instance standalone) -----------
cat <<ENV
# --- RDS DB Instance (standalone) ---
RDS_REGION=${REGION}
RDS_DBI_ID=${ID}
RDS_DBI_ARN=${ARN}
RDS_ENGINE=${ENG}
RDS_ENGINE_VERSION=${ENGV}
RDS_CLASS=${CLASS}
RDS_PORT=${PORT}
RDS_ENDPOINT=${ENDPOINT_ADDR}
RDS_ENDPOINT_PORT=${ENDPOINT_PORT}
RDS_AZ=${AZ}
RDS_PUBLICLY_ACCESSIBLE=${PUBACC}
RDS_AUTO_MINOR_VERSION_UPGRADE=${AMVU}
RDS_ENHANCED_MONITORING_INTERVAL=${MON_INT}
RDS_ENHANCED_MONITORING_ROLE_ARN=${MON_ROLE}
RDS_PERF_INSIGHTS_ENABLED=${PI_EN}
RDS_PERF_INSIGHTS_KMS_KEY_ID=${PI_KMS}
RDS_PERF_INSIGHTS_RETENTION_DAYS=${PI_RET}
RDS_ENABLED_CW_LOGS_EXPORTS=${LOGS_CSV}

# Networking
RDS_DB_SUBNET_GROUP_NAME=${SNG_NAME}
RDS_DB_SUBNET_GROUP_VPC_ID=${SNG_VPC}
RDS_DB_SUBNET_GROUP_SUBNET_IDS=${SNG_SUBNETS_CSV}
RDS_DB_SUBNET_GROUP_AZS=${SNG_AZS_CSV}
RDS_VPC_SECURITY_GROUP_IDS=${SG_IDS_CSV}

# Parámetros / opciones
RDS_DB_PARAMETER_GROUPS=${PARAM_GRP_CSV}
RDS_OPTION_GROUPS=${OPT_GRP_CSV}

# Storage / protección
RDS_STORAGE_TYPE=${STORAGE_TYPE}
RDS_ALLOCATED_STORAGE_GB=${ALLOC_STORAGE}
RDS_MAX_ALLOCATED_STORAGE_GB=${MAX_ALLOC_STORAGE}
RDS_IOPS=${IOPS}
RDS_STORAGE_THROUGHPUT=${ST_THROUGHPUT}
RDS_MULTI_AZ=${MULTIAZ}
RDS_DELETION_PROTECTION=${DEL_PROT}
RDS_LICENSE_MODEL=${LIC}
RDS_STORAGE_ENCRYPTED=${ENC}
RDS_KMS_KEY_ID=${KMS}

# Tags
RDS_DBI_TAGS=${DBI_TAGS_CSV}
ENV

# Tags como variables individuales
echo "$DBI_TAGS_JSON" | jq -r '.TagList[]? | "\(.Key)|\(.Value)"' | \
while IFS="|" read -r k v; do
  key="RDS_DBI_TAG_$(echo "$k" | tr '[:lower:]' '[:upper:]' | sed -E 's/[^A-Z0-9]+/_/g')"
  echo "${key}=${v}"
done
