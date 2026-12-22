#!/usr/bin/env bash
# =============================================================================
# record.sh -- the deployment.json record a workflow deployment keeps
# =============================================================================
# The TTL reaper reads these records; nothing about the TTL lives in the
# Terraform configuration, so re-running a deploy never changes cloud tags.
#
# Usage:
#   record.sh start  <cloud> <name> <ttl_hours>  before apply (0 = indefinite); also stores
#                                                <cloud>/terraform.tfvars.json for destroy
#   record.sh ready  <cloud> <name> <gui_url>    after a successful apply: the TTL starts now
#   record.sh failed <cloud> <name>              apply failed and the resources were kept
#   record.sh delete <cloud> <name>              after destroy
#
# Fields: cloud name location size faig_version build_tag status ttl_hours deployed_at
# ready_at expires_at (epoch seconds, null = indefinite) url run_url
# deployed_by reap_requested_at.
#
# Before apply, expires_at allows 2 hours on top of the TTL, the deploy's
# timeout, so the reaper never queues a destroy behind a deploy that is still
# running. Once the GUI is up, the TTL counts from then.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
CMD="${1:?usage}"; CLOUD="${2:?usage}"; NAME="${3:?usage}"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
now=$(date -u +%s)

state() { "$HERE/state.sh" "$@"; }
load() { state get "$CLOUD" "$NAME" deployment.json "$tmp/r.json" || echo '{}' > "$tmp/r.json"; }
save() { state put "$CLOUD" "$NAME" "$tmp/r.json" deployment.json; }

case "$CMD" in
  start)
    TTL="${4:?ttl_hours}"
    jq -n --arg cloud "$CLOUD" --arg name "$NAME" --arg location "${LOCATION:-}" --arg size "${SIZE:-}" \
      --arg version "${FAIG_VERSION:-}" --arg build_tag "${BUILD_TAG:-}" --argjson ttl "$TTL" --argjson now "$now" \
      --arg run_url "${GITHUB_SERVER_URL:-}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}" \
      --arg actor "${GITHUB_ACTOR:-}" \
      '{cloud: $cloud, name: $name, location: $location, size: $size, faig_version: $version, build_tag: $build_tag,
        status: "deploying", ttl_hours: $ttl, deployed_at: $now, ready_at: null,
        expires_at: (if $ttl > 0 then $now + ($ttl + 2) * 3600 else null end),
        url: null, run_url: $run_url, deployed_by: $actor}' > "$tmp/r.json"
    save
    state put "$CLOUD" "$NAME" "$ROOT/$CLOUD/terraform.tfvars.json" terraform.tfvars.json
    ;;
  ready)
    load
    jq --argjson now "$now" --arg url "${4:-}" \
      '.status = "ready" | .ready_at = $now | .url = (if $url == "" then null else $url end)
       | .expires_at = (if (.ttl_hours // 0) > 0 then $now + .ttl_hours * 3600 else null end)' \
      "$tmp/r.json" > "$tmp/n.json" && mv "$tmp/n.json" "$tmp/r.json"
    save
    ;;
  failed)
    load
    jq '.status = "failed"' "$tmp/r.json" > "$tmp/n.json" && mv "$tmp/n.json" "$tmp/r.json"
    save
    ;;
  delete)
    state rm "$CLOUD" "$NAME" deployment.json
    state rm "$CLOUD" "$NAME" terraform.tfvars.json
    ;;
  *)
    echo "Usage: $0 <start|ready|failed|delete> <cloud> <name> [...]" >&2; exit 2 ;;
esac
