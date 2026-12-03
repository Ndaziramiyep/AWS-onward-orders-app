#!/usr/bin/env bash
# Load test through the ALB, to show auto scaling at work (stack 05-autoscaling in the infra repo).
# Workers call the app's /cpu endpoint, which burns CPU on the task that answers. While it runs, the
# script prints the ECS service's running/desired task counts every 15 s. Target tracking (CPU 55%)
# needs a few minutes above target before it adds tasks, so keep the default 10 minutes or more.
#
# Usage: ./scripts/test_load.sh [duration_seconds] [concurrency] [cpu_seconds_per_request]
#   defaults: 600 s, 20 workers, 2 s of CPU per request (the app caps it at 10)
#   TARGET_URL=http://... skips the lookup of the ALB address from stack onward-orders-lab-03-alb.
# Exit code 1: some requests failed (not 2xx), which means users would have seen errors.
# Needs curl and the AWS CLI (cloudformation:DescribeStacks, ecs:DescribeServices).
# Stop early with Ctrl+C: the workers are stopped and the summary is still printed.

# Stop on any error, unset variable or pipe failure.
set -euo pipefail

# Settings: shared ones from config.sh, overridable through the environment.
source "$(dirname "$0")/config.sh"
CLUSTER="${CLUSTER:-onward-orders-lab-cluster}"   # ClusterName, 04-ecs
SERVICE="${SERVICE:-onward-orders-lab-service}"   # ServiceName, 04-ecs
ALB_STACK="${ALB_STACK:-onward-orders-lab-03-alb}"

DURATION="${1:-600}"
CONCURRENCY="${2:-20}"
CPU_SECONDS="${3:-2}"
INTERVAL=15

if [[ -z "${TARGET_URL:-}" ]]; then
  ALB_DNS="$(aws cloudformation describe-stacks --region "$REGION" --stack-name "$ALB_STACK" \
    --query "Stacks[0].Outputs[?OutputKey=='LoadBalancerDnsName'].OutputValue | [0]" --output text)"
  [[ -n "$ALB_DNS" && "$ALB_DNS" != "None" ]] || { echo "No LoadBalancerDnsName output on $ALB_STACK" >&2; exit 1; }
  TARGET_URL="http://$ALB_DNS"
fi
URL="$TARGET_URL"

WORK="$(mktemp -d)"
PIDS=()

ecs_counts() {
  aws ecs describe-services --region "$REGION" --cluster "$CLUSTER" --services "$SERVICE" \
    --query 'services[0].[runningCount,desiredCount]' --output text 2>/dev/null || echo "? ?"
}

stop_workers() {
  ((${#PIDS[@]})) && kill "${PIDS[@]}" 2>/dev/null || true
  wait 2>/dev/null || true
}
trap 'stop_workers; rm -rf "$WORK"' EXIT
trap 'echo; echo "Stopped early."; END=0' INT

code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$URL/health" || true)"
[[ "$code" == 200 ]] || { echo "$URL/health returned $code; is the service up?" >&2; exit 1; }

read -r START_RUNNING START_DESIRED <<<"$(ecs_counts)"
MAX_DESIRED="$START_DESIRED"
echo "Target:      $URL/cpu?seconds=$CPU_SECONDS"
echo "Load:        $CONCURRENCY workers for ${DURATION}s"
echo "ECS service: $SERVICE, $START_RUNNING running / $START_DESIRED desired at start"
echo

END=$(( $(date +%s) + DURATION ))
for i in $(seq 1 "$CONCURRENCY"); do
  (
    while (( $(date +%s) < END )); do
      curl -s -o /dev/null -w '%{http_code}\n' --max-time 30 "$URL/cpu?seconds=$CPU_SECONDS" || echo 000
    done > "$WORK/codes.$i"
  ) &
  PIDS+=("$!")
done

# Counts response lines matching the grep arguments, across all workers.
count() { cat "$WORK"/codes.* 2>/dev/null | grep -c "$@" || true; }

printf '%-8s %-10s %-8s %-8s %s\n' "elapsed" "requests" "errors" "running" "desired"
START=$(date +%s)
while (( $(date +%s) < END )); do
  left=$(( END - $(date +%s) ))
  sleep $(( left < INTERVAL ? (left > 0 ? left : 1) : INTERVAL )) || true
  read -r running desired <<<"$(ecs_counts)"
  [[ "$desired" =~ ^[0-9]+$ ]] && (( desired > MAX_DESIRED )) && MAX_DESIRED="$desired"
  printf '%-8s %-10s %-8s %-8s %s\n' "$(( $(date +%s) - START ))s" "$(count .)" "$(count -v '^2')" "$running" "$desired"
done

stop_workers
TOTAL="$(count .)"
ERRORS="$(count -v '^2')"
echo
echo "Requests:    $TOTAL, of which not 2xx: $ERRORS"
echo "Status codes:"
cat "$WORK"/codes.* 2>/dev/null | sort | uniq -c | sed 's/^/  /'
echo "Tasks:       desired $START_DESIRED at start, $MAX_DESIRED at most during the test"
if [[ "$MAX_DESIRED" =~ ^[0-9]+$ && "$START_DESIRED" =~ ^[0-9]+$ ]] && (( MAX_DESIRED > START_DESIRED )); then
  echo "Auto scaling added tasks. They are removed again after the scale-in cooldown once CPU drops."
else
  echo "No scale-out seen. Run longer or with more workers, e.g. ./scripts/test_load.sh 900 40"
fi
(( ERRORS == 0 ))
