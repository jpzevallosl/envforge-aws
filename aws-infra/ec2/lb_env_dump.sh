#!/usr/bin/env bash
# lb_env_dump.sh — imprime variables estilo .env para un Load Balancer (ALB/NLB)
set -Eeuo pipefail

REGION="${1:-}"
IDENT="${2:-}"   # LB ARN o LB Name
[[ -z "$REGION" || -z "$IDENT" ]] && { echo "Uso: $0 <region> <lb-arn|lb-name>"; exit 1; }

need() { command -v "$1" >/dev/null || { echo "Falta $1"; exit 2; }; }
need aws; need jq

# 1) Resolver ARN
LB_ARN=""
if [[ "$IDENT" == arn:aws:elasticloadbalancing:* ]]; then
  LB_ARN="$IDENT"
else
  BY_NAME="$(aws elbv2 describe-load-balancers --region "$REGION" --names "$IDENT" 2>/dev/null || true)"
  LB_ARN="$(echo "$BY_NAME" | jq -r '.LoadBalancers[0].LoadBalancerArn // empty')"
  [[ -z "$LB_ARN" ]] && { echo "No se encontró LB por nombre: $IDENT"; exit 3; }
fi

# 2) Describe LB + Attributes + Tags + Listeners
LB_JSON="$(aws elbv2 describe-load-balancers --region "$REGION" --load-balancer-arns "$LB_ARN")"
ATTR_JSON="$(aws elbv2 describe-load-balancer-attributes --region "$REGION" --load-balancer-arn "$LB_ARN")"
TAGS_JSON="$(aws elbv2 describe-tags --region "$REGION" --resource-arns "$LB_ARN" 2>/dev/null || echo '{}')"
LIS_JSON="$(aws elbv2 describe-listeners --region "$REGION" --load-balancer-arn "$LB_ARN" 2>/dev/null || echo '{"Listeners":[]}')"

[[ "$(echo "$LB_JSON" | jq -r '.LoadBalancers|length')" = "0" ]] && { echo "LB no encontrado"; exit 4; }

# 3) Campos base del LB
LB_NAME="$(echo "$LB_JSON" | jq -r '.LoadBalancers[0].LoadBalancerName')"
LB_TYPE="$(echo "$LB_JSON" | jq -r '.LoadBalancers[0].Type')"
LB_SCHEME="$(echo "$LB_JSON" | jq -r '.LoadBalancers[0].Scheme')"
LB_STATUS="$(echo "$LB_JSON" | jq -r '.LoadBalancers[0].State.Code')"
LB_VPC_ID="$(echo "$LB_JSON" | jq -r '.LoadBalancers[0].VpcId')"
LB_IP_TYPE="$(echo "$LB_JSON" | jq -r '.LoadBalancers[0].IpAddressType // empty')"
LB_HOSTED_ZONE="$(echo "$LB_JSON" | jq -r '.LoadBalancers[0].CanonicalHostedZoneId')"
LB_DNS_NAME="$(echo "$LB_JSON" | jq -r '.LoadBalancers[0].DNSName')"
LB_CREATED="$(echo "$LB_JSON" | jq -r '.LoadBalancers[0].CreatedTime')"
LB_SGS_CSV="$(echo "$LB_JSON" | jq -r '.LoadBalancers[0].SecurityGroups // [] | join(",")')"
LB_AZS_CSV="$(echo "$LB_JSON" | jq -r '.LoadBalancers[0].AvailabilityZones // [] | map(.ZoneName) | join(",")')"
LB_SUBNETS_CSV="$(echo "$LB_JSON" | jq -r '.LoadBalancers[0].AvailabilityZones // [] | map(.SubnetId) | join(",")')"

# 4) Atributos (función helper)
attr() { echo "$ATTR_JSON" | jq -r --arg k "$1" '.Attributes[]? | select(.Key==$k) | .Value // empty'; }

ATTR_CROSS_ZONE="$(attr 'load_balancing.cross_zone.enabled')"
ATTR_DELETE_PROT="$(attr 'deletion_protection.enabled')"
ATTR_IDLE_TIMEOUT="$(attr 'idle_timeout.timeout_seconds')"                         # ALB
ATTR_HTTP2_ENABLED="$(attr 'routing.http2.enabled')"
ATTR_WAF_FAIL_OPEN="$(attr 'waf.fail_open.enabled')"
ATTR_DESYNC_MODE="$(attr 'routing.http.desync_mitigation_mode')"
ATTR_DROP_INVALID_HDRS="$(attr 'routing.http.drop_invalid_header_fields.enabled')"
ATTR_XFF_MODE="$(attr 'routing.http.xff_header_processing.mode')"                   # append|preserve|remove
ATTR_XFF_CLIENT_PORT="$(attr 'routing.http.xff_client_port.enabled')"
ATTR_ZONAL_SHIFT_ENABLED="$(attr 'zonal_shift.config.enabled')"

# TLS version & cipher headers (la consola lo muestra como “TLS version and cipher headers”)
TLS1="$(attr 'routing.http.request.x_amzn_tls_version_and_cipher_suite.enabled')"
TLS2="$(attr 'routing.http.request.x_amzn_tls_version_and_cipher_suites.enabled')"
ATTR_TLS_VERSION_CIPHER_HEADERS="${TLS1:-$TLS2}"

# Logs
ATTR_ALB_LOGS_ENABLED="$(attr 'access_logs.s3.enabled')"
ATTR_ALB_LOGS_BUCKET="$(attr 'access_logs.s3.bucket')"
ATTR_ALB_LOGS_PREFIX="$(attr 'access_logs.s3.prefix')"
ATTR_CONN_LOGS_ENABLED="$(attr 'connection_logs.s3.enabled')"                      # NLB
ATTR_CONN_LOGS_BUCKET="$(attr 'connection_logs.s3.bucket')"
ATTR_CONN_LOGS_PREFIX="$(attr 'connection_logs.s3.prefix')"

# 5) Listeners
LIST_COUNT="$(echo "$LIS_JSON" | jq -r '.Listeners|length')"

# 6) Tags (CSV)
TAGS_CSV="$(echo "$TAGS_JSON" | jq -r '.TagDescriptions[0].Tags // [] | map("\(.Key)=\(.Value)") | join(",")')"

# ----------- Salida .env -----------
cat <<ENV
# --- Load Balancer ---
LB_REGION=${REGION}
LB_ARN=${LB_ARN}
LB_NAME=${LB_NAME}
LB_TYPE=${LB_TYPE}
LB_SCHEME=${LB_SCHEME}
LB_STATUS=${LB_STATUS}
LB_VPC_ID=${LB_VPC_ID}
LB_IP_ADDRESS_TYPE=${LB_IP_TYPE}
LB_HOSTED_ZONE_ID=${LB_HOSTED_ZONE}
LB_DNS_NAME=${LB_DNS_NAME}
LB_CREATED_TIME=${LB_CREATED}

# --- Network mapping ---
LB_AVAILABILITY_ZONES=${LB_AZS_CSV}
LB_SUBNET_IDS=${LB_SUBNETS_CSV}

# --- Security ---
LB_SECURITY_GROUP_IDS=${LB_SGS_CSV}

# --- Attributes (consola: Attributes/Monitoring/Protection) ---
LB_ATTR_CROSS_ZONE_ENABLED=${ATTR_CROSS_ZONE}
LB_ATTR_DELETION_PROTECTION_ENABLED=${ATTR_DELETE_PROT}
LB_ATTR_IDLE_TIMEOUT_SECONDS=${ATTR_IDLE_TIMEOUT}
LB_ATTR_HTTP2_ENABLED=${ATTR_HTTP2_ENABLED}
LB_ATTR_WAF_FAIL_OPEN=${ATTR_WAF_FAIL_OPEN}
LB_ATTR_DESYNC_MITIGATION_MODE=${ATTR_DESYNC_MODE}
LB_ATTR_DROP_INVALID_HEADER_FIELDS_ENABLED=${ATTR_DROP_INVALID_HDRS}
LB_ATTR_XFF_HEADER_PROCESSING_MODE=${ATTR_XFF_MODE}
LB_ATTR_XFF_CLIENT_PORT_ENABLED=${ATTR_XFF_CLIENT_PORT}
LB_ATTR_ZONAL_SHIFT_ENABLED=${ATTR_ZONAL_SHIFT_ENABLED}
LB_ATTR_TLS_VERSION_CIPHER_HEADERS_ENABLED=${ATTR_TLS_VERSION_CIPHER_HEADERS}

# Access logs (ALB)
LB_ATTR_ACCESS_LOGS_S3_ENABLED=${ATTR_ALB_LOGS_ENABLED}
LB_ATTR_ACCESS_LOGS_S3_BUCKET=${ATTR_ALB_LOGS_BUCKET}
LB_ATTR_ACCESS_LOGS_S3_PREFIX=${ATTR_ALB_LOGS_PREFIX}
# Connection logs (NLB)
LB_ATTR_CONNECTION_LOGS_S3_ENABLED=${ATTR_CONN_LOGS_ENABLED}
LB_ATTR_CONNECTION_LOGS_S3_BUCKET=${ATTR_CONN_LOGS_BUCKET}
LB_ATTR_CONNECTION_LOGS_S3_PREFIX=${ATTR_CONN_LOGS_PREFIX}

# --- Listeners ---
LB_LISTENER_COUNT=${LIST_COUNT}
ENV

# Bloques por listener: LISTENER_1_*, LISTENER_2_*, ...
for ((i=0; i<LIST_COUNT; i++)); do
  L_ARN="$(echo "$LIS_JSON" | jq -r --argjson i "$i" '.Listeners[$i].ListenerArn')"
  L_PORT="$(echo "$LIS_JSON" | jq -r --argjson i "$i" '.Listeners[$i].Port')"
  L_PROTO="$(echo "$LIS_JSON" | jq -r --argjson i "$i" '.Listeners[$i].Protocol')"
  L_SSL="$(echo "$LIS_JSON" | jq -r --argjson i "$i" '.Listeners[$i].SslPolicy // empty')"
  L_CERTS="$(echo "$LIS_JSON" | jq -r --argjson i "$i" '.Listeners[$i].Certificates // [] | map(.CertificateArn) | join(",")')"
  L_ACT_TYPE="$(echo "$LIS_JSON" | jq -r --argjson i "$i" '.Listeners[$i].DefaultActions[0].Type // empty')"

  # Target groups en la acción por defecto (forward simple o weighted)
  L_TG_ARNS="$(echo "$LIS_JSON" | jq -r --argjson i "$i" '
    if .Listeners[$i].DefaultActions[0].Type=="forward" then
      (
        .Listeners[$i].DefaultActions[0].TargetGroupArn // empty
      ) as $single
      |
      if ($single|length)>0 then $single
      else (.Listeners[$i].DefaultActions[0].ForwardConfig.TargetGroups // [] | map(.TargetGroupArn) | join(","))
      end
    else "" end
  ')"

  idx=$((i+1))
  cat <<ENV
LISTENER_${idx}_ARN=${L_ARN}
LISTENER_${idx}_PROTOCOL=${L_PROTO}
LISTENER_${idx}_PORT=${L_PORT}
LISTENER_${idx}_SSL_POLICY=${L_SSL}
LISTENER_${idx}_CERTIFICATE_ARNS=${L_CERTS}
LISTENER_${idx}_DEFAULT_ACTION_TYPE=${L_ACT_TYPE}
LISTENER_${idx}_DEFAULT_TARGET_GROUP_ARNS=${L_TG_ARNS}
ENV
done

# --- Tags (CSV y TAG_* individuales) ---
echo "LB_TAGS=${TAGS_CSV}"
echo "$TAGS_JSON" | jq -r '.TagDescriptions[0].Tags[]? | "\(.Key)|\(.Value)"' | \
while IFS="|" read -r k v; do
  key="LB_TAG_$(echo "$k" | tr '[:lower:]' '[:upper:]' | sed -E 's/[^A-Z0-9]+/_/g')"
  echo "${key}=${v}"
done

