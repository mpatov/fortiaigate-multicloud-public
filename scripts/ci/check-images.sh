#!/usr/bin/env bash
# =============================================================================
# check-images.sh -- stop before the plan if the ECR registry lacks an image
# =============================================================================
# Usage: check-images.sh <REGISTRY> <BUILD_TAG>   (other registries: skipped)
set -euo pipefail

REGISTRY="$1"; TAG="$2"
[[ "$REGISTRY" =~ ^([0-9]{12})\.dkr\.ecr\.([a-z0-9-]+)\.amazonaws\.com$ ]] || exit 0
account="${BASH_REMATCH[1]}"; region="${BASH_REMATCH[2]}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
components=$(sed -n '/components = \[/,/\]/p' "$ROOT/modules/release/main.tf" | grep -o '"[^"]*"' | tr -d '"')

missing=""
for c in $components; do
  aws ecr describe-images --registry-id "$account" --region "$region" --repository-name "fortiaigate/$c" \
    --image-ids "imageTag=$TAG" >/dev/null 2>&1 || missing+=" $c"
done
if [[ -n "$missing" ]]; then
  echo "::error title=Images missing::$REGISTRY has no $TAG image for:$missing. Push them first: scripts/push-images.sh (README step 2)."
  exit 1
fi
echo "All $(wc -w <<<"$components" | tr -d ' ') images of $TAG are in $REGISTRY"
