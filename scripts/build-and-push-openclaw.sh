#!/usr/bin/env bash
# scripts/build-and-push-openclaw.sh
# =====================================================================
# Build + push the openclaw-aegis wrap image (Phase 8).
#
# Runs the docker build on EC2 — same kernel arch as the deploy
# target, no Lima cross-arch surprises. The Dockerfile.openclaw
# itself is self-contained: stage 1 pulls aegis binaries from
# aegismesh/runner (in ECR), stage 2 pulls openclaw upstream from
# Docker Hub. No local build context needed beyond the Dockerfile.
#
# What this script does:
#   1. Pre-flight: env, EC2 reachable, ECR repo exists (created on the
#      fly if not — operator account has create perms).
#   2. Copy Dockerfile.openclaw to EC2.
#   3. ECR login on EC2 + Docker Hub pull of openclaw upstream.
#   4. docker build with --build-arg pinning AEGIS_TAG.
#   5. docker tag + push to ECR.
#   6. Verify the digest landed; print + append to IMAGES.lock.json.
#
# Usage:
#     ./scripts/build-and-push-openclaw.sh
#
# Re-running is safe — ECR repo creation is idempotent, docker build
# uses cache, push is content-addressed (skips if digest already in ECR).

source "$(dirname "$0")/_lib.sh"
load_env
# Always-required vars: ECR target + AEGIS_TAG (the runner base) +
# OPENCLAW_AEGIS_TAG (the wrap image we're producing).
require_env AWS_REGION AWS_ACCOUNT AEGIS_TAG OPENCLAW_AEGIS_TAG
# EC2_* are only required when we're actually shelling to a remote
# host. is_local_build_mode() is true when EC2_HOST is unset (or when
# LOCAL_BUILD=1 is forced) — in that case we run the docker commands
# directly on the operator's machine with no SSH dance.
if ! is_local_build_mode; then
    require_env EC2_HOST EC2_SSH_USER EC2_SSH_KEY
fi
derive_ecr_registry

if is_local_build_mode; then
    say "build mode: LOCAL (no EC2_HOST set; running docker on this machine)"
    REMOTE_BUILD_DIR="${PROJECT_ROOT}"
else
    REMOTE_BUILD_DIR="${REMOTE_BUILD_DIR:-/home/${EC2_SSH_USER}/openclaw-build}"
fi
IMAGE_REPO="openclaw/openclaw-aegis"
IMAGE_REF="${ECR_REGISTRY}/${IMAGE_REPO}:${OPENCLAW_AEGIS_TAG}"

# ── 1. Pre-flight ────────────────────────────────────────────────
say "1/6  pre-flight"

# 1a. The aegismesh/runner image we layer on must be in ECR.
if ! aws ecr describe-images \
        --region "$AWS_REGION" \
        --repository-name "aegismesh/runner" \
        --image-ids "imageTag=${AEGIS_TAG}" \
        --query 'imageDetails[0].imageDigest' \
        --output text >/dev/null 2>&1; then
    bad "aegismesh/runner:${AEGIS_TAG} not in ECR — Phase 2b must have pushed it.
    Run: ./scripts/verify-aegis-images.sh"
fi
ok "aegismesh/runner:${AEGIS_TAG} present (the wrap base)"

# 1b. Create the openclaw/openclaw-aegis ECR repo if missing.
if ! aws ecr describe-repositories \
        --region "$AWS_REGION" \
        --repository-names "$IMAGE_REPO" \
        >/dev/null 2>&1; then
    say "  creating ECR repo ${IMAGE_REPO} (first push)"
    aws ecr create-repository \
        --region "$AWS_REGION" \
        --repository-name "$IMAGE_REPO" \
        --image-scanning-configuration scanOnPush=false \
        >/dev/null
fi
ok "ECR repo ${IMAGE_REPO} ready"

# ── 2. Sync Dockerfile to build host ─────────────────────────────
# In local-build mode the Dockerfile is already in PROJECT_ROOT so
# nothing to sync — just touch the dir to keep step numbering stable.
if is_local_build_mode; then
    say "2/6  Dockerfile.openclaw is local (skipping rsync)"
    ok "Dockerfile in place at ${PROJECT_ROOT}/Dockerfile.openclaw"
else
    say "2/6  rsync Dockerfile.openclaw → ${EC2_HOST}:${REMOTE_BUILD_DIR}"
    ec2_run "mkdir -p ${REMOTE_BUILD_DIR}"

    ssh_key="${EC2_SSH_KEY/#\~/$HOME}"
    rsync_ssh="ssh -i ${ssh_key} -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
    rsync -az \
        -e "${rsync_ssh}" \
        "${PROJECT_ROOT}/Dockerfile.openclaw" \
        "${EC2_SSH_USER}@${EC2_HOST}:${REMOTE_BUILD_DIR}/"
    ok "Dockerfile synced"
fi

# ── 3. ECR login + pull base images on EC2 ───────────────────────
say "3/6  ECR login + pull bases on EC2"
ec2_run "
    aws ecr get-login-password --region ${AWS_REGION} \
        | docker login --username AWS --password-stdin ${ECR_REGISTRY} \
        >/dev/null
    docker pull ${ECR_REGISTRY}/aegismesh/runner:${AEGIS_TAG} 2>&1 | tail -2
    docker pull ghcr.io/openclaw/openclaw:latest 2>&1 | tail -2
"
ok "bases pulled"

# ── 4. Build ─────────────────────────────────────────────────────
say "4/6  docker build (this is the slow part — apt + npm + ~3 GB transfers)"
build_log=$(ec2_run "
    cd ${REMOTE_BUILD_DIR}
    docker build \
        --build-arg ECR_REGISTRY=${ECR_REGISTRY} \
        --build-arg AEGIS_TAG=${AEGIS_TAG} \
        -f Dockerfile.openclaw \
        -t ${IMAGE_REF} \
        . 2>&1 | tail -20
" 2>&1)
echo "$build_log" | sed 's/^/    /'
# Verify directly via the docker daemon rather than greping build-log output
# strings. The previous heuristic (`grep 'naming to <ref>\|writing image'`)
# fired false negatives whenever docker switched between classic + buildkit
# output ordering — `Successfully tagged …` matches neither pattern, so a
# successful build was reported as "did not produce" and the script bailed
# before push. `docker image inspect` is unambiguous: exit 0 = the daemon
# has the image, exit 1 = it doesn't. Source-of-truth check.
if ! ec2_run "docker image inspect ${IMAGE_REF} >/dev/null 2>&1"; then
    bad "build did not produce ${IMAGE_REF}. Last 20 build-log lines above; full log on EC2."
fi
ok "image built"

# ── 5. Push ──────────────────────────────────────────────────────
say "5/6  docker push ${IMAGE_REF}"
ec2_run "docker push ${IMAGE_REF} 2>&1 | tail -3" | sed 's/^/    /'
ok "image pushed"

# ── 5.5. Prune stale local builds ────────────────────────────────
# Each openclaw-aegis build is ~3.6 GB. Without pruning, every
# deploy adds another image to the local docker cache and a
# 29 GB root volume fills after ~6 deploys. Once disk hits ~90 %,
# spire-server's sqlite WAL can ENOSPC during agent SVID rotation
# and cascade into spire-agent crash + lost SVIDs across the
# cluster. Drop everything except the just-pushed tag and the
# tag currently mounted in the running openclaw container.
say "5.5/6  prune stale openclaw-aegis images on ${EC2_HOST}"
ec2_run "
    KEEP_NEW='${OPENCLAW_AEGIS_TAG}'
    KEEP_RUNNING=\$(docker inspect openclaw --format '{{.Config.Image}}' 2>/dev/null | awk -F: '{print \$NF}')
    docker images '${ECR_REGISTRY}/${IMAGE_REPO}' --format '{{.Tag}} {{.ID}}' \
        | awk -v new=\"\$KEEP_NEW\" -v cur=\"\$KEEP_RUNNING\" \
            '\$1!=new && \$1!=cur && \$1!=\"<none>\" { print \$2 }' \
        | xargs -r docker rmi 2>&1 | tail -3 || true
" | sed 's/^/    /'
ok "stale builds pruned"

# ── 6. Verify + capture digest ───────────────────────────────────
say "6/6  verify ECR has ${IMAGE_REF}"
digest=$(aws ecr describe-images \
    --region "$AWS_REGION" \
    --repository-name "$IMAGE_REPO" \
    --image-ids "imageTag=${OPENCLAW_AEGIS_TAG}" \
    --query 'imageDetails[0].imageDigest' \
    --output text 2>/dev/null || echo "")
if [[ -z "$digest" || "$digest" == "None" ]]; then
    bad "${IMAGE_REF} not visible in ECR after push — check IAM perms"
fi
ok "${IMAGE_REF} → ${digest:0:23}…"

# Print final summary + the deploy hint.
cat <<EOF

${0}: build + push complete.

  image:   ${IMAGE_REF}
  digest:  ${digest}

Next:
  ./deploy/deploy.sh                # roll openclaw onto the live platform
  ./deploy/smoke.sh                 # 6-check post-deploy assertion
  ./deploy/tail-ledger.sh           # watch openclaw_demo ledger rows live

EOF
