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
#   2. Sync: git clone-or-pull the openclaw repo on EC2 (no rsync /
#      scp — the repo is the single source of truth, EC2 just
#      tracks origin/main).
#   3. Login: ECR docker-login on EC2.
#   4. Up: docker compose up -d openclaw.
#   5. Health: wait for the in-container healthcheck to pass.
#   6. Register: aegis bundle apply (POST AgentCard + rego to CP).
#   7. Verify: GET /api/v1/agents/openclaw on the CP, confirm the
#      response matches our AgentCard.
#
# Secrets: this script does NOT scp .env. The operator drops a host
# secrets file at /etc/aegis/openclaw.env (mode 0640 root:ubuntu)
# once during host provisioning — it persists across deploys and
# never leaves the host. Compose reads it via `set -a; source ...`.
#
# Run from the openclaw folder root:
#     ./deploy/deploy.sh                # normal deploy (preserves state)
#     ./deploy/deploy.sh --reseed       # drop openclaw-state volume so
#                                       # config/openclaw.json gets re-
#                                       # applied. Use after changing the
#                                       # primary model, MCP server list,
#                                       # gateway settings, or any seed-
#                                       # only field. Loses the gateway
#                                       # auth token — operator must
#                                       # re-fetch it from container
#                                       # logs after deploy.
#
# Exit codes:
#   0 — deploy succeeded
#   1 — pre-flight failed; nothing changed on EC2
#   2 — sync or compose-up failed (look at log/ for details)
#   3 — health timed out; container is up but not healthy
#   4 — bundle apply or verification failed; container running but
#       not registered with the CP

# ── Argv parsing ────────────────────────────────────────────────────
RESEED=0
for arg in "$@"; do
    case "$arg" in
        --reseed) RESEED=1 ;;
        --help|-h)
            sed -n '/^# Run from/,/^# Exit codes/p' "$0"
            exit 0
            ;;
        *) echo "unknown flag: $arg" >&2; exit 1 ;;
    esac
done

source "$(dirname "$0")/../scripts/_lib.sh"
load_env
# GEMINI_API_KEY is no longer required on the operator's Mac — it's
# read from /etc/aegis/openclaw.env on the EC2 by docker compose at
# `up` time. Keeping the name as a documented env on the EC2.
# M38 (2026-05-14) — the proxy half collapsed into the platform stack
# (aegis-proxy service deployed via `aegis platform up --profile node`),
# so OPENCLAW_PROXY_TAG is no longer required. AEGIS_TAG remains in
# play because the openclaw-bundle-applier one-shot still derives
# from the aegismesh/runner image.
require_env AWS_REGION AWS_ACCOUNT AEGIS_TAG OPENCLAW_BOT_TAG \
            EC2_HOST EC2_SSH_USER EC2_SSH_KEY \
            OPENCLAW_REPO OPENCLAW_BRANCH OPENCLAW_CLONE_URL
derive_ecr_registry

REMOTE_DIR="${REMOTE_DIR:-/home/${EC2_SSH_USER}/openclaw}"
PLATFORM_PROJECT="${AEGIS_CORE_PROJECT:-aegis}"
HOST_ENV_FILE="/etc/aegis/openclaw.env"  # operator-dropped secrets
NODE_ENV_FILE="/etc/aegis/node.env"      # written by `aegis cloud aws launch --role node`

# Resolve the CP HTTP base URL the EC2 uses to reach control-plane.
# When this EC2 is a multi-node "openclaw" node, /etc/aegis/node.env
# carries AEGIS_CORE_HOST=<private-ip-of-core> + AEGIS_CP_HTTP_PORT.
# Same-host (combined-mode dev) leaves node.env absent and we fall
# back to localhost:18080.
say "0/7  resolving CP URL from ${NODE_ENV_FILE} on ${EC2_HOST}"
CP_URL_REMOTE=$(ec2_run "
    if [ -r ${NODE_ENV_FILE} ]; then
        set -a; source ${NODE_ENV_FILE}; set +a
        echo http://\${AEGIS_CORE_HOST}:\${AEGIS_CP_HTTP_PORT:-18080}
    else
        echo http://127.0.0.1:18080
    fi
")
ok "CP URL: ${CP_URL_REMOTE}"

# ── 1. Pre-flight ────────────────────────────────────────────────
say "1/7  pre-flight"

# 1a-pre. Disk-space gate. The bot pull is ~1-2 GB and the node
# accumulates one per deploy; on a 29 GB root volume the disk fills
# after several deploys, and we'd rather refuse here than discover
# later that spire-server's sqlite hit ENOSPC during agent SVID
# rotation (spire-agent then crashes + every cached SVID becomes a
# ticking timer until it expires).
disk_free_gb=$(ec2_run "df -BG / | awk 'NR==2 {gsub(/G/,\"\",\$4); print \$4+0}'")
if (( disk_free_gb < 6 )); then
    bad "Only ${disk_free_gb} GB free on / at ${EC2_HOST} — need at least 6 GB.
    The bot pull is ~1-2 GB and the deploy will fail or silently fill
    the disk. Recommended: ssh ${EC2_HOST} and run
        docker image prune -a --filter 'until=24h'
    to reclaim stale builds, then re-run this script."
fi
ok "disk: ${disk_free_gb} GB free on /"

# 1a. The bot image exists in ECR. M38 dropped the proxy image — the
# platform's aegis-proxy service is owned by `aegis platform up`.
if ! aws ecr describe-images \
        --region "$AWS_REGION" \
        --repository-name "openclaw/openclaw-bot" \
        --image-ids "imageTag=${OPENCLAW_BOT_TAG}" \
        --query 'imageDetails[0].imageDigest' \
        --output text >/dev/null 2>&1; then
    bad "openclaw/openclaw-bot:${OPENCLAW_BOT_TAG} not found in ECR.
    Run ./scripts/build-and-push-openclaw.sh before deploying."
fi
ok "openclaw/openclaw-bot:${OPENCLAW_BOT_TAG} present in ECR"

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
#
# Two posture levels:
#   - Soft warn for "Up but not healthy" (could just be starting).
#   - Hard fail for ANY service in `Exited` state. We learned the hard
#     way: aegis-edge-proxy crashed at boot with PermissionDenied on
#     SVID fetch, and because `docker compose up -d` itself returned 0,
#     the deploy reported success even though EXEC_DENYLIST and
#     FILE_DENYLIST never populated downstream. An Exited infra
#     container is a silent kill-switch on kernel-level deny — refuse
#     to ship on top of that.
#
# We use `docker ps -a` (capital A) so Exited containers are visible —
# the default `docker ps` only lists running ones, which is exactly
# why this slipped through last time.
exited=$(ec2_run "
    docker ps -a --filter label=com.docker.compose.project=${PLATFORM_PROJECT} \
        --filter status=exited \
        --format '{{.Names}}\t{{.Status}}'
")
if [[ -n "$exited" ]]; then
    warn "platform services in Exited state — refusing to deploy on top of broken infra:"
    printf '%s\n' "$exited" | sed 's/^/    /'
    # Show last 30 lines from each so the operator sees the crash reason
    # without a separate ssh round-trip. `awk '{print $1}'` extracts the
    # service name from the first column.
    while IFS=$'\t' read -r svc _rest; do
        [[ -z "$svc" ]] && continue
        warn "    --- last 30 lines from ${svc} ---"
        ec2_run "docker logs --tail 30 ${svc} 2>&1" | sed 's/^/      /' || true
    done <<< "$exited"
    bad "fix the failing service(s) above before re-running deploy.sh
    Common cause: SPIRE workload entry not registered for the service's
    SPIFFE id (look for 'PermissionDenied' / 'no identity issued')."
fi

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

# ── 2. Sync (git fetch + checkout pinned ref) ──────────────────────
# Single source of truth is the openclaw GitHub repo. Operator commits
# locally → pushes → EC2 fetches + checks out an immutable ref.
#
# OPENCLAW_REF accepts a TAG (recommended for prod: e.g. "v1.0.0") or
# a branch name (e.g. "main", useful for dev). Tag is immutable — once
# you've validated v1.0.0 in staging, prod will pull the same SHA. The
# previous version of this script used OPENCLAW_BRANCH and did a `git
# pull main` which silently picked up whoever pushed last between
# stage and prod deploys.
REF="${OPENCLAW_REF:-${OPENCLAW_BRANCH:-main}}"
say "2/7  git fetch + checkout ${OPENCLAW_REPO}@${REF} → ${EC2_HOST}:${REMOTE_DIR}"
ec2_run "
    set -e
    if [ -d '${REMOTE_DIR}/.git' ] && git -C '${REMOTE_DIR}' rev-parse --git-dir >/dev/null 2>&1; then
        echo '  [openclaw] repo present; fetching ${REF}'
        git -C '${REMOTE_DIR}' fetch --quiet --tags origin
        git -C '${REMOTE_DIR}' checkout --quiet --detach '${REF}'
    else
        echo '  [openclaw] cloning ${OPENCLAW_REPO}@${REF}'
        rm -rf '${REMOTE_DIR}'  # clear any half-rsync'd remnant from a prior deploy.sh run
        git clone --quiet '${OPENCLAW_CLONE_URL}' '${REMOTE_DIR}'
        git -C '${REMOTE_DIR}' fetch --quiet --tags origin
        git -C '${REMOTE_DIR}' checkout --quiet --detach '${REF}'
    fi
    git -C '${REMOTE_DIR}' rev-parse --short HEAD
"
ok "repo synced via git (ref=${REF})"

# ── 2.5. Splice config/AGENTS.md into the seed JSON ─────────────────
# OpenCLAW only injects `/workspace/AGENTS.md` content into the LLM
# system prompt during the first-run interview (`bootstrapMode === "full"`,
# guarded by `bootstrapPending`). After the workspace is bootstrapped
# (which happens on first boot) the file is read but never reaches the
# LLM. The supported escape hatch is `agents.defaults.systemPromptOverride`
# in openclaw.json, which is honoured on every turn regardless of
# bootstrap state. We splice the AGENTS.md content in here at deploy
# time so the bot can attribute Aegis denies to the right layer in chat.
say "2.5/7  splicing config/AGENTS.md into seed config (systemPromptOverride)"
ec2_run "
    set -e
    cd '${REMOTE_DIR}'
    if [ ! -r config/AGENTS.md ]; then
        echo 'ERROR: config/AGENTS.md missing — required for systemPromptOverride splice' >&2
        exit 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        echo 'ERROR: jq not installed on ${EC2_HOST}; need it to splice AGENTS.md into seed' >&2
        echo 'sudo apt-get update && sudo apt-get install -y jq' >&2
        exit 1
    fi
    # Splice AGENTS.md into systemPromptOverride only. The earlier
    # loopDetection splice was rejected by openclaw's gateway schema
    # validator ('Unrecognized key: loopDetection'), crashing startup
    # on every restart. Loop-detection is desirable but requires
    # openclaw version with the matching schema; deferred to a
    # tenant-controlled config rather than deploy-time forced splice.
    jq --rawfile agents config/AGENTS.md \
       '.agents.defaults.systemPromptOverride = \$agents' \
       config/openclaw.json > config/openclaw.json.spliced
    bytes=\$(stat -c %s config/openclaw.json.spliced)
    echo \"spliced seed: \${bytes} bytes (AGENTS.md inlined as systemPromptOverride)\"
"
ok "seed JSON ready (AGENTS.md inlined)"

# Secrets: operator-dropped, host-local. Fail fast if missing so we
# don't bring up openclaw with an empty GEMINI_API_KEY (which would
# silently fall through to mock-LLM-only mode).
say "    checking ${HOST_ENV_FILE} (operator-dropped secrets)"
ec2_run "
    if [ ! -r '${HOST_ENV_FILE}' ]; then
        echo 'ERROR: ${HOST_ENV_FILE} missing or unreadable.' >&2
        echo 'Drop it once during host provisioning. Required keys:' >&2
        echo '  GEMINI_API_KEY=...' >&2
        echo '  AEGIS_TAG=...' >&2
        echo '  OPENCLAW_BOT_TAG=...' >&2
        echo 'Recommended: sudo install -m 0640 -o root -g ubuntu /dev/stdin ${HOST_ENV_FILE} <<EOF' >&2
        exit 1
    fi
"
ok "${HOST_ENV_FILE} present on host"

# ── 3. ECR login on EC2 ──────────────────────────────────────────
say "3/7  ECR docker login on ${EC2_HOST}"
ec2_run "
    aws ecr get-login-password --region ${AWS_REGION} \
        | docker login --username AWS --password-stdin ${ECR_REGISTRY} \
        >/dev/null
"
ok "EC2 docker login OK"

# ── 3.5. Optional reseed (drop persisted state volume) ──────────
# Use this when config/openclaw.json has changed in a way the
# entrypoint's "copy seed.json on first boot" pattern won't pick up
# (because the persisted /root/.openclaw/openclaw.json already exists).
# Loses the gateway auth token — operator pulls the new one from
# `docker logs openclaw | grep "auth token"` after deploy.
if (( RESEED )); then
    say "3.5/7  --reseed: dropping openclaw_openclaw-state volume"
    ec2_run "
        cd '${REMOTE_DIR}'
        if docker ps --format '{{.Names}}' | grep -q '^openclaw\$'; then
            env_args=''
            [ -r ${HOST_ENV_FILE} ] && env_args=\"\${env_args} --env-file ${HOST_ENV_FILE}\"
            [ -r ${NODE_ENV_FILE} ] && env_args=\"\${env_args} --env-file ${NODE_ENV_FILE}\"
            AEGIS_CORE_PROJECT=${PLATFORM_PROJECT} \
            docker compose \${env_args} -f docker-compose.aegis.yml -p openclaw \
                down openclaw 2>&1 | tail -3
        fi
        sudo docker volume rm openclaw_openclaw-state 2>/dev/null || true
    " | sed 's/^/    /'
    ok "state volume dropped — seed will re-apply on next start"
fi

# ── 4. Bring up openclaw ─────────────────────────────────────────
say "4/7  docker compose up -d openclaw"
# M38.3 — bundle-applier container_name is version-suffixed
# (openclaw-bundle-applier-${OPENCLAW_BOT_TAG}) so consecutive deploys
# don't collide on the static name. Cleanup is idempotent: any prior
# tag's leftover one-shot container is removed before compose-up so
# the new tag's applier can claim its container_name without `Conflict.
# The container is already exited (one-shot), so `docker rm -f` is
# safe — never targets a running container.
say "    cleanup: remove stale openclaw-bundle-applier-* containers (idempotent)"
ec2_run "
    docker ps -a --format '{{.Names}}' \
        | grep '^openclaw-bundle-applier-' \
        | xargs -r docker rm -f >/dev/null 2>&1 || true
"
ok "stale bundle-applier containers cleared"

# Secrets come from /etc/aegis/openclaw.env (operator-dropped, mode
# 0640 root:ubuntu). Compose reads it via `--env-file` so every key
# in the file becomes available to the YAML substitution pass that
# resolves ${GEMINI_API_KEY} etc.
#
# M38 — pass each env file as `--env-file` but only when it exists.
# `docker compose --env-file <missing>` hard-errors, so we build the
# flag list dynamically on the EC2 side. Combined-mode dev hosts
# typically lack /etc/aegis/node.env; node-mode hosts have both.
ec2_run "
    cd ${REMOTE_DIR}
    env_args=''
    [ -r ${HOST_ENV_FILE} ] && env_args=\"\${env_args} --env-file ${HOST_ENV_FILE}\"
    [ -r ${NODE_ENV_FILE} ] && env_args=\"\${env_args} --env-file ${NODE_ENV_FILE}\"
    AEGIS_CORE_PROJECT=${PLATFORM_PROJECT} \
    docker compose \${env_args} \
        -f docker-compose.aegis.yml -p openclaw up -d openclaw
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
# Use the resolved CP URL — same-host falls back to docker DNS via
# the aegis-full network; multi-node hits the core's private IP +
# published 18080 as resolved at the top of this script.
# The aegis CLI reads AEGIS_CP_HTTP (not AEGIS_CP_URL) per
# cmd/aegis/bundle.go:139, with --control-plane as explicit override.
# Pass both: the env var so any other code path that reads it sees the
# right value, and the flag so this exact command can't be silently
# undone by a different default.
# AEGIS_CP_ADMIN_TOKEN — forwarded from /etc/aegis/openclaw.env on the
# node into the runner container. When set, the registrar's CP fallback
# kicks in for cross-host SPIRE entry registration: if `docker exec
# aegis-spire-server-1` fails locally (no such container), the registrar
# POSTs to <CP>/api/v1/spire/entry which docker-execs server-side. Empty
# token = old behaviour (warning + skip; operator must register by hand).
ec2_run "
    set -a
    [ -f ${HOST_ENV_FILE} ] && source ${HOST_ENV_FILE}
    [ -f ${NODE_ENV_FILE} ] && source ${NODE_ENV_FILE}
    set +a
    docker run --rm \
        --network ${PLATFORM_PROJECT_NETWORK:-aegis-full} \
        -v ${REMOTE_DIR}/bundles/openclaw:/etc/aegis/bundle:ro \
        -v /var/run/docker.sock:/var/run/docker.sock \
        -e AEGIS_CP_HTTP=${CP_URL_REMOTE} \
        -e AEGIS_CP_URL=${CP_URL_REMOTE} \
        -e AEGIS_CP_ADMIN_TOKEN=\"\${AEGIS_CP_ADMIN_TOKEN:-}\" \
        -e AEGIS_SPIRE_PARENT_ID=\"\${AEGIS_SPIRE_PARENT_ID:-}\" \
        ${ECR_REGISTRY}/aegismesh/runner:${AEGIS_TAG} \
        aegis bundle apply --control-plane ${CP_URL_REMOTE} /etc/aegis/bundle/ 2>&1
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
