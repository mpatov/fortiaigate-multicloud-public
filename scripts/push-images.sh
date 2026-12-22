#!/usr/bin/env bash
# =============================================================================
# push-images.sh -- push the FortiAIGate image TARs to ECR, ACR or Artifact
# Registry.
# =============================================================================
# Usage: push-images.sh <aws|azure|gcp> <TAR_DIR> <BUILD_TAG> <REGISTRY_PREFIX> [AWS_REGION]
#
#   REGISTRY_PREFIX  what the chart gets as image registry, without /fortiaigate:
#                      aws    <acct>.dkr.ecr.<region>.amazonaws.com
#                      azure  <name>.azurecr.io
#                      gcp    <region>-docker.pkg.dev/<project>/<repo>
#
# Every image goes to <prefix>/fortiaigate/<component> under the build tag AND
# the tag it was built with (RepoTags in the TAR): 8.0.2 GA pins custom-triton,
# vllm-server and faig-models to their own tags in the chart. Images that are
# already there under both tags are skipped, so a re-run only uploads what is
# missing.
#
# The upload takes hours (about 40 GiB). The registry password is fetched
# again before every image, so a CLI sign-in that renews itself (aws login,
# aws sso login, az login, gcloud auth login) carries the whole run; a failed
# image is retried once with a fresh password.
#
# Needs skopeo and jq, plus the cloud's CLI (aws / az / gcloud) logged in.
set -euo pipefail

CLOUD="${1:?Usage: $0 <aws|azure|gcp> <TAR_DIR> <BUILD_TAG> <REGISTRY_PREFIX> [AWS_REGION]}"
TAR_DIR="${2:?TAR_DIR missing}"
TAG="${3:?BUILD_TAG missing}"
PREFIX="${4:?REGISTRY_PREFIX missing}"
AWS_REGION="${5:-${AWS_REGION:-}}"

# Images the chart deploys: keep in step with modules/release/main.tf.
COMPONENTS=(api custom-triton license_manager logd webui llm-gateway guardrail
            guardrail-scanner vllm-server faig-models)

for t in skopeo jq; do
  command -v "$t" >/dev/null || { echo "ERROR: $t is required" >&2; exit 1; }
done
[[ -d "$TAR_DIR" ]] || { echo "ERROR: $TAR_DIR is not a directory" >&2; exit 1; }
case "$CLOUD" in
  aws)   [[ -n "$AWS_REGION" ]] || { echo "ERROR: AWS_REGION missing" >&2; exit 1; } ;;
  azure|gcp) ;;
  *)     echo "ERROR: cloud must be aws, azure or gcp" >&2; exit 1 ;;
esac

signin_expired() {
  echo "ERROR: the $CLOUD CLI sign-in is missing or has expired." >&2
  case "$CLOUD" in
    aws)   echo "       Sign in again (aws login, or aws sso login --profile <name>) and re-run: finished images are skipped." >&2 ;;
    azure) echo "       Sign in again (az login) and re-run: finished images are skipped." >&2 ;;
    gcp)   echo "       Sign in again (gcloud auth login) and re-run: finished images are skipped." >&2 ;;
  esac
  exit 1
}

# -- Registry password (short-lived, never written to disk) -------------------
CREDS=""
refresh_creds() {
  local pw
  case "$CLOUD" in
    aws)   pw=$(aws ecr get-login-password --region "$AWS_REGION" 2>/dev/null) || signin_expired
           CREDS="AWS:${pw}" ;;
    azure) pw=$(az acr login --name "${PREFIX%%.*}" --expose-token --output tsv --query accessToken 2>/dev/null) || signin_expired
           CREDS="00000000-0000-0000-0000-000000000000:${pw}" ;;
    gcp)   pw=$(gcloud auth print-access-token 2>/dev/null) || signin_expired
           CREDS="oauth2accesstoken:${pw}" ;;
  esac
  [[ -n "$pw" ]] || signin_expired
}

component_of() {
  basename "$1" | sed -E 's/^FAIG_//; s/-V[0-9]+\.[0-9]+\.[0-9]+-build[0-9]+-FORTINET\.tar$//'
}

original_tag() {
  tar -xOf "$1" manifest.json 2>/dev/null \
    | jq -r '.[0].RepoTags[0] // empty' 2>/dev/null | sed -E 's/.*:([^:/]+)$/\1/'
}

exists() {
  skopeo inspect --creds "$CREDS" --raw "docker://$1" >/dev/null 2>&1
}

upload() {  # <tar> <repo:tag>
  skopeo copy --retry-times 3 --dest-creds "$CREDS" "docker-archive:$1" "docker://$2" >/dev/null
}

refresh_creds

# The TAR of a component in TAR_DIR, or nothing (bash 3.2: no assoc arrays).
shopt -s nullglob
TARS=("$TAR_DIR"/FAIG_*.tar)
tar_for() {
  local t
  for t in ${TARS[@]+"${TARS[@]}"}; do
    [[ "$(component_of "$t")" == "$1" ]] && { echo "$t"; return; }
  done
}

# -- Every image the chart needs: a TAR here, or already in the registry ------
missing=""
for c in "${COMPONENTS[@]}"; do
  [[ -n "$(tar_for "$c")" ]] || exists "${PREFIX}/fortiaigate/${c}:${TAG}" || missing+=" $c"
done
if [[ -n "$missing" ]]; then
  echo "ERROR: no FAIG_<component>-${TAG}-FORTINET.tar in $TAR_DIR, nor in the registry, for:${missing}" >&2
  echo "       Download them from FortiCloud (same folder as the other images) and re-run." >&2
  exit 1
fi

# -- ECR has no create-on-push: create every repository before the uploads ----
if [[ "$CLOUD" == aws ]]; then
  for c in "${COMPONENTS[@]}"; do
    [[ -n "$(tar_for "$c")" ]] || continue
    aws ecr describe-repositories --region "$AWS_REGION" --repository-names "fortiaigate/${c}" >/dev/null 2>&1 \
      || aws ecr create-repository --region "$AWS_REGION" --repository-name "fortiaigate/${c}" >/dev/null \
      || signin_expired
  done
fi

pushed=0 skipped=0 failed=0
for c in "${COMPONENTS[@]}"; do
  tar_path=$(tar_for "$c")
  [[ -n "$tar_path" ]] || continue

  repo="${PREFIX}/fortiaigate/${c}"
  tags=("$TAG")
  orig=$(original_tag "$tar_path")
  [[ -n "$orig" && "$orig" != "$TAG" ]] && tags+=("$orig")

  refresh_creds
  have_all=true
  for t in "${tags[@]}"; do exists "${repo}:${t}" || { have_all=false; break; }; done
  if $have_all; then
    echo "= ${repo}:{$(IFS=,; echo "${tags[*]}")} already present"
    skipped=$((skipped + 1)); continue
  fi

  # Upload once, then add the second tag server-side (no second upload).
  # Layers already in the registry are not sent again.
  echo "> ${repo}:${tags[0]}  ($(du -h "$tar_path" | cut -f1))  $(date +%H:%M)"
  if ! upload "$tar_path" "${repo}:${tags[0]}"; then
    echo "  retrying with a fresh registry password" >&2
    refresh_creds
    if ! upload "$tar_path" "${repo}:${tags[0]}"; then
      echo "! push failed: ${repo}:${tags[0]}" >&2; failed=$((failed + 1)); continue
    fi
  fi
  refresh_creds
  for t in "${tags[@]:1}"; do
    skopeo copy --retry-times 3 --src-creds "$CREDS" --dest-creds "$CREDS" \
      "docker://${repo}:${tags[0]}" "docker://${repo}:${t}" >/dev/null \
      || { echo "! tagging failed: ${repo}:${t}" >&2; failed=$((failed + 1)); }
  done
  pushed=$((pushed + 1))
done

echo "Images: ${pushed} pushed, ${skipped} already present, ${failed} failed"
[[ $failed -eq 0 ]] || { echo "Re-run the same command to retry: finished images are skipped." >&2; exit 1; }
