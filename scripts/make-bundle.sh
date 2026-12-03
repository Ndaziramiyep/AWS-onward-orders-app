#!/usr/bin/env bash
# Release tool for the app: builds the deploy bundle, pushes images, waits for and rolls back releases.
# A release is: push of the "latest" tag -> EventBridge -> CodePipeline -> CodeDeploy blue/green canary.
#
# Usage:
#   ./scripts/make-bundle.sh <commit> <out.zip>          build the deploy bundle (same as "bundle")
#   ./scripts/make-bundle.sh bundle <commit> <out.zip>
#   REGISTRY=<account>.dkr.ecr.<region>.amazonaws.com ./scripts/make-bundle.sh push
#   IMAGE_DIGEST=sha256:... ./scripts/make-bundle.sh wait
#   ./scripts/make-bundle.sh rollback <commit-sha> [--yes]
# Settings: config.sh. Needs the AWS CLI and Python 3; push also needs Docker.
#
# bundle   taskdef.json + appspec.yaml at the zip root, which is what the pipeline's CodeDeployToECS
#          action reads.
#          - taskdef.json is generated from the latest ACTIVE revision of the task definition family in
#            ECS (the bootstrap revision from stack 04-ecs, then the revisions the pipeline registers):
#            read-only fields are removed and the image becomes <IMAGE1_NAME>, which the pipeline
#            replaces with the new image URI. This repo keeps no task definition of its own. To change
#            CPU, memory, the health check or env vars, register a new revision of the family; the next
#            release deploys it.
#          - appspec.yaml is taken from git at <commit>, so a rollback uses the AppSpec of that commit.
#          Exit code 2: the family has no active revision yet (stack 04-ecs not created).
# push     Builds the image once and pushes two tags: the short git SHA (immutable, rollback target) and
#          "latest" (moving tag; its push starts the release). The bundle is uploaded before "latest" moves,
#          so the pipeline run reads it. In GitHub Actions it writes image_digest=sha256:... to $GITHUB_OUTPUT.
# wait     Waits for the pipeline run that deploys IMAGE_DIGEST. Exits 0 only when it Succeeded (all
#          traffic on the new version, old tasks removed), so a green GitHub check means every user is on
#          the new version. IGNORE_EXECUTION_IDS (space separated) skips runs that already deployed this
#          digest. FIND_MINUTES (10) and WAIT_MINUTES (40) are the time limits.
# rollback Rolls back to an image that was already built, without rebuilding it: uploads a bundle with
#          that commit's AppSpec (task settings stay as they are in ECS), points "latest" at the old image,
#          then waits. Git is not changed: main still holds the bad code, so revert the bad commit too.

# Stop on any error, unset variable or pipe failure.
set -euo pipefail

# Settings and helpers: config.sh, overridable through the environment.
source "$(dirname "$0")/config.sh"
SELF="$0"

usage() {
  sed -n '2,11p' "$SELF" >&2
  exit 1
}

# ---------------------------------------------------------------- bundle
cmd_bundle() {
  local ref="${1:?usage: make-bundle.sh bundle <commit> <out.zip>}"
  local out="${2:?usage: make-bundle.sh bundle <commit> <out.zip>}"
  local py work
  py="$(find_python)"
  work="$(mktemp -d)"
  trap "rm -rf '$work'" EXIT

  # The latest ACTIVE revision of the family (naming only the family resolves to it).
  if ! aws ecs describe-task-definition --region "$REGION" --task-definition "$TASK_FAMILY" \
      --include TAGS --output json > "$work/described.json" 2> "$work/ecs.err"; then
    if grep -q "Unable to describe task definition" "$work/ecs.err"; then
      echo "No active revision of task definition family $TASK_FAMILY (stack 04-ecs not created yet)." >&2
      exit 2
    fi
    cat "$work/ecs.err" >&2
    exit 1
  fi
  "$py" -c 'import json,sys; t=json.load(open(sys.argv[1]))["taskDefinition"]; print("Generating taskdef.json from", t["taskDefinitionArn"])' \
    "$work/described.json"

  # Turn the registered revision back into register-task-definition input.
  "$py" - "$work/described.json" "$work/taskdef.json" <<'EOF'
import json, sys

described = json.load(open(sys.argv[1]))
taskdef = described["taskDefinition"]

# Fields ECS sets on registration; register-task-definition rejects them.
for field in ("taskDefinitionArn", "revision", "status", "requiresAttributes", "compatibilities",
              "registeredAt", "registeredBy", "deregisteredAt"):
    taskdef.pop(field, None)

apps = [c for c in taskdef.get("containerDefinitions", []) if c.get("name") == "app"]
if not apps:
    sys.exit("taskdef: no container named 'app' (appspec.yaml routes traffic to it)")
apps[0]["image"] = "<IMAGE1_NAME>"  # The pipeline puts the new image URI here

# Keep the revision's tags (aws:* are reserved, e.g. CloudFormation's on the bootstrap revision).
tags = [t for t in described.get("tags", []) if not t["key"].startswith("aws:")]
tags = [t for t in tags if t["key"] != "ManagedBy"] + [{"key": "ManagedBy", "value": "codepipeline"}]
taskdef["tags"] = tags

json.dump(taskdef, open(sys.argv[2], "w"), indent=2)
EOF

  # AppSpec: deploy/ in new commits, repo root in old ones.
  if git cat-file -e "$ref:deploy/appspec.yaml" 2>/dev/null; then
    git show "$ref:deploy/appspec.yaml" > "$work/appspec.yaml"
  elif git cat-file -e "$ref:appspec.yaml" 2>/dev/null; then
    git show "$ref:appspec.yaml" > "$work/appspec.yaml"
  else
    echo "No deploy/appspec.yaml or appspec.yaml in $ref" >&2
    exit 1
  fi

  rm -f "$out"
  if command -v zip >/dev/null 2>&1; then
    zip -j -q "$out" "$work/taskdef.json" "$work/appspec.yaml"
  else
    "$py" -c 'import sys,zipfile,os; z=zipfile.ZipFile(sys.argv[1],"w",zipfile.ZIP_DEFLATED); [z.write(f, os.path.basename(f)) for f in sys.argv[2:]]; z.close()' \
      "$out" "$work/taskdef.json" "$work/appspec.yaml"
  fi
}

# Builds the bundle for <commit> in a separate process (so its exit code 2 is kept) and uploads it.
# Returns 2 without uploading when there is no task definition yet.
upload_bundle() { # <commit> <s3 metadata>
  local dir status=0
  dir="$(mktemp -d)"
  "$BASH" "$SELF" bundle "$1" "$dir/bundle.zip" || status=$?
  if (( status == 0 )); then
    aws s3 cp "$dir/bundle.zip" "s3://$BUNDLE_BUCKET/$BUNDLE_KEY" --region "$REGION" \
      --metadata "$2" --only-show-errors || { rm -rf "$dir"; return 1; }
    echo "Uploaded deploy bundle to s3://$BUNDLE_BUCKET/$BUNDLE_KEY"
  fi
  rm -rf "$dir"
  return "$status"
}

# ---------------------------------------------------------------- push
cmd_push() {
  local registry="${REGISTRY:?set REGISTRY to <account>.dkr.ecr.<region>.amazonaws.com}"
  local commit="${GITHUB_SHA:-$(git rev-parse HEAD)}"
  local sha="${commit::7}"
  local image="$registry/$REPOSITORY"
  local existing digest status=0

  # SHA tags are immutable, so a re-run of a commit that already pushed its image (e.g. a run that
  # failed after the push) must reuse that image: a rebuild has a new digest and ECR would reject it.
  existing="$(image_detail "$sha" imageDigest)"
  [[ "$existing" == None ]] && existing=""
  if [[ -n "$existing" ]]; then
    echo "$image:$sha already exists ($existing); reusing it instead of rebuilding."
  else
    # Build once with both tags; the SHA is baked in as the app version.
    docker build --build-arg APP_VERSION="$sha" -t "$image:$sha" -t "$image:latest" .
    docker push "$image:$sha"
  fi

  # Bundle BEFORE the "latest" push, so the pipeline run that push starts reads it.
  upload_bundle "$commit" "commit=$commit" || status=$?
  if (( status == 2 )); then
    # First image of a rebuild: stack 04-ecs (and so the pipeline) does not exist yet. The service
    # starts from the bootstrap task definition; re-run this workflow once 04-ecs exists.
    echo "::warning::No task definition in ECS yet (stack 04-ecs missing); deploy bundle not uploaded."
  elif (( status != 0 )); then
    exit "$status"
  fi

  # The digest identifies this exact image in the pipeline run that deploys it.
  digest="$(image_detail "$sha" imageDigest)"

  # Moving tag last: the "latest" push is what triggers the release.
  if [[ -z "$existing" ]]; then
    docker push "$image:latest"
  elif [[ "$(image_detail latest imageDigest)" == "$digest" ]]; then
    echo "latest already points at $sha; its release was started by the earlier run."
  else
    retag_latest "$sha" # Re-run: point "latest" at the existing image
  fi
  echo "Pushed $image:$sha ($digest)"

  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "image_digest=$digest" >> "$GITHUB_OUTPUT"
    echo "### Pushed \`$image:$sha\` (\`$digest\`)" >> "$GITHUB_STEP_SUMMARY"
  fi
}

# ---------------------------------------------------------------- wait
cmd_wait() {
  local digest="${IMAGE_DIGEST:?set IMAGE_DIGEST to the pushed image digest (sha256:...)}"
  local ignore="${IGNORE_EXECUTION_IDS:-}"
  local find_minutes="${FIND_MINUTES:-10}" wait_minutes="${WAIT_MINUTES:-40}"
  local console="https://$REGION.console.aws.amazon.com/codesuite/codepipeline/pipelines/$PIPELINE/executions"
  local err exec_id="" runs run deadline status deploy now last="" last_print=0

  # During a rebuild the first image is pushed before the 06-delivery stack creates the pipeline.
  # That image is deployed by the ECS service itself, so there is no release to wait for.
  if ! err="$(aws_call codepipeline get-pipeline-state --name "$PIPELINE" 2>&1 >/dev/null)"; then
    if [[ "$err" == *PipelineNotFoundException* ]]; then
      log "Pipeline $PIPELINE does not exist yet (first image of a rebuild) - nothing to wait for."
      exit 0
    fi
    echo "$err" >&2
    exit 1
  fi

  # Finds the pipeline run whose ECR source revision is this image's digest.
  log "Looking for the $PIPELINE run that deploys $digest ..."
  deadline=$((SECONDS + find_minutes * 60))
  while (( SECONDS < deadline )); do
    # Newest first; take the newest run for this digest that is not ignored.
    runs="$(aws_call codepipeline list-pipeline-executions --pipeline-name "$PIPELINE" --max-items 20 --output text \
      --query "pipelineExecutionSummaries[?sourceRevisions[?revisionId=='$digest']].pipelineExecutionId" \
      2>/dev/null || true)"
    for run in $runs; do
      [[ "$run" == None || " $ignore " == *" $run "* ]] && continue
      exec_id="$run"
      break
    done
    [[ -n "$exec_id" ]] && break
    sleep 15
  done
  if [[ -z "$exec_id" ]]; then
    log "No pipeline run started for $digest within $find_minutes min. Check the EventBridge rule."
    exit 1
  fi
  log "Pipeline run: $console/$exec_id/timeline?region=$REGION"

  # Polls the run until it finishes. Prints on every change, and at least once a minute.
  deadline=$((SECONDS + wait_minutes * 60))
  while (( SECONDS < deadline )); do
    if ! status="$(aws_call codepipeline get-pipeline-execution --pipeline-name "$PIPELINE" \
        --pipeline-execution-id "$exec_id" --query 'pipelineExecution.status' --output text 2>&1)"; then
      log "Could not read the pipeline status, retrying: ${status:-timed out}"
      sleep 15
      continue
    fi
    deploy="$(aws_call codepipeline get-pipeline-state --name "$PIPELINE" --output text \
      --query "stageStates[?stageName=='Deploy'] | [0].actionStates[0].latestExecution.[status,summary]" \
      2>/dev/null || echo "unknown")"
    now="$status | deploy: ${deploy//$'\t'/ - }"
    if [[ "$now" != "$last" ]] || (( SECONDS - last_print >= 60 )); then
      log "$now"
      last="$now"
      last_print=$SECONDS
    fi

    case "$status" in
      Succeeded)
        log "Release complete: every user is on the new version."
        [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] && echo "### Live on AWS: pipeline run \`$exec_id\` succeeded" >> "$GITHUB_STEP_SUMMARY"
        exit 0 ;;
      Failed|Stopped|Cancelled|Superseded)
        log "Release $status - CodeDeploy keeps or restores the previous version. See $console/$exec_id/timeline?region=$REGION"
        [[ -n "${GITHUB_STEP_SUMMARY:-}" ]] && echo "### Release $status: pipeline run \`$exec_id\`" >> "$GITHUB_STEP_SUMMARY"
        exit 1 ;;
    esac
    sleep 15
  done

  log "Release still not finished after $wait_minutes min. See $console/$exec_id/timeline?region=$REGION"
  exit 1
}

# ---------------------------------------------------------------- rollback
cmd_rollback() {
  local target="${1:?usage: make-bundle.sh rollback <commit-sha> [--yes]}"
  local confirmed="${2:-}"
  local commit sha target_digest current_digest old_runs answer

  # Resolve the target to a full commit; its short SHA is the image tag that push used.
  if ! commit="$(git rev-parse --verify --quiet "$target^{commit}")"; then
    echo "Unknown commit $target. Run 'git fetch' if it is not in your local clone." >&2
    exit 1
  fi
  sha="${commit::7}"

  # The image to roll back to, and what "latest" points at now.
  target_digest="$(image_detail "$sha" imageDigest)"
  if [[ -z "$target_digest" || "$target_digest" == None ]]; then
    echo "No image tagged $sha in $REPOSITORY. Only commits shipped by 'make-bundle.sh push' can be rolled back to." >&2
    exit 1
  fi
  current_digest="$(image_detail latest imageDigest)"

  if [[ "$target_digest" == "$current_digest" ]]; then
    echo "latest already points at $sha ($target_digest). Nothing to roll back."
    exit 0
  fi

  echo "Roll back $REPOSITORY:latest"
  echo "  from: ${current_digest:-none}"
  echo "  to:   $sha ($target_digest) - $(git log -1 --format='%s' "$commit")"
  if [[ "$confirmed" != "--yes" ]]; then
    read -r -p "This starts a production release. Continue? [y/N] " answer
    [[ "$answer" == [yY] ]] || { echo "Cancelled."; exit 1; }
  fi

  # Pipeline runs that already deployed this digest. wait skips them, so it waits for the new run
  # instead of reporting the old, already finished one.
  old_runs="$(aws codepipeline list-pipeline-executions --region "$REGION" --pipeline-name "$PIPELINE" \
    --max-items 20 --output text \
    --query "pipelineExecutionSummaries[?sourceRevisions[?revisionId=='$target_digest']].pipelineExecutionId" \
    2>/dev/null | tr '\t' ' ' | grep -v '^None$' || true)"

  # Bundle first, like push: the run started by the tag move must read this commit's specs.
  upload_bundle "$commit" "commit=$commit,rollback=true"

  retag_latest "$sha"
  echo "latest now points at $sha. The release pipeline is starting."
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    echo "### Rolling back to \`$sha\` (\`$target_digest\`)" >> "$GITHUB_STEP_SUMMARY"
  fi

  IMAGE_DIGEST="$target_digest" IGNORE_EXECUTION_IDS="$old_runs" cmd_wait
}

# ---------------------------------------------------------------- dispatch
case "${1:-}" in
  bundle)   shift; cmd_bundle "$@" ;;
  push)     shift; cmd_push ;;
  wait)     shift; cmd_wait ;;
  rollback) shift; cmd_rollback "$@" ;;
  ""|-h|--help) usage ;;
  *)        cmd_bundle "$@" ;; # <commit> <out.zip>, the original form (used by the infra repo's deployer)
esac
