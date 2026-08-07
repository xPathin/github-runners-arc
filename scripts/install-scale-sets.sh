#!/usr/bin/env bash

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "$script_dir/lib.sh"

need_command ssh
need_command scp
need_command curl
need_command jq
need_command openssl
load_app_credentials
load_scale_set_records
declare -a DEPLOY_RECORDS=()

import_app_secret() {
  local namespace=$1
  local secret_name=$2
  local installation_id=$3

  log "importing the GitHub App credential into namespace $namespace"
  ssh "${ssh_options[@]}" "$RUNNER_HOST" \
    "set -Eeuo pipefail
     kubectl create namespace '$namespace' --dry-run=client -o yaml | kubectl apply -f -
     kubectl label namespace '$namespace' app.kubernetes.io/part-of=arc --overwrite
     umask 077
     key_file=\$(mktemp /run/ensombl-runners.XXXXXX.pem)
     trap 'rm -f \"\$key_file\"' EXIT
     tee \"\$key_file\" >/dev/null
     kubectl create secret generic '$secret_name' \\
       --namespace '$namespace' \\
       --from-literal=github_app_id='$GITHUB_APP_ID' \\
       --from-literal=github_app_installation_id='$installation_id' \\
       --from-file=github_app_private_key=\"\$key_file\" \\
       --dry-run=client -o yaml | kubectl apply -f -" \
    < "$GITHUB_APP_PEM"
}

verify_installation_permission() {
  local account=$1
  local scope=$2
  local required_permission installation

  if [[ "$scope" == organization ]]; then
    required_permission=organization_self_hosted_runners
  else
    required_permission=administration
  fi

  installation=$(github_app_installations | jq -c \
    --arg account "$account" \
    '.[] | select((.account.login | ascii_downcase) == ($account | ascii_downcase) and .suspended_at == null)')
  [[ -n "$installation" ]] || die "no active GitHub App installation found for $account"
  [[ $(jq -r --arg permission "$required_permission" '.permissions[$permission] // "none"' <<< "$installation") == write ]] || \
    die "$account requires GitHub App $required_permission permission set to write for $scope-scoped runners"
}

wait_for_ssh "$RUNNER_HOST" 10
ssh "${ssh_options[@]}" "$RUNNER_HOST" 'install -d -m 0700 /root/arc'

for record in "${SCALE_SET_RECORDS[@]}"; do
  IFS='|' read -r account target scope namespace scale_set secret_name values_file <<< "$record"
  log "validating the active GitHub App installation for $account ($target)"
  installation_id=$(github_app_installation_id "$account")
  verify_installation_permission "$account" "$scope"
  DEPLOY_RECORDS+=("$record|$installation_id")
done

for record in "${DEPLOY_RECORDS[@]}"; do
  IFS='|' read -r account target scope namespace scale_set secret_name values_file installation_id <<< "$record"
  import_app_secret "$namespace" "$secret_name" "$installation_id"

  values_name=$(basename -- "$values_file")
  scp -q "$values_file" "$RUNNER_HOST:/root/arc/$values_name"
  log "installing ephemeral runner scale set $scale_set for $target"
  ssh "${ssh_options[@]}" "$RUNNER_HOST" \
    helm upgrade --install "$scale_set" \
      oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
      --version "$ARC_CHART_VERSION" \
      --namespace "$namespace" \
      --values "/root/arc/$values_name" \
      --wait --timeout 5m
done

for record in "${DEPLOY_RECORDS[@]}"; do
  IFS='|' read -r account target scope namespace scale_set secret_name values_file installation_id <<< "$record"
  log "waiting for the listener for $scale_set"
  ssh "${ssh_options[@]}" "$RUNNER_HOST" bash -s -- "$scale_set" <<'REMOTE'
set -Eeuo pipefail
scale_set=$1
for attempt in $(seq 1 60); do
  if kubectl get pod --namespace arc-systems \
    --selector "actions.github.com/scale-set-name=$scale_set" \
    --output name | grep -q .; then
    kubectl wait --for=condition=Ready pod --namespace arc-systems \
      --selector "actions.github.com/scale-set-name=$scale_set" --timeout=120s
    exit 0
  fi
  sleep 2
done
printf 'listener pod was not created for %s\n' "$scale_set" >&2
exit 1
REMOTE
done

ssh "${ssh_options[@]}" "$RUNNER_HOST" bash -s <<'REMOTE'
set -Eeuo pipefail
helm list -A
kubectl get autoscalingrunnersets.actions.github.com -A
kubectl get autoscalinglisteners.actions.github.com -A
REMOTE

log "all allowlisted runner scale sets are registered"
