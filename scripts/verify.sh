#!/usr/bin/env bash

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "$script_dir/lib.sh"

need_command gh
need_command nc
need_command ssh
load_scale_set_records

log "checking Proxmox VM"
ssh "${ssh_options[@]}" "$PROXMOX_HOST" \
  "qm status '$VM_ID'; qm config '$VM_ID' | grep -E '^(name|cores|memory|balloon|scsi0|net0|onboot|startup|tags):'"

log "checking router reservation and absence of a runner WAN forward"
ssh "${ssh_options[@]}" "$ROUTER_HOST" sh -s -- "$VM_IP" <<'REMOTE'
set -eu
vm_ip=$1
uci show dhcp.github_runners
if uci show firewall | grep -F ".dest_ip='$vm_ip'" >/dev/null 2>&1; then
  printf 'unexpected WAN redirect targets %s\n' "$vm_ip" >&2
  exit 1
fi
REMOTE

log "checking key-only SSH and node services"
ssh "${ssh_options[@]}" "$RUNNER_HOST" bash -s <<'REMOTE'
set -Eeuo pipefail

systemctl is-system-running
test -z "$(systemctl --failed --no-legend)"
systemctl is-active ssh nftables k3s qemu-guest-agent
kubectl wait --for=condition=Ready node/github-runners --timeout=120s
k3s secrets-encrypt status
helm status arc --namespace arc-systems >/dev/null
kubectl get autoscalingrunnersets.actions.github.com -A
kubectl get autoscalinglisteners.actions.github.com -A
kubectl get pods -A
REMOTE

log "checking every configured runner scale set"
for record in "${SCALE_SET_RECORDS[@]}"; do
  IFS='|' read -r account target scope namespace scale_set secret_name values_file <<< "$record"
  ssh "${ssh_options[@]}" "$RUNNER_HOST" bash -s -- "$namespace" "$scale_set" <<'REMOTE'
set -Eeuo pipefail
namespace=$1
scale_set=$2
helm status "$scale_set" --namespace "$namespace" >/dev/null
kubectl get autoscalingrunnerset.actions.github.com "$scale_set" --namespace "$namespace" >/dev/null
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

log "checking network policy from the LAN"
nc -zvw2 "$VM_IP" 22 >/dev/null
if nc -zvw2 "$VM_IP" 6443 >/dev/null 2>&1; then
  die "Kubernetes API port 6443 is unexpectedly reachable from the LAN"
fi

log "checking GitHub runner-group policy"
for account in "${ALLOWED_ACCOUNT_LIST[@]}"; do
  if [[ $(gh api "/users/$account" --jq .type) != Organization ]]; then
    continue
  fi
  gh api "/orgs/$account/actions/runner-groups" \
    --jq ".runner_groups[] | select(.name == \"$RUNNER_GROUP\") | {name,visibility,allows_public_repositories}"
  public_allowed=$(gh api "/orgs/$account/actions/runner-groups" \
    --jq ".runner_groups[] | select(.name == \"$RUNNER_GROUP\") | .allows_public_repositories")
  [[ "$public_allowed" == false ]] || die "$account/$RUNNER_GROUP allows public repositories"
done

log "all infrastructure, network, ARC, and GitHub policy checks passed"
