#!/usr/bin/env bash
# =============================================================================
# trust-github.sh -- let this repository's GitHub Actions sign in to a cloud
# (OIDC, no stored keys), and print or set the GitHub environment's values.
# =============================================================================
# Usage: scripts/trust-github.sh <aws|azure|gcp> [options]
#
#   --check            Only compare; change nothing (exit 1 if a change is needed)
#   --yes              Don't ask before changing
#   --set-github       Also create the GitHub environment (deployments from main
#                      only) and write its secrets and variables
#   --repo OWNER/NAME  Default: the repository of this checkout
#
#   aws    --region R            ECR region, for IMAGE_REGISTRY (default eu-west-2)
#          --state-bucket B      the step 3 bucket: TF_STATE_BUCKET, CHART_SOURCE
#          --role-name N         default FortiAIGate-GitHub
#   azure  --storage-account SA  the step 3 storage account
#          --resource-group RG   its resource group (default rg-fortiaigate-shared)
#          --acr NAME            the step 2 registry
#          --app-name N          default fortiaigate-github
#   gcp    --project P           required
#          --state-bucket B      the step 3 bucket
#          --registry-location L --registry-repo R   default europe-west4, fortiaigate-images
#
# Safe to run again: it creates what is missing, corrects what is wrong (the
# trust always ends up naming exactly this repository and environment), then
# reads the result back and checks it against the subject GitHub sends.
# Bash 3.2 compatible (macOS).
set -euo pipefail

usage() { sed -n '6,23p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
die()   { echo "ERROR: $*" >&2; exit 1; }
say()   { echo "$*"; }

[[ "${1:-}" =~ ^(-h|--help)$ ]] && usage 0
CLOUD="${1:-}"; [[ "$CLOUD" =~ ^(aws|azure|gcp)$ ]] || usage 1
shift
ENV_NAME="$CLOUD"
CHECK=false YES=false SET_GITHUB=false REPO=""
AWS_REGION_ARG="eu-west-2" STATE_BUCKET="" ROLE_NAME="FortiAIGate-GitHub"
SA_NAME="" STATE_RG="rg-fortiaigate-shared" ACR="" APP_NAME="fortiaigate-github"
PROJECT="" REG_LOC="europe-west4" REG_REPO="fortiaigate-images"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK=true ;;
    --yes) YES=true ;;
    --set-github) SET_GITHUB=true ;;
    --repo) REPO="${2:?}"; shift ;;
    --region) AWS_REGION_ARG="${2:?}"; shift ;;
    --state-bucket) STATE_BUCKET="${2:?}"; shift ;;
    --role-name) ROLE_NAME="${2:?}"; shift ;;
    --storage-account) SA_NAME="${2:?}"; shift ;;
    --resource-group) STATE_RG="${2:?}"; shift ;;
    --acr) ACR="${2:?}"; shift ;;
    --app-name) APP_NAME="${2:?}"; shift ;;
    --project) PROJECT="${2:?}"; shift ;;
    --registry-location) REG_LOC="${2:?}"; shift ;;
    --registry-repo) REG_REPO="${2:?}"; shift ;;
    -h|--help) usage 0 ;;
    *) die "unknown option $1 (see --help)" ;;
  esac
  shift
done

HERE="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_TAG=$(sed -nE 's/^ *build_tag *= *"([^"]+)".*/\1/p' "$HERE/modules/release/main.tf" | head -1)
ISSUER="https://token.actions.githubusercontent.com"

command -v jq >/dev/null || die "jq is required"
command -v gh >/dev/null || die "the GitHub CLI (gh) is required: brew install gh"

# -- The repository: names and numeric IDs, straight from GitHub --------------
gh auth status >/dev/null 2>&1 || die "gh is not signed in: run  gh auth login"
if [[ -z "$REPO" ]]; then
  REPO=$(cd "$HERE" && gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null) \
    || die "can't tell the repository of $HERE: pass --repo OWNER/NAME"
fi
read -r OWNER NAME OWNER_ID REPO_ID < <(gh api "repos/$REPO" --jq '"\(.owner.login) \(.name) \(.owner.id) \(.id)"' 2>/dev/null) \
  || die "gh can't read repository $REPO"
[[ -n "${REPO_ID:-}" && -n "${OWNER_ID:-}" ]] || die "gh returned no IDs for $REPO"
REPO="$OWNER/$NAME"
SUB_NAME="repo:$REPO:environment:$ENV_NAME"
SUB_ID="repo:$OWNER@$OWNER_ID/$NAME@$REPO_ID:environment:$ENV_NAME"

# The subject GitHub actually sends: by name, or by IDs (repositories created
# after 15 July 2026, or opted in). A custom template is not supported.
SENT_SUB="$SUB_NAME"
if oidc=$(gh api "repos/$REPO/actions/oidc/customization/sub" 2>/dev/null); then
  [[ "$(jq -r '.use_default' <<<"$oidc")" == false ]] \
    && die "$REPO uses a custom OIDC subject template; the trust here expects GitHub's default"
  [[ "$(jq -r '.use_immutable_subject // false' <<<"$oidc")" == true ]] && SENT_SUB="$SUB_ID"
fi

# -- Changes: listed first, made after confirmation ---------------------------
CHANGES=()
APPLY=false
# change "<what>" cmd args...: run it when applying, list it otherwise.
change() {
  local what="$1"; shift
  if $APPLY; then say "  + $what"; "$@" >/dev/null; else CHANGES+=("$what"); fi
}
# Fills OUT_KEYS / OUT_VALS / OUT_KINDS for the step 5 table.
OUT_KEYS=() OUT_VALS=() OUT_KINDS=()
out() { OUT_KINDS+=("$1"); OUT_KEYS+=("$2"); OUT_VALS+=("$3"); }
WARN=() NOTES=()
warn() { WARN+=("$*"); }    # the trust or a value is wrong: nothing is written
note() { NOTES+=("$*"); }   # worth knowing, not blocking

signin() { die "the $1 CLI is not signed in, or its sign-in has expired: run  $2  and try again"; }

# =============================================================================
# AWS
# =============================================================================
aws_trust_doc() {
  jq -n --arg p "arn:aws:iam::$ACCOUNT:oidc-provider/token.actions.githubusercontent.com" \
        --arg a "$SUB_NAME" --arg b "$SUB_ID" '{
    Version: "2012-10-17",
    Statement: [{ Effect: "Allow", Principal: { Federated: $p },
      Action: "sts:AssumeRoleWithWebIdentity",
      Condition: {
        StringEquals: { "token.actions.githubusercontent.com:aud": "sts.amazonaws.com" },
        StringLike: { "token.actions.githubusercontent.com:sub": [$a, $b] } } }] }'
}

# Canonical form of a trust policy, to compare ours with what the role has.
aws_trust_canon() {
  jq -cS '[.Statement[] | {Effect, Action: ([.Action] | flatten | sort),
            Principal: ([.Principal.Federated] | flatten | sort),
            aud: ([.Condition.StringEquals["token.actions.githubusercontent.com:aud"]] | flatten | sort),
            sub: ([(.Condition.StringLike // {})["token.actions.githubusercontent.com:sub"],
                   (.Condition.StringEquals // {})["token.actions.githubusercontent.com:sub"]]
                  | flatten | map(select(. != null)) | sort)}]'
}

do_aws() {
  command -v aws >/dev/null || die "the AWS CLI is required"
  ACCOUNT=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) || signin aws "aws login"
  TARGET="AWS account $ACCOUNT"
  local provider="arn:aws:iam::$ACCOUNT:oidc-provider/token.actions.githubusercontent.com"
  local trust; trust=$(aws_trust_doc)

  # OIDC provider (once per account), with the STS audience.
  local clients
  if clients=$(aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$provider" \
                 --query 'ClientIDList' --output json 2>/dev/null); then
    jq -e 'index("sts.amazonaws.com")' <<<"$clients" >/dev/null \
      || change "add audience sts.amazonaws.com to the GitHub OIDC provider" \
           aws iam add-client-id-to-open-id-connect-provider --open-id-connect-provider-arn "$provider" --client-id sts.amazonaws.com
  else
    change "create the GitHub OIDC provider ($provider)" \
      aws iam create-open-id-connect-provider --url "$ISSUER" --client-id-list sts.amazonaws.com
  fi

  # Role: trust exactly this repository's environment.
  local role
  if role=$(aws iam get-role --role-name "$ROLE_NAME" --output json 2>/dev/null); then
    if [[ "$(jq '.Role.AssumeRolePolicyDocument' <<<"$role" | aws_trust_canon)" != "$(aws_trust_canon <<<"$trust")" ]]; then
      change "set the trust of role $ROLE_NAME to $REPO, environment $ENV_NAME" \
        aws iam update-assume-role-policy --role-name "$ROLE_NAME" --policy-document "$trust"
    fi
    [[ "$(jq '.Role.MaxSessionDuration' <<<"$role")" -ge 7200 ]] \
      || change "raise the maximum session of role $ROLE_NAME to 2 hours" \
           aws iam update-role --role-name "$ROLE_NAME" --max-session-duration 7200
    # Permissions: only for a role that has none (a scoped-down role is kept).
    if [[ "$(aws iam list-attached-role-policies --role-name "$ROLE_NAME" --query 'length(AttachedPolicies)' --output text)" == 0 \
       && "$(aws iam list-role-policies --role-name "$ROLE_NAME" --query 'length(PolicyNames)' --output text)" == 0 ]]; then
      change "attach AdministratorAccess to role $ROLE_NAME" \
        aws iam attach-role-policy --role-name "$ROLE_NAME" --policy-arn arn:aws:iam::aws:policy/AdministratorAccess
    fi
  else
    change "create role $ROLE_NAME trusting $REPO, environment $ENV_NAME" \
      aws iam create-role --role-name "$ROLE_NAME" --assume-role-policy-document "$trust" --max-session-duration 7200
    change "attach AdministratorAccess to role $ROLE_NAME" \
      aws iam attach-role-policy --role-name "$ROLE_NAME" --policy-arn arn:aws:iam::aws:policy/AdministratorAccess
  fi
}

verify_aws() {
  local doc
  doc=$(aws iam get-role --role-name "$ROLE_NAME" --query Role.AssumeRolePolicyDocument --output json 2>/dev/null) \
    || { warn "role $ROLE_NAME not found"; return; }
  aws iam get-open-id-connect-provider --open-id-connect-provider-arn \
    "arn:aws:iam::$ACCOUNT:oidc-provider/token.actions.githubusercontent.com" >/dev/null 2>&1 \
    || warn "the GitHub OIDC provider is missing in account $ACCOUNT"
  jq -e --arg s "$SENT_SUB" '[.Statement[].Condition.StringLike["token.actions.githubusercontent.com:sub"]] | flatten | index($s)' \
    <<<"$doc" >/dev/null || warn "role $ROLE_NAME does not trust the subject GitHub sends: $SENT_SUB"

  out secret AWS_ROLE_ARN "arn:aws:iam::$ACCOUNT:role/$ROLE_NAME"
  out variable IMAGE_REGISTRY "$ACCOUNT.dkr.ecr.$AWS_REGION_ARG.amazonaws.com"
  aws ecr describe-images --region "$AWS_REGION_ARG" --repository-name fortiaigate/faig-models \
    --image-ids "imageTag=$BUILD_TAG" >/dev/null 2>&1 \
    || note "ECR in $AWS_REGION_ARG has no fortiaigate/faig-models:$BUILD_TAG yet: finish step 2 (push-images.sh) before deploying"
  if [[ -n "$STATE_BUCKET" ]]; then
    out variable TF_STATE_BUCKET "$STATE_BUCKET"
    out variable CHART_SOURCE "s3://$STATE_BUCKET/fortiaigate/chart/{build_tag}/"
    aws s3 ls "s3://$STATE_BUCKET/fortiaigate/chart/$BUILD_TAG/Chart.yaml" >/dev/null 2>&1 \
      || warn "s3://$STATE_BUCKET/fortiaigate/chart/$BUILD_TAG/Chart.yaml not found: check the bucket name and step 3"
  fi
}

# =============================================================================
# Azure
# =============================================================================
do_azure() {
  command -v az >/dev/null || die "the Azure CLI is required"
  local acct; acct=$(az account show --output json 2>/dev/null) || signin az "az login"
  SUB=$(jq -r .id <<<"$acct"); TENANT=$(jq -r .tenantId <<<"$acct")
  TARGET="Azure subscription $(jq -r .name <<<"$acct") ($SUB)"

  APP_ID=$(az ad app list --display-name "$APP_NAME" --query '[0].appId' --output tsv 2>/dev/null || true)
  if [[ -z "$APP_ID" ]]; then
    change "create app registration $APP_NAME" az ad app create --display-name "$APP_NAME"
    $APPLY && APP_ID=$(az ad app list --display-name "$APP_NAME" --query '[0].appId' --output tsv)
  fi
  SP_ID=""
  if [[ -n "$APP_ID" ]]; then
    SP_ID=$(az ad sp show --id "$APP_ID" --query id --output tsv 2>/dev/null || true)
    if [[ -z "$SP_ID" ]]; then
      change "create its service principal" az ad sp create --id "$APP_ID"
      $APPLY && SP_ID=$(az ad sp show --id "$APP_ID" --query id --output tsv)
    fi
  else
    $APPLY || CHANGES+=("create its service principal")
  fi

  local p
  for p in Microsoft.Compute Microsoft.ContainerService Microsoft.ContainerRegistry Microsoft.Storage Microsoft.Network; do
    [[ "$(az provider show --namespace "$p" --query registrationState --output tsv 2>/dev/null)" == Registered ]] \
      || change "register resource provider $p" az provider register --namespace "$p"
  done

  azure_role() {  # <role> <scope>
    if [[ -n "$SP_ID" && "$(az role assignment list --assignee "$SP_ID" --role "$1" --scope "$2" --query 'length(@)' --output tsv 2>/dev/null)" -gt 0 ]]; then
      return
    fi
    if $APPLY; then
      change "give it $1 on $2" az role assignment create --assignee-object-id "$SP_ID" \
        --assignee-principal-type ServicePrincipal --role "$1" --scope "$2"
    else
      CHANGES+=("give it $1 on $2")
    fi
  }
  azure_role Contributor "/subscriptions/$SUB"
  azure_role "User Access Administrator" "/subscriptions/$SUB"
  if [[ -n "$SA_NAME" ]]; then
    local sa_id; sa_id=$(az storage account show --name "$SA_NAME" --resource-group "$STATE_RG" --query id --output tsv 2>/dev/null) \
      || die "storage account $SA_NAME not found in $STATE_RG (step 3)"
    azure_role "Storage Blob Data Contributor" "$sa_id"
  fi

  # Federated credentials: one per subject form, named as in earlier versions.
  local creds="[]"
  [[ -n "$APP_ID" ]] && creds=$(az ad app federated-credential list --id "$APP_ID" --output json 2>/dev/null || echo "[]")
  azure_fic() {  # <name> <subject>
    local cur; cur=$(jq -r --arg n "$1" '.[] | select(.name == $n) | "\(.subject)|\(.issuer)|\(.audiences | join(","))"' <<<"$creds")
    local want="$2|$ISSUER|api://AzureADTokenExchange"
    [[ "$cur" == "$want" ]] && return
    local params; params=$(jq -cn --arg n "$1" --arg s "$2" --arg i "$ISSUER" \
      '{name: $n, issuer: $i, subject: $s, audiences: ["api://AzureADTokenExchange"]}')
    if [[ -z "$cur" ]]; then
      change "add federated credential $1 ($2)" az ad app federated-credential create --id "$APP_ID" --parameters "$params"
    else
      change "correct federated credential $1 to $2" az ad app federated-credential update --id "$APP_ID" \
        --federated-credential-id "$1" --parameters "$params"
    fi
  }
  azure_fic "github-$ENV_NAME-legacy" "$SUB_NAME"
  azure_fic "github-$ENV_NAME-immutable" "$SUB_ID"
}

verify_azure() {
  [[ -n "${APP_ID:-}" ]] || { warn "app registration $APP_NAME not found"; return; }
  jq -e --arg s "$SENT_SUB" 'map(.subject) | index($s)' \
    <<<"$(az ad app federated-credential list --id "$APP_ID" --output json 2>/dev/null || echo '[]')" >/dev/null \
    || warn "app $APP_NAME has no federated credential for the subject GitHub sends: $SENT_SUB"
  out secret AZURE_CLIENT_ID "$APP_ID"
  out secret AZURE_TENANT_ID "$TENANT"
  out secret AZURE_SUBSCRIPTION_ID "$SUB"
  if [[ -n "$SA_NAME" ]]; then
    out variable TF_STATE_RESOURCE_GROUP "$STATE_RG"
    out variable TF_STATE_STORAGE_ACCOUNT "$SA_NAME"
    out variable CHART_SOURCE "https://$SA_NAME.blob.core.windows.net/charts/fortiaigate/{build_tag}"
  fi
  if [[ -n "$ACR" ]]; then
    local acr; acr=$(az acr show --name "$ACR" --query '[loginServer,id]' --output tsv 2>/dev/null) \
      || { warn "registry $ACR not found (step 2)"; return; }
    out variable IMAGE_REGISTRY "$(sed -n 1p <<<"$acr")"
    out variable IMAGE_REGISTRY_ID "$(sed -n 2p <<<"$acr")"
  fi
}

# =============================================================================
# GCP
# =============================================================================
do_gcp() {
  command -v gcloud >/dev/null || die "the gcloud CLI is required"
  [[ -n "$PROJECT" ]] || die "--project is required for gcp"
  PROJECT_NUMBER=$(gcloud projects describe "$PROJECT" --format='value(projectNumber)' 2>/dev/null) \
    || signin gcloud "gcloud auth login"
  TARGET="GCP project $PROJECT ($PROJECT_NUMBER)"
  SA_EMAIL="fortiaigate-github@$PROJECT.iam.gserviceaccount.com"
  local cond="assertion.repository_id == '$REPO_ID' && assertion.environment == '$ENV_NAME'"
  local mapping="google.subject=assertion.sub,attribute.repository_id=assertion.repository_id"
  local member="principalSet://iam.googleapis.com/projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/github/attribute.repository_id/$REPO_ID"

  local enabled api
  enabled=$(gcloud services list --enabled --project "$PROJECT" --format='value(config.name)' 2>/dev/null || true)
  for api in iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com serviceusage.googleapis.com \
             cloudresourcemanager.googleapis.com compute.googleapis.com; do
    grep -qx "$api" <<<"$enabled" || change "enable $api" gcloud services enable "$api" --project "$PROJECT"
  done

  gcloud iam workload-identity-pools describe github --location=global --project="$PROJECT" >/dev/null 2>&1 \
    || change "create workload identity pool github" \
         gcloud iam workload-identity-pools create github --location=global --project="$PROJECT"

  local prov
  if prov=$(gcloud iam workload-identity-pools providers describe github --location=global \
              --workload-identity-pool=github --project="$PROJECT" --format=json 2>/dev/null); then
    if [[ "$(jq -r '.attributeCondition // ""' <<<"$prov")" != "$cond" \
       || "$(jq -r '.attributeMapping["attribute.repository_id"] // ""' <<<"$prov")" != "assertion.repository_id" \
       || "$(jq -r '.oidc.issuerUri // ""' <<<"$prov")" != "$ISSUER" ]]; then
      change "set provider github to trust only $REPO ($REPO_ID), environment $ENV_NAME" \
        gcloud iam workload-identity-pools providers update-oidc github --project="$PROJECT" --location=global \
          --workload-identity-pool=github --issuer-uri="$ISSUER" --attribute-mapping="$mapping" --attribute-condition="$cond"
    fi
  else
    change "create provider github trusting $REPO ($REPO_ID), environment $ENV_NAME" \
      gcloud iam workload-identity-pools providers create-oidc github --project="$PROJECT" --location=global \
        --workload-identity-pool=github --issuer-uri="$ISSUER" --attribute-mapping="$mapping" --attribute-condition="$cond"
  fi

  gcloud iam service-accounts describe "$SA_EMAIL" --project="$PROJECT" >/dev/null 2>&1 \
    || change "create service account $SA_EMAIL" gcloud iam service-accounts create fortiaigate-github --project="$PROJECT"

  local policy r
  policy=$(gcloud projects get-iam-policy "$PROJECT" --format=json 2>/dev/null || echo '{}')
  for r in container.admin compute.admin file.editor artifactregistry.admin iam.serviceAccountAdmin \
           iam.serviceAccountUser resourcemanager.projectIamAdmin serviceusage.serviceUsageAdmin storage.objectAdmin; do
    jq -e --arg r "roles/$r" --arg m "serviceAccount:$SA_EMAIL" \
      '.bindings // [] | map(select(.role == $r and (.condition == null) and (.members | index($m)))) | length > 0' \
      <<<"$policy" >/dev/null \
      || change "grant roles/$r to $SA_EMAIL" gcloud projects add-iam-policy-binding "$PROJECT" \
           --member="serviceAccount:$SA_EMAIL" --role="roles/$r" --condition=None
  done

  local sapol
  sapol=$(gcloud iam service-accounts get-iam-policy "$SA_EMAIL" --project="$PROJECT" --format=json 2>/dev/null || echo '{}')
  jq -e --arg m "$member" '.bindings // [] | map(select(.role == "roles/iam.workloadIdentityUser" and (.members | index($m)))) | length > 0' \
    <<<"$sapol" >/dev/null \
    || change "let the pool act as $SA_EMAIL (repository $REPO_ID)" \
         gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" --project="$PROJECT" \
           --role=roles/iam.workloadIdentityUser --member="$member"
}

verify_gcp() {
  local cond
  cond=$(gcloud iam workload-identity-pools providers describe github --location=global \
           --workload-identity-pool=github --project="$PROJECT" --format='value(attributeCondition)' 2>/dev/null) \
    || { warn "provider github not found"; return; }
  [[ "$cond" == "assertion.repository_id == '$REPO_ID' && assertion.environment == '$ENV_NAME'" ]] \
    || warn "provider github does not trust $REPO ($REPO_ID), environment $ENV_NAME: $cond"
  out variable GCP_PROJECT_ID "$PROJECT"
  out variable GCP_WORKLOAD_IDENTITY_PROVIDER "projects/$PROJECT_NUMBER/locations/global/workloadIdentityPools/github/providers/github"
  out variable GCP_SERVICE_ACCOUNT "$SA_EMAIL"
  out variable IMAGE_REGISTRY "$REG_LOC-docker.pkg.dev/$PROJECT/$REG_REPO"
  if [[ -n "$STATE_BUCKET" ]]; then
    out variable TF_STATE_BUCKET "$STATE_BUCKET"
    out variable CHART_SOURCE "gs://$STATE_BUCKET/fortiaigate/chart/{build_tag}/"
  fi
}

# =============================================================================
# GitHub environment
# =============================================================================
github_changes() {
  local envj
  if envj=$(gh api "repos/$REPO/environments/$ENV_NAME" 2>/dev/null); then
    [[ "$(jq -r '.deployment_branch_policy.custom_branch_policies // false' <<<"$envj")" == true ]] \
      || change "GitHub: limit environment $ENV_NAME to selected branches" \
           gh api -X PUT "repos/$REPO/environments/$ENV_NAME" --input - <<<'{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
  else
    change "GitHub: create environment $ENV_NAME, limited to selected branches" \
      gh api -X PUT "repos/$REPO/environments/$ENV_NAME" --input - <<<'{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
  fi
  grep -qx main <<<"$(gh api "repos/$REPO/environments/$ENV_NAME/deployment-branch-policies" --jq '.branch_policies[].name' 2>/dev/null || true)" \
    || change "GitHub: allow branch main to deploy to $ENV_NAME" \
         gh api -X POST "repos/$REPO/environments/$ENV_NAME/deployment-branch-policies" -f name=main -f type=branch
  local clouds; clouds=$(gh variable get FAIG_CLOUDS --repo "$REPO" 2>/dev/null || true)
  local list; list=$(tr -s ', ' '\n' <<<"$clouds" | grep -v '^$' || true)
  if ! grep -qx "$CLOUD" <<<"$list"; then
    local new; new=$(printf '%s\n%s\n' "$list" "$CLOUD" | grep -v '^$' | paste -sd, -)
    change "GitHub: repository variable FAIG_CLOUDS = $new" gh variable set FAIG_CLOUDS --repo "$REPO" --body "$new"
  fi
}

github_write() {
  local i
  [[ ${#OUT_KEYS[@]} -gt 0 ]] || return 0
  for i in "${!OUT_KEYS[@]}"; do
    if [[ "${OUT_KINDS[$i]}" == secret ]]; then
      gh secret set "${OUT_KEYS[$i]}" --env "$ENV_NAME" --repo "$REPO" --body "${OUT_VALS[$i]}" >/dev/null
    else
      gh variable set "${OUT_KEYS[$i]}" --env "$ENV_NAME" --repo "$REPO" --body "${OUT_VALS[$i]}" >/dev/null
    fi
    say "  + GitHub: ${OUT_KINDS[$i]} ${OUT_KEYS[$i]} in environment $ENV_NAME"
  done
}

# =============================================================================
# Run: compare, show, confirm, change, verify
# =============================================================================
plan() { "do_$CLOUD"; $SET_GITHUB && github_changes; return 0; }

plan
say "Repository : $REPO (owner $OWNER_ID, repository $REPO_ID), environment $ENV_NAME"
say "Cloud      : $TARGET"
if [[ "$CLOUD" == gcp ]]; then
  say "Trusts     : repository_id $REPO_ID, environment $ENV_NAME"
else
  say "Subject    : $SENT_SUB  (what GitHub sends)"
fi
say

if [[ ${#CHANGES[@]} -eq 0 ]]; then
  say "Already correct: nothing to change."
elif $CHECK; then
  say "Needed (--check, nothing changed):"; printf '  - %s\n' "${CHANGES[@]}"; exit 1
else
  say "To change:"; printf '  - %s\n' "${CHANGES[@]}"
  if ! $YES; then
    [[ -t 0 ]] || die "not a terminal: re-run with --yes to make these changes"
    where="$TARGET"; $SET_GITHUB && where="$TARGET and GitHub repository $REPO"
    read -r -p "Make these changes in $where? [y/N] " a
    [[ "$a" =~ ^[Yy] ]] || { say "Nothing changed."; exit 1; }
  fi
  CHANGES=(); APPLY=true; plan
  # IAM changes take a few seconds to show everywhere.
  sleep 10
fi

"verify_$CLOUD"
if $SET_GITHUB && ! $CHECK && [[ ${#WARN[@]} -eq 0 ]]; then github_write; fi

say
say "GitHub environment '$ENV_NAME' (README step 5):"
if [[ ${#OUT_KEYS[@]} -gt 0 ]]; then
  for i in "${!OUT_KEYS[@]}"; do printf '  %-8s %-32s %s\n' "${OUT_KINDS[$i]}" "${OUT_KEYS[$i]}" "${OUT_VALS[$i]}"; done
fi
say "  repository variable FAIG_CLOUDS must include $CLOUD"
[[ ${#NOTES[@]} -eq 0 ]] || { say; printf 'NOTE: %s\n' "${NOTES[@]}"; }

if [[ ${#WARN[@]} -gt 0 ]]; then
  say; printf 'WARNING: %s\n' "${WARN[@]}" >&2
  $SET_GITHUB && say "GitHub values not written: fix the above and re-run." >&2
  exit 1
fi
say; say "Check passed: the trust matches what GitHub sends."
