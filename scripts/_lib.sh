#!/usr/bin/env bash
# Shared helpers for openclaw scripts.
#
# Sourced by every other script in this folder. Provides:
#   - load_env       : sources .env relative to the project root
#   - require_env    : fail fast if a named env var is unset
#   - ec2_ssh        : SSH wrapper that uses $EC2_SSH_KEY + $EC2_HOST
#   - ec2_run        : run a command on EC2 with stdout streamed back
#   - say / ok / warn / bad : terminal output helpers (same vocabulary
#                              as the upstream aegis-mesh scripts so
#                              output reads consistently for anyone
#                              who has worked across both)
#
# This file lives at the openclaw project root via `scripts/_lib.sh`.
# All other scripts source it as `source "$(dirname "$0")/_lib.sh"`
# so they remain runnable from any cwd.

set -euo pipefail

# ─── Output helpers ────────────────────────────────────────────────

say()  { printf '\033[0;34m▶\033[0m %s\n' "$*" >&2; }
ok()   { printf '\033[0;32m✓\033[0m %s\n' "$*" >&2; }
warn() { printf '\033[0;33m!\033[0m %s\n' "$*" >&2; }
bad()  { printf '\033[0;31m✗\033[0m %s\n' "$*" >&2; exit 1; }

# ─── Project root + .env loader ────────────────────────────────────

# Resolve the project root by walking up from this file. _lib.sh
# sits at <root>/scripts/_lib.sh; project root is the parent of
# scripts/.
_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${_lib_dir}/.." && pwd)"
unset _lib_dir

# Load .env from the project root if present. Variables defined
# inline (export FOO=bar in the caller's shell) take precedence —
# we only set values that aren't already set, so the caller can
# override individual fields without editing .env.
load_env() {
    local env_file="${PROJECT_ROOT}/.env"
    if [[ -f "$env_file" ]]; then
        # shellcheck disable=SC1090
        set -a; source "$env_file"; set +a
    fi
}

# Fail fast when a required env var is missing. Pass the name(s) to
# require; the function prints which one is missing and exits 1 so
# we never silently inherit an empty value into a docker tag or
# AWS region.
require_env() {
    local missing=()
    for name in "$@"; do
        if [[ -z "${!name:-}" ]]; then
            missing+=("$name")
        fi
    done
    if [[ ${#missing[@]} -gt 0 ]]; then
        bad "missing required env: ${missing[*]} — set them in .env or your shell"
    fi
}

# ─── EC2 SSH helpers ───────────────────────────────────────────────
#
# All Linux work runs on EC2 (eBPF + LSM require a real kernel).
# `ec2_run` streams remote stdout/stderr back to the caller with
# timestamps disabled so the output stays interleaved cleanly. We
# always pass `-T` (no PTY) for scripted use.

ec2_ssh() {
    require_env EC2_HOST EC2_SSH_USER EC2_SSH_KEY
    local key
    key="${EC2_SSH_KEY/#\~/$HOME}"  # expand leading ~
    ssh -i "$key" \
        -o StrictHostKeyChecking=no \
        -o UserKnownHostsFile=/dev/null \
        -o LogLevel=ERROR \
        -o ConnectTimeout=10 \
        -o ServerAliveInterval=30 \
        -o ServerAliveCountMax=20 \
        -T \
        "${EC2_SSH_USER}@${EC2_HOST}" "$@"
}

# is_local_build_mode: true when no EC2_HOST is set (the operator is
# running this directly on a docker-capable host — e.g. an existing
# openclaw-node, or a Linux/buildx-equipped Mac). Auto-detected so the
# operator doesn't have to remember an explicit env flag; can also be
# forced with LOCAL_BUILD=1.
is_local_build_mode() {
    [[ "${LOCAL_BUILD:-}" == "1" ]] && return 0
    [[ -z "${EC2_HOST:-}" ]]
}

# ec2_run: dispatches to either ec2_ssh (when EC2_HOST set) or local
# bash (when in local-build mode). The single-string-arg contract is
# preserved so heredocs / pipes work either way. Migrating from "EC2
# always" to "EC2-or-local" without rewriting every caller.
ec2_run() {
    if is_local_build_mode; then
        # Local mode — execute in the operator's shell. Inherit env
        # so AWS / ECR_REGISTRY / AEGIS_TAG flow through.
        bash -c "$1"
    else
        ec2_ssh "$@"
    fi
}

# ─── ECR registry derivation ───────────────────────────────────────

# If the caller hasn't set ECR_REGISTRY explicitly, derive it from
# AWS_ACCOUNT + AWS_REGION. Both must be set; require_env enforces.
derive_ecr_registry() {
    if [[ -z "${ECR_REGISTRY:-}" ]]; then
        require_env AWS_ACCOUNT AWS_REGION
        ECR_REGISTRY="${AWS_ACCOUNT}.dkr.ecr.${AWS_REGION}.amazonaws.com"
        export ECR_REGISTRY
    fi
}
