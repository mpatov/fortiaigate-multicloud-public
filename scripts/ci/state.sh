#!/usr/bin/env bash
# =============================================================================
# state.sh -- remote Terraform state and deployment records (GitHub Actions)
# =============================================================================
# Every deployment made by the workflows keeps its files in the cloud it runs
# in, under one prefix:
#
#   fortiaigate/<cloud>/<name>/terraform.tfstate   Terraform state (GCS: default.tfstate)
#   fortiaigate/<cloud>/<name>/terraform.tfvars.json  the variables it was deployed with
#   fortiaigate/<cloud>/<name>/deployment.json     status, TTL, expiry, GUI URL
#
# Store, by cloud (variables of the GitHub environment of the same name):
#   aws    S3 bucket       TF_STATE_BUCKET [TF_STATE_REGION, looked up if empty]
#   azure  blob container  TF_STATE_STORAGE_ACCOUNT TF_STATE_RESOURCE_GROUP [TF_STATE_CONTAINER=tfstate]
#   gcp    GCS bucket      TF_STATE_BUCKET
#
# Usage:
#   state.sh backend <cloud> <name> <stack_dir>      write <stack_dir>/backend_override.tf
#   state.sh put     <cloud> <name> <file> [object]  upload (object defaults to the file's name)
#   state.sh get     <cloud> <name> <object> <file>  download; exit 3 if it does not exist
#   state.sh rm      <cloud> <name> <object>         delete (no error if absent)
#   state.sh list    <cloud>                         names that have a deployment.json
set -euo pipefail

usage() { sed -n '/^# Usage:/,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
CMD="${1:-}"; CLOUD="${2:-}"
[[ -n "$CMD" && -n "$CLOUD" ]] || usage
shift 2
PREFIX="fortiaigate/$CLOUD"

need() {
  local v
  for v in "$@"; do
    [[ -n "${!v:-}" ]] || { echo "ERROR: $v is not set (a variable of the GitHub environment '$CLOUD')" >&2; exit 1; }
  done
}

case "$CLOUD" in
  aws)   need TF_STATE_BUCKET ;;
  azure) need TF_STATE_STORAGE_ACCOUNT TF_STATE_RESOURCE_GROUP; TF_STATE_CONTAINER="${TF_STATE_CONTAINER:-tfstate}" ;;
  gcp)   need TF_STATE_BUCKET ;;
  *)     echo "ERROR: unknown cloud '$CLOUD' (aws, azure or gcp)" >&2; exit 2 ;;
esac

s3_region() {
  if [[ -z "${TF_STATE_REGION:-}" ]]; then
    TF_STATE_REGION=$(aws s3api get-bucket-location --bucket "$TF_STATE_BUCKET" --query LocationConstraint --output text)
    case "$TF_STATE_REGION" in None|null|"") TF_STATE_REGION=us-east-1 ;; EU) TF_STATE_REGION=eu-west-1 ;; esac
  fi
  echo "$TF_STATE_REGION"
}

az_blob() {  # az_blob <subcommand> [args] -- Entra ID auth: needs Storage Blob Data Contributor
  az storage blob "$@" --account-name "$TF_STATE_STORAGE_ACCOUNT" --container-name "$TF_STATE_CONTAINER" \
    --auth-mode login --only-show-errors
}

exists() {  # exists <key>
  case "$CLOUD" in
    aws)   aws s3api head-object --region "$(s3_region)" --bucket "$TF_STATE_BUCKET" --key "$1" >/dev/null 2>&1 ;;
    azure) [[ "$(az_blob exists --name "$1" --query exists -o tsv)" == "true" ]] ;;
    gcp)   gcloud storage objects describe "gs://$TF_STATE_BUCKET/$1" >/dev/null 2>&1 ;;
  esac
}

case "$CMD" in
  backend)
    NAME="${1:?name}"; DIR="${2:?stack dir}"
    case "$CLOUD" in
      aws) cat > "$DIR/backend_override.tf" <<EOF
terraform {
  backend "s3" {
    bucket       = "$TF_STATE_BUCKET"
    key          = "$PREFIX/$NAME/terraform.tfstate"
    region       = "$(s3_region)"
    encrypt      = true
    use_lockfile = true
  }
}
EOF
      ;;
      azure) cat > "$DIR/backend_override.tf" <<EOF
terraform {
  backend "azurerm" {
    resource_group_name  = "$TF_STATE_RESOURCE_GROUP"
    storage_account_name = "$TF_STATE_STORAGE_ACCOUNT"
    container_name       = "$TF_STATE_CONTAINER"
    key                  = "$PREFIX/$NAME/terraform.tfstate"
    use_azuread_auth     = true
  }
}
EOF
      ;;
      gcp) cat > "$DIR/backend_override.tf" <<EOF
terraform {
  backend "gcs" {
    bucket = "$TF_STATE_BUCKET"
    prefix = "$PREFIX/$NAME"
  }
}
EOF
      ;;
    esac
    ;;

  put)
    NAME="${1:?name}"; FILE="${2:?file}"; OBJ="${3:-$(basename "$FILE")}"; KEY="$PREFIX/$NAME/$OBJ"
    case "$CLOUD" in
      aws)   aws s3 cp --only-show-errors --region "$(s3_region)" "$FILE" "s3://$TF_STATE_BUCKET/$KEY" ;;
      azure) az_blob upload --overwrite --name "$KEY" --file "$FILE" >/dev/null ;;
      gcp)   gcloud storage cp --quiet "$FILE" "gs://$TF_STATE_BUCKET/$KEY" ;;
    esac
    ;;

  get)
    NAME="${1:?name}"; OBJ="${2:?object}"; FILE="${3:?file}"; KEY="$PREFIX/$NAME/$OBJ"
    exists "$KEY" || exit 3
    case "$CLOUD" in
      aws)   aws s3 cp --only-show-errors --region "$(s3_region)" "s3://$TF_STATE_BUCKET/$KEY" "$FILE" ;;
      azure) az_blob download --name "$KEY" --file "$FILE" --overwrite >/dev/null ;;
      gcp)   gcloud storage cp --quiet "gs://$TF_STATE_BUCKET/$KEY" "$FILE" ;;
    esac
    ;;

  rm)
    NAME="${1:?name}"; OBJ="${2:?object}"; KEY="$PREFIX/$NAME/$OBJ"
    exists "$KEY" || exit 0
    case "$CLOUD" in
      aws)   aws s3 rm --only-show-errors --region "$(s3_region)" "s3://$TF_STATE_BUCKET/$KEY" ;;
      azure) az_blob delete --name "$KEY" ;;
      gcp)   gcloud storage rm --quiet "gs://$TF_STATE_BUCKET/$KEY" ;;
    esac
    ;;

  list)
    case "$CLOUD" in
      aws)   aws s3api list-objects-v2 --region "$(s3_region)" --bucket "$TF_STATE_BUCKET" --prefix "$PREFIX/" \
               --query 'Contents[].Key' --output text | tr '\t' '\n' ;;
      azure) az_blob list --prefix "$PREFIX/" --query '[].name' -o tsv ;;
      gcp)   gcloud storage ls "gs://$TF_STATE_BUCKET/$PREFIX/**" 2>/dev/null | sed "s#^gs://$TF_STATE_BUCKET/##" || true ;;
    esac | sed -nE "s#^$PREFIX/([^/]+)/deployment\.json\$#\1#p" | sort -u
    ;;

  *) usage ;;
esac
