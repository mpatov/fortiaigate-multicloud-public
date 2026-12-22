#!/usr/bin/env bash
# Delete FortiAIGate's volume claims and namespace while the cluster still
# runs, and wait until their volumes are gone, so that the cluster's disk
# drivers delete the cloud disks (EBS, Persistent Disk) before the cluster is
# deleted. Run by Terraform on destroy (aws/, gcp/), as the script-based
# automation does before it deletes a cluster.
#
#   KUBECONFIG=<file> scripts/release-volumes.sh <namespace> [timeout seconds]
#
# Never fails the destroy: if the cluster cannot be reached it only warns.
set -uo pipefail

NS="${1:?namespace}"
TIMEOUT="${2:-600}"

warn() { echo "WARNING: $*" >&2; exit 0; }

command -v kubectl >/dev/null || warn "kubectl not found: FortiAIGate's disks may stay behind; check the cloud console after the destroy."
kubectl version --request-timeout=20s >/dev/null 2>&1 || warn "cluster not reachable: FortiAIGate's disks may stay behind; check the cloud console after the destroy."

if kubectl get namespace "$NS" >/dev/null 2>&1; then
  echo "Deleting the volume claims and namespace $NS..."
  kubectl -n "$NS" delete pvc --all --wait=false || true
  kubectl delete namespace "$NS" --wait=true --timeout="${TIMEOUT}s" || true
fi

# A volume with the Delete policy disappears once its disk is deleted.
end=$((SECONDS + TIMEOUT))
while :; do
  left=$(kubectl get pv -o jsonpath="{range .items[?(@.spec.claimRef.namespace==\"$NS\")]}{.metadata.name}{\"\\n\"}{end}" 2>/dev/null | grep -c . || true)
  [[ "$left" -eq 0 ]] && { echo "Volumes of $NS released."; exit 0; }
  (( SECONDS >= end )) && warn "$left volume(s) of $NS still exist after ${TIMEOUT}s: check for leftover disks after the destroy."
  echo "Waiting for $left volume(s) of $NS to be deleted..."
  sleep 10
done
