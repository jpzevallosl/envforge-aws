#!/usr/bin/env bash
# tg_env_dump.sh — imprime variables estilo .env para un Target Group (ALB/NLB)
set -Eeuo pipefail

REGION="${1:-}"
IDENT="${2:-}"   # TG ARN o TG Name
[[ -z "$REGION" || -z "$IDENT" ]] && { echo "Uso: $0 <region> <tg-arn|tg-name>"; exit 1; }

req() { command -v "$1" >/dev/null || { echo "Falta $1 (instala y reintenta)"; exit 2; }; }
req jq; req aws

# 1) Resolver ARN
TG_ARN=""
if [[ "$IDENT" == arn:aws:elasticloadbalancing:* ]]; then
  TG_ARN="$IDENT"
else
  DESC_BY_NAME="$(aws elbv2 describe-target-groups --region "$REGION" --names "$IDENT" 2>/dev/null || true)"
  TG_ARN="$(echo "$DESC_BY_NAME" | jq -r '.TargetGroups[0].TargetGroupArn // empty')"
  [[ -z "$TG_ARN" ]] && { echo "No se encontró TG por nombre: $IDENT"; exit 3; }
fi

# 2) Describe TG + Attributes + Tags
TG_JSON="$(aws elbv2 describe-target-groups --region "$REGION" --target-group-arns "$TG_ARN")"
ATTR_JSON="$(aws elbv2 describe-target-group-attributes --region "$REGION" --target-group-arn "$TG_ARN")"
TAGS_JSON="$(aws elbv2 describe-tags --region "$REGION" --resource-arns "$TG_ARN" 2>/dev/null || echo '{}')"

# 3) Campos del TG (solo lo necesario)
TG_NAME="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].TargetGroupName')"
TG_VPC_ID="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].VpcId // empty')"
TG_TARGET_TYPE="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].TargetType // empty')"
TG_PROTOCOL="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].Protocol // empty')"
TG_PORT="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].Port // empty')"
TG_PROTOCOL_VERSION="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].ProtocolVersion // empty')"
TG_IP_ADDR_TYPE="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].IpAddressType // empty')"   # puede venir vacío

# Health checks
HC_PROTOCOL="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].HealthCheckProtocol // empty')"
HC_PATH="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].HealthCheckPath // empty')"
HC_PORT="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].HealthCheckPort // empty')"
HC_INTERVAL="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].HealthCheckIntervalSeconds // empty')"
HC_TIMEOUT="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].HealthCheckTimeoutSeconds // empty')"
HC_HEALTHY="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].HealthyThresholdCount // empty')"
HC_UNHEALTHY="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].UnhealthyThresholdCount // empty')"
HC_CODES="$(echo "$TG_JSON" | jq -r '.TargetGroups[0].Matcher.HttpCode // empty')"

# 4) Attributes útiles (si no existen, quedan vacíos)
attr() { echo "$ATTR_JSON" | jq -r --arg k "$1" '.Attributes[]? | select(.Key==$k) | .Value // empty'; }

ATTR_DEREG_DELAY="$(attr 'deregistration_delay.timeout_seconds')"
ATTR_ALGO_TYPE="$(attr 'load_balancing.algorithm.type')"                     # round_robin | least_outstanding_requests
ATTR_SLOW_START="$(attr 'slow_start.duration_seconds')"
ATTR_STICKY_ENABLED="$(attr 'stickiness.enabled')"
ATTR_STICKY_TYPE="$(attr 'stickiness.type')"                                 # lb_cookie | app_cookie
ATTR_STICKY_LB_COOKIE_SEC="$(attr 'stickiness.lb_cookie.duration_seconds')"
ATTR_STICKY_APP_COOKIE_NAME="$(attr 'stickiness.app_cookie.cookie_name')"
ATTR_STICKY_APP_COOKIE_SEC="$(attr 'stickiness.app_cookie.duration_seconds')"
ATTR_CROSS_ZONE="$(attr 'load_balancing.cross_zone.enabled')"                # true/false/blank (heredado)
ATTR_HTTP2_ENABLED="$(attr 'routing.http2.enabled')"
ATTR_GRPC_ENABLED="$(attr 'routing.grpc.enabled')"
ATTR_DROP_BAD_HDRS="$(attr 'routing.http.drop_invalid_header_fields.enabled')"
ATTR_PROXY_V2="$(attr 'proxy_protocol_v2.enabled')"                          # NLB

# 5) Tags (CSV y TAG_* variables)
TAGS_CSV="$(echo "$TAGS_JSON" | jq -r '.TagDescriptions[0].Tags // [] | map("\(.Key)=\(.Value)") | join(",")')"

# 6) Salida .env (sin load balancer ni registered targets)
cat <<ENV
# --- Target Group ---
TG_REGION=${REGION}
TG_ARN=${TG_ARN}
TG_NAME=${TG_NAME}
TG_VPC_ID=${TG_VPC_ID}
TG_TARGET_TYPE=${TG_TARGET_TYPE}
TG_IP_ADDRESS_TYPE=${TG_IP_ADDR_TYPE}
TG_PROTOCOL=${TG_PROTOCOL}
TG_PORT=${TG_PORT}
TG_PROTOCOL_VERSION=${TG_PROTOCOL_VERSION}

# --- Health checks ---
TG_HC_PROTOCOL=${HC_PROTOCOL}
TG_HC_PATH=${HC_PATH}
TG_HC_PORT=${HC_PORT}
TG_HC_INTERVAL_SECONDS=${HC_INTERVAL}
TG_HC_TIMEOUT_SECONDS=${HC_TIMEOUT}
TG_HC_HEALTHY_THRESHOLD=${HC_HEALTHY}
TG_HC_UNHEALTHY_THRESHOLD=${HC_UNHEALTHY}
TG_HC_SUCCESS_CODES=${HC_CODES}

# --- Target group attributes ---
TG_ATTR_DEREGISTRATION_DELAY_SECONDS=${ATTR_DEREG_DELAY}
TG_ATTR_ALGORITHM_TYPE=${ATTR_ALGO_TYPE}
TG_ATTR_SLOW_START_SECONDS=${ATTR_SLOW_START}
TG_ATTR_STICKINESS_ENABLED=${ATTR_STICKY_ENABLED}
TG_ATTR_STICKINESS_TYPE=${ATTR_STICKY_TYPE}
TG_ATTR_STICKINESS_LB_COOKIE_DURATION_SECONDS=${ATTR_STICKY_LB_COOKIE_SEC}
TG_ATTR_STICKINESS_APP_COOKIE_NAME=${ATTR_STICKY_APP_COOKIE_NAME}
TG_ATTR_STICKINESS_APP_COOKIE_DURATION_SECONDS=${ATTR_STICKY_APP_COOKIE_SEC}
TG_ATTR_CROSS_ZONE_ENABLED=${ATTR_CROSS_ZONE}
TG_ATTR_HTTP2_ENABLED=${ATTR_HTTP2_ENABLED}
TG_ATTR_GRPC_ENABLED=${ATTR_GRPC_ENABLED}
TG_ATTR_DROP_INVALID_HEADER_FIELDS_ENABLED=${ATTR_DROP_BAD_HDRS}
TG_ATTR_PROXY_PROTOCOL_V2_ENABLED=${ATTR_PROXY_V2}

# --- Tags ---
TG_TAGS=${TAGS_CSV}
ENV

# TAG_* individuales (útiles para CDK/CloudFormation)
echo "$TAGS_JSON" | jq -r '.TagDescriptions[0].Tags[]? | "\(.Key)|\(.Value)"' | \
while IFS="|" read -r k v; do
  key="TG_TAG_$(echo "$k" | tr '[:lower:]' '[:upper:]' | sed -E 's/[^A-Z0-9]+/_/g')"
  echo "${key}=${v}"
done
