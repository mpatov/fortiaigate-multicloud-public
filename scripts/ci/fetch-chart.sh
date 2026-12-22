#!/usr/bin/env bash
# =============================================================================
# fetch-chart.sh -- download the FortiAIGate Helm chart for a workflow run
# =============================================================================
# Usage: fetch-chart.sh <source> <dest_dir>
#
# <source> (the CHART_SOURCE variable or secret) is one of:
#   s3://bucket/path/          a folder with the extracted chart (Chart.yaml inside)
#   s3://bucket/path/chart.tgz a packaged chart (.tgz / .tar.gz)
#   gs://bucket/path[/chart.tgz]                                     same, Cloud Storage
#   https://<account>.blob.core.windows.net/<container>/path[/chart.tgz]  same, Azure Blob
#   https://... with a query string (pre-signed S3 URL, Azure SAS)   a packaged chart
#   https://.../chart.tgz      a packaged chart on any web server
#
# The cloud CLIs use the credentials the workflow logged in with, so the chart
# normally sits in the same cloud as the deployment. A pre-signed URL works
# from any cloud.
set -euo pipefail

SRC="${1:?Usage: $0 <source> <dest_dir>}"; DEST="${2:?Usage: $0 <source> <dest_dir>}"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/dir"

is_tgz() { [[ "$1" == *.tgz || "$1" == *.tar.gz ]]; }

case "$SRC" in
  s3://*)
    if is_tgz "$SRC"; then aws s3 cp --only-show-errors "$SRC" "$tmp/chart.tgz"
    else aws s3 sync --only-show-errors "${SRC%/}/" "$tmp/dir/"; fi ;;
  gs://*)
    if is_tgz "$SRC"; then gcloud storage cp --quiet "$SRC" "$tmp/chart.tgz"
    else gcloud storage rsync --recursive --quiet "${SRC%/}" "$tmp/dir"; fi ;;
  *\?*)
    curl -fsSL "$SRC" -o "$tmp/chart.tgz" ;;
  https://*.blob.core.windows.net/*)
    rest="${SRC#https://}"; account="${rest%%.*}"; path="${rest#*/}"
    container="${path%%/*}"; blob=""; [[ "$path" == */* ]] && blob="${path#*/}"
    if is_tgz "$blob"; then
      az storage blob download --auth-mode login --only-show-errors --account-name "$account" \
        --container-name "$container" --name "$blob" --file "$tmp/chart.tgz" >/dev/null
    else
      pattern="*"; [[ -n "${blob%/}" ]] && pattern="${blob%/}/*"
      az storage blob download-batch --auth-mode login --only-show-errors --account-name "$account" \
        --source "$container" --destination "$tmp/dir" --pattern "$pattern" >/dev/null
    fi ;;
  http://*|https://*)
    curl -fsSL "$SRC" -o "$tmp/chart.tgz" ;;
  *)
    echo "ERROR: CHART_SOURCE '$SRC' is not an s3://, gs:// or https:// location" >&2; exit 1 ;;
esac

[[ -f "$tmp/chart.tgz" ]] && tar -xzf "$tmp/chart.tgz" -C "$tmp/dir"

# The chart is the shallowest Chart.yaml (subcharts sit deeper, under charts/).
chart_yaml=$(find "$tmp/dir" -name Chart.yaml -not -path '*/charts/*' \
  | awk '{ print gsub("/", "/"), $0 }' | sort -n | head -1 | cut -d' ' -f2-)
[[ -n "$chart_yaml" ]] || { echo "ERROR: no Chart.yaml found in $SRC" >&2; exit 1; }

rm -rf "$DEST"; mkdir -p "$DEST"
cp -a "$(dirname "$chart_yaml")/." "$DEST/"
echo "Chart from $SRC: $(grep -E '^(version|appVersion):' "$DEST/Chart.yaml" | tr '\n' ' ')"
