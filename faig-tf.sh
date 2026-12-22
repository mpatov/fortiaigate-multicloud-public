#!/usr/bin/env bash
# =============================================================================
# faig-tf.sh -- run the FortiAIGate Terraform stack of one cloud
# =============================================================================
# Usage: ./faig-tf.sh <aws|azure|gcp> <command> [terraform args...]
#
#   sizes            list the GPU families the cloud supports (no credentials needed)
#   init|plan|apply|destroy|output|...   passed to terraform in <cloud>/
#
# Before plan, apply and destroy it checks that chart_dir is the chart of the
# FortiAIGate build and patches it (scripts/chart-check.sh). chart_dir is read
# from TF_VAR_chart_dir, <cloud>/terraform.tfvars.json or <cloud>/terraform.tfvars.
# After apply it prints the GUI URL once the load balancer has an address.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

CLOUD="${1:-}"; CMD="${2:-}"
case "$CLOUD" in aws|azure|gcp) ;; *)
  echo "Usage: $0 <aws|azure|gcp> <sizes|init|plan|apply|destroy|...> [terraform args]" >&2; exit 2 ;;
esac
[[ -n "$CMD" ]] || { echo "Usage: $0 $CLOUD <sizes|init|plan|apply|destroy|...>" >&2; exit 2; }
shift 2

STACK="$ROOT/$CLOUD"
command -v terraform >/dev/null || { echo "ERROR: terraform >= 1.9 is required" >&2; exit 1; }

# -- sizes: print the GPU families without touching the cloud -----------------
if [[ "$CMD" == "sizes" ]]; then
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
  cat > "$tmp/main.tf" <<EOF
module "s" {
  source = "$ROOT/modules/sizing"
  cloud  = "$CLOUD"
}
output "families" { value = module.s.families }
output "default" { value = module.s.default_gpu_instance_type }
EOF
  (cd "$tmp" && terraform init -input=false >/dev/null && terraform apply -auto-approve -input=false >/dev/null \
    && echo "size = the GPU instance type, with one GPU. Families (example type, GPU):" \
    && terraform output -json families | jq -r 'to_entries[] | "  \(.key)\t\(.value)"' | column -t -s $'\t' \
    && echo "Default: $(terraform output -raw default). The plan checks the GPU count, memory and availability.")
  exit 0
fi

# -- chart checks before plan/apply/destroy ----------------------------------------
tfvar() {  # tfvar <name>: TF_VAR_<name>, then terraform.tfvars.json, then terraform.tfvars
  local env="TF_VAR_$1"
  [[ -n "${!env:-}" ]] && { echo "${!env}"; return; }
  if [[ -f "$STACK/terraform.tfvars.json" ]]; then
    jq -r --arg k "$1" '.[$k] // empty' "$STACK/terraform.tfvars.json"
    return
  fi
  [[ -f "$STACK/terraform.tfvars" ]] || return 0
  sed -nE "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"([^\"]*)\".*/\1/p" "$STACK/terraform.tfvars" | head -1
}

if [[ "$CMD" == "plan" || "$CMD" == "apply" || "$CMD" == "destroy" ]]; then
  CHART_DIR="$(tfvar chart_dir)"
  [[ -n "$CHART_DIR" && -f "$CHART_DIR/Chart.yaml" ]] \
    || { echo "ERROR: chart_dir '${CHART_DIR:-}' has no Chart.yaml (set it in $CLOUD/terraform.tfvars)" >&2; exit 1; }
  "$ROOT/scripts/chart-check.sh" "$CHART_DIR"
fi

cd "$STACK"
terraform "$CMD" "$@"

# -- GUI address after apply -------------------------------------------------------
if [[ "$CMD" == "apply" ]]; then
  echo
  eval "$(terraform output -raw kubeconfig_command)" >/dev/null 2>&1 || true
  url_cmd="$(terraform output -raw gui_url_command)"
  # Azure and GCP know the address at once. On AWS the ALB gets its name from
  # the load balancer controller, usually after 2-5 minutes: wait up to
  # FAIG_URL_WAIT_SECONDS (default 15 minutes).
  wait_s="${FAIG_URL_WAIT_SECONDS:-900}"
  [[ "$wait_s" =~ ^[0-9]+$ ]] || wait_s=900
  deadline=$((SECONDS + wait_s))
  while :; do
    url="$(eval "$url_cmd" 2>/dev/null || true)"
    [[ "$url" =~ ^https://[^/]+/ui$ ]] && break
    (( SECONDS >= deadline )) && break
    (( (SECONDS / 15) % 4 == 0 )) && echo "Waiting for the load balancer address ($(( (deadline - SECONDS) / 60 )) min left)..."
    sleep 15
  done
  terraform output size
  if [[ "${url:-}" =~ ^https://[^/]+/ui$ ]]; then
    echo "FortiAIGate GUI: $url"
    echo "The certificate is self-signed: browsers warn. Clients trust it with"
    echo "  terraform -chdir=$CLOUD output -raw tls_certificate > faig.pem"
  else
    echo "Load balancer has no address after $((wait_s / 60)) minutes. Later: $url_cmd"
  fi
  terraform output release
  cat <<'EOF'

Next, in the GUI:
  1. Create the admin account (the first visit runs the one-time setup;
     you log in with the e-mail address afterwards).
  2. Upload the licence on the License page -- one per GPU card. Until one is
     Active the management API is read-only and traffic is not scanned. A
     licence still bound to a cluster destroyed less than ~2 h ago stays
     invalid until FortiGuard releases it.
  3. Add your LLM providers (Bedrock, OpenAI, Azure OpenAI, Vertex AI, ...) and
     create virtual keys.
Triton/vLLM needs up to ~30 min on a fresh GPU node (image pull + engine build)
before guardrails using DLP or Natural Language detectors work:
  kubectl -n fortiaigate get pods -o wide
EOF
fi
