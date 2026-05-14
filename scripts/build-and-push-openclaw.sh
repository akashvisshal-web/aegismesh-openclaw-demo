#!/usr/bin/env bash
# scripts/build-and-push-openclaw.sh
# =====================================================================
# Build + push the openclaw bot image:
#   - openclaw/openclaw-bot:${OPENCLAW_BOT_TAG}     (the lean bot)
#
# M38 (2026-05-14) collapsed the bot/proxy sidecar pair to a single bot
# image. The proxy half (aegis-proxy + dnsproxy + iptables) now ships
# in the platform stack as the per-node `aegis-proxy` service, deployed
# via `aegis platform up --profile node`. This script no longer builds
# Dockerfile.openclaw-proxy (deleted in M38) or openclaw/openclaw-proxy
# in ECR; both are owned by the aegis-mesh team's pipeline.
#
# Runs the docker build on EC2 (when EC2_HOST is set) or locally
# (when LOCAL_BUILD=1 or EC2_HOST is empty). Same kernel arch as the
# deploy target — no Lima cross-arch surprises.
#
# What this script does:
#   1. Pre-flight: env, ECR repo exists (created on the fly if not).
#   2. Sync build context to the host (Dockerfile.openclaw-bot +
#      aegis/undici-shim.js).
#   3. ECR login on the host + pull base image (ghcr.io/openclaw).
#   4. docker build.
#   5. docker tag + push to ECR.
#   6. Verify the digest landed.
#
# Usage:
#     ./scripts/build-and-push-openclaw.sh
#
# Re-running is safe — ECR repo creation is idempotent, docker build
# uses cache, push is content-addressed (skips if digest already in ECR).

source "$(dirname "$0")/_lib.sh"
load_env
# Always-required vars: ECR target + bot tag. AEGIS_TAG is no longer
# required here because we don't build the proxy image from the runner
# base; the platform stack pulls the runner image as its own
# aegis-proxy service.
require_env AWS_REGION AWS_ACCOUNT OPENCLAW_BOT_TAG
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

BOT_REPO="openclaw/openclaw-bot"
BOT_REF="${ECR_REGISTRY}/${BOT_REPO}:${OPENCLAW_BOT_TAG}"

# ── 1. Pre-flight ────────────────────────────────────────────────
say "1/6  pre-flight"

# 1a. Create the bot ECR repo if missing. The platform proxy's
# `aegismesh/runner` repo is owned by the aegis-mesh side; we don't
# touch it here.
if ! aws ecr describe-repositories \
        --region "$AWS_REGION" \
        --repository-names "$BOT_REPO" \
        >/dev/null 2>&1; then
    say "  creating ECR repo ${BOT_REPO} (first push)"
    aws ecr create-repository \
        --region "$AWS_REGION" \
        --repository-name "$BOT_REPO" \
        --image-scanning-configuration scanOnPush=false \
        >/dev/null
fi
ok "ECR repo ${BOT_REPO} ready"

# ── 2. Sync build context to host ────────────────────────────────
# The bot image needs Dockerfile.openclaw-bot + aegis/undici-shim.js.
# In local-build mode the files are already in PROJECT_ROOT.
if is_local_build_mode; then
    say "2/6  build context is local (skipping rsync)"
    ok "Dockerfile + context in place at ${PROJECT_ROOT}"
else
    say "2/6  rsync build context → ${EC2_HOST}:${REMOTE_BUILD_DIR}"
    ec2_run "mkdir -p ${REMOTE_BUILD_DIR}"

    ssh_key="${EC2_SSH_KEY/#\~/$HOME}"
    rsync_ssh="ssh -i ${ssh_key} -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
    # Sync Dockerfile.openclaw-bot + the aegis/ shim dir.
    # --delete keeps the remote in sync if files were removed locally.
    rsync -az --delete \
        -e "${rsync_ssh}" \
        --include='Dockerfile.openclaw-bot' \
        --include='aegis/***' \
        --exclude='*' \
        "${PROJECT_ROOT}/" \
        "${EC2_SSH_USER}@${EC2_HOST}:${REMOTE_BUILD_DIR}/"
    ok "build context synced"
fi

# ── 3. ECR login + pull base image on host ───────────────────────
say "3/6  ECR login + pull base"
ec2_run "
    aws ecr get-login-password --region ${AWS_REGION} \
        | docker login --username AWS --password-stdin ${ECR_REGISTRY} \
        >/dev/null
    docker pull ghcr.io/openclaw/openclaw:latest 2>&1 | tail -2
"
ok "base pulled"

# ── 4. Build openclaw-bot ────────────────────────────────────────
say "4/6  docker build ${BOT_REF}"
bot_build_log=$(ec2_run "
    cd ${REMOTE_BUILD_DIR}
    docker build \
        -f Dockerfile.openclaw-bot \
        -t ${BOT_REF} \
        . 2>&1 | tail -20
" 2>&1)
echo "$bot_build_log" | sed 's/^/    /'
# Verify via docker image inspect (rather than scraping the build log
# for a literal "wrote image" line — the log content rotates with
# buildkit / classic builder versions and the old `grep` of build
# output triggered false-negatives on green builds).
if ! ec2_run "docker image inspect ${BOT_REF} >/dev/null 2>&1"; then
    bad "build did not produce ${BOT_REF}. Last 20 build-log lines above."
fi
ok "openclaw-bot built"

# ── 5. Push ──────────────────────────────────────────────────────
say "5/6  docker push"
ec2_run "docker push ${BOT_REF} 2>&1 | tail -3" | sed 's/^/    /'
ok "image pushed"

# ── 5.5. Prune stale local builds ────────────────────────────────
# Each build is a few hundred MB; without pruning the host fills up
# over time. Keep only the just-pushed tag + the one currently
# running (if any).
say "5.5/6  prune stale openclaw image builds"
ec2_run "
    KEEP_NEW='${OPENCLAW_BOT_TAG}'
    KEEP_RUNNING=\$(docker inspect openclaw --format '{{.Config.Image}}' 2>/dev/null | awk -F: '{print \$NF}')
    docker images '${ECR_REGISTRY}/${BOT_REPO}' --format '{{.Tag}} {{.ID}}' \
        | awk -v new=\"\$KEEP_NEW\" -v cur=\"\$KEEP_RUNNING\" \
            '\$1!=new && \$1!=cur && \$1!=\"<none>\" { print \$2 }' \
        | xargs -r docker rmi 2>&1 | tail -3 || true
" | sed 's/^/    /'
ok "stale builds pruned"

# ── 6. Verify + capture digest ───────────────────────────────────
say "6/6  verify ECR has bot ref"
digest=$(aws ecr describe-images \
    --region "$AWS_REGION" \
    --repository-name "$BOT_REPO" \
    --image-ids "imageTag=${OPENCLAW_BOT_TAG}" \
    --query 'imageDetails[0].imageDigest' \
    --output text 2>/dev/null || echo "")
if [[ -z "$digest" || "$digest" == "None" ]]; then
    bad "${BOT_REF} not visible in ECR after push — check IAM perms"
fi
ok "${BOT_REF} → ${digest:0:23}…"

# Print final summary + the deploy hint.
cat <<EOF

${0}: build + push complete.

  bot:    ${BOT_REF}

Next:
  ./deploy/deploy.sh                # roll openclaw onto the live platform
  ./deploy/smoke.sh                 # post-deploy assertion
  ./deploy/tail-ledger.sh           # watch openclaw_demo ledger rows live

EOF
