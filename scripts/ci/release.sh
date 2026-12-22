#!/usr/bin/env bash
# =============================================================================
# release.sh -- print "<version> <build_tag>" of the FortiAIGate build
# =============================================================================
# Read from modules/release, the one place the build is set, so the workflows
# never need their own copy.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
f="$ROOT/modules/release/main.tf"
version=$(sed -n -E 's/^[[:space:]]*version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$f" | head -1)
build_tag=$(sed -n -E 's/^[[:space:]]*build_tag[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$f" | head -1)
[[ -n "$version" && -n "$build_tag" ]] || { echo "ERROR: no version/build_tag in $f" >&2; exit 1; }
echo "$version $build_tag"
