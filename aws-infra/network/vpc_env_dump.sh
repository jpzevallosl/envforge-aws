#!/usr/bin/env bash
# vpc_env_dump.sh — SOLO LEE y escupe variables .env para una VPC (EC2)
set -Eeuo pipefail

REGION="${1:-}"
IDENT="${2:-}"   # Name tag, VPC ID (vpc-xxxx) o ARN (arn:aws:ec2:...:vpc/vpc-xxxx)
[[ -z "$REGION" || -z "$IDENT" ]] && { echo "Uso: $0 <region> <vpc-name|vpc-id|vpc-arn>"; exit 1; }

need(){ command -v "$1" >/dev/null || { echo "Falta $1"; exit 2; }; }
need aws; need jq

# --- Normaliza IDENT si viene como ARN ---
if [[ "$IDENT" == arn:aws:ec2:*:vpc/* || "$IDENT" == arn:aws:ec2:*:*:vpc/* ]]; then
  IDENT="${IDENT##*/}"   # deja vpc-xxxx
fi

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text 2>/dev/null || echo "")"

# --- Resolver la VPC por Name tag primero, luego por ID ---
VPC_DESC="$(aws ec2 describe-vpcs --region "$REGION" \
  --filters "Name=tag:Name,Values=${IDENT}" 2>/dev/null || echo '{}')"

if [[ "$(echo "$VPC_DESC" | jq -r '.Vpcs|length')" = "0" ]]; then
  if [[ "$IDENT" =~ ^vpc-([0-9a-f]{8,})$ ]]; then
    VPC_DESC="$(aws ec2 describe-vpcs --region "$REGION" --vpc-ids "$IDENT" 2>/dev/null || echo '{}')"
  fi
fi

[[ "$(echo "$VPC_DESC" | jq -r '.Vpcs|length')" = "0" ]] && { echo "VPC no encontrada por nombre/ID: $IDENT"; exit 3; }

# Accesos directos
VPC_ID="$(echo "$VPC_DESC" | jq -r '.Vpcs[0].VpcId')"
VPC_CIDR="$(echo "$VPC_DESC" | jq -r '.Vpcs[0].CidrBlock')"
VPC_STATE="$(echo "$VPC_DESC" | jq -r '.Vpcs[0].State')"
VPC_TENANCY="$(echo "$VPC_DESC" | jq -r '.Vpcs[0].InstanceTenancy')"
VPC_DHCP_OPTS_ID="$(echo "$VPC_DESC" | jq -r '.Vpcs[0].DhcpOptionsId')"

# Asociaciones CIDR IPv4/IPv6 (como JSON minificado)  ✅ FIX de quoting
VPC_CIDR_ASSOC_JSON="$(echo "$VPC_DESC" | jq -c '
  .Vpcs[0].CidrBlockAssociationSet // [] |
  map({associationId:.AssociationId, cidr:.CidrBlock, state:(.CidrBlockState.State // "")})
')"

VPC_IPV6_ASSOC_JSON="$(echo "$VPC_DESC" | jq -c '
  .Vpcs[0].Ipv6CidrBlockAssociationSet // [] |
  map({
    associationId: .AssociationId,
    ipv6Cidr: (.Ipv6CidrBlock // ""),
    state: (.Ipv6CidrBlockState.State // ""),
    networkBorderGroup: (.NetworkBorderGroup // ""),
    ipv6Pool: (.Ipv6Pool // "")
  })
')"

# Atributos DNS (se consultan con describe-vpc-attribute)
DNS_HOSTNAMES="$(aws ec2 describe-vpc-attribute --region "$REGION" --vpc-id "$VPC_ID" --attribute enableDnsHostnames \
  --query 'EnableDnsHostnames.Value' --output text 2>/dev/null || echo false)"
DNS_SUPPORT="$(aws ec2 describe-vpc-attribute --region "$REGION" --vpc-id "$VPC_ID" --attribute enableDnsSupport \
  --query 'EnableDnsSupport.Value' --output text 2>/dev/null || echo false)"

# IGW adjunto(s)
IGW_JSON="$(aws ec2 describe-internet-gateways --region "$REGION" \
  --filters "Name=attachment.vpc-id,Values=$VPC_ID" 2>/dev/null || echo '{"InternetGateways":[]}')"
IGW_IDS_CSV="$(echo "$IGW_JSON" | jq -r '[.InternetGateways[]?.InternetGatewayId] | join(",")')"

# Route table principal y NACL/SG por defecto
MAIN_RTB_ID="$(aws ec2 describe-route-tables --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=association.main,Values=true" \
  --query 'RouteTables[0].RouteTableId' --output text 2>/dev/null || echo "")"

DEFAULT_NACL_ID="$(aws ec2 describe-network-acls --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=default,Values=true" \
  --query 'NetworkAcls[0].NetworkAclId' --output text 2>/dev/null || echo "")"

DEFAULT_SG_ID="$(aws ec2 describe-security-groups --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=default" \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo "")"

# Flow Logs de la VPC
FLOW_JSON="$(aws ec2 describe-flow-logs --region "$REGION" \
  --filter "Name=resource-id,Values=$VPC_ID" 2>/dev/null || echo '{"FlowLogs":[]}')"
FLOW_COUNT="$(echo "$FLOW_JSON" | jq -r '.FlowLogs|length')"

# DHCP options (detalle)
DHCP_JSON="{}"
if [[ -n "$VPC_DHCP_OPTS_ID" && "$VPC_DHCP_OPTS_ID" != "default" ]]; then
  DHCP_JSON="$(aws ec2 describe-dhcp-options --region "$REGION" \
    --dhcp-options-ids "$VPC_DHCP_OPTS_ID" 2>/dev/null || echo '{"DhcpOptions":[]}')"
fi
DHCP_KV_CSV="$(echo "$DHCP_JSON" | jq -r '
  (.DhcpOptions[0].DhcpConfigurations // [])
  | map(. as $c | "\($c.Key)=\($c.Values|map(.Value)|join(\"|\"))")
  | join(",")
')"

# Tags de la VPC
VPC_TAGS_CSV="$(echo "$VPC_DESC" | jq -r '.Vpcs[0].Tags // [] | map("\(.Key)=\(.Value)") | join(",")')"

# ARN de la VPC (construido)
VPC_ARN=""
[[ -n "$ACCOUNT_ID" ]] && VPC_ARN="arn:aws:ec2:${REGION}:${ACCOUNT_ID}:vpc/${VPC_ID}"

# ---------- Salida .env ----------
cat <<ENV
# --- VPC core ---
VPC_REGION=${REGION}
VPC_ID=${VPC_ID}
VPC_ARN=${VPC_ARN}
VPC_STATE=${VPC_STATE}
VPC_INSTANCE_TENANCY=${VPC_TENANCY}
VPC_CIDR_BLOCK=${VPC_CIDR}
VPC_CIDR_ASSOC_JSON=${VPC_CIDR_ASSOC_JSON}
VPC_IPV6_ASSOC_JSON=${VPC_IPV6_ASSOC_JSON}

# DNS attributes
VPC_ENABLE_DNS_HOSTNAMES=${DNS_HOSTNAMES}
VPC_ENABLE_DNS_SUPPORT=${DNS_SUPPORT}

# Defaults / attachments
VPC_MAIN_ROUTE_TABLE_ID=${MAIN_RTB_ID}
VPC_DEFAULT_NETWORK_ACL_ID=${DEFAULT_NACL_ID}
VPC_DEFAULT_SECURITY_GROUP_ID=${DEFAULT_SG_ID}
VPC_INTERNET_GATEWAY_IDS=${IGW_IDS_CSV}

# DHCP Options
VPC_DHCP_OPTIONS_ID=${VPC_DHCP_OPTS_ID}
VPC_DHCP_OPTIONS_KV=${DHCP_KV_CSV}

# Flow Logs (resumen)
VPC_FLOW_LOG_COUNT=${FLOW_COUNT}
VPC_TAGS=${VPC_TAGS_CSV}
ENV

# Flow Logs detallados (indexados)
for ((i=0; i<${FLOW_COUNT:-0}; i++)); do
  F="$(echo "$FLOW_JSON" | jq -c --argjson i "$i" '.FlowLogs[$i]')"
  FL_ID="$(echo "$F" | jq -r '.FlowLogId')"
  FL_DEST_TYPE="$(echo "$F" | jq -r '.LogDestinationType')"         # cloud-watch-logs | s3 | kinesis-data-firehose
  FL_DEST="$(echo "$F" | jq -r '.LogDestination // empty')"
  FL_GROUP="$(echo "$F" | jq -r '.LogGroupName // empty')"
  FL_TRAFFIC="$(echo "$F" | jq -r '.TrafficType')"                  # ACCEPT | REJECT | ALL
  FL_FORMAT="$(echo "$F" | jq -r '.LogFormat // empty')"
  FL_AGG="$(echo "$F" | jq -r '.MaxAggregationInterval // empty')"  # 60 | 600
  FL_PERM_ARN="$(echo "$F" | jq -r '.DeliverLogsPermissionArn // empty')"
  FL_STATUS="$(echo "$F" | jq -r '.FlowLogStatus // empty')"
  idx=$((i+1))
  cat <<ENV
VPC_FLOW_LOG_${idx}_ID=${FL_ID}
VPC_FLOW_LOG_${idx}_DESTINATION_TYPE=${FL_DEST_TYPE}
VPC_FLOW_LOG_${idx}_DESTINATION=${FL_DEST}
VPC_FLOW_LOG_${idx}_LOG_GROUP_NAME=${FL_GROUP}
VPC_FLOW_LOG_${idx}_TRAFFIC_TYPE=${FL_TRAFFIC}
VPC_FLOW_LOG_${idx}_LOG_FORMAT=${FL_FORMAT}
VPC_FLOW_LOG_${idx}_MAX_AGGREGATION_SECONDS=${FL_AGG}
VPC_FLOW_LOG_${idx}_DELIVER_PERMISSION_ARN=${FL_PERM_ARN}
VPC_FLOW_LOG_${idx}_STATUS=${FL_STATUS}
ENV

  # Tags del flow log como variables individuales
  FTAGS="$(aws ec2 describe-tags --region "$REGION" \
    --filters "Name=resource-id,Values=$FL_ID" 2>/dev/null || echo '{"Tags":[]}')"
  echo "$FTAGS" | jq -r '.Tags[]? | "\(.Key)|\(.Value)"' | \
  while IFS="|" read -r k v; do
    key="VPC_FLOW_LOG_${idx}_TAG_$(echo "$k" | tr '[:lower:]' '[:upper:]' | sed -E 's/[^A-Z0-9]+/_/g')"
    echo "${key}=${v}"
  done
done

# Tags de la VPC como variables individuales
echo "$VPC_DESC" | jq -r '.Vpcs[0].Tags[]? | "\(.Key)|\(.Value)"' | \
while IFS="|" read -r k v; do
  key="VPC_TAG_$(echo "$k" | tr '[:lower:]' '[:upper:]' | sed -E 's/[^A-Z0-9]+/_/g')"
  echo "${key}=${v}"
done

