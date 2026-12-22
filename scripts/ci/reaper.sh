#!/usr/bin/env bash
# =============================================================================
# reaper.sh -- start the destroy of every deployment whose TTL has run out
# =============================================================================
# Usage: reaper.sh <cloud>
#
# Reads every fortiaigate/<cloud>/*/deployment.json (state.sh list) and, for
# each one past its expires_at, dispatches destroy.yml (needs GH_TOKEN with
# actions: write). A deployment without expires_at (TTL "indefinite") is never
# touched. A destroy is requested at most once every 90 minutes per deployment,
# so a destroy that is still running or queued is not requested again.
# DRY_RUN=true only reports. A table goes to $GITHUB_STEP_SUMMARY.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLOUD="${1:?Usage: $0 <cloud>}"
DRY_RUN="${DRY_RUN:-false}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/stdout}"
RETRY_AFTER=5400
now=$(date -u +%s)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

fmt() { [[ -n "${1:-}" ]] && date -u -d "@$1" '+%Y-%m-%d %H:%M' 2>/dev/null || echo "-"; }

names=$("$HERE/state.sh" list "$CLOUD")
{
  echo "### ${CLOUD}"
  echo
  if [[ -z "$names" ]]; then echo "No deployments."; echo; fi
} >> "$SUMMARY"
[[ -z "$names" ]] && exit 0

{
  echo "| Deployment | Version | Location | Size | Status | TTL | Expires (UTC) | Reaper |"
  echo "|---|---|---|---|---|---|---|---|"
} >> "$SUMMARY"

failed=0
for name in $names; do
  if ! "$HERE/state.sh" get "$CLOUD" "$name" deployment.json "$tmp/r.json"; then
    continue
  fi
  read -r location size version status ttl expires requested < <(jq -r \
    '[.location // "-", .size // "-", .faig_version // "-", .status // "-", (.ttl_hours // 0), (.expires_at // ""), (.reap_requested_at // 0)]
     | map(tostring) | map(if . == "" then "none" else . end) | join(" ")' "$tmp/r.json")
  [[ "$expires" == "none" ]] && expires=""
  ttl_txt="indefinite"; [[ "$ttl" != "0" ]] && ttl_txt="${ttl} h"

  if [[ -z "$expires" ]]; then
    action="kept (no TTL)"
  elif (( now < expires )); then
    left=$(( (expires - now) / 60 ))
    action="$(( left / 60 )) h $(( left % 60 )) min left"
  elif (( now - requested < RETRY_AFTER )); then
    action="destroy requested $(( (now - requested) / 60 )) min ago"
  elif [[ "$DRY_RUN" == "true" ]]; then
    action="expired: would destroy (dry run)"
  else
    echo "[$CLOUD] $name expired at $(fmt "$expires") UTC: dispatching destroy.yml"
    if gh workflow run destroy.yml --repo "$GITHUB_REPOSITORY" --ref "${GITHUB_REF_NAME:-main}" \
         -f cloud="$CLOUD" -f name="$name" -f confirm=DESTROY; then
      jq --argjson now "$now" '.reap_requested_at = $now | .status = "destroying"' "$tmp/r.json" > "$tmp/n.json"
      "$HERE/state.sh" put "$CLOUD" "$name" "$tmp/n.json" deployment.json
      action="**expired: destroy started**"
    else
      action="expired: dispatching destroy FAILED"
      failed=1
    fi
  fi
  echo "| \`$name\` | $version | $location | $size | $status | $ttl_txt | $(fmt "$expires") | $action |" >> "$SUMMARY"
done
echo >> "$SUMMARY"
exit "$failed"
