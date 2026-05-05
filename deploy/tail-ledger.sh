#!/usr/bin/env bash
# openclaw/deploy/tail-ledger.sh
# =====================================================================
# Stream new ledger rows scoped to the openclaw_demo tenant.
#
# Two modes:
#   default  — live tail. Polls postgres every second for new rows
#              and prints them as they appear. Ctrl-C to stop.
#   --last N — print the N most recent rows then exit (no follow).
#
# Why postgres direct rather than CP /api/v1/audit/sem:
#   The CP's audit endpoint is filterable but its WebSocket / SSE
#   feed is correlation-scoped (per-scenario) — not "tail-everything".
#   A direct LISTEN/NOTIFY on postgres is simpler for an operator
#   poking at the demo. The demo CP uses NOTIFY on every insert.
#
# Usage:
#     ./deploy/tail-ledger.sh
#     ./deploy/tail-ledger.sh --last 50
#     ./deploy/tail-ledger.sh --since '2026-05-01 10:00:00'

source "$(dirname "$0")/../scripts/_lib.sh"
load_env
require_env EC2_HOST EC2_SSH_USER EC2_SSH_KEY

PLATFORM_PROJECT="${AEGIS_CORE_PROJECT:-aegis}"
PG_CONTAINER="${PLATFORM_PROJECT}-postgres-1"

LAST_N=""
SINCE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --last)  LAST_N="$2"; shift 2 ;;
        --since) SINCE="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,/^source/p' "$0" | head -22
            exit 0
            ;;
        *) bad "unknown flag: $1" ;;
    esac
done

# Columns we actually want to see in a tail. Wide enough to be useful,
# narrow enough to fit in a terminal.
COLS="sequence_num, decision, layer, reason_code, agent_id, target, created_at"

# Build the WHERE clause. tenant_id is the always-on filter.
where="tenant_id = 'openclaw_demo'"
[[ -n "$SINCE" ]] && where="${where} AND created_at >= '${SINCE}'"

# ── Mode: --last N ───────────────────────────────────────────────
if [[ -n "$LAST_N" ]]; then
    say "ledger: last ${LAST_N} rows for tenant=openclaw_demo"
    ec2_run "
        docker exec ${PG_CONTAINER} psql -U aegis -d aegis -P pager=off -c \"
            SELECT ${COLS}
            FROM audit_ledger
            WHERE ${where}
            ORDER BY sequence_num DESC
            LIMIT ${LAST_N}
        \"
    "
    exit 0
fi

# ── Mode: live tail (default) ────────────────────────────────────
say "ledger: live tail for tenant=openclaw_demo (Ctrl-C to stop)"
say "tip: in another terminal, open http://${EC2_HOST}:18789 and chat — "
say "     each LLM call / tool call / exec lands here as it happens."
echo

# Get the current max sequence_num so we only stream NEW rows.
last_seq=$(ec2_run "
    docker exec ${PG_CONTAINER} psql -U aegis -d aegis -tAc \
        \"SELECT COALESCE(MAX(sequence_num), 0) FROM audit_ledger WHERE ${where}\"
")
last_seq=${last_seq:-0}
say "starting from sequence_num > ${last_seq}"
echo

trap 'echo; ok "tail stopped"; exit 0' INT TERM

while true; do
    new_rows=$(ec2_run "
        docker exec ${PG_CONTAINER} psql -U aegis -d aegis -P pager=off -tAF $'\t' -c \"
            SELECT ${COLS}
            FROM audit_ledger
            WHERE ${where} AND sequence_num > ${last_seq}
            ORDER BY sequence_num ASC
            LIMIT 200
        \" 2>/dev/null
    ")
    if [[ -n "$new_rows" ]]; then
        # Print rows colourised by decision. ANSI codes: green=allow,
        # red=deny, yellow=redact/missing, default=other.
        while IFS=$'\t' read -r seq decision layer reason agent target ts; do
            [[ -z "$seq" ]] && continue
            case "$decision" in
                allow)            colour=$'\033[0;32m' ;;
                deny|kernel_deny) colour=$'\033[0;31m' ;;
                redact|missing)   colour=$'\033[0;33m' ;;
                *)                colour=$'\033[0m'    ;;
            esac
            reset=$'\033[0m'
            printf "${colour}#%s  %-8s  %-20s  %-32s  %s${reset}  %s  %s\n" \
                "$seq" "$decision" "$layer" "$reason" "$agent" "$target" "$ts"
            last_seq="$seq"
        done <<< "$new_rows"
    fi
    sleep 1
done
