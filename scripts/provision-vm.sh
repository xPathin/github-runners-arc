#!/usr/bin/env bash

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "$script_dir/lib.sh"

need_command ssh
need_command ssh-add
need_command awk

log "checking Proxmox and router access"
ssh "${ssh_options[@]}" "$PROXMOX_HOST" 'command -v qm >/dev/null'
ssh "${ssh_options[@]}" "$ROUTER_HOST" 'command -v uci >/dev/null'

primary_key=$(ssh-add -L | awk -v wanted="$VM_SSH_KEY_COMMENT" '$0 ~ (" " wanted "$")')
key_count=$(printf '%s\n' "$primary_key" | awk 'NF { count++ } END { print count + 0 }')
[[ "$key_count" -eq 1 ]] || die "expected exactly one SSH agent key ending in '$VM_SSH_KEY_COMMENT'; found $key_count"

log "placing the selected public key in Proxmox temporary storage"
printf '%s\n' "$primary_key" | ssh "${ssh_options[@]}" "$PROXMOX_HOST" \
  'umask 077; tee /run/github-runners-primary.pub >/dev/null; test -s /run/github-runners-primary.pub'

log "ensuring Proxmox VM $VM_ID ($VM_NAME) exists"
ssh "${ssh_options[@]}" "$PROXMOX_HOST" bash -s -- \
  "$VM_ID" "$VM_NAME" "$VM_MAC" "$VM_CORES" "$VM_MEMORY_MB" "$VM_DISK_SIZE" \
  "$VM_STORAGE" "$VM_BRIDGE" "$VM_DNS" "$VM_SEARCH_DOMAIN" \
  "$DEBIAN_IMAGE_URL" "$DEBIAN_IMAGE_SHA512" "$DEBIAN_IMAGE_BUILD" <<'REMOTE'
set -Eeuo pipefail

vm_id=$1
vm_name=$2
vm_mac=$3
vm_cores=$4
vm_memory_mb=$5
vm_disk_size=$6
vm_storage=$7
vm_bridge=$8
vm_dns=$9
vm_search_domain=${10}
image_url=${11}
image_sha512=${12}
image_build=${13}
image_path="/var/lib/vz/template/iso/debian-13-genericcloud-amd64-${image_build}.qcow2"
key_path=/run/github-runners-primary.pub

cleanup() {
  rm -f "$key_path"
}
trap cleanup EXIT

if qm config "$vm_id" >/dev/null 2>&1; then
  current_name=$(qm config "$vm_id" | awk -F': ' '$1 == "name" { print $2 }')
  [[ "$current_name" == "$vm_name" ]] || {
    printf 'VM ID %s already belongs to %s, not %s\n' "$vm_id" "$current_name" "$vm_name" >&2
    exit 1
  }
  printf 'VM %s already exists; leaving its disks and cloud-init identity intact\n' "$vm_id"
else
  if [[ ! -f "$image_path" ]]; then
    curl -fL --retry 3 --output "$image_path" "$image_url"
  fi
  printf '%s  %s\n' "$image_sha512" "$image_path" | sha512sum -c -

  qm create "$vm_id" \
    --name "$vm_name" \
    --description 'Ephemeral GitHub Actions runners via k3s and ARC for CargoClaimSolutions and ensombl' \
    --ostype l26 \
    --cpu host \
    --sockets 1 \
    --cores "$vm_cores" \
    --memory "$vm_memory_mb" \
    --balloon 0 \
    --scsihw virtio-scsi-single \
    --net0 "virtio=${vm_mac},bridge=${vm_bridge},firewall=1" \
    --agent enabled=1 \
    --onboot 1 \
    --startup order=3,up=30 \
    --tags 'ci;github-actions;k3s'

  qm importdisk "$vm_id" "$image_path" "$vm_storage"
  qm set "$vm_id" --scsi0 "${vm_storage}:vm-${vm_id}-disk-0,discard=on,iothread=1,ssd=1"
  qm resize "$vm_id" scsi0 "$vm_disk_size"
  qm set "$vm_id" \
    --ide2 "${vm_storage}:cloudinit" \
    --boot order=scsi0 \
    --serial0 socket \
    --vga serial0 \
    --ciuser root \
    --sshkeys "$key_path" \
    --ipconfig0 ip=dhcp,ip6=auto \
    --nameserver "$vm_dns" \
    --searchdomain "$vm_search_domain" \
    --ciupgrade 1
fi

if [[ $(qm status "$vm_id" | awk '{ print $2 }') != running ]]; then
  qm start "$vm_id"
fi
REMOTE

log "ensuring the router reserves $VM_IP for $VM_MAC"
ssh "${ssh_options[@]}" "$ROUTER_HOST" sh -s -- "$VM_IP" "$VM_MAC" "$VM_NAME" <<'REMOTE'
set -eu
vm_ip=$1
vm_mac=$2
vm_name=$3

uci -q delete dhcp.github_runners
uci set dhcp.github_runners=host
uci set dhcp.github_runners.name="$vm_name"
uci set dhcp.github_runners.mac="$vm_mac"
uci set dhcp.github_runners.ip="$vm_ip"
uci commit dhcp
/etc/init.d/dnsmasq reload

if uci show firewall | grep -F ".dest_ip='$vm_ip'" >/dev/null 2>&1; then
  printf 'WARNING: an existing WAN redirect targets %s; review it manually\n' "$vm_ip" >&2
fi
REMOTE

log "waiting for key-only root SSH on $RUNNER_HOST"
wait_for_ssh "$RUNNER_HOST" 40
ssh "${ssh_options[@]}" "$RUNNER_HOST" 'hostnamectl --static; cloud-init status --wait'

log "VM provisioning is ready"
