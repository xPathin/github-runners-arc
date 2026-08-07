#!/usr/bin/env bash

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "$script_dir/lib.sh"

need_command ssh
need_command scp

wait_for_ssh "$RUNNER_HOST" 10

log "copying the firewall policy"
ssh "${ssh_options[@]}" "$RUNNER_HOST" 'install -d -m 0700 /root/arc; install -d -m 0700 /run/github-runners-bootstrap'
scp -q "$repo_root/config/nftables.conf" "$RUNNER_HOST:/run/github-runners-bootstrap/"

log "installing and configuring the runner node"
ssh "${ssh_options[@]}" "$RUNNER_HOST" bash -s -- \
  "$K3S_VERSION" "$HELM_VERSION" "$HELM_SHA256" "$ARC_CHART_VERSION" <<'REMOTE'
set -Eeuo pipefail

k3s_version=$1
helm_version=$2
helm_sha256=$3
arc_chart_version=$4
bootstrap_dir=/run/github-runners-bootstrap

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y \
  apt-listchanges \
  ca-certificates \
  curl \
  jq \
  nftables \
  openssl \
  qemu-guest-agent \
  tar \
  unattended-upgrades

timedatectl set-timezone Asia/Makassar

install -d -m 0755 /etc/ssh/sshd_config.d
printf '%s\n' \
  'PermitRootLogin prohibit-password' \
  'PasswordAuthentication no' \
  'KbdInteractiveAuthentication no' \
  'AuthenticationMethods publickey' \
  > /etc/ssh/sshd_config.d/90-github-runners.conf
sshd -t
systemctl reload ssh

install -d -m 0755 /etc/systemd/resolved.conf.d
printf '%s\n' \
  '[Resolve]' \
  'LLMNR=no' \
  'MulticastDNS=no' \
  > /etc/systemd/resolved.conf.d/90-github-runners.conf
systemctl restart systemd-resolved

current_k3s_version=''
if command -v k3s >/dev/null 2>&1; then
  current_k3s_version=$(k3s --version | awk 'NR == 1 { print $3 }')
fi
if [[ "$current_k3s_version" != "$k3s_version" ]]; then
  curl -sfL https://get.k3s.io | \
    INSTALL_K3S_VERSION="$k3s_version" \
    INSTALL_K3S_EXEC='server --disable traefik --disable servicelb --secrets-encryption --write-kubeconfig-mode 600' \
    sh -
fi

current_helm_version=''
if command -v helm >/dev/null 2>&1; then
  current_helm_version=$(helm version --short | cut -d+ -f1)
fi
if [[ "$current_helm_version" != "$helm_version" ]]; then
  helm_archive="helm-${helm_version}-linux-amd64.tar.gz"
  curl -fsSL --output "/tmp/${helm_archive}" "https://get.helm.sh/${helm_archive}"
  printf '%s  %s\n' "$helm_sha256" "/tmp/${helm_archive}" | sha256sum -c -
  tar -xzf "/tmp/${helm_archive}" -C /tmp
  install -m 0755 /tmp/linux-amd64/helm /usr/local/bin/helm
  rm -rf /tmp/linux-amd64 "/tmp/${helm_archive}"
fi

install -d -m 0700 /root/.kube /root/arc
ln -sfn /etc/rancher/k3s/k3s.yaml /root/.kube/config
install -m 0600 "$bootstrap_dir/nftables.conf" /etc/nftables.conf

systemctl enable --now apt-daily.timer apt-daily-upgrade.timer
systemctl start qemu-guest-agent
systemctl enable --now nftables
systemctl enable --now k3s

kubectl wait --for=condition=Ready node/github-runners --timeout=120s

helm upgrade --install arc \
  --namespace arc-systems \
  --create-namespace \
  --version "$arc_chart_version" \
  --wait \
  --timeout 5m \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set-controller

rm -rf "$bootstrap_dir"

systemctl is-active ssh nftables k3s qemu-guest-agent
kubectl get nodes
kubectl get pods -n arc-systems
helm list -A
k3s secrets-encrypt status
REMOTE

log "runner node bootstrap is ready"
