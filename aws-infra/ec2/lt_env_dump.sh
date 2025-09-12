#!/usr/bin/env bash
# lt_env_dump.sh — Imprime variables estilo .env para un Launch Template (EC2)
set -Eeuo pipefail

REGION="${1:-}"
IDENT="${2:-}"        # NOMBRE del LT (preferido) o ID (lt-xxxx)
REQ_VER="${3:-}"      # versión; si vacío, usa la Default del LT
[[ -z "$REGION" || -z "$IDENT" ]] && { echo "Uso: $0 <region> <lt-name|lt-id> [version]"; exit 1; }

need(){ command -v "$1" >/dev/null || { echo "Falta $1"; exit 2; }; }
need aws; need jq

# --- Resolver LaunchTemplateId/Name: intenta por NOMBRE primero, luego por ID ---
LT_DESC="$(aws ec2 describe-launch-templates --region "$REGION" \
          --filters "Name=launch-template-name,Values=${IDENT}" 2>/dev/null || true)"

if [[ "$(echo "$LT_DESC" | jq -r '.LaunchTemplates|length')" = "0" ]]; then
  # Si no hubo coincidencia por nombre, y el IDENT parece un ID, intenta por ID
  if [[ "$IDENT" =~ ^lt-[0-9a-f]+$ ]]; then
    LT_DESC="$(aws ec2 describe-launch-templates --region "$REGION" \
              --launch-template-ids "$IDENT" 2>/dev/null || true)"
  fi
fi

[[ "$(echo "$LT_DESC" | jq -r '.LaunchTemplates|length')" = "0" ]] && {
  echo "Launch Template no encontrado (ni por nombre ni por ID): $IDENT"
  exit 3
}

LT_ID="$(echo   "$LT_DESC" | jq -r '.LaunchTemplates[0].LaunchTemplateId')"
LT_NAME="$(echo "$LT_DESC" | jq -r '.LaunchTemplates[0].LaunchTemplateName')"
LT_DEF_VER="$(echo "$LT_DESC" | jq -r '.LaunchTemplates[0].DefaultVersionNumber')"
LT_CREATOR="$(echo "$LT_DESC" | jq -r '.LaunchTemplates[0].CreatedBy // empty')"
LT_CREATE_TIME="$(echo "$LT_DESC" | jq -r '.LaunchTemplates[0].CreateTime // empty')"

VER="${REQ_VER:-$LT_DEF_VER}"  # acepta número, "$Default" o "$Latest"

# --- Traer datos de la versión seleccionada ---
LT_VER_JSON="$(aws ec2 describe-launch-template-versions --region "$REGION" \
              --launch-template-id "$LT_ID" --versions "$VER")"
[[ "$(echo "$LT_VER_JSON" | jq -r '.LaunchTemplateVersions|length')" = "0" ]] && {
  echo "Versión $VER no encontrada para $LT_NAME ($LT_ID)"; exit 4; }

DATA='.LaunchTemplateVersions[0].LaunchTemplateData'

# --- Datos “Instance details” / básicos ---
AMI_ID="$(echo "$LT_VER_JSON" | jq -r "$DATA.ImageId // empty")"
INSTANCE_TYPE="$(echo "$LT_VER_JSON" | jq -r "$DATA.InstanceType // empty")"
KEY_NAME="$(echo "$LT_VER_JSON" | jq -r "$DATA.KeyName // empty")"
MONITORING="$(echo "$LT_VER_JSON" | jq -r "$DATA.Monitoring.Enabled // false")"
EBS_OPTIMIZED="$(echo "$LT_VER_JSON" | jq -r "$DATA.EbsOptimized // false")"
CPU_CREDITS="$(echo "$LT_VER_JSON" | jq -r "$DATA.CreditSpecification.CpuCredits // empty")"

# --- IAM Instance Profile (ARN/Name) ---
IIP_NAME="$(echo "$LT_VER_JSON" | jq -r "$DATA.IamInstanceProfile.Name // empty")"
IIP_ARN="$( echo "$LT_VER_JSON" | jq -r "$DATA.IamInstanceProfile.Arn  // empty")"

# --- Network Interfaces / SGs / Subnets ---
SG_IDS_CSV="$(echo "$LT_VER_JSON" | jq -r "
  $DATA
  | if (.SecurityGroupIds and (.SecurityGroupIds|length>0)) then .SecurityGroupIds | join(\",\")
    elif (.NetworkInterfaces and (.NetworkInterfaces|length>0))
      then ([ .NetworkInterfaces[]?.Groups[]? ] | unique | join(\",\"))
    else \"\" end
")"

SUBNETS_CSV="$(echo "$LT_VER_JSON" | jq -r "
  $DATA
  | if (.NetworkInterfaces and (.NetworkInterfaces|length>0))
      then ([ .NetworkInterfaces[]?.SubnetId ] | unique | map(select(.!=null)) | join(\",\"))
    else \"\" end
")"

ASSOC_PUBLIC_IP="$(echo "$LT_VER_JSON" | jq -r "
  $DATA
  | if (.NetworkInterfaces and (.NetworkInterfaces|length>0))
      then any(.NetworkInterfaces[]?; .AssociatePublicIpAddress==true)
      else false end
")"

PRIMARY_PRIVATE_IP="$(echo "$LT_VER_JSON" | jq -r "
  $DATA
  | if (.NetworkInterfaces and (.NetworkInterfaces|length>0))
      then (.NetworkInterfaces[0].PrivateIpAddress // empty)
    else \"\" end
")"

# --- Metadata / Advanced details ---
IMDS_TOKENS="$(echo "$LT_VER_JSON" | jq -r "$DATA.MetadataOptions.HttpTokens // empty")"          # required|optional
IMDS_ENDPOINT="$(echo "$LT_VER_JSON" | jq -r "$DATA.MetadataOptions.HttpEndpoint // empty")"      # enabled|disabled
IMDS_HOP_LIMIT="$(echo "$LT_VER_JSON" | jq -r "$DATA.MetadataOptions.HttpPutResponseHopLimit // empty")"
SHUTDOWN_BEHAVIOR="$(echo "$LT_VER_JSON" | jq -r "$DATA.InstanceInitiatedShutdownBehavior // empty")"  # stop|terminate
PLACEMENT_GROUP="$(echo "$LT_VER_JSON" | jq -r "$DATA.Placement.GroupName // empty")"
TENANCY="$(echo "$LT_VER_JSON" | jq -r "$DATA.Placement.Tenancy // empty")"
HIBERNATION_CONFIGURED="$(echo "$LT_VER_JSON" | jq -r "$DATA.HibernationOptions.Configured // false")"
ENCLAVE_ENABLED="$(echo "$LT_VER_JSON" | jq -r "$DATA.EnclaveOptions.Enabled // false")"
CORE_COUNT="$(echo "$LT_VER_JSON" | jq -r "$DATA.CpuOptions.CoreCount // empty")"
THREADS_PER_CORE="$(echo "$LT_VER_JSON" | jq -r "$DATA.CpuOptions.ThreadsPerCore // empty")"

# --- Storage / Block device mappings (minificado en JSON) ---
BDM_JSON="$(echo "$LT_VER_JSON" | jq -c "
  [$DATA.BlockDeviceMappings[]? | {device: .DeviceName,
    ebs: ( .Ebs // {} | {
      deleteOnTermination: (.DeleteOnTermination // false),
      encrypted: (.Encrypted // false),
      volumeSize: (.VolumeSize // empty),
      volumeType: (.VolumeType // empty),
      iops: (.Iops // empty),
      throughput: (.Throughput // empty),
      snapshotId: (.SnapshotId // empty)
    })
  }]
")"

# --- User data (base64 tal cual, apto para .env) ---
USER_DATA_B64="$(echo "$LT_VER_JSON" | jq -r "$DATA.UserData // empty")"

# --- Tags ---
TEMPLATE_TAGS_CSV="$(echo "$LT_DESC" | jq -r '.LaunchTemplates[0].Tags // [] | map("\(.Key)=\(.Value)") | join(",")')"
RES_TAGS_INSTANCE_CSV="$(echo "$LT_VER_JSON" | jq -r "
  [$DATA.TagSpecifications[]? | select(.ResourceType==\"instance\") | .Tags[]? | \"\(.Key)=\(.Value)\"] | join(\",\")
")"
RES_TAGS_VOLUME_CSV="$(echo "$LT_VER_JSON" | jq -r "
  [$DATA.TagSpecifications[]? | select(.ResourceType==\"volume\") | .Tags[]? | \"\(.Key)=\(.Value)\"] | join(\",\")
")"

# ---------- Salida .env ----------
cat <<ENV
# --- Launch Template (cabecera) ---
LT_REGION=${REGION}
LT_ID=${LT_ID}
LT_NAME=${LT_NAME}
LT_VERSION=${VER}
LT_CREATED_BY=${LT_CREATOR}
LT_CREATE_TIME=${LT_CREATE_TIME}

# --- Instance details ---
AMI_ID=${AMI_ID}
INSTANCE_TYPE=${INSTANCE_TYPE}
KEY_NAME=${KEY_NAME}
MONITORING_ENABLED=${MONITORING}
EBS_OPTIMIZED=${EBS_OPTIMIZED}
CPU_CREDITS=${CPU_CREDITS}

# --- IAM / Roles ---
IAM_INSTANCE_PROFILE_NAME=${IIP_NAME}
IAM_INSTANCE_PROFILE_ARN=${IIP_ARN}

# --- Networking ---
SECURITY_GROUP_IDS=${SG_IDS_CSV}
SUBNET_IDS=${SUBNETS_CSV}
ASSOCIATE_PUBLIC_IP=${ASSOC_PUBLIC_IP}
PRIMARY_PRIVATE_IP=${PRIMARY_PRIVATE_IP}

# --- Metadata & Advanced ---
IMDS_TOKENS=${IMDS_TOKENS}
IMDS_ENDPOINT=${IMDS_ENDPOINT}
IMDS_HOP_LIMIT=${IMDS_HOP_LIMIT}
INSTANCE_SHUTDOWN_BEHAVIOR=${SHUTDOWN_BEHAVIOR}
PLACEMENT_GROUP=${PLACEMENT_GROUP}
TENANCY=${TENANCY}
HIBERNATION_CONFIGURED=${HIBERNATION_CONFIGURED}
ENCLAVE_ENABLED=${ENCLAVE_ENABLED}
CPU_CORE_COUNT=${CORE_COUNT}
CPU_THREADS_PER_CORE=${THREADS_PER_CORE}

# --- Storage ---
BLOCK_DEVICE_MAPPINGS_JSON=${BDM_JSON}

# --- User data (base64) ---
USER_DATA_BASE64=${USER_DATA_B64}

# --- Tags ---
TEMPLATE_TAGS=${TEMPLATE_TAGS_CSV}
RESOURCE_TAGS_INSTANCE=${RES_TAGS_INSTANCE_CSV}
RESOURCE_TAGS_VOLUME=${RES_TAGS_VOLUME_CSV}
ENV

# Tags del template como variables LT_TAG_*
echo "$LT_DESC" | jq -r '.LaunchTemplates[0].Tags[]? | "\(.Key)|\(.Value)"' | \
while IFS="|" read -r k v; do
  key="LT_TAG_$(echo "$k" | tr '[:lower:]' '[:upper:]' | sed -E 's/[^A-Z0-9]+/_/g')"
  echo "${key}=${v}"
done

# Tags de recursos (instance) como LT_RT_INST_TAG_*
echo "$LT_VER_JSON" | jq -r "$DATA.TagSpecifications[]? | select(.ResourceType==\"instance\") | .Tags[]? | \"\(.Key)|\(.Value)\"" | \
while IFS="|" read -r k v; do
  key="LT_RT_INST_TAG_$(echo "$k" | tr '[:lower:]' '[:upper:]' | sed -E 's/[^A-Z0-9]+/_/g')"
  echo "${key}=${v}"
done

# Tags de recursos (volume) como LT_RT_VOL_TAG_*
echo "$LT_VER_JSON" | jq -r "$DATA.TagSpecifications[]? | select(.ResourceType==\"volume\") | .Tags[]? | \"\(.Key)|\(.Value)\"" | \
while IFS="|" read -r k v; do
  key="LT_RT_VOL_TAG_$(echo "$k" | tr '[:lower:]' '[:upper:]' | sed -E 's/[^A-Z0-9]+/_/g')"
  echo "${key}=${v}"
done

