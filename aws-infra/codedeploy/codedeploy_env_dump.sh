#!/usr/bin/env bash
# codedeploy_env_dump.sh — SOLO LEE y escupe variables .env para CodeDeploy (Application + Deployment Group)
set -Eeuo pipefail

REGION="${1:-}"
APP_IDENT="${2:-}"   # Application name (o ARN: arn:aws:codedeploy:...:application:NAME)
DG_IDENT="${3:-}"    # Deployment group name (o ARN: arn:aws:codedeploy:...:deploymentgroup:APP/GROUP)
[[ -z "$REGION" || -z "$APP_IDENT" || -z "$DG_IDENT" ]] && { echo "Uso: $0 <region> <application-name|arn> <deployment-group-name|arn>"; exit 1; }

need(){ command -v "$1" >/dev/null || { echo "Falta $1"; exit 2; }; }
need aws; need jq

# --- Resolver nombres a partir de ARN si hiciera falta ---
APP_NAME="$APP_IDENT"
DG_NAME="$DG_IDENT"

if [[ "$APP_IDENT" == arn:aws:codedeploy:*:application:* ]]; then
  APP_NAME="${APP_IDENT##*:application:}"
fi
if [[ "$DG_IDENT" == arn:aws:codedeploy:*:deploymentgroup:*/* ]]; then
  DG_PAIR="${DG_IDENT##*:deploymentgroup:}"
  APP_NAME="${DG_PAIR%%/*}"
  DG_NAME="${DG_PAIR#*/}"
fi

# --- Cuenta (para armar ARNs de tags) ---
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text 2>/dev/null || echo "")"
APP_ARN=""
DG_ARN=""
[[ -n "$ACCOUNT_ID" ]] && APP_ARN="arn:aws:codedeploy:${REGION}:${ACCOUNT_ID}:application:${APP_NAME}"
[[ -n "$ACCOUNT_ID" ]] && DG_ARN="arn:aws:codedeploy:${REGION}:${ACCOUNT_ID}:deploymentgroup:${APP_NAME}/${DG_NAME}"

# --- Application ---
APP_JSON="$(aws deploy get-application --region "$REGION" --application-name "$APP_NAME" 2>/dev/null || true)"
[[ "$(echo "$APP_JSON" | jq -r '.application|type?')" != "object" ]] && { echo "Aplicación no encontrada: $APP_NAME"; exit 3; }

CD_APP_NAME="$(echo "$APP_JSON" | jq -r '.application.applicationName')"
CD_APP_ID="$(echo "$APP_JSON" | jq -r '.application.applicationId')"
CD_APP_COMPUTE_PLATFORM="$(echo "$APP_JSON" | jq -r '.application.computePlatform // "Server"')"
CD_APP_CREATE_TIME="$(echo "$APP_JSON" | jq -r '.application.createTime // empty')"
CD_APP_LINKED_TO_GITHUB="$(echo "$APP_JSON" | jq -r '.application.linkedToGitHub // false')"

# Tags de la aplicación (si permisos)
APP_TAGS_JSON="$(aws deploy list-tags-for-resource --region "$REGION" --resource-arn "$APP_ARN" 2>/dev/null || echo '{"Tags": []}')"
CD_APP_TAGS_CSV="$(echo "$APP_TAGS_JSON" | jq -r '.Tags // [] | map("\(.Key)=\(.Value)") | join(",")')"

# --- Deployment Group ---
DG_WRAPPER_JSON="$(aws deploy get-deployment-group --region "$REGION" --application-name "$APP_NAME" --deployment-group-name "$DG_NAME" 2>/dev/null || true)"
[[ "$(echo "$DG_WRAPPER_JSON" | jq -r '.deploymentGroupInfo|type?')" != "object" ]] && { echo "Deployment group no encontrado: $DG_NAME (app: $APP_NAME)"; exit 4; }
DG_JSON="$(echo "$DG_WRAPPER_JSON" | jq '.deploymentGroupInfo')"

CD_DG_NAME="$(echo "$DG_JSON" | jq -r '.deploymentGroupName')"
CD_DG_ID="$(echo "$DG_JSON" | jq -r '.deploymentGroupId')"
CD_SERVICE_ROLE_ARN="$(echo "$DG_JSON" | jq -r '.serviceRoleArn')"
CD_DEPLOYMENT_CONFIG_NAME="$(echo "$DG_JSON" | jq -r '.deploymentConfigName')"
CD_DEPLOYMENT_STYLE_TYPE="$(echo "$DG_JSON" | jq -r '.deploymentStyle.deploymentType // empty')"          # IN_PLACE | BLUE_GREEN
CD_DEPLOYMENT_STYLE_OPTION="$(echo "$DG_JSON" | jq -r '.deploymentStyle.deploymentOption // empty')"      # WITH_TRAFFIC_CONTROL | WITHOUT_TRAFFIC_CONTROL
CD_OUTDATED_INSTANCES_STRATEGY="$(echo "$DG_JSON" | jq -r '.outdatedInstancesStrategy // empty')"         # UPDATE | IGNORE

# Selección de targets (EC2/OnPrem)
CD_ASG_NAMES_CSV="$(echo "$DG_JSON" | jq -r '[.autoScalingGroups[]?.name] | join(",")')"
CD_EC2_TAG_FILTERS_JSON="$(echo "$DG_JSON" | jq -c '.ec2TagFilters // []')"
CD_EC2_TAG_SET_JSON="$(echo "$DG_JSON" | jq -c '.ec2TagSet // {}')"
CD_ONPREM_TAG_FILTERS_JSON="$(echo "$DG_JSON" | jq -c '.onPremisesTagFilters // []')"
CD_ONPREM_TAG_SET_JSON="$(echo "$DG_JSON" | jq -c '.onPremisesTagSet // {}')"

# ECS (si computePlatform == ECS)
CD_ECS_SERVICES_CSV="$(echo "$DG_JSON" | jq -r '[.ecsServices[]? | "\(.clusterName)/\(.serviceName)"] | join(",")')"

# Alarms & Auto Rollback
CD_ALARM_ENABLED="$(echo "$DG_JSON" | jq -r '.alarmConfiguration.enabled // false')"
CD_ALARM_IGNORE_FAILURE="$(echo "$DG_JSON" | jq -r '.alarmConfiguration.ignorePollAlarmFailure // false')"
CD_ALARM_NAMES_CSV="$(echo "$DG_JSON" | jq -r '[.alarmConfiguration.alarms[]?.name] | join(",")')"

CD_AUTOROLL_ENABLED="$(echo "$DG_JSON" | jq -r '.autoRollbackConfiguration.enabled // false')"
CD_AUTOROLL_EVENTS_CSV="$(echo "$DG_JSON" | jq -r '[.autoRollbackConfiguration.events[]?] | join(",")')" # DEPLOYMENT_FAILURE, DEPLOYMENT_STOP_ON_ALARM, etc.

# Triggers
CD_TRIGGER_COUNT="$(echo "$DG_JSON" | jq -r '.triggerConfigurations | length')"

# Load balancer info (blue/green o clásico)
CD_LB_CLASSIC_NAMES_CSV="$(echo "$DG_JSON" | jq -r '[.loadBalancerInfo.elbInfoList[]?.name] | join(",")')"
CD_LB_TG_NAMES_CSV="$(echo "$DG_JSON" | jq -r '[.loadBalancerInfo.targetGroupInfoList[]?.name] | join(",")')"
CD_LB_PAIR_TG_PROD_CSV="$(echo "$DG_JSON" | jq -r '
  [.loadBalancerInfo.targetGroupPairInfoList[]?.targetGroups[]?.name] | join(",")
')"
CD_LB_PAIR_LISTENERS_PROD_CSV="$(echo "$DG_JSON" | jq -r '
  [.loadBalancerInfo.targetGroupPairInfoList[]?.prodTrafficRoute.listenerArns[]?] | join(",")
')"
CD_LB_PAIR_LISTENERS_TEST_CSV="$(echo "$DG_JSON" | jq -r '
  [.loadBalancerInfo.targetGroupPairInfoList[]?.testTrafficRoute.listenerArns[]?] | join(",")
')"

# Blue/Green specifics
CD_BG_TERMINATE_ACTION="$(echo "$DG_JSON" | jq -r '.blueGreenDeploymentConfiguration.terminateBlueInstancesOnDeploymentSuccess.action // empty')" # TERMINATE/KEEP_ALIVE
CD_BG_TERMINATE_WAIT_MIN="$(echo "$DG_JSON" | jq -r '.blueGreenDeploymentConfiguration.terminateBlueInstancesOnDeploymentSuccess.terminationWaitTimeInMinutes // empty')"
CD_BG_READY_ACTION_ON_TIMEOUT="$(echo "$DG_JSON" | jq -r '.blueGreenDeploymentConfiguration.deploymentReadyOption.actionOnTimeout // empty')"   # CONTINUE_DEPLOYMENT/STOP_DEPLOYMENT
CD_BG_READY_WAIT_MIN="$(echo "$DG_JSON" | jq -r '.blueGreenDeploymentConfiguration.deploymentReadyOption.waitTimeInMinutes // empty')"
CD_BG_GREEN_PROVISIONING_ACTION="$(echo "$DG_JSON" | jq -r '.blueGreenDeploymentConfiguration.greenFleetProvisioningOption.action // empty')"   # COPY_AUTO_SCALING_GROUP/DISCOVER_EXISTING

# Tags del Deployment Group (si permisos)
DG_TAGS_JSON="$(aws deploy list-tags-for-resource --region "$REGION" --resource-arn "$DG_ARN" 2>/dev/null || echo '{"Tags": []}')"
CD_DG_TAGS_CSV="$(echo "$DG_TAGS_JSON" | jq -r '.Tags // [] | map("\(.Key)=\(.Value)") | join(",")')"

# --- Salida .env ---
cat <<ENV
# --- CodeDeploy Application ---
CD_APP_REGION=${REGION}
CD_APP_ARN=${APP_ARN}
CD_APP_NAME=${CD_APP_NAME}
CD_APP_ID=${CD_APP_ID}
CD_APP_COMPUTE_PLATFORM=${CD_APP_COMPUTE_PLATFORM}
CD_APP_CREATE_TIME=${CD_APP_CREATE_TIME}
CD_APP_LINKED_TO_GITHUB=${CD_APP_LINKED_TO_GITHUB}
CD_APP_TAGS=${CD_APP_TAGS_CSV}

# --- Deployment Group ---
CD_DG_ARN=${DG_ARN}
CD_DG_NAME=${CD_DG_NAME}
CD_DG_ID=${CD_DG_ID}
CD_SERVICE_ROLE_ARN=${CD_SERVICE_ROLE_ARN}
CD_DEPLOYMENT_CONFIG_NAME=${CD_DEPLOYMENT_CONFIG_NAME}
CD_DEPLOYMENT_STYLE_TYPE=${CD_DEPLOYMENT_STYLE_TYPE}
CD_DEPLOYMENT_STYLE_OPTION=${CD_DEPLOYMENT_STYLE_OPTION}
CD_OUTDATED_INSTANCES_STRATEGY=${CD_OUTDATED_INSTANCES_STRATEGY}

# --- Target selection (EC2/OnPrem/ECS) ---
CD_AUTO_SCALING_GROUPS=${CD_ASG_NAMES_CSV}
CD_EC2_TAG_FILTERS_JSON=${CD_EC2_TAG_FILTERS_JSON}
CD_EC2_TAG_SET_JSON=${CD_EC2_TAG_SET_JSON}
CD_ONPREM_TAG_FILTERS_JSON=${CD_ONPREM_TAG_FILTERS_JSON}
CD_ONPREM_TAG_SET_JSON=${CD_ONPREM_TAG_SET_JSON}
CD_ECS_SERVICES=${CD_ECS_SERVICES_CSV}

# --- Load balancer info ---
CD_ELB_CLASSIC_NAMES=${CD_LB_CLASSIC_NAMES_CSV}
CD_TG_NAMES=${CD_LB_TG_NAMES_CSV}
CD_PAIR_TG_PROD_NAMES=${CD_LB_PAIR_TG_PROD_CSV}
CD_PAIR_LISTENER_ARNS_PROD=${CD_LB_PAIR_LISTENERS_PROD_CSV}
CD_PAIR_LISTENER_ARNS_TEST=${CD_LB_PAIR_LISTENERS_TEST_CSV}

# --- Blue/Green configuration ---
CD_BG_TERMINATE_BLUE_ACTION=${CD_BG_TERMINATE_ACTION}
CD_BG_TERMINATE_BLUE_WAIT_MIN=${CD_BG_TERMINATE_WAIT_MIN}
CD_BG_READY_ACTION_ON_TIMEOUT=${CD_BG_READY_ACTION_ON_TIMEOUT}
CD_BG_READY_WAIT_MIN=${CD_BG_READY_WAIT_MIN}
CD_BG_GREEN_PROVISIONING_ACTION=${CD_BG_GREEN_PROVISIONING_ACTION}

# --- Alarms & Auto-Rollback ---
CD_ALARM_ENABLED=${CD_ALARM_ENABLED}
CD_ALARM_IGNORE_FAILURE=${CD_ALARM_IGNORE_FAILURE}
CD_ALARM_NAMES=${CD_ALARM_NAMES_CSV}
CD_AUTO_ROLLBACK_ENABLED=${CD_AUTOROLL_ENABLED}
CD_AUTO_ROLLBACK_EVENTS=${CD_AUTOROLL_EVENTS_CSV}

# --- Triggers (resumen) ---
CD_TRIGGER_COUNT=${CD_TRIGGER_COUNT}
ENV

# Triggers indexados: CD_TRIGGER_1_NAME / _TARGET_ARN / _EVENTS
for ((i=0; i<${CD_TRIGGER_COUNT:-0}; i++)); do
  NAME="$(echo "$DG_JSON" | jq -r --argjson i "$i" '.triggerConfigurations[$i].triggerName // empty')"
  TARGET="$(echo "$DG_JSON" | jq -r --argjson i "$i" '.triggerConfigurations[$i].triggerTargetArn // empty')"
  EVENTS="$(echo "$DG_JSON" | jq -r --argjson i "$i" '[.triggerConfigurations[$i].triggerEvents[]?] | join(",")')"
  idx=$((i+1))
  echo "CD_TRIGGER_${idx}_NAME=${NAME}"
  echo "CD_TRIGGER_${idx}_TARGET_ARN=${TARGET}"
  echo "CD_TRIGGER_${idx}_EVENTS=${EVENTS}"
done

# Tags del DG como variables CD_DG_TAG_*
echo "$DG_TAGS_JSON" | jq -r '.Tags[]? | "\(.Key)|\(.Value)"' | \
while IFS="|" read -r k v; do
  key="CD_DG_TAG_$(echo "$k" | tr '[:lower:]' '[:upper:]' | sed -E 's/[^A-Z0-9]+/_/g')"
  echo "${key}=${v}"
done

# Tags de la App como variables CD_APP_TAG_*
echo "$APP_TAGS_JSON" | jq -r '.Tags[]? | "\(.Key)|\(.Value)"' | \
while IFS="|" read -r k v; do
  key="CD_APP_TAG_$(echo "$k" | tr '[:lower:]' '[:upper:]' | sed -E 's/[^A-Z0-9]+/_/g')"
  echo "${key}=${v}"
done

