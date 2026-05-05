#!/usr/bin/env bash
# openclaw/deploy/teardown.sh
# =====================================================================
# Bring the wrapped openclaw container down. Leaves the platform
# alone — `aegis platform up` is owned by aegis-mesh ops, not this
# folder.
#
# By default we ALSO deregister the AgentCard from the control-plane
# (so the demo's identity slot is free for a re-register from a fresh
# bundle). Pass --keep-registration to skip that step.
#
# By default the workspace volume PERSISTS across teardowns so the
# agent's filesystem-MCP state survives a redeploy. Pass --purge to
# drop the volume too.
#
# Usage:
#   ./deploy/teardown.sh
#   ./deploy/teardown.sh --keep-registration
#   ./deploy/teardown.sh --purge
#   ./deploy/teardown.sh --keep-registration --purge

source "$(dirname "$0")/../scripts/_lib.sh"
load_env
require_env EC2_HOST EC2_SSH_USER EC2_SSH_KEY

KEEP_REGISTRATION=0
PURGE=0
for arg in "$@"; do
    case "$arg" in
        --keep-registration) KEEP_REGISTRATION=1 ;;
        --purge)             PURGE=1 ;;
        -h|--help)
            sed -n '2,/^source/p' "$0" | head -25
            exit 0
            ;;
        *) bad "unknown flag: $arg" ;;
    esac
done

REMOTE_DIR="${REMOTE_DIR:-/home/${EC2_SSH_USER}/openclaw}"
PLATFORM_PROJECT="${AEGIS_CORE_PROJECT:-aegis}"

# ── 1. Deregister from CP (unless --keep-registration) ───────────
if (( KEEP_REGISTRATION == 0 )); then
    say "1/2  DELETE /api/v1/agents/openclaw"
    if ec2_run "docker ps --format '{{.Names}}' | grep -qx openclaw"; then
        ec2_run "docker exec openclaw aegis bundle remove openclaw 2>/dev/null || true"
        ok "openclaw deregistered from CP (best-effort)"
    else
        warn "openclaw container not running — CP entry left in place; remove via:
        curl -X DELETE http://${EC2_HOST}:18080/api/v1/agents/openclaw"
    fi
else
    say "1/2  skipping deregistration (--keep-registration)"
fi

# ── 2. Compose down ──────────────────────────────────────────────
say "2/2  docker compose down"
compose_down_args=""
if (( PURGE == 1 )); then
    compose_down_args="--volumes"
    warn "--purge: openclaw-workspace volume will be dropped"
fi

ec2_run "
    if [ -d ${REMOTE_DIR} ]; then
        cd ${REMOTE_DIR}
        if [ -f .env ]; then set -a; source .env; set +a; fi
        AEGIS_CORE_PROJECT=${PLATFORM_PROJECT} \
        docker compose -f docker-compose.aegis.yml -p openclaw down ${compose_down_args} 2>&1 \
            | grep -vE '^WARN|^Network.*External' || true
    else
        echo 'no ${REMOTE_DIR} on host — nothing to compose down'
    fi
"
ok "compose down complete"

if (( PURGE == 1 )); then
    ec2_run "docker volume rm openclaw_openclaw-workspace 2>/dev/null || true"
    ok "openclaw-workspace volume dropped"
fi

cat <<EOF

${0}: teardown complete. Platform compose project '${PLATFORM_PROJECT}' is untouched.
  re-deploy:  ./deploy/deploy.sh

EOF
