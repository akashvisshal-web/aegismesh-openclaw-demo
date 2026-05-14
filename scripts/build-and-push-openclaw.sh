#!/usr/bin/env bash
# scripts/build-and-push-openclaw.sh
# =====================================================================
# Build + push the two openclaw sidecar-split images:
#   - openclaw/openclaw-bot:${OPENCLAW_BOT_TAG}     (the lean bot)
#   - openclaw/openclaw-proxy:${OPENCLAW_PROXY_TAG} (the proxy sidecar)
#
# Runs the docker build on EC2 (when EC2_HOST is set) or locally
# (when LOCAL_BUILD=1 or EC2_HOST is empty). Same kernel arch as the
# deploy target — no Lima cross-arch surprises.
#
# What this script does, for each image:
#   1. Pre-flight: env, ECR repo exists (created on the fly if not).
#   2. Sync build context to the host (Dockerfile + aegis/ + bundles/
#      for the proxy; Dockerfile + aegis/ for the bot).
#   3. ECR login on the host + pull base images.
#   4. docker build with --build-arg pinning AEGIS_TAG for the proxy.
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
# Always-required vars: ECR target + AEGIS_TAG (the runner base the
# proxy is built FROM) + both new image tags.
require_env AWS_REGION AWS_ACCOUNT AEGIS_TAG OPENCLAW_BOT_TAG OPENCLAW_PROXY_TAG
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

PROXY_REPO="openclaw/openclaw-proxy"
PROXY_REF="${ECR_REGISTRY}/${PROXY_REPO}:${OPENCLAW_PROXY_TAG}"

# ── 1. Pre-flight ────────────────────────────────────────────────
say "1/6  pre-flight"

# 1a. The aegismesh/runner base for openclaw-proxy must be in ECR.
if ! aws ecr describe-images \
        --region "$AWS_REGION" \
        --repository-name "aegismesh/runner" \
        --image-ids "imageTag=${AEGIS_TAG}" \
        --query 'imageDetails[0].imageDigest' \
        --output text >/dev/null 2>&1; then
    bad "aegismesh/runner:${AEGIS_TAG} not in ECR — the proxy build needs it as a base.
    Run the aegis-mesh side build-and-push first."
fi
ok "aegismesh/runner:${AEGIS_TAG} present (the proxy base)"

# 1b. Create both ECR repos if missing.
for repo in "$BOT_REPO" "$PROXY_REPO"; do
    if ! aws ecr describe-repositories \
            --region "$AWS_REGION" \
            --repository-names "$repo" \
            >/dev/null 2>&1; then
        say "  creating ECR repo ${repo} (first push)"
        aws ecr create-repository \
            --region "$AWS_REGION" \
            --repository-name "$repo" \
            --image-scanning-configuration scanOnPush=false \
            >/dev/null
    fi
done
ok "ECR repos ${BOT_REPO} + ${PROXY_REPO} ready"

# ── 2. Sync build context to host ────────────────────────────────
# The bot image needs Dockerfile.openclaw-bot + aegis/undici-shim.js.
# The proxy image needs Dockerfile.openclaw-proxy + bundles/openclaw/.
# In local-build mode the files are already in PROJECT_ROOT.
if is_local_build_mode; then
    say "2/6  build context is local (skipping rsync)"
    ok "Dockerfiles + context in place at ${PROJECT_ROOT}"
else
    say "2/6  rsync build context → ${EC2_HOST}:${REMOTE_BUILD_DIR}"
    ec2_run "mkdir -p ${REMOTE_BUILD_DIR}"

    ssh_key="${EC2_SSH_KEY/#\~/$HOME}"
    rsync_ssh="ssh -i ${ssh_key} -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"
    # Sync the two Dockerfiles, the aegis/ shim dir, and the bundles
    # dir (the proxy image COPYs it in). --delete keeps the remote in
    # sync if files were removed locally.
    rsync -az --delete \
        -e "${rsync_ssh}" \
        --include='Dockerfile.openclaw-bot' \
        --include='Dockerfile.openclaw-proxy' \
        --include='aegis/***' \
        --include='bundles/***' \
        --exclude='*' \
        "${PROJECT_ROOT}/" \
        "${EC2_SSH_USER}@${EC2_HOST}:${REMOTE_BUILD_DIR}/"
    ok "build context synced"
fi

# ── 3. ECR login + pull base images on host ──────────────────────
say "3/6  ECR login + pull bases"
ec2_run "
    aws ecr get-login-password --region ${AWS_REGION} \
        | docker login --username AWS --password-stdin ${ECR_REGISTRY} \
        >/dev/null
    docker pull ${ECR_REGISTRY}/aegismesh/runner:${AEGIS_TAG} 2>&1 | tail -2
    docker pull ghcr.io/openclaw/openclaw:latest 2>&1 | tail -2
"
ok "bases pulled"

# ── 4. Build ─────────────────────────────────────────────────────
# ── 4a. openclaw-bot ─────────────────────────────────────────────
say "4a/6  docker build ${BOT_REF}"
bot_build_log=$(ec2_run "
    cd ${REMOTE_BUILD_DIR}
    docker build \
        -f Dockerfile.openclaw-bot \
        -t ${BOT_REF} \
        . 2>&1 | tail -20
" 2>&1)
echo "$bot_build_log" | sed 's/^/    /'
if ! ec2_run "docker image inspect ${BOT_REF} >/dev/null 2>&1"; then
    bad "build did not produce ${BOT_REF}. Last 20 build-log lines above."
fi
ok "openclaw-bot built"

# ── 4b. openclaw-proxy ───────────────────────────────────────────
say "4b/6  docker build ${PROXY_REF} (--build-arg AEGIS_TAG=${AEGIS_TAG})"
proxy_build_log=$(ec2_run "
    cd ${REMOTE_BUILD_DIR}
    docker build \
        --build-arg ECR_REGISTRY=${ECR_REGISTRY} \
        --build-arg AEGIS_TAG=${AEGIS_TAG} \
        -f Dockerfile.openclaw-proxy \
        -t ${PROXY_REF} \
        . 2>&1 | tail -20
" 2>&1)
echo "$proxy_build_log" | sed 's/^/    /'
if ! ec2_run "docker image inspect ${PROXY_REF} >/dev/null 2>&1"; then
    bad "build did not produce ${PROXY_REF}. Last 20 build-log lines above."
fi
ok "openclaw-proxy built"

# ── 5. Push ──────────────────────────────────────────────────────
say "5/6  docker push (both images)"
ec2_run "docker push ${BOT_REF}   2>&1 | tail -3" | sed 's/^/    /'
ec2_run "docker push ${PROXY_REF} 2>&1 | tail -3" | sed 's/^/    /'
ok "images pushed"

# ── 5.5. Prune stale local builds ────────────────────────────────
# Each build is a few GB; without pruning the host fills up after
# ~6 deploys. Keep only the just-pushed tag + the one currently
# running (if any).
say "5.5/6  prune stale openclaw image builds"
for repo in "$BOT_REPO" "$PROXY_REPO"; do
    case "$repo" in
        "$BOT_REPO")   keep_new="$OPENCLAW_BOT_TAG"   ; container="openclaw"       ;;
        "$PROXY_REPO") keep_new="$OPENCLAW_PROXY_TAG" ; container="openclaw-proxy" ;;
    esac
    ec2_run "
        KEEP_NEW='${keep_new}'
        KEEP_RUNNING=\$(docker inspect ${container} --format '{{.Config.Image}}' 2>/dev/null | awk -F: '{print \$NF}')
        docker images '${ECR_REGISTRY}/${repo}' --format '{{.Tag}} {{.ID}}' \
            | awk -v new=\"\$KEEP_NEW\" -v cur=\"\$KEEP_RUNNING\" \
                '\$1!=new && \$1!=cur && \$1!=\"<none>\" { print \$2 }' \
            | xargs -r docker rmi 2>&1 | tail -3 || true
    " | sed 's/^/    /'
done
ok "stale builds pruned"

# ── 6. Verify + capture digests ──────────────────────────────────
say "6/6  verify ECR has both refs"
for ref_pair in "${BOT_REPO}:${OPENCLAW_BOT_TAG}|${BOT_REF}" "${PROXY_REPO}:${OPENCLAW_PROXY_TAG}|${PROXY_REF}"; do
    repo_tag="${ref_pair%%|*}"
    repo="${repo_tag%%:*}"
    tag="${repo_tag##*:}"
    full_ref="${ref_pair##*|}"
    digest=$(aws ecr describe-images \
        --region "$AWS_REGION" \
        --repository-name "$repo" \
        --image-ids "imageTag=${tag}" \
        --query 'imageDetails[0].imageDigest' \
        --output text 2>/dev/null || echo "")
    if [[ -z "$digest" || "$digest" == "None" ]]; then
        bad "${full_ref} not visible in ECR after push — check IAM perms"
    fi
    ok "${full_ref} → ${digest:0:23}…"
done

# Print final summary + the deploy hint.
cat <<EOF

${0}: build + push complete.

  bot:    ${BOT_REF}
  proxy:  ${PROXY_REF}

Next:
  ./deploy/deploy.sh                # roll openclaw onto the live platform
  ./deploy/smoke.sh                 # post-deploy assertion
  ./deploy/tail-ledger.sh           # watch openclaw_demo ledger rows live

EOF
