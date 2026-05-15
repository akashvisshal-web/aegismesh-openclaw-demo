#!/usr/bin/env bash
# scripts/smoke-systemd.sh
# =====================================================================
# Systemd-mode smoke for the openclaw × aegis-mesh integration.
#
# Two phases:
#   setup    — prints the manual provisioning steps + checks
#              prerequisites are in place. Read-only.
#   verify   — assumes the units are installed + started; checks
#              they are active, healthy, and the registry-file
#              DiscoveryProvider sees the bot.
#
# Usage:
#   ./scripts/smoke-systemd.sh setup
#   ./scripts/smoke-systemd.sh verify
#
# Does NOT auto-install — systemd mode is operator-owned by design.
# Auto-installing would skip the security review of the unit files.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PHASE="${1:-help}"

bold() { printf "\033[1m%s\033[0m\n" "$*"; }
fail() { printf "\033[31m  FAIL\033[0m %s\n" "$*"; exit 1; }
pass() { printf "\033[32m  +\033[0m %s\n" "$*"; }
warn() { printf "\033[33m  ~\033[0m %s\n" "$*"; }
info() { printf "  %s\n" "$*"; }

cmd_setup() {
  bold "openclaw × aegis-mesh — systemd-mode setup checklist"
  echo

  bold "Required binaries"
  for bin in /usr/local/bin/aegis /usr/local/bin/aegis-proxy /usr/bin/node; do
    if [ -x "$bin" ]; then pass "$bin present"; else warn "$bin MISSING — install before proceeding"; fi
  done

  bold "Required paths"
  for d in /etc/aegis /opt/aegis-shim /opt/openclaw /var/lib/openclaw /var/run/aegis; do
    if [ -d "$d" ]; then pass "$d/ exists"; else warn "$d/ MISSING — see ops/systemd/README.md step 6/7/8"; fi
  done

  bold "Required files"
  for f in /etc/aegis/node.env /etc/openclaw/openclaw.env /opt/aegis-shim/undici-shim.js; do
    if [ -f "$f" ]; then pass "$f present"; else warn "$f MISSING — see ops/systemd/README.md"; fi
  done

  bold "Systemd unit files (source — not yet installed)"
  for u in aegis-proxy.service openclaw-bot.service; do
    if [ -f "${REPO_ROOT}/ops/systemd/$u" ]; then pass "ops/systemd/$u present"; else fail "ops/systemd/$u MISSING from repo"; fi
  done

  bold "Manual install steps"
  cat <<'STEPS'
  sudo cp ops/systemd/aegis-proxy.service  /etc/systemd/system/
  sudo cp ops/systemd/openclaw-bot.service /etc/systemd/system/
  sudo systemctl daemon-reload
  sudo systemctl enable --now spire-agent aegis-proxy openclaw-bot

  # Then run:
  ./scripts/smoke-systemd.sh verify
STEPS

  bold "Optional — pre-install syntax check"
  if command -v systemd-analyze >/dev/null 2>&1; then
    for u in "${REPO_ROOT}/ops/systemd/aegis-proxy.service" "${REPO_ROOT}/ops/systemd/openclaw-bot.service"; do
      if systemd-analyze verify "$u" 2>/tmp/sd-analyze.err; then
        pass "systemd-analyze verify $u — clean"
      else
        warn "systemd-analyze verify reported (see /tmp/sd-analyze.err):"
        cat /tmp/sd-analyze.err | sed 's/^/    /' >&2 || true
      fi
    done
  else
    warn "systemd-analyze not in PATH — skipping unit-file lint"
  fi
}

cmd_verify() {
  bold "openclaw × aegis-mesh — systemd-mode verify"
  echo

  if ! command -v systemctl >/dev/null 2>&1; then
    fail "systemctl not in PATH — are you on Linux with systemd?"
  fi

  bold "Units active"
  for u in spire-agent aegis-proxy openclaw-bot; do
    if systemctl is-active --quiet "$u"; then
      pass "$u: active"
    else
      fail "$u: NOT active — see 'systemctl status $u' / 'journalctl -u $u --no-pager -n 50'"
    fi
  done

  bold "Registry-file discovery"
  if [ -f /var/run/aegis/agents/openclaw.json ]; then
    pass "/var/run/aegis/agents/openclaw.json present — aegis run wrote registry entry"
  else
    fail "/var/run/aegis/agents/openclaw.json MISSING — openclaw-bot.service did not run aegis run successfully"
  fi

  bold "Listeners"
  if curl -fsS --max-time 5 http://127.0.0.10:15041/healthz >/dev/null 2>&1; then
    pass "aegis-proxy HTTPS_PROXY listener at 127.0.0.10:15041"
  else
    fail "aegis-proxy not reachable at 127.0.0.10:15041"
  fi
  if curl -fsS --max-time 5 http://127.0.0.1:18789/healthz >/dev/null 2>&1; then
    pass "openclaw webchat at 127.0.0.1:18789"
  else
    warn "openclaw webchat unreachable — bot may still be initializing"
  fi

  bold "MITM CA"
  if [ -f /etc/aegis/aegis-mitm.crt ]; then
    pass "/etc/aegis/aegis-mitm.crt present"
  else
    fail "/etc/aegis/aegis-mitm.crt MISSING — aegis-proxy did not write per-node CA"
  fi

  echo
  bold "OK — systemd-mode verify passed"
}

case "$PHASE" in
  setup)  cmd_setup ;;
  verify) cmd_verify ;;
  help|*) cat <<USAGE
Usage: $0 {setup|verify}

  setup   — print the manual systemd-mode provisioning steps + check
            prerequisites. Read-only, safe to run anywhere.
  verify  — check installed units are active + bot is enrolled. Run on
            the target node AFTER installing the unit files.
USAGE
    exit 1
    ;;
esac
