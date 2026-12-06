#!/usr/bin/env bash
set -Eeuo pipefail

REGION="ap-south-1"
ACCOUNT_ID="809554586055"

CLUSTER="multi-tier-poc-cluster"
FRONTEND_SERVICE="multi-tier-poc-frontend"
BACKEND_SERVICE="multi-tier-poc-backend"
ASG="multi-tier-poc-ecs-asg"
DB="multi-tier-poc-db"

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
echo "       POC AWS NIGHT SHUTDOWN"
echo "======================================"
echo "Region: $REGION"
echo "Cluster: $CLUSTER"
echo "ASG: $ASG"
echo "RDS: $DB"
echo
echo "This takes the site offline, terminates the ECS EC2 hosts, and pauses RDS."
read -r -p "Type STOP to continue: " CONFIRM

[[ "$CONFIRM" == "STOP" ]] || exit 0

CAPACITY=$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-name "$ASG" --region "$REGION" --query 'AutoScalingGroups[0].[MinSize,DesiredCapacity,MaxSize]' --output text)
case "$CAPACITY" in
    $'0\t0\t4'|$'2\t2\t4') ;;
    *) fail "Unexpected Auto Scaling capacity ($CAPACITY). Let Jenkins finish deploying and cleaning up." ;;
esac

# Let an active deployment finish before intentionally taking the site offline.
for SERVICE in "$FRONTEND_SERVICE" "$BACKEND_SERVICE"; do
    STATE=$(aws ecs describe-services --cluster "$CLUSTER" --services "$SERVICE"          --region "$REGION" --query 'services[0].[status,length(deployments),deployments[0].rolloutState]'          --output text)
    [[ "$STATE" == $'ACTIVE\t1\tCOMPLETED' ]] ||
        fail "$SERVICE has an active deployment or could not be verified."
done

# 1. Scale down ECS services
log "Scaling ECS services to zero..."

aws ecs update-service \
    --cluster "$CLUSTER" \
    --service "$FRONTEND_SERVICE" \
    --desired-count 0 \
    --region "$REGION" >/dev/null

aws ecs update-service \
    --cluster "$CLUSTER" \
    --service "$BACKEND_SERVICE" \
    --desired-count 0 \
    --region "$REGION" >/dev/null

log "Waiting for ECS services to stabilize..."

aws ecs wait services-stable \
    --cluster "$CLUSTER" \
    --services "$FRONTEND_SERVICE" "$BACKEND_SERVICE" \
    --region "$REGION"

DRAINED=$(aws ecs describe-services --cluster "$CLUSTER"      --services "$FRONTEND_SERVICE" "$BACKEND_SERVICE" --region "$REGION"      --query 'length(services[?desiredCount==`0` && runningCount==`0` && pendingCount==`0`])' --output text)
[[ "$DRAINED" == "2" ]] || fail "Both services must have zero desired, running, and pending tasks."

log "Both ECS services scaled down."

# 2. Scale down EC2 Auto Scaling Group
# Protected instances cannot scale in, even when desired capacity is zero.
PROTECTED=$(aws autoscaling describe-auto-scaling-groups      --auto-scaling-group-names "$ASG" --region "$REGION"      --query 'AutoScalingGroups[0].Instances[?ProtectedFromScaleIn==`true`].InstanceId' --output text)
if [[ -n "$PROTECTED" && "$PROTECTED" != "None" ]]; then
    read -r -a INSTANCE_IDS <<< "$PROTECTED"
    log "Removing scale-in protection from drained ECS hosts..."
    aws autoscaling set-instance-protection --auto-scaling-group-name "$ASG"          --instance-ids "${INSTANCE_IDS[@]}" --no-protected-from-scale-in --region "$REGION"
fi

log "Scaling EC2 Auto Scaling Group to zero..."

aws autoscaling update-auto-scaling-group \
    --auto-scaling-group-name "$ASG" \
    --min-size 0 \
    --desired-capacity 0 \
    --region "$REGION"

log "Waiting for EC2 instances to terminate..."

for i in $(seq 1 60); do
    MEMBERS=$(aws autoscaling describe-auto-scaling-groups \
        --auto-scaling-group-names "$ASG" \
        --region "$REGION" \
        --query "length(AutoScalingGroups[0].Instances)" \
        --output text)

    if [[ "$MEMBERS" == "0" ]]; then
        break
    fi

    sleep 15
done

[[ "$MEMBERS" == "0" ]] ||
    fail "ASG instances did not scale down within 15 minutes."

log "EC2 capacity scaled down."

# 3. Stop RDS
DB_STATUS=$(aws rds describe-db-instances \
    --db-instance-identifier "$DB" \
    --region "$REGION" \
    --query 'DBInstances[0].DBInstanceStatus' \
    --output text)

if [[ "$DB_STATUS" == "available" ]]; then
    log "Stopping RDS database..."

    aws rds stop-db-instance \
        --db-instance-identifier "$DB" \
        --region "$REGION" >/dev/null

    aws rds wait db-instance-stopped \
        --db-instance-identifier "$DB" \
        --region "$REGION"

elif [[ "$DB_STATUS" == "stopping" ]]; then
    log "RDS is already stopping. Waiting for it to stop..."
    aws rds wait db-instance-stopped --db-instance-identifier "$DB" --region "$REGION"

elif [[ "$DB_STATUS" == "stopped" ]]; then
    log "RDS is already stopped."
else
    fail "Unexpected RDS status: $DB_STATUS. Check manually."
fi

echo
echo "======================================"
log "POC SHUTDOWN COMPLETED"
echo "======================================"

