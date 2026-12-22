#!/usr/bin/env bash
# =============================================================================
# chart-check.sh -- check the FortiAIGate chart against the build, patch it
# =============================================================================
# Usage: chart-check.sh <CHART_DIR>
#
# 1. The chart must belong to the build of modules/release: its appVersion
#    must match that version, and the GA chart has the policyGuard vLLM
#    template, templates/_vllm.tpl (an interim build reports the same
#    appVersion without it).
# 2. Triton progressDeadlineSeconds: the chart keeps a startupProbe that
#    allows 30 minutes for the FP16 TensorRT engine build, but with the 600 s
#    default the Deployment reports ProgressDeadlineExceeded while the pod is
#    still building. Checks first and is safe to repeat.
set -euo pipefail

CHART_DIR="${1:?Usage: $0 <CHART_DIR>}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
chart_yaml="$CHART_DIR/Chart.yaml"
triton="$CHART_DIR/templates/triton-server.yaml"

[[ -f "$chart_yaml" ]] || { echo "ERROR: $chart_yaml not found" >&2; exit 1; }
read -r version build_tag < <("$HERE/ci/release.sh")

app_version=$({ grep -E '^appVersion:' "$chart_yaml" || true; } | head -1 | awk '{print $2}' | tr -d "\"' ")
base="${app_version%%-*}"
has_vllm=false; [[ -f "$CHART_DIR/templates/_vllm.tpl" ]] && has_vllm=true

if [[ "$base" != "$version" || "$has_vllm" != true ]]; then
  echo "ERROR: $CHART_DIR is not the FortiAIGate $version GA chart (appVersion '${app_version}', templates/_vllm.tpl $($has_vllm && echo present || echo missing))." >&2
  echo "       Download FAIG_helm_chart-${build_tag}-FORTINET.tar.gz from FortiCloud and extract it." >&2
  exit 1
fi
echo "Chart: FortiAIGate ${app_version} GA"

if [[ ! -f "$triton" ]]; then
  echo "WARN: $triton not found -- Triton fix not checked" >&2
elif grep -q "progressDeadlineSeconds" "$triton"; then
  echo "Chart fix: Triton progressDeadlineSeconds already present"
else
  tmp=$(mktemp)
  awk '/^[[:space:]]+replicas:/ && !done {
    print "  progressDeadlineSeconds: 1800  # FP16 TensorRT engine build takes up to 30 min"
    done=1
  }
  { print }' "$triton" > "$tmp"
  if grep -q "progressDeadlineSeconds" "$tmp"; then
    mv "$tmp" "$triton"
    echo "Chart fix: Triton progressDeadlineSeconds -> 1800"
  else
    rm -f "$tmp"
    echo "WARN: no 'replicas:' anchor in $triton -- progressDeadlineSeconds not set" >&2
  fi
fi
