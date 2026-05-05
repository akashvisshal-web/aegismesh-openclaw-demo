#!/usr/bin/env bash
# openclaw/deploy/deploy.sh
# =====================================================================
# Deploy the wrapped openclaw container into the existing Aegis Mesh
# platform on EC2.
#
# What this does:
#   1. Pre-flight: validate env, verify ECR has the openclaw-aegis
#      image (Phase 8 must have shipped it), confirm the platform
#      compose project is up + healthy on EC2.
#   2. Sync: rsync bundles/ + config/ + docker-compose.aegis.yml to
#      EC2:~/openclaw/.
#   3. Login: ECR docker-login on EC2.
#   4. Up: docker compose up -d openclaw.
#   5. Health: wait for the in-container healthcheck to pass.
#   6. Register: aegis bundle apply (POST AgentCard + rego to CP).
#   7. Verify: GET /api/v1/agents/openclaw on the CP, confirm the
#      response matches our AgentCard.
#
# Run from the openclaw folder root:
#     ./deploy/deploy.sh
#
# Exit codes:
#   0 — deploy succeeded
#   1 — pre-flight failed; nothing changed on EC2
#   2 — sync or compose-up failed (look at log/ for details)
#   3 — health timed out; container is up but not healthy
#   4 — bundle apply or verification failed; container running but
#       not registered with the CP

source "$(dirname "$0")/../scripts/_lib.sh"
load_env
require_env AWS_REGION AWS_ACCOUNT AEGIS_TAG OPENCLAW_AEGIS_TAG \
            EC2_HOST EC2_SSH_USER EC2_SSH_KEY GEMINI_API_KEY
derive_ecr_registry

REMOTE_DIR="${REMOTE_DIR:-/home/${EC2_SSH_USER}/openclaw}"
PLATFORM_PROJECT="${AEGIS_CORE_PROJECT:-aegis}"
CP_URL_REMOTE="http://127.0.0.1:18080"   # CP HTTP admin from EC2 localhost

# ── 1. Pre-flight ────────────────────────────────────────────────
say "1/7  pre-flight"

# 1a. openclaw-aegis image exists in ECR (Phase 8 must have shipped).
openclaw_image="${ECR_REGISTRY}/openclaw/openclaw-aegis:${OPENCLAW_AEGIS_TAG}"
if ! aws ecr describe-images \
        --region "$AWS_REGION" \
        --repository-name "openclaw/openclaw-aegis" \
        --image-ids "imageTag=${OPENCLAW_AEGIS_TAG}" \
        --query 'imageDetails[0].imageDigest' \
        --output text >/dev/null 2>&1; then
    bad "openclaw-aegis:${OPENCLAW_AEGIS_TAG} not found in ECR.
    Run Phase 8 to build + push it before deploying."
fi
ok "openclaw-aegis:${OPENCLAW_AEGIS_TAG} present in ECR"

# 1b. Platform compose project is up + healthy on EC2.
platform_status=$(ec2_run "
    docker compose ls --filter name=^${PLATFORM_PROJECT}\$ --format json 2>/dev/null \
        | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d[0][\"Status\"] if d else \"\")'
" 2>/dev/null || echo "")
if [[ ! "$platform_status" =~ running ]]; then
    bad "Aegis platform compose project '${PLATFORM_PROJECT}' is not running on ${EC2_HOST}.
    Bring the platform up first (it's owned by aegis-mesh ops, not this folder)."
fi
ok "platform compose project '${PLATFORM_PROJECT}' is up: ${platform_status}"

# 1c. Required platform services are healthy.
unhealthy=$(ec2_run "
    docker ps --filter label=com.docker.compose.project=${PLATFORM_PROJECT} \
        --format '{{.Names}}\t{{.Status}}' \
        | grep -vE '\(healthy\)|Up.*starting' \
        | grep -vE '^\$' \
        || true
")
if [[ -n "$unhealthy" ]]; then
    warn "some platform services are not (yet) healthy:"
    printf '%s\n' "$unhealthy" | sed 's/^/    /'
    warn "continuing — services may still be starting"
fi

# ── 2. Sync ──────────────────────────────────────────────────────
say "2/7  rsync bundle + config + compose to ${EC2_HOST}:${REMOTE_DIR}"
ec2_run "mkdir -p ${REMOTE_DIR}/{bundles,config,deploy}"

# Resolve EC2_SSH_KEY for rsync (expand leading ~).
ssh_key="${EC2_SSH_KEY/#\~/$HOME}"
rsync_ssh="ssh -i ${ssh_key} -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR"

rsync -az --delete \
    -e "${rsync_ssh}" \
    "${PROJECT_ROOT}/bundles/openclaw/" \
    "${EC2_SSH_USER}@${EC2_HOST}:${REMOTE_DIR}/bundles/openclaw/"

# Config goes under config/ — explicit destination so the relative
# path in docker-compose.yml (`./config/openclaw.json`) resolves to a
# real file (not a docker-auto-created empty directory).
rsync -az \
    -e "${rsync_ssh}" \
    "${PROJECT_ROOT}/config/openclaw.json" \
    "${EC2_SSH_USER}@${EC2_HOST}:${REMOTE_DIR}/config/openclaw.json"

rsync -az \
    -e "${rsync_ssh}" \
    "${PROJECT_ROOT}/docker-compose.aegis.yml" \
    "${PROJECT_ROOT}/.env" \
    "${EC2_SSH_USER}@${EC2_HOST}:${REMOTE_DIR}/"

ok "files synced"

# ── 3. ECR login on EC2 ──────────────────────────────────────────
say "3/7  ECR docker login on ${EC2_HOST}"
ec2_run "
    aws ecr get-login-password --region ${AWS_REGION} \
        | docker login --username AWS --password-stdin ${ECR_REGISTRY} \
        >/dev/null
"
ok "EC2 docker login OK"

# ── 4. Bring up openclaw ─────────────────────────────────────────
say "4/7  docker compose up -d openclaw"
ec2_run "
    cd ${REMOTE_DIR}
    set -a; source .env; set +a
    AEGIS_CORE_PROJECT=${PLATFORM_PROJECT} \
    docker compose -f docker-compose.aegis.yml -p openclaw up -d openclaw
"
ok "openclaw container started"

# ── 5. Wait for health ───────────────────────────────────────────
say "5/7  waiting for openclaw container to become healthy"
deadline=$(( $(date +%s) + 180 ))
while true; do
    state=$(ec2_run "docker inspect --format '{{.State.Health.Status}}' openclaw 2>/dev/null || echo missing")
    case "$state" in
        healthy)  ok "openclaw is healthy"; break ;;
        starting|unhealthy) ;;
        missing)
            bad "container 'openclaw' not found on EC2 — compose up did not start it" ;;
    esac
    if (( $(date +%s) >= deadline )); then
        ec2_run "docker logs --tail 80 openclaw" >&2 || true
        bad "openclaw failed to become healthy within 180s — see logs above"
    fi
    sleep 5
done

# ── 6. Bundle apply (register with CP) ───────────────────────────
say "6/7  aegis bundle apply — register AgentCard + rego with CP"
# We CAN'T `docker exec openclaw aegis bundle apply` because the
# openclaw container's DNS proxy refuses to resolve `control-plane`
# until its own rego is registered — chicken-and-egg. Same pattern
# as fintech_01: run bundle apply from a one-shot runner container
# on aegis-full, which has docker's built-in DNS for service names.
#
# /var/run/docker.sock is mounted so the SPIRE workload-entry
# registration step (pkg/spire/registrar.go) can docker-exec into
# spire-server to create the entry for our SPIFFE ID. Without it
# the `aegis spire register` step warns + skips — fine when mTLS
# is OFF, but our agent has AEGIS_MTLS_ENABLED=true so we need
# the entry actually created.
ec2_run "
    docker run --rm \
        --network ${PLATFORM_PROJECT_NETWORK:-aegis-full} \
        -v ${REMOTE_DIR}/bundles/openclaw:/etc/aegis/bundle:ro \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -e AEGIS_CP_URL=http://control-plane:8080 \
        ${ECR_REGISTRY}/aegismesh/runner:${AEGIS_TAG} \
        aegis bundle apply /etc/aegis/bundle/ 2>&1
" | sed 's/^/    /'
ok "bundle applied"

# ── 7. Verify registration ───────────────────────────────────────
say "7/7  verify CP returns the AgentCard"
agent_json=$(ec2_run "curl -fsS ${CP_URL_REMOTE}/api/v1/agents/openclaw" 2>/dev/null || echo "")
if [[ -z "$agent_json" ]]; then
    bad "CP returned no AgentCard for 'openclaw' — bundle apply may have failed silently"
fi
spiffe=$(echo "$agent_json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("spiffe_id",""))' 2>/dev/null)
if [[ "$spiffe" != "spiffe://aegis.local/openclaw/assistant" ]]; then
    bad "CP returned an AgentCard with unexpected spiffe_id: ${spiffe:-<empty>}"
fi
ok "CP confirms openclaw registered with spiffe_id=${spiffe}"

cat <<EOF

${0}: deploy complete.

  WebChat:   http://${EC2_HOST}:18789
  CP admin:  http://${EC2_HOST}:18080/api/v1/agents/openclaw
  Logs:      ssh ${EC2_SSH_USER}@${EC2_HOST} 'docker logs -f openclaw'

Next:
  ./deploy/smoke.sh         # assert kernel deny works end-to-end
  ./deploy/tail-ledger.sh   # stream openclaw_demo ledger rows

EOF
