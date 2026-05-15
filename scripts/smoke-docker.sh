#!/usr/bin/env bash
# scripts/smoke-docker.sh
# =====================================================================
# Docker-mode smoke test for the openclaw × aegis-mesh integration.
#
# Validates:
#   1. docker-compose.aegis.yml parses + composes cleanly.
#   2. The expected services (openclaw, openclaw-bundle-applier) are
#      present.
#   3. network_mode: service:aegis-proxy (Wave 3) is wired.
#   4. com.aegis.netns-of=aegis-proxy label is set on the bot.
#   5. If the platform is up + the bot is running, the bot's webchat
#      and the proxy's HTTPS_PROXY listener are reachable.
#
# Exits 0 on clean smoke, non-zero on first failure. Designed for CI
# pre-merge gating + operator post-deploy verification.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
COMPOSE_FILE="${REPO_ROOT}/docker-compose.aegis.yml"

bold() { printf "\033[1m%s\033[0m\n" "$*"; }
fail() { printf "\033[31m  FAIL\033[0m %s\n" "$*"; exit 1; }
pass() { printf "\033[32m  +\033[0m %s\n" "$*"; }
warn() { printf "\033[33m  ~\033[0m %s\n" "$*"; }

bold "openclaw × aegis-mesh — docker-mode smoke"
echo

# ── 1. Compose file parses ──────────────────────────────────────
bold "[1/5] docker compose config (parse + interpolation)"
# Need GEMINI_API_KEY non-empty for the interpolation guard in
# compose to pass during `config`. Pull from .env if present, else
# stub a placeholder for the syntactic check.
if [ -f "${REPO_ROOT}/.env" ]; then
  set -a; . "${REPO_ROOT}/.env"; set +a
fi
export GEMINI_API_KEY="${GEMINI_API_KEY:-smoke-stub-key-not-used}"
export OPENCLAW_SKIP_CHANNELS="${OPENCLAW_SKIP_CHANNELS:-}"
export AEGIS_TAG="${AEGIS_TAG:-0.7.44}"
export OPENCLAW_BOT_TAG="${OPENCLAW_BOT_TAG:-0.2.1}"

# Wave 3: `network_mode: service:aegis-proxy` requires the platform
# compose to be merged in via -f, otherwise compose rejects the
# undefined service reference. Smoke against the merged form when
# the platform.yml is reachable; fall back to standalone YAML lint
# (which catches structural errors but doesn't validate references).
PLATFORM_YAML="${AEGIS_PLATFORM_YML:-/etc/aegis/platform.yml}"
if [ ! -f "$PLATFORM_YAML" ] && command -v aegis >/dev/null 2>&1; then
  PLATFORM_YAML="$(aegis platform compose-file 2>/dev/null || true)"
fi

if [ -f "$PLATFORM_YAML" ]; then
  if docker compose -f "$PLATFORM_YAML" -f "$COMPOSE_FILE" --profile node config \
        >/tmp/openclaw-smoke-config.yml 2>/tmp/openclaw-smoke-config.err; then
    pass "merged compose (platform + tenant) parses"
  else
    cat /tmp/openclaw-smoke-config.err >&2
    fail "compose config failed — see /tmp/openclaw-smoke-config.err"
  fi
else
  warn "platform.yml not found ($PLATFORM_YAML) — falling back to standalone YAML lint"
  # Standalone validation: compose will error on the service:aegis-proxy
  # reference, but a python yaml round-trip catches structural errors.
  if python3 -c "import yaml,sys; yaml.safe_load(open('$COMPOSE_FILE'))" 2>/tmp/openclaw-smoke-config.err; then
    pass "YAML parses (no reference check)"
    # Still render via compose to produce the file the next checks read
    docker compose -f "$COMPOSE_FILE" config --no-interpolate --no-normalize \
        >/tmp/openclaw-smoke-config.yml 2>/dev/null || \
      cp "$COMPOSE_FILE" /tmp/openclaw-smoke-config.yml
  else
    cat /tmp/openclaw-smoke-config.err >&2
    fail "YAML parse error"
  fi
fi

# ── 2. Expected services present ────────────────────────────────
bold "[2/5] expected services"
for svc in openclaw openclaw-bundle-applier; do
  if grep -qE "^  ${svc}:" /tmp/openclaw-smoke-config.yml; then
    pass "service ${svc} declared"
  else
    fail "service ${svc} MISSING from rendered compose"
  fi
done

# ── 3. Wave 3 network_mode ──────────────────────────────────────
bold "[3/5] Wave 3 network_mode + netns-of label"
if grep -q "network_mode: service:aegis-proxy" /tmp/openclaw-smoke-config.yml; then
  pass "network_mode: service:aegis-proxy"
else
  fail "expected 'network_mode: service:aegis-proxy' in rendered compose"
fi

# Rendered output should NOT carry the legacy container:aegis-aegis-proxy-1 form
if grep -q "container:aegis-aegis-proxy-1" /tmp/openclaw-smoke-config.yml; then
  fail "legacy 'container:aegis-aegis-proxy-1' still present — Wave 3 switch incomplete"
else
  pass "legacy 'container:aegis-aegis-proxy-1' gone"
fi

if grep -q "com.aegis.netns-of: aegis-proxy" /tmp/openclaw-smoke-config.yml; then
  pass "com.aegis.netns-of=aegis-proxy label set"
else
  fail "com.aegis.netns-of=aegis-proxy label MISSING — netns-watcher cascade won't fire"
fi

# ── 4. Live readiness (best-effort) ─────────────────────────────
bold "[4/5] live readiness (best-effort, skipped if containers absent)"
if docker ps --filter "name=openclaw" --format '{{.Names}}' 2>/dev/null | grep -q '^openclaw$'; then
  pass "openclaw container is running"

  # Webchat listener — proxy publishes 18789 on its container IP
  if curl -fsS --max-time 5 http://127.0.0.1:18789/healthz >/dev/null 2>&1; then
    pass "webchat /healthz reachable on 127.0.0.1:18789"
  else
    warn "webchat /healthz unreachable — bot may still be cold-starting"
  fi

  # Proxy listener (from inside the bot's netns)
  if docker exec openclaw curl -fsS --max-time 5 http://127.0.0.10:15041/healthz >/dev/null 2>&1; then
    pass "proxy reachable from bot netns at 127.0.0.10:15041"
  else
    warn "proxy unreachable from bot netns — platform aegis-proxy not healthy?"
  fi
else
  warn "openclaw container not running — skipping live checks"
fi

# ── 5. Bundle layout ────────────────────────────────────────────
bold "[5/5] bundle layout (operator-side sanity)"
if [ -d "${REPO_ROOT}/bundles/openclaw" ]; then
  pass "bundles/openclaw/ exists"
else
  fail "bundles/openclaw/ MISSING — bundle-applier will exit with no work"
fi

if [ -f "${REPO_ROOT}/bundles/openclaw/aegis-agent.yaml" ]; then
  pass "bundles/openclaw/aegis-agent.yaml present"
else
  warn "bundles/openclaw/aegis-agent.yaml MISSING — bundle apply may fail"
fi

echo
bold "OK — docker-mode smoke passed"
