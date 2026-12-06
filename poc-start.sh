#!/usr/bin/env bash
set -Eeuo pipefail

REGION="ap-south-1"
ACCOUNT_ID="809554586055"

CLUSTER="multi-tier-poc-cluster"
FRONTEND_SERVICE="multi-tier-poc-frontend"
BACKEND_SERVICE="multi-tier-poc-backend"
ASG="multi-tier-poc-ecs-asg"
DB="multi-tier-poc-db"

NORMAL_CAPACITY=2
MAX_CAPACITY=4

log() {
    echo "[$(date '+%F %T')] $*"
}

fail() {
    log "ERROR: $*"
    exit 1
}

command -v aws >/dev/null || fail "AWS CLI is not installed."

ACTUAL_ACCOUNT=$(aws sts get-caller-identity \
    --query Account --output text)

[[ "$ACTUAL_ACCOUNT" == "$ACCOUNT_ID" ]] ||
    fail "Wrong AWS account: $ACTUAL_ACCOUNT"

echo
echo "======================================"
echo "       POC AWS MORNING STARTUP"
echo "======================================"
echo
read -r -p "Type START to continue: " CONFIRM

[[ "$CONFIRM" == "START" ]] || exit 0

# A deployment can raise capacity temporarily. Leave it to Jenkins to finish.
CAPACITY=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-name "$ASG"      --region "$REGION" --query 'AutoScalingGroups[0].[MinSize,DesiredCapacity,MaxSize]' --output text)
case "$CAPACITY" in
    $'0\t0\t4'|$'2\t2\t4') ;;
    *) fail "Unexpected Auto Scaling capacity ($CAPACITY). Check for a deployment or unfinished shutdown." ;;
esac

for SERVICE in "$FRONTEND_SERVICE" "$BACKEND_SERVICE"; do
    STATE=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE"          --region "$REGION" --query 'services[0].[status,length(deployments),deployments[0].rolloutState]'          --output text)
    [[ "$STATE" == $'ACTIVE\t1\tCOMPLETED' ]] ||
        fail "$SERVICE has an active deployment or could not be verified."
done

# 1. Start RDS first
DB_STATUS=$(aws rds describe-db-instances \
    --db-instance-identifier "$DB" \
    --region "$REGION" \
    --query 'DBInstances[0].DBInstanceStatus' \
    --output text)

if [[ "$DB_STATUS" == "stopping" ]]; then
    log "Waiting for the previous RDS shutdown to finish..."
    aws rds wait db-instance-stopped --db-instance-identifier "$DB" --region "$REGION"
    DB_STATUS="stopped"
fi

if [[ "$DB_STATUS" == "stopped" ]]; then
    log "Starting RDS database..."

    aws rds start-db-instance \
        --db-instance-identifier "$DB" \
        --region "$REGION" >/dev/null

elif [[ "$DB_STATUS" == "available" ]]; then
    log "RDS is already available."
elif [[ "$DB_STATUS" == "starting" ]]; then
    log "RDS is already starting."
else
    fail "Unexpected RDS status: $DB_STATUS. Check manually."
fi

log "Waiting for RDS to become available..."

aws rds wait db-instance-available \
    --db-instance-identifier "$DB" \
    --region "$REGION"

log "RDS is available."

# 2. Restore EC2 Auto Scaling Group
log "Restoring EC2 capacity to two instances..."

if [[ "$CAPACITY" == $'0\t0\t4' ]]; then
    aws autoscaling update-auto-scaling-group \
        --auto-scaling-group-name "$ASG" \
        --min-size "$NORMAL_CAPACITY" \
        --desired-capacity "$NORMAL_CAPACITY" \
        --max-size "$MAX_CAPACITY" \
        --region "$REGION"
fi

# 3. Wait for EC2 instances to become InService
log "Waiting for EC2 capacity..."

for i in $(seq 1 60); do
    IN_SERVICE=$(aws autoscaling describe-auto-scaling-groups \
        --auto-scaling-group-names "$ASG" \
        --region "$REGION" \
        --query "length(AutoScalingGroups[0].Instances[?LifecycleState=='InService' && HealthStatus=='Healthy'])" \
        --output text)

    if (( IN_SERVICE >= NORMAL_CAPACITY )); then
        break
    fi

    sleep 15
done

(( IN_SERVICE >= NORMAL_CAPACITY )) ||
    fail "EC2 instances did not become ready within 15 minutes."

# 4. Wait for ECS container instances to register
log "Waiting for ECS container instances..."

REGISTERED=0

for i in $(seq 1 60); do
    ARNS=$(aws ecs list-container-instances --cluster "$CLUSTER" --region "$REGION" \
        --status ACTIVE --query 'containerInstanceArns' --output text)
    REGISTERED=0
    if [[ -n "$ARNS" && "$ARNS" != "None" ]]; then
        read -r -a INSTANCE_ARNS <<< "$ARNS"
        REGISTERED=$(aws ecs describe-container-instances --cluster "$CLUSTER" --region "$REGION" \
            --container-instances "${INSTANCE_ARNS[@]}" \
            --query 'length(containerInstances[?status==`ACTIVE` && agentConnected==`true`])' --output text)
    fi

    if (( REGISTERED >= NORMAL_CAPACITY )); then
        break
    fi

    sleep 15
done

(( REGISTERED >= NORMAL_CAPACITY )) ||
    fail "ECS container instances did not register within 15 minutes."

log "ECS container instances registered: $REGISTERED"

# 5. Restore frontend and backend tasks
log "Restoring ECS services to two tasks each..."

aws ecs update-service \
    --cluster "$CLUSTER" \
    --service "$FRONTEND_SERVICE" \
    --desired-count "$NORMAL_CAPACITY" \
    --region "$REGION" >/dev/null

aws ecs update-service \
    --cluster "$CLUSTER" \
    --service "$BACKEND_SERVICE" \
    --desired-count "$NORMAL_CAPACITY" \
    --region "$REGION" >/dev/null

# 6. Wait for healthy ECS service deployments
log "Waiting for ECS services to stabilize..."

aws ecs wait services-stable \
    --cluster "$CLUSTER" \
    --services "$FRONTEND_SERVICE" "$BACKEND_SERVICE" \
    --region "$REGION"

for SERVICE in "$BACKEND_SERVICE" "$FRONTEND_SERVICE"; do
    TARGET_GROUP=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --region "$REGION" --query 'services[0].loadBalancers[0].targetGroupArn' --output text)
    [[ "$TARGET_GROUP" == arn:* ]] || fail "Missing load balancer target group for $SERVICE."

    log "Waiting for two healthy load balancer targets for $SERVICE..."
    for attempt in $(seq 1 40); do
        HEALTHY=$(aws elbv2 describe-target-health --target-group-arn "$TARGET_GROUP" --region "$REGION" --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)
        if (( HEALTHY >= NORMAL_CAPACITY )); then
            break
        fi
        sleep 15
    done
    (( HEALTHY >= NORMAL_CAPACITY )) || fail "$SERVICE did not reach two healthy targets."
done

echo
echo "======================================"
log "POC STARTUP COMPLETED"
echo "======================================"

aws ecs describe-services \
    --cluster "$CLUSTER" \
    --services "$FRONTEND_SERVICE" "$BACKEND_SERVICE" \
    --region "$REGION" \
    --query 'services[].{Service:serviceName,Desired:desiredCount,Running:runningCount}' \
    --output table

aws rds describe-db-instances \
    --db-instance-identifier "$DB" \
    --region "$REGION" \
    --query 'DBInstances[0].{Database:DBInstanceIdentifier,Status:DBInstanceStatus}' \
    --output table

