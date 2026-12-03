# shellcheck shell=bash
# Shared settings for the release scripts; sourced, not run. Each one can be overridden through
# the environment. The values are outputs of the infra stacks (AWS-onward-orders-app-infra).
# The GitHub role ARN is the AWS_ROLE_ARN repository secret, read by each workflow in .github/workflows/.

REGION="${AWS_REGION:-eu-west-1}"
REPOSITORY="${ECR_REPOSITORY:-onward-orders-lab}"                                 # 01-foundation
PIPELINE="${PIPELINE_NAME:-onward-orders-lab-pipeline}"                           # 06-delivery
# BundleBucketName, 01-foundation. The account ID is looked up from the active credentials, so it is not hardcoded.
if [ -z "${BUNDLE_BUCKET:-}" ]; then
  ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
  BUNDLE_BUCKET="onward-orders-lab-bundle-${ACCOUNT_ID}-${REGION}"
fi
BUNDLE_KEY="${BUNDLE_KEY:-deploy/bundle.zip}"                                     # BundleObjectKey, 01-foundation
TASK_FAMILY="${TASK_FAMILY:-onward-orders-lab}"                                   # Task definition family, 04-ecs

# Never open a pager for AWS CLI output.
export AWS_PAGER=""

# ---------------------------------------------------------------- shared helpers
# Used by make-bundle.sh (bundle, push, wait, rollback) and test_load.sh.

# Timestamped log line.
log() {
  echo "$(date -u +%H:%M:%S) $*"
}

# AWS CLI call with a hard time limit, so a stuck network call can never hang a job.
aws_call() {
  timeout 60 aws --region "$REGION" --cli-connect-timeout 10 --cli-read-timeout 30 "$@"
}

# One field of an image tag in ECR (e.g. imageDigest), empty if the tag does not exist.
image_detail() { # <tag> <query>
  aws ecr describe-images --region "$REGION" --repository-name "$REPOSITORY" --image-ids imageTag="$1" \
    --query "imageDetails[0].$2" --output text 2>/dev/null || true
}

# Points "latest" at an existing tag by re-putting its manifest (no layers are pulled or pushed).
# Moving "latest" is what starts a release: EventBridge -> CodePipeline -> CodeDeploy.
retag_latest() { # <tag>
  local media_type manifest
  media_type="$(image_detail "$1" imageManifestMediaType)"
  manifest="$(aws ecr batch-get-image --region "$REGION" --repository-name "$REPOSITORY" \
    --image-ids imageTag="$1" --query 'images[0].imageManifest' --output text)"
  aws ecr put-image --region "$REGION" --repository-name "$REPOSITORY" --image-tag latest \
    --image-manifest "$manifest" --image-manifest-media-type "$media_type" >/dev/null
}

# A Python that really runs (on Windows "python3" can be a Microsoft Store stub).
find_python() {
  local candidate
  for candidate in python3 python; do
    if "$candidate" -c 'import sys' >/dev/null 2>&1; then echo "$candidate"; return 0; fi
  done
  echo "Need Python 3" >&2
  return 1
}
