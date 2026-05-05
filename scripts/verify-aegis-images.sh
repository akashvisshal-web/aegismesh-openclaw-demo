#!/usr/bin/env bash
# verify-aegis-images.sh — assert the 8 Aegis component images
# exist in ECR at the tag this folder is pinned to.
#
# This folder is a pure consumer. Building Aegis images is the
# aegis-mesh repo's responsibility (see its `ops/aws/full-stack-up.sh
# build-and-push-ecr` subcommand). All we do here is verify that
# the images we plan to compose against actually exist, and capture
# their digests for reproducibility.
#
# Run this:
#   - before any deploy, to fail fast if a required image is missing
#   - after the aegis-mesh team publishes a new tag, to refresh the
#     digest manifest
#
# Usage:
#   ./scripts/verify-aegis-images.sh
#
# Exit codes:
#   0  all 8 required images present at $AEGIS_TAG
#   1  one or more missing — message includes the exact repo + tag
#      to publish from the aegis-mesh repo

source "$(dirname "$0")/_lib.sh"
load_env
require_env AWS_REGION AWS_ACCOUNT AEGIS_TAG
derive_ecr_registry

# The 8 component images we consume. Order is the order they appear
# in the compose stack. Mock-upstream + demo-logstream are bundled
# images the aegis-mesh repo also publishes — we treat them as
# optional here because a deploy can swap mock-upstream for a real
# LLM endpoint without rebuilding anything.
REQUIRED_REPOS=(
    aegismesh/control-plane
    aegismesh/runner
    aegismesh/aegis-enforcer
    aegismesh/aegis-sensor
    aegismesh/spire-server
    aegismesh/spire-agent
    aegismesh/opa
    aegismesh/semantic-firewall
)
OPTIONAL_REPOS=(
    aegismesh/mock-upstream
    aegismesh/demo-logstream
)

say "verifying ECR has every required Aegis image at :${AEGIS_TAG}"
say "  registry: ${ECR_REGISTRY}"

# Parallel indexed arrays — bash 3.2 (macOS default) has no associative arrays.
# digest_repos[i] is the repo, digest_values[i] is its digest.
digest_repos=()
digest_values=()
missing=()

check_repo() {
    local repo="$1"
    local digest
    digest=$(aws ecr describe-images \
        --region "$AWS_REGION" \
        --repository-name "$repo" \
        --image-ids "imageTag=${AEGIS_TAG}" \
        --query 'imageDetails[0].imageDigest' \
        --output text 2>/dev/null || echo "MISSING")
    if [[ "$digest" == "MISSING" || "$digest" == "None" || -z "$digest" ]]; then
        echo "MISSING"
    else
        echo "$digest"
    fi
}

for repo in "${REQUIRED_REPOS[@]}"; do
    digest=$(check_repo "$repo")
    if [[ "$digest" == "MISSING" ]]; then
        warn "  ${repo}:${AEGIS_TAG} — NOT FOUND"
        missing+=("$repo")
    else
        ok "  ${repo}:${AEGIS_TAG} → ${digest:0:23}…"
        digest_repos+=("$repo")
        digest_values+=("$digest")
    fi
done

for repo in "${OPTIONAL_REPOS[@]}"; do
    digest=$(check_repo "$repo")
    if [[ "$digest" == "MISSING" ]]; then
        warn "  ${repo}:${AEGIS_TAG} — not found (optional)"
    else
        ok "  ${repo}:${AEGIS_TAG} → ${digest:0:23}… (optional)"
        digest_repos+=("$repo")
        digest_values+=("$digest")
    fi
done

if (( ${#missing[@]} > 0 )); then
    bad "$(cat <<EOF
${#missing[@]} required image(s) missing from ECR at :${AEGIS_TAG}:
$(printf '  - %s\n' "${missing[@]}")

These are built and pushed from the aegis-mesh repo, not from here.
To publish them, in your aegis-mesh checkout run:

    AEGIS_TAG=${AEGIS_TAG} AWS_REGION=${AWS_REGION} \\
        ./ops/aws/full-stack-up.sh build-and-push-ecr

Then re-run this script.
EOF
)"
fi

# Write a digest manifest for downstream phases. Compose can pin
# to digests instead of tags for fully reproducible deploys.
lockfile="${PROJECT_ROOT}/IMAGES.lock.json"
say "writing ${lockfile}"
{
    echo "{"
    echo "  \"registry\": \"${ECR_REGISTRY}\","
    echo "  \"tag\": \"${AEGIS_TAG}\","
    echo "  \"verified_at\": \"$(date -u +%Y-%m-%dT%H:%M:%SZ)\","
    echo "  \"images\": {"
    first=1
    i=0
    while (( i < ${#digest_repos[@]} )); do
        if (( first == 0 )); then echo ","; fi
        printf '    "%s": "%s"' "${digest_repos[$i]}" "${digest_values[$i]}"
        first=0
        i=$((i + 1))
    done
    echo
    echo "  }"
    echo "}"
} > "$lockfile"

ok "all 8 required images present at :${AEGIS_TAG}; lockfile written"
