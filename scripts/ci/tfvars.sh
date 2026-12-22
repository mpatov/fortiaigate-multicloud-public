#!/usr/bin/env bash
# =============================================================================
# tfvars.sh -- print terraform.tfvars.json for a workflow deployment
# =============================================================================
# Reads the workflow inputs from the environment:
#   CLOUD NAME LOCATION SIZE CHART_DIR IMAGE_REGISTRY
#   INGRESS_ALLOWED_CIDRS (comma-separated; empty = the stack's default, open)
#   aws:   LOCATION is the region
#   azure: LOCATION is the location; AZURE_SUBSCRIPTION_ID, IMAGE_REGISTRY_ID (optional)
#   gcp:   LOCATION is the zone (the region is derived from it); GCP_PROJECT_ID
#
# api_allowed_cidrs is left at the stack's default on purpose: the runners of
# the deploy, destroy and TTL reaper runs have changing addresses and all need
# the Kubernetes API.
set -euo pipefail

: "${CLOUD:?}" "${NAME:?}" "${LOCATION:?}" "${SIZE:?}" "${CHART_DIR:?}"

cidrs=$(jq -cn --arg s "${INGRESS_ALLOWED_CIDRS:-}" \
  '$s | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))')

base=$(jq -n \
  --arg name "$NAME" --arg size "$SIZE" --arg chart_dir "$CHART_DIR" \
  --arg image_registry "${IMAGE_REGISTRY:-}" --argjson cidrs "$cidrs" \
  '{name: $name, size: $size, chart_dir: $chart_dir, image_registry: $image_registry}
   + (if ($cidrs | length) > 0 then {ingress_allowed_cidrs: $cidrs} else {} end)')

case "$CLOUD" in
  aws)
    jq --arg region "$LOCATION" \
      '. + {region: $region, tags: {"deployed-by": "github-actions"}}' <<<"$base" ;;
  azure)
    : "${AZURE_SUBSCRIPTION_ID:?AZURE_SUBSCRIPTION_ID secret of the azure environment}"
    jq --arg location "$LOCATION" --arg sub "$AZURE_SUBSCRIPTION_ID" --arg acr "${IMAGE_REGISTRY_ID:-}" \
      '. + {location: $location, subscription_id: $sub, image_registry_id: $acr,
            tags: {"deployed-by": "github-actions"}}' <<<"$base" ;;
  gcp)
    : "${GCP_PROJECT_ID:?GCP_PROJECT_ID variable of the gcp environment}"
    jq --arg zone "$LOCATION" --arg region "${LOCATION%-*}" --arg project "$GCP_PROJECT_ID" \
      '. + {project_id: $project, region: $region, zone: $zone,
            labels: {"deployed-by": "github-actions"}}' <<<"$base" ;;
  *)
    echo "ERROR: unknown cloud '$CLOUD'" >&2; exit 2 ;;
esac
