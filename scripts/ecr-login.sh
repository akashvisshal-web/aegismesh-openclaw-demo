#!/usr/bin/env bash
# ecr-login.sh — log Docker into the ECR registry defined in .env.
#
# Idempotent: safe to run repeatedly. Picks up credentials from the
# user's existing AWS CLI config (via `aws sts get-caller-identity`
# implicitly when AWS_PROFILE is set, or default profile otherwise).
#
# Usage:
#   ./scripts/ecr-login.sh                    # log in on this host
#   REMOTE=1 ./scripts/ecr-login.sh           # also log in on EC2
#
# Why two modes:
#   - The Mac side runs `aws ecr describe-images` after a build,
#     so it needs to be logged in for ECR API calls (handled by
#     AWS CLI auth, not docker login).
#   - The EC2 side runs `docker push`, so it needs `docker login`.
#   - During local development we may also `docker pull` from Mac
#     (e.g. to inspect an image), so Mac docker login is useful.
#
# Why not `aws ecr` plugin: works fine on Mac, but on EC2 we want
# the lowest-friction path that doesn't depend on Docker version
# specifics. `get-login-password | docker login --password-stdin`
# is the documented AWS pattern and works everywhere.

source "$(dirname "$0")/_lib.sh"
load_env
require_env AWS_REGION
derive_ecr_registry

login_local() {
    say "Mac: docker login → ${ECR_REGISTRY}"
    aws ecr get-login-password --region "$AWS_REGION" \
        | docker login \
            --username AWS \
            --password-stdin "$ECR_REGISTRY" \
            >/dev/null
    ok "Mac docker login OK"
}

login_remote() {
    require_env EC2_HOST EC2_SSH_USER EC2_SSH_KEY
    say "EC2 (${EC2_HOST}): docker login → ${ECR_REGISTRY}"
    ec2_run "
        set -e
        aws ecr get-login-password --region '$AWS_REGION' \
            | docker login \
                --username AWS \
                --password-stdin '$ECR_REGISTRY' \
                >/dev/null
        echo 'EC2 docker login OK'
    "
    ok "EC2 docker login OK"
}

login_local
if [[ "${REMOTE:-0}" == "1" ]]; then
    login_remote
fi
