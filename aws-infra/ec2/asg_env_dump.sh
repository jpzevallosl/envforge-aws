#!/usr/bin/env bash
# asg_env_dump.sh — SOLO LEE y escupe un .env con TODO lo relevante del ASG
set -Eeuo pipefail
REGION="${1:-us-east-1}"
ASG="${2:-}"
[[ -z "$ASG" ]] && { echo "Uso: $0 <region> <asg-name>"; exit 1; }
command -v jq >/dev/null || { echo "Falta jq (sudo apt-get install -y jq)"; exit 2; }

# ---------- Describe del ASG ----------
ASG_JSON="$(aws autoscaling describe-auto-scaling-groups --region "$REGION" --auto-scaling-group-names "$ASG")"
[[ "$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups|length')" = "0" ]] && { echo "ASG no encontrado"; exit 3; }

# Core
MIN="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].MinSize')"
MAX="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].MaxSize')"
DESIRED="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].DesiredCapacity')"
AZS_CSV="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].AvailabilityZones | join(",")')"
SUBNET_IDS_CSV="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].VPCZoneIdentifier')"
HCT="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].HealthCheckType')"
GRACE="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].HealthCheckGracePeriod')"
COOLDOWN="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].DefaultCooldown')"
PROTECT="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].NewInstancesProtectedFromScaleIn')"
TERMINATION_CSV="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].TerminationPolicies | join(",")')"

# Avanzado / mantenimiento / capacity reservation
DEFAULT_INSTANCE_WARMUP="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].DefaultInstanceWarmup // empty')"
MAX_INSTANCE_LIFETIME="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].MaxInstanceLifetime // empty')"
PLACEMENT_GROUP="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].PlacementGroup // empty')"
SERVICE_LINKED_ROLE_ARN="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].ServiceLinkedRoleARN // empty')"
SUSPENDED_PROCESSES_CSV="$(echo "$ASG_JSON" | jq -r '[.AutoScalingGroups[0].SuspendedProcesses[]?.ProcessName] | join(",")')"

IM_MIN_HEALTHY="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].InstanceMaintenancePolicy.MinHealthyPercentage // empty')"
IM_MAX_HEALTHY="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].InstanceMaintenancePolicy.MaxHealthyPercentage // empty')"
IM_REPLACEMENT_BEHAVIOR="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].InstanceMaintenancePolicy.ReplacementBehavior // empty')"

CAP_RES_PREFERENCE="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].CapacityReservationOptions.CapacityReservationPreference // empty')"
CAP_RES_GROUP_ARNS_CSV="$(echo "$ASG_JSON" | jq -r '[.AutoScalingGroups[0].CapacityReservationOptions.CapacityReservationResourceGroupArns[]?] | join(",")')"

# VPC (derivada de la primera subnet)
VPC_ID=""
if [[ -n "$SUBNET_IDS_CSV" ]]; then
  FIRST_SUBNET="${SUBNET_IDS_CSV%%,*}"
  VPC_ID="$(aws ec2 describe-subnets --region "$REGION" --subnet-ids "$FIRST_SUBNET" \
           --query 'Subnets[0].VpcId' --output text 2>/dev/null || echo "")"
fi

# Target Groups
TG_ARNS_CSV="$(aws autoscaling describe-load-balancer-target-groups --region "$REGION" --auto-scaling-group-name "$ASG" \
  | jq -r '[.LoadBalancerTargetGroups[].LoadBalancerTargetGroupARN] | join(",")')"

# Launch Template / Launch Configuration
LT_ID="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].LaunchTemplate.LaunchTemplateId // empty')"
LT_NAME="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].LaunchTemplate.LaunchTemplateName // empty')"
LT_VER="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].LaunchTemplate.Version // empty')"
LC_NAME="$(echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].LaunchConfigurationName // empty')"

AMI_ID=""; INSTANCE_TYPE=""; KEY_NAME=""; ROLE_ARN=""; SG_IDS_CSV=""
if [[ -n "$LT_ID" ]]; then
  LT_JSON="$(aws ec2 describe-launch-template-versions --region "$REGION" --launch-template-id "$LT_ID" ${LT_VER:+--versions "$LT_VER"})"
  AMI_ID="$(echo "$LT_JSON" | jq -r '.LaunchTemplateVersions[0].LaunchTemplateData.ImageId // empty')"
  INSTANCE_TYPE="$(echo "$LT_JSON" | jq -r '.LaunchTemplateVersions[0].LaunchTemplateData.InstanceType // empty')"
  KEY_NAME="$(echo "$LT_JSON" | jq -r '.LaunchTemplateVersions[0].LaunchTemplateData.KeyName // empty')"
  SG_IDS_CSV="$(echo "$LT_JSON" | jq -r '
    .LaunchTemplateVersions[0].LaunchTemplateData
    | if (.SecurityGroupIds and (.SecurityGroupIds|length>0)) then .SecurityGroupIds | join(",")
      elif (.NetworkInterfaces and (.NetworkInterfaces|length>0)) then ([ .NetworkInterfaces[]?.Groups[]? ] | unique | join(","))
      else "" end
  ')"
  IIP_NAME="$(echo "$LT_JSON" | jq -r '.LaunchTemplateVersions[0].LaunchTemplateData.IamInstanceProfile.Name // empty')"
  IIP_ARN="$(echo "$LT_JSON"  | jq -r '.LaunchTemplateVersions[0].LaunchTemplateData.IamInstanceProfile.Arn  // empty')"
  if [[ -n "$IIP_NAME" ]]; then
    ROLE_ARN="$(aws iam get-instance-profile --instance-profile-name "$IIP_NAME" \
               --query 'InstanceProfile.Roles[0].Arn' --output text 2>/dev/null || echo "")"
  elif [[ -n "$IIP_ARN" ]]; then
    NAME_FROM_ARN="${IIP_ARN##*/}"
    ROLE_ARN="$(aws iam get-instance-profile --instance-profile-name "$NAME_FROM_ARN" \
               --query 'InstanceProfile.Roles[0].Arn' --output text 2>/dev/null || echo "")"
  fi
elif [[ -n "$LC_NAME" ]]; then
  LC_JSON="$(aws autoscaling describe-launch-configurations --region "$REGION" --launch-configuration-names "$LC_NAME")"
  AMI_ID="$(echo "$LC_JSON" | jq -r '.LaunchConfigurations[0].ImageId // empty')"
  INSTANCE_TYPE="$(echo "$LC_JSON" | jq -r '.LaunchConfigurations[0].InstanceType // empty')"
  KEY_NAME="$(echo "$LC_JSON" | jq -r '.LaunchConfigurations[0].KeyName // empty')"
  SG_IDS_CSV="$(echo "$LC_JSON" | jq -r '.LaunchConfigurations[0].SecurityGroups | join(",")')"
  IIP_NAME="$(echo "$LC_JSON" | jq -r '.LaunchConfigurations[0].IamInstanceProfile // empty')"
  [[ -n "$IIP_NAME" ]] && ROLE_ARN="$(aws iam get-instance-profile --instance-profile-name "$IIP_NAME" \
                     --query 'InstanceProfile.Roles[0].Arn' --output text 2>/dev/null || echo "")"
fi

# Políticas de escalado
POL_JSON="$(aws autoscaling describe-policies --region "$REGION" --auto-scaling-group-name "$ASG")"
SCALING_POLICY_COUNT="$(echo "$POL_JSON" | jq -r '.ScalingPolicies|length')"
SCALING_POLICY_TYPES_CSV="$(echo "$POL_JSON" | jq -r '[.ScalingPolicies[].PolicyType] | unique | join(",")')"

# TargetTracking (CPU) — si existe
SCALING_POLICY_NAME="$(echo "$POL_JSON" | jq -r '
  [ .ScalingPolicies[]
    | select(.PolicyType=="TargetTrackingScaling")
    | select(.TargetTrackingConfiguration.PredefinedMetricSpecification.PredefinedMetricType=="ASGAverageCPUUtilization")
  ][0].PolicyName // empty
')"
SCALING_POLICY_TYPE="$( [[ -n "$SCALING_POLICY_NAME" ]] && echo "TargetTrackingScaling" || echo "" )"
SCALING_METRIC="$(echo "$POL_JSON" | jq -r '
  [ .ScalingPolicies[]
    | select(.PolicyType=="TargetTrackingScaling")
  ][0].TargetTrackingConfiguration.PredefinedMetricSpecification.PredefinedMetricType //
  [ .ScalingPolicies[]
    | select(.PolicyType=="TargetTrackingScaling")
  ][0].TargetTrackingConfiguration.CustomizedMetricSpecification.MetricName // empty
')"
CPU_TARGET="$(echo "$POL_JSON" | jq -r '
  [ .ScalingPolicies[]
    | select(.PolicyType=="TargetTrackingScaling")
    | select(.TargetTrackingConfiguration.PredefinedMetricSpecification.PredefinedMetricType=="ASGAverageCPUUtilization")
  ][0].TargetTrackingConfiguration.TargetValue // empty
')"
CPU_WARMUP="$(echo "$POL_JSON" | jq -r '
  [ .ScalingPolicies[]
    | select(.PolicyType=="TargetTrackingScaling")
    | select(.TargetTrackingConfiguration.PredefinedMetricSpecification.PredefinedMetricType=="ASGAverageCPUUtilization")
  ][0].EstimatedInstanceWarmup // 0
')"
CPU_DISABLE_IN="$(echo "$POL_JSON" | jq -r '
  [ .ScalingPolicies[]
    | select(.PolicyType=="TargetTrackingScaling")
    | select(.TargetTrackingConfiguration.PredefinedMetricSpecification.PredefinedMetricType=="ASGAverageCPUUtilization")
  ][0].TargetTrackingConfiguration.DisableScaleIn // false
')"
PREDICTIVE_PRESENT="$(echo "$POL_JSON" | jq -r 'any(.ScalingPolicies[]?; .PolicyType=="PredictiveScaling")')"
STEP_COUNT="$(echo "$POL_JSON" | jq -r '[.ScalingPolicies[]? | select(.PolicyType=="StepScaling")] | length')"

# Tags (CSV + variables TAG_*)
TAGS_CSV="$(echo "$ASG_JSON" | jq -r '[.AutoScalingGroups[0].Tags[] | "\(.Key)=\(.Value)"] | join(",")')"

# ---------- Salida .env ----------
cat <<ENV
# --- ASG core ---
REGION=${REGION}
ASG_NAME=${ASG}
VPC_ID=${VPC_ID}
AVAILABILITY_ZONES=${AZS_CSV}
SUBNET_IDS=${SUBNET_IDS_CSV}
MIN_CAPACITY=${MIN}
MAX_CAPACITY=${MAX}
DESIRED_CAPACITY=${DESIRED}
COOLDOWN_SECONDS=${COOLDOWN}
HEALTH_CHECK_TYPE=${HCT}
HEALTH_CHECK_GRACE_SECONDS=${GRACE}
PROTECT_FROM_SCALE_IN=${PROTECT}
TERMINATION_POLICIES=${TERMINATION_CSV}

# --- Instance maintenance policy ---
IM_REPLACEMENT_BEHAVIOR=${IM_REPLACEMENT_BEHAVIOR}
IM_MIN_HEALTHY_PERCENT=${IM_MIN_HEALTHY}
IM_MAX_HEALTHY_PERCENT=${IM_MAX_HEALTHY}

# --- Capacity reservation preference ---
CAPACITY_RESERVATION_PREFERENCE=${CAP_RES_PREFERENCE}
CAPACITY_RESERVATION_GROUP_ARNS=${CAP_RES_GROUP_ARNS_CSV}

# --- Advanced configurations ---
DEFAULT_INSTANCE_WARMUP_SECONDS=${DEFAULT_INSTANCE_WARMUP}
MAX_INSTANCE_LIFETIME_SECONDS=${MAX_INSTANCE_LIFETIME}
PLACEMENT_GROUP=${PLACEMENT_GROUP}
SERVICE_LINKED_ROLE_ARN=${SERVICE_LINKED_ROLE_ARN}
SUSPENDED_PROCESSES=${SUSPENDED_PROCESSES_CSV}

# --- Launch Template / LC ---
LAUNCH_TEMPLATE_ID=${LT_ID}
LAUNCH_TEMPLATE_NAME=${LT_NAME}
LAUNCH_TEMPLATE_VERSION=${LT_VER}
LAUNCH_CONFIGURATION_NAME=${LC_NAME}
AMI_ID=${AMI_ID}
INSTANCE_TYPE=${INSTANCE_TYPE}
KEY_NAME=${KEY_NAME}
SECURITY_GROUP_IDS=${SG_IDS_CSV}
INSTANCE_ROLE_ARN=${ROLE_ARN}

# --- Load Balancing ---
TARGET_GROUP_ARNS=${TG_ARNS_CSV}

# --- Scaling policies (overview) ---
SCALING_POLICY_COUNT=${SCALING_POLICY_COUNT}
SCALING_POLICY_TYPES=${SCALING_POLICY_TYPES_CSV}

# --- Target Tracking (CPU) ---
SCALING_POLICY_NAME=${SCALING_POLICY_NAME}
SCALING_POLICY_TYPE=${SCALING_POLICY_TYPE}
SCALING_METRIC=${SCALING_METRIC}
SCALING_CPU_TARGET_PERCENT=${CPU_TARGET}
SCALING_CPU_WARMUP_SECONDS=${CPU_WARMUP}
SCALING_CPU_DISABLE_SCALE_IN=${CPU_DISABLE_IN}
PREDICTIVE_SCALING_PRESENT=${PREDICTIVE_PRESENT}
STEP_SCALING_COUNT=${STEP_COUNT}

# --- Tags ---
TAGS=${TAGS_CSV}
ENV

# Tags también como variables TAG_*
echo "$ASG_JSON" | jq -r '.AutoScalingGroups[0].Tags[] | "\(.Key)|\(.Value)"' | \
while IFS="|" read -r k v; do
  var="TAG_$(echo "$k" | tr '[:lower:]' '[:upper:]' | sed -E 's/[^A-Z0-9]+/_/g')"
  echo "${var}=${v}"
done

