#!/usr/bin/env bash
# apigw_env_dump.sh — SOLO LEE y escupe variables .env para API Gateway (v2 HTTP/WebSocket o v1 REST)
set -Eeuo pipefail

REGION="${1:-}"
IDENT="${2:-}"   # nombre, ID o ARN
[[ -z "$REGION" || -z "$IDENT" ]] && { echo "Uso: $0 <region> <api-name|api-id|api-arn>"; exit 1; }

need(){ command -v "$1" >/dev/null || { echo "Falta $1 (instala y reintenta)"; exit 2; }; }
need aws; need jq

# Declaración global para evitar 'unbound variable' con set -u
declare -A NEEDED_VPC_LINKS=()

# =========================================================
# 1) Intento: API Gateway v2 (HTTP / WEBSOCKET)
# =========================================================
V2_LIST="$(aws apigatewayv2 get-apis --region "$REGION" 2>/dev/null || echo '{"Items": []}')"

# Resolver por nombre o id
V2_MATCH="$(echo "$V2_LIST" | jq -c --arg q "$IDENT" '
  .Items
  | map(select(.Name==$q or .ApiId==$q or .ApiEndpoint==$q))
  | .[0]
')"

# Si NO match y es ARN del estilo v2 (/apis/{id}), extraer id y buscar
if [[ "$V2_MATCH" == "null" && "$IDENT" == arn:aws:apigateway:*:*:/apis/* ]]; then
  API_ID_FROM_ARN="${IDENT##*/apis/}"
  API_ID_FROM_ARN="${API_ID_FROM_ARN%%/*}"
  V2_MATCH="$(echo "$V2_LIST" | jq -c --arg id "$API_ID_FROM_ARN" '(.Items|map(select(.ApiId==$id)))[0]')"
fi

if [[ "$V2_MATCH" != "null" ]]; then
  API_ID="$(echo "$V2_MATCH" | jq -r '.ApiId')"
  API_NAME="$(echo "$V2_MATCH" | jq -r '.Name')"
  API_PROTOCOL="$(echo "$V2_MATCH" | jq -r '.ProtocolType')"
  API_DESC="$(echo "$V2_MATCH" | jq -r '.Description // empty')"
  API_VERSION="$(echo "$V2_MATCH" | jq -r '.Version // empty')"
  API_ENDPOINT="$(echo "$V2_MATCH" | jq -r '.ApiEndpoint // empty')"
  API_DISABLE_EXEC="$(echo "$V2_MATCH" | jq -r '.DisableExecuteApiEndpoint // false')"
  API_ROUTE_SEL_EXPR="$(echo "$V2_MATCH" | jq -r '.RouteSelectionExpression // empty')"
  API_APIKEY_SEL_EXPR="$(echo "$V2_MATCH" | jq -r '.ApiKeySelectionExpression // empty')"
  API_CORS_JSON="$(echo "$V2_MATCH" | jq -c '.CorsConfiguration // {}')"

  # Tags (API-level)
  API_ARN="arn:aws:apigateway:${REGION}::/apis/${API_ID}"
  TAGS_JSON="$(aws apigatewayv2 get-tags --region "$REGION" --resource-arn "$API_ARN" 2>/dev/null || echo '{}')"
  TAGS_CSV="$(echo "$TAGS_JSON" | jq -r '.Tags? | to_entries | map("\(.key)=\(.value)") | join(",")')"

  # Stages
  STAGES_JSON="$(aws apigatewayv2 get-stages --region "$REGION" --api-id "$API_ID" 2>/dev/null || echo '{"Items": []}')"
  STAGE_COUNT="$(echo "$STAGES_JSON" | jq -r '.Items|length')"

  # Routes & Integrations
  ROUTES_JSON="$(aws apigatewayv2 get-routes --region "$REGION" --api-id "$API_ID" 2>/dev/null || echo '{"Items": []}')"
  INTS_JSON="$(aws apigatewayv2 get-integrations --region "$REGION" --api-id "$API_ID" 2>/dev/null || echo '{"Items": []}')"
  ROUTE_COUNT="$(echo "$ROUTES_JSON" | jq -r '.Items|length')"
  INT_COUNT="$(echo "$INTS_JSON" | jq -r '.Items|length')"

  # Authorizers
  AUTHZ_JSON="$(aws apigatewayv2 get-authorizers --region "$REGION" --api-id "$API_ID" 2>/dev/null || echo '{"Items": []}')"
  AUTHZ_COUNT="$(echo "$AUTHZ_JSON" | jq -r '.Items|length')"

  # Domain names + API mappings (solo los de este API)
  DOMS_JSON="$(aws apigatewayv2 get-domain-names --region "$REGION" 2>/dev/null || echo '{"Items":[]}')"
  DOM_COUNT="$(echo "$DOMS_JSON" | jq -r '.Items|length')"

  # VPC Links referenciados por integraciones
  VPC_LINK_IDS="$(echo "$INTS_JSON" | jq -r '.Items[]? | select(.ConnectionType=="VPC_LINK") | .ConnectionId' | sort -u | paste -sd, -)"
  VPCS_JSON="{}"
  if [[ -n "$VPC_LINK_IDS" ]]; then
    ALL_VPCS="$(aws apigatewayv2 get-vpc-links --region "$REGION" 2>/dev/null || echo '{"Items":[]}')"
    VPCS_JSON="$(echo "$ALL_VPCS" | jq -c --arg ids "$VPC_LINK_IDS" '
      .Items | map(select((.VpcLinkId) as $id | ($ids|split(",")|index($id))))')"
  fi

  # ---------- Salida .env v2 ----------
  cat <<ENV
# --- API Gateway v2 (HTTP/WebSocket) ---
APIGW_REGION=${REGION}
APIGW_STYLE=V2
APIGW_API_ID=${API_ID}
APIGW_API_NAME=${API_NAME}
APIGW_PROTOCOL_TYPE=${API_PROTOCOL}
APIGW_DESCRIPTION=${API_DESC}
APIGW_VERSION_LABEL=${API_VERSION}
APIGW_API_ENDPOINT=${API_ENDPOINT}
APIGW_DISABLE_EXECUTE_API_ENDPOINT=${API_DISABLE_EXEC}
APIGW_ROUTE_SELECTION_EXPRESSION=${API_ROUTE_SEL_EXPR}
APIGW_APIKEY_SELECTION_EXPRESSION=${API_APIKEY_SEL_EXPR}
APIGW_CORS_JSON=${API_CORS_JSON}
APIGW_TAGS=${TAGS_CSV}

# Stages
APIGW_STAGE_COUNT=${STAGE_COUNT}
ENV

  for ((i=0;i<STAGE_COUNT;i++)); do
    S="$(echo "$STAGES_JSON" | jq -c --argjson i "$i" '.Items[$i]')"
    S_NAME="$(echo "$S" | jq -r '.StageName')"
    S_AUTO="$(echo "$S" | jq -r '.AutoDeploy // false')"
    S_DESC="$(echo "$S" | jq -r '.Description // empty')"
    S_VARS_JSON="$(echo "$S" | jq -c '.StageVariables // {}')"
    S_ACCESS_DEST="$(echo "$S" | jq -r '.AccessLogSettings.DestinationArn // empty')"
    S_ACCESS_FMT="$(echo "$S" | jq -r '.AccessLogSettings.Format // empty')"
    S_DEFAULT_ROUTE_SETTINGS="$(echo "$S" | jq -c '.DefaultRouteSettings // {}')"
    S_ROUTE_SETTINGS="$(echo "$S" | jq -c '.RouteSettings // {}')"

    idx=$((i+1))
    cat <<ENV
APIGW_STAGE_${idx}_NAME=${S_NAME}
APIGW_STAGE_${idx}_AUTO_DEPLOY=${S_AUTO}
APIGW_STAGE_${idx}_DESCRIPTION=${S_DESC}
APIGW_STAGE_${idx}_VARIABLES_JSON=${S_VARS_JSON}
APIGW_STAGE_${idx}_ACCESS_LOG_DEST_ARN=${S_ACCESS_DEST}
APIGW_STAGE_${idx}_ACCESS_LOG_FORMAT=${S_ACCESS_FMT}
APIGW_STAGE_${idx}_DEFAULT_ROUTE_SETTINGS_JSON=${S_DEFAULT_ROUTE_SETTINGS}
APIGW_STAGE_${idx}_ROUTE_SETTINGS_JSON=${S_ROUTE_SETTINGS}
ENV
  done

  # Rutas e integraciones
  echo "APIGW_ROUTE_COUNT=${ROUTE_COUNT}"
  for ((i=0;i<ROUTE_COUNT;i++)); do
    R="$(echo "$ROUTES_JSON" | jq -c --argjson i "$i" '.Items[$i]')"
    R_KEY="$(echo "$R" | jq -r '.RouteKey')"
    R_ID="$(echo "$R" | jq -r '.RouteId')"
    R_AUTH_TYPE="$(echo "$R" | jq -r '.AuthorizationType // empty')"
    R_AUTHZ_ID="$(echo "$R" | jq -r '.AuthorizerId // empty')"
    R_TARGET="$(echo "$R" | jq -r '.Target // empty')" # "integrations/abc123" o vacío

    # Resolver Integration
    I_ID=""; [[ "$R_TARGET" == integrations/* ]] && I_ID="${R_TARGET##*/}"
    I_JSON="{}"
    if [[ -n "$I_ID" ]]; then
      I_JSON="$(echo "$INTS_JSON" | jq -c --arg id "$I_ID" '
        (.Items|map(select(.IntegrationId==$id)))[0] // {}')"
    fi

    I_TYPE="$(echo "$I_JSON" | jq -r '.IntegrationType // empty')"
    I_URI="$(echo "$I_JSON" | jq -r '.IntegrationUri // empty')"
    I_METHOD="$(echo "$I_JSON" | jq -r '.IntegrationMethod // empty')"
    I_PAYLOAD="$(echo "$I_JSON" | jq -r '.PayloadFormatVersion // empty')"
    I_CONN_TYPE="$(echo "$I_JSON" | jq -r '.ConnectionType // empty')"
    I_CONN_ID="$(echo "$I_JSON" | jq -r '.ConnectionId // empty')"
    I_TIMEOUT="$(echo "$I_JSON" | jq -r '.TimeoutInMillis // empty')"
    I_TLS_SNI="$(echo "$I_JSON" | jq -r '.TlsConfig.ServerNameToVerify // empty')"
    I_CRED_ARN="$(echo "$I_JSON" | jq -r '.CredentialsArn // empty')"
    I_REQ_PARAMS_JSON="$(echo "$I_JSON" | jq -c '.RequestParameters // {}')"
    I_RESP_PARAMS_JSON="$(echo "$I_JSON" | jq -c '.ResponseParameters // {}')"

    idx=$((i+1))
    cat <<ENV
APIGW_ROUTE_${idx}_ID=${R_ID}
APIGW_ROUTE_${idx}_KEY=${R_KEY}
APIGW_ROUTE_${idx}_AUTH_TYPE=${R_AUTH_TYPE}
APIGW_ROUTE_${idx}_AUTHORIZER_ID=${R_AUTHZ_ID}
APIGW_ROUTE_${idx}_TARGET_INTEGRATION_ID=${I_ID}
APIGW_INT_${idx}_TYPE=${I_TYPE}
APIGW_INT_${idx}_URI=${I_URI}
APIGW_INT_${idx}_METHOD=${I_METHOD}
APIGW_INT_${idx}_PAYLOAD_FORMAT_VERSION=${I_PAYLOAD}
APIGW_INT_${idx}_CONNECTION_TYPE=${I_CONN_TYPE}
APIGW_INT_${idx}_VPC_LINK_ID=${I_CONN_ID}
APIGW_INT_${idx}_TIMEOUT_MS=${I_TIMEOUT}
APIGW_INT_${idx}_TLS_SNI=${I_TLS_SNI}
APIGW_INT_${idx}_CREDENTIALS_ARN=${I_CRED_ARN}
APIGW_INT_${idx}_REQUEST_PARAMS_JSON=${I_REQ_PARAMS_JSON}
APIGW_INT_${idx}_RESPONSE_PARAMS_JSON=${I_RESP_PARAMS_JSON}
ENV
  done

  # Authorizers
  echo "APIGW_AUTHORIZER_COUNT=${AUTHZ_COUNT}"
  for ((i=0;i<AUTHZ_COUNT;i++)); do
    A="$(echo "$AUTHZ_JSON" | jq -c --argjson i "$i" '.Items[$i]')"
    A_ID="$(echo "$A" | jq -r '.AuthorizerId')"
    A_NAME="$(echo "$A" | jq -r '.Name')"
    A_TYPE="$(echo "$A" | jq -r '.AuthorizerType')"
    A_IDP_ARN="$(echo "$A" | jq -r '.IdentitySource[]? // empty' | paste -sd, -)"
    A_JWT_ISSUER="$(echo "$A" | jq -r '.JwtConfiguration.Issuer // empty')"
    A_JWT_AUD="$(echo "$A" | jq -r '.JwtConfiguration.Audience // [] | join(",")')"
    idx=$((i+1))
    cat <<ENV
APIGW_AUTHZ_${idx}_ID=${A_ID}
APIGW_AUTHZ_${idx}_NAME=${A_NAME}
APIGW_AUTHZ_${idx}_TYPE=${A_TYPE}
APIGW_AUTHZ_${idx}_IDENTITY_SOURCES=${A_IDP_ARN}
APIGW_AUTHZ_${idx}_JWT_ISSUER=${A_JWT_ISSUER}
APIGW_AUTHZ_${idx}_JWT_AUDIENCE=${A_JWT_AUD}
ENV
  done

  # Domain names + API mappings de este API
  echo "APIGW_DOMAIN_COUNT=${DOM_COUNT}"
  for ((i=0;i<DOM_COUNT;i++)); do
    D_NAME="$(echo "$DOMS_JSON" | jq -r --argjson i "$i" '.Items[$i].DomainName')"
    # Mappings del dominio
    MAPS="$(aws apigatewayv2 get-api-mappings --region "$REGION" --domain-name "$D_NAME" 2>/dev/null || echo '{"Items":[]}')"
    MAPS_FOR_API="$(echo "$MAPS" | jq -c --arg id "$API_ID" '[.Items[]|select(.ApiId==$id)]')"
    MAPS_COUNT="$(echo "$MAPS_FOR_API" | jq -r 'length')"
    [[ "$MAPS_COUNT" == "0" ]] && continue
    for ((m=0;m<MAPS_COUNT;m++)); do
      M="$(echo "$MAPS_FOR_API" | jq -c --argjson m "$m" '.[$m]')"
      M_API_ID="$(echo "$M" | jq -r '.ApiId')"
      M_STAGE="$(echo "$M" | jq -r '.Stage')"
      M_BASEPATH="$(echo "$M" | jq -r '.ApiMappingKey // "(root)"')"
      idx=$((m+1))
      echo "APIGW_DOMAIN_${i}_NAME=${D_NAME}"
      echo "APIGW_DOMAIN_${i}_MAP_${idx}_API_ID=${M_API_ID}"
      echo "APIGW_DOMAIN_${i}_MAP_${idx}_STAGE=${M_STAGE}"
      echo "APIGW_DOMAIN_${i}_MAP_${idx}_BASE_PATH=${M_BASEPATH}"
    done
  done

  # VPC Links usados por las integraciones
  VPCS_LEN="$(echo "$VPCS_JSON" | jq -r 'length')"
  echo "APIGW_VPC_LINK_COUNT=${VPCS_LEN}"
  for ((i=0;i<VPCS_LEN;i++)); do
    V="$(echo "$VPCS_JSON" | jq -c --argjson i "$i" '.[$i]')"
    VID="$(echo "$V" | jq -r '.VpcLinkId')"
    VNAME="$(echo "$V" | jq -r '.Name')"
    VSGS="$(echo "$V" | jq -r '.SecurityGroupIds|join(",")')"
    VSUBS="$(echo "$V" | jq -r '.SubnetIds|join(",")')"
    VSTAT="$(echo "$V" | jq -r '.VpcLinkStatus')"
    idx=$((i+1))
    cat <<ENV
APIGW_VPC_LINK_${idx}_ID=${VID}
APIGW_VPC_LINK_${idx}_NAME=${VNAME}
APIGW_VPC_LINK_${idx}_SECURITY_GROUP_IDS=${VSGS}
APIGW_VPC_LINK_${idx}_SUBNET_IDS=${VSUBS}
APIGW_VPC_LINK_${idx}_STATUS=${VSTAT}
ENV
  done

  exit 0
fi

# =========================================================
# 2) Fallback: API Gateway v1 (REST API)
# =========================================================
RESTS="$(aws apigateway get-rest-apis --region "$REGION" --max-items 500 2>/dev/null || echo '{"items":[]}')"
REST_MATCH="$(echo "$RESTS" | jq -c --arg q "$IDENT" '
  .items
  | map(select(.name==$q or .id==$q))
  | .[0]
')"

# Si es ARN v1 (/restapis/{id}), extraer id y buscar
if [[ "$REST_MATCH" == "null" && "$IDENT" == arn:aws:apigateway:*:*:/restapis/* ]]; then
  RID="${IDENT##*/restapis/}"; RID="${RID%%/*}"
  REST_MATCH="$(echo "$RESTS" | jq -c --arg id "$RID" '(.items|map(select(.id==$id)))[0]')"
fi

[[ "$REST_MATCH" == "null" || -z "$REST_MATCH" ]] && { echo "No se encontró API Gateway por nombre/ID/ARN: $IDENT"; exit 10; }

R_ID="$(echo "$REST_MATCH" | jq -r '.id')"
R_NAME="$(echo "$REST_MATCH" | jq -r '.name')"
R_DESC="$(echo "$REST_MATCH" | jq -r '.description // empty')"
R_VER="$(echo "$REST_MATCH" | jq -r '.version // empty')"
R_APIKEY_SOURCE="$(echo "$REST_MATCH" | jq -r '.apiKeySource // empty')"
R_BIN_MEDIA="$(echo "$REST_MATCH" | jq -r '.binaryMediaTypes // [] | join(",")')"
R_MIN_COMP="$(echo "$REST_MATCH" | jq -r '.minimumCompressionSize // empty')"
R_POLICY="$(echo "$REST_MATCH" | jq -c '.policy // {}')"
R_ENDPOINT_TYPES="$(echo "$REST_MATCH" | jq -r '.endpointConfiguration.types // [] | join(",")')"
R_VPCE_IDS="$(echo "$REST_MATCH" | jq -r '.endpointConfiguration.vpcEndpointIds // [] | join(",")')"

# Tags (API-level)
R_ARN="arn:aws:apigateway:${REGION}::/restapis/${R_ID}"
R_TAGS_JSON="$(aws apigateway get-tags --region "$REGION" --resource-arn "$R_ARN" 2>/dev/null || echo '{}')"
R_TAGS_CSV="$(echo "$R_TAGS_JSON" | jq -r '.tags? | to_entries | map("\(.key)=\(.value)") | join(",")')"

# Stages
R_STAGES_JSON="$(aws apigateway get-stages --region "$REGION" --rest-api-id "$R_ID" 2>/dev/null || echo '{"item":[]}')"
R_STAGE_COUNT="$(echo "$R_STAGES_JSON" | jq -r '.item|length')"

# Resources (paths) + Methods & Integrations
RES_JSON="$(aws apigateway get-resources --region "$REGION" --rest-api-id "$R_ID" 2>/dev/null || echo '{"items":[]}')"
RES_COUNT="$(echo "$RES_JSON" | jq -r '.items|length')"

# Authorizers
R_AUTHZ_JSON="$(aws apigateway get-authorizers --region "$REGION" --rest-api-id "$R_ID" 2>/dev/null || echo '{"items":[]}')"
R_AUTHZ_COUNT="$(echo "$R_AUTHZ_JSON" | jq -r '.items|length')"

# Models
R_MODELS_JSON="$(aws apigateway get-models --region "$REGION" --rest-api-id "$R_ID" 2>/dev/null || echo '{"items":[]}')"
R_MODELS_COUNT="$(echo "$R_MODELS_JSON" | jq -r '.items|length')"

# Domain names + base path mappings hacia este API
R_DOMS_JSON="$(aws apigateway get-domain-names --region "$REGION" 2>/dev/null || echo '{"items":[]}')"

# (Re)inicia el acumulador de VPC Links por si venimos de otra rama
declare -A NEEDED_VPC_LINKS=()

# ---------- Salida .env v1 (cabecera) ----------
cat <<ENV
# --- API Gateway v1 (REST) ---
APIGW_REGION=${REGION}
APIGW_STYLE=V1_REST
APIGW_REST_API_ID=${R_ID}
APIGW_REST_API_NAME=${R_NAME}
APIGW_DESCRIPTION=${R_DESC}
APIGW_VERSION_LABEL=${R_VER}
APIGW_APIKEY_SOURCE=${R_APIKEY_SOURCE}
APIGW_BINARY_MEDIA_TYPES=${R_BIN_MEDIA}
APIGW_MIN_COMPRESSION_SIZE=${R_MIN_COMP}
APIGW_POLICY_JSON=${R_POLICY}
APIGW_ENDPOINT_TYPES=${R_ENDPOINT_TYPES}
APIGW_VPC_ENDPOINT_IDS=${R_VPCE_IDS}
APIGW_TAGS=${R_TAGS_CSV}

# Stages
APIGW_STAGE_COUNT=${R_STAGE_COUNT}
ENV

# Stages con settings
for ((i=0;i<R_STAGE_COUNT;i++)); do
  S="$(echo "$R_STAGES_JSON" | jq -c --argjson i "$i" '.item[$i]')"
  S_NAME="$(echo "$S" | jq -r '.stageName')"
  S_DEPLOY_ID="$(echo "$S" | jq -r '.deploymentId // empty')"
  S_DESC="$(echo "$S" | jq -r '.description // empty')"
  S_CACHE_ENABLED="$(echo "$S" | jq -r '.cacheClusterEnabled // false')"
  S_CACHE_SIZE="$(echo "$S" | jq -r '.cacheClusterSize // empty')"
  S_TRACING="$(echo "$S" | jq -r '.tracingEnabled // false')"
  S_WEBACL="$(echo "$S" | jq -r '.webAclArn // empty')"
  S_VARS_JSON="$(echo "$S" | jq -c '.variables // {}')"
  S_ACCESS_DEST="$(echo "$S" | jq -r '.accessLogSettings.destinationArn // empty')"
  S_ACCESS_FMT="$(echo "$S" | jq -r '.accessLogSettings.format // empty')"
  S_METHOD_SETTINGS_JSON="$(echo "$S" | jq -c '.methodSettings // {}')"

  idx=$((i+1))
  cat <<ENV
APIGW_STAGE_${idx}_NAME=${S_NAME}
APIGW_STAGE_${idx}_DEPLOYMENT_ID=${S_DEPLOY_ID}
APIGW_STAGE_${idx}_DESCRIPTION=${S_DESC}
APIGW_STAGE_${idx}_CACHE_CLUSTER_ENABLED=${S_CACHE_ENABLED}
APIGW_STAGE_${idx}_CACHE_CLUSTER_SIZE=${S_CACHE_SIZE}
APIGW_STAGE_${idx}_TRACING_ENABLED=${S_TRACING}
APIGW_STAGE_${idx}_WEB_ACL_ARN=${S_WEBACL}
APIGW_STAGE_${idx}_VARIABLES_JSON=${S_VARS_JSON}
APIGW_STAGE_${idx}_ACCESS_LOG_DEST_ARN=${S_ACCESS_DEST}
APIGW_STAGE_${idx}_ACCESS_LOG_FORMAT=${S_ACCESS_FMT}
APIGW_STAGE_${idx}_METHOD_SETTINGS_JSON=${S_METHOD_SETTINGS_JSON}
ENV
done

# Resources y métodos
echo "APIGW_RESOURCE_COUNT=${RES_COUNT}"
for ((r=0;r<RES_COUNT;r++)); do
  RSC="$(echo "$RES_JSON" | jq -c --argjson r "$r" '.items[$r]')"
  RID="$(echo "$RSC" | jq -r '.id')"
  RPATH="$(echo "$RSC" | jq -r '.path')"
  METHODS="$(echo "$RSC" | jq -r '.resourceMethods|keys[]?' 2>/dev/null || true)"

  echo "APIGW_RES_${r}_ID=${RID}"
  echo "APIGW_RES_${r}_PATH=${RPATH}"

  # Por cada método: get-method + get-integration
  if [[ -n "$METHODS" ]]; then
    while IFS= read -r METH; do
      GM="$(aws apigateway get-method --region "$REGION" --rest-api-id "$R_ID" --resource-id "$RID" --http-method "$METH" 2>/dev/null || echo '{}')"
      AUTH_TYPE="$(echo "$GM" | jq -r '.authorizationType // empty')"
      AUTHZ_ID="$(echo "$GM" | jq -r '.authorizerId // empty')"
      APIKEY_REQ="$(echo "$GM" | jq -r '.apiKeyRequired // false')"
      REQ_PARAMS_JSON="$(echo "$GM" | jq -c '.requestParameters // {}')"
      REQ_MODELS_JSON="$(echo "$GM" | jq -c '.requestModels // {}')"

      GI="$(aws apigateway get-integration --region "$REGION" --rest-api-id "$R_ID" --resource-id "$RID" --http-method "$METH" 2>/dev/null || echo '{}')"
      I_TYPE="$(echo "$GI" | jq -r '.type // empty')"                      # HTTP, HTTP_PROXY, AWS, AWS_PROXY, MOCK
      I_URI="$(echo "$GI" | jq -r '.uri // empty')"
      I_HTTP_METHOD="$(echo "$GI" | jq -r '.httpMethod // empty')"
      I_CONN_TYPE="$(echo "$GI" | jq -r '.connectionType // empty')"       # INTERNET | VPC_LINK
      I_CONN_ID="$(echo "$GI" | jq -r '.connectionId // empty')"           # VpcLinkId
      I_TIMEOUT="$(echo "$GI" | jq -r '.timeoutInMillis // empty')"
      I_CRED="$(echo "$GI" | jq -r '.credentials // empty')"
      I_PASSTHROUGH="$(echo "$GI" | jq -r '.passthroughBehavior // empty')"
      I_CACHE_NS="$(echo "$GI" | jq -r '.cacheNamespace // empty')"
      I_CACHE_KEYS_CSV="$(echo "$GI" | jq -r '.cacheKeyParameters // [] | join(",")')"
      I_CONTENT_HANDLING="$(echo "$GI" | jq -r '.contentHandling // empty')"
      I_REQPARAMS_JSON="$(echo "$GI" | jq -c '.requestParameters // {}')"
      I_REQTMPL_JSON="$(echo "$GI" | jq -c '.requestTemplates // {}')"

      # acumular VPC Link usado
      if [[ -n "$I_CONN_ID" ]]; then NEEDED_VPC_LINKS["$I_CONN_ID"]=1; fi

      echo "APIGW_RES_${r}_${METH}_AUTH_TYPE=${AUTH_TYPE}"
      echo "APIGW_RES_${r}_${METH}_AUTHORIZER_ID=${AUTHZ_ID}"
      echo "APIGW_RES_${r}_${METH}_APIKEY_REQUIRED=${APIKEY_REQ}"
      echo "APIGW_RES_${r}_${METH}_REQ_PARAMS_JSON=${REQ_PARAMS_JSON}"
      echo "APIGW_RES_${r}_${METH}_REQ_MODELS_JSON=${REQ_MODELS_JSON}"

      echo "APIGW_RES_${r}_${METH}_INT_TYPE=${I_TYPE}"
      echo "APIGW_RES_${r}_${METH}_INT_URI=${I_URI}"
      echo "APIGW_RES_${r}_${METH}_INT_HTTP_METHOD=${I_HTTP_METHOD}"
      echo "APIGW_RES_${r}_${METH}_INT_CONNECTION_TYPE=${I_CONN_TYPE}"
      echo "APIGW_RES_${r}_${METH}_INT_VPC_LINK_ID=${I_CONN_ID}"
      echo "APIGW_RES_${r}_${METH}_INT_TIMEOUT_MS=${I_TIMEOUT}"
      echo "APIGW_RES_${r}_${METH}_INT_CREDENTIALS_ARN=${I_CRED}"
      echo "APIGW_RES_${r}_${METH}_INT_PASSTHROUGH=${I_PASSTHROUGH}"
      echo "APIGW_RES_${r}_${METH}_INT_CACHE_NAMESPACE=${I_CACHE_NS}"
      echo "APIGW_RES_${r}_${METH}_INT_CACHE_KEY_PARAMS=${I_CACHE_KEYS_CSV}"
      echo "APIGW_RES_${r}_${METH}_INT_CONTENT_HANDLING=${I_CONTENT_HANDLING}"
      echo "APIGW_RES_${r}_${METH}_INT_REQ_PARAMS_JSON=${I_REQPARAMS_JSON}"
      echo "APIGW_RES_${r}_${METH}_INT_REQ_TEMPLATES_JSON=${I_REQTMPL_JSON}"
    done <<< "$METHODS"
  fi
done

# Authorizers
echo "APIGW_AUTHORIZER_COUNT=${R_AUTHZ_COUNT}"
for ((i=0;i<R_AUTHZ_COUNT;i++)); do
  A="$(echo "$R_AUTHZ_JSON" | jq -c --argjson i "$i" '.items[$i]')"
  A_ID="$(echo "$A" | jq -r '.id')"
  A_NAME="$(echo "$A" | jq -r '.name')"
  A_TYPE="$(echo "$A" | jq -r '.type')"   # TOKEN | COGNITO_USER_POOLS | REQUEST
  A_PROVIDER_ARNS="$(echo "$A" | jq -r '.providerARNs // [] | join(",")')"
  A_AUTHORIZER_URI="$(echo "$A" | jq -r '.authorizerUri // empty')"
  A_AUTH_RESULT_TTL="$(echo "$A" | jq -r '.authorizerResultTtlInSeconds // empty')"
  idx=$((i+1))
  cat <<ENV
APIGW_AUTHZ_${idx}_ID=${A_ID}
APIGW_AUTHZ_${idx}_NAME=${A_NAME}
APIGW_AUTHZ_${idx}_TYPE=${A_TYPE}
APIGW_AUTHZ_${idx}_PROVIDER_ARNS=${A_PROVIDER_ARNS}
APIGW_AUTHZ_${idx}_AUTHORIZER_URI=${A_AUTHORIZER_URI}
APIGW_AUTHZ_${idx}_RESULT_TTL_SECONDS=${A_AUTH_RESULT_TTL}
ENV
done

# Models (resumen)
echo "APIGW_MODEL_COUNT=${R_MODELS_COUNT}"
for ((i=0;i<R_MODELS_COUNT;i++)); do
  M="$(echo "$R_MODELS_JSON" | jq -c --argjson i "$i" '.items[$i]')"
  MN="$(echo "$M" | jq -r '.name')"
  MC="$(echo "$M" | jq -r '.contentType')"
  MID="$(echo "$M" | jq -r '.id')"
  idx=$((i+1))
  echo "APIGW_MODEL_${idx}_ID=${MID}"
  echo "APIGW_MODEL_${idx}_NAME=${MN}"
  echo "APIGW_MODEL_${idx}_CONTENT_TYPE=${MC}"
done

# Domain names + base path mappings destinados a este API
R_DOM_COUNT="$(echo "$R_DOMS_JSON" | jq -r '.items|length')"
echo "APIGW_DOMAIN_COUNT=${R_DOM_COUNT}"
for ((i=0;i<R_DOM_COUNT;i++)); do
  D_NAME="$(echo "$R_DOMS_JSON" | jq -r --argjson i "$i" '.items[$i].domainName')"
  BPM="$(aws apigateway get-base-path-mappings --region "$REGION" --domain-name "$D_NAME" 2>/dev/null || echo '{"items":[]}')"
  BPM_FOR_API="$(echo "$BPM" | jq -c --arg id "$R_ID" '[.items[]|select(.restApiId==$id)]')"
  BPM_COUNT="$(echo "$BPM_FOR_API" | jq -r 'length')"
  [[ "$BPM_COUNT" == "0" ]] && continue
  for ((m=0;m<BPM_COUNT;m++)); do
    B="$(echo "$BPM_FOR_API" | jq -c --argjson m "$m" '.[$m]')"
    B_BASE="$(echo "$B" | jq -r '.basePath // "(root)"')"
    B_STAGE="$(echo "$B" | jq -r '.stage // empty')"
    echo "APIGW_DOMAIN_${i}_NAME=${D_NAME}"
    echo "APIGW_DOMAIN_${i}_MAP_${m}_BASE_PATH=${B_BASE}"
    echo "APIGW_DOMAIN_${i}_MAP_${m}_STAGE=${B_STAGE}"
  done
done

# VPC Links usados por integraciones (REST v1)
if (( ${#NEEDED_VPC_LINKS[@]} > 0 )); then
  ALL_VPCS="$(aws apigateway get-vpc-links --region "$REGION" 2>/dev/null || echo '{"items":[]}')"
  # Construir arreglo JSON con los IDs a buscar
  IDS_JSON="$(printf '%s\n' "${!NEEDED_VPC_LINKS[@]}" | jq -R -s 'split("\n")|map(select(length>0))')"
  SEL="$(echo "$ALL_VPCS" | jq -c --argjson arr "$IDS_JSON" '
    .items | map(select(.id as $id | ($arr|index($id))))
  ')"
  VLEN="$(echo "$SEL" | jq -r 'length')"
  echo "APIGW_VPC_LINK_COUNT=${VLEN}"
  for ((i=0;i<VLEN;i++)); do
    V="$(echo "$SEL" | jq -c --argjson i "$i" '.[$i]')"
    VID="$(echo "$V" | jq -r '.id')"
    VNAME="$(echo "$V" | jq -r '.name')"
    VSTAT="$(echo "$V" | jq -r '.status')"
    VSGS="$(echo "$V" | jq -r '.securityGroupIds|join(",")')"
    VSUBS="$(echo "$V" | jq -r '.subnetIds|join(",")')"
    echo "APIGW_VPC_LINK_${i}_ID=${VID}"
    echo "APIGW_VPC_LINK_${i}_NAME=${VNAME}"
    echo "APIGW_VPC_LINK_${i}_STATUS=${VSTAT}"
    echo "APIGW_VPC_LINK_${i}_SECURITY_GROUP_IDS=${VSGS}"
    echo "APIGW_VPC_LINK_${i}_SUBNET_IDS=${VSUBS}"
  done
else
  echo "APIGW_VPC_LINK_COUNT=0"
fi

