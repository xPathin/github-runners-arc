#!/usr/bin/env bash

bootstrap_tools() {
  local tools_dir="$repo_root/.tools"
  local bin_dir="$tools_dir/bin"
  local venv_dir="$tools_dir/ansible"
  local archive

  [[ $(uname -s) == Linux && $(uname -m) == x86_64 ]] || \
    die "operator workstation must be Linux x86_64"
  mkdir -p "$bin_dir"
  for command in curl jq python3 sha256sum unzip; do
    need_command "$command"
  done

  if [[ ! -x "$bin_dir/tofu" ]] || \
    [[ $($bin_dir/tofu version -json 2>/dev/null | jq -r .terraform_version || true) != "$TOFU_VERSION" ]]; then
    archive=$(mktemp)
    curl -fsSL --retry 3 \
      "https://github.com/opentofu/opentofu/releases/download/v${TOFU_VERSION}/tofu_${TOFU_VERSION}_linux_amd64.zip" \
      -o "$archive"
    printf '%s  %s\n' "$TOFU_LINUX_AMD64_SHA256" "$archive" | sha256sum -c -
    unzip -p "$archive" tofu > "$bin_dir/tofu"
    chmod 0755 "$bin_dir/tofu"
    rm -f -- "$archive"
  fi

  if [[ ! -x "$venv_dir/bin/ansible-playbook" ]] || \
    [[ $($venv_dir/bin/python -m pip show ansible-core 2>/dev/null | awk '/^Version:/ { print $2 }') != "$ANSIBLE_CORE_VERSION" ]]; then
    python3 -m venv "$venv_dir"
    "$venv_dir/bin/python" -m pip install --disable-pip-version-check \
      "ansible-core==$ANSIBLE_CORE_VERSION"
  fi
}

ensure_proxmox_identity() {
  local cleanup=${1:-false}
  local variables_file="$repo_root/terraform/proxmox/environment.tfvars"
  local node_name image_datastore vm_datastore
  node_name=$(awk -F'"' '$1 ~ /^proxmox_node_name[[:space:]]*=/ { print $2 }' "$variables_file")
  image_datastore=$(awk -F'"' '$1 ~ /^image_datastore[[:space:]]*=/ { print $2 }' "$variables_file")
  vm_datastore=$(awk -F'"' '$1 ~ /^vm_datastore[[:space:]]*=/ { print $2 }' "$variables_file")
  [[ -n "$node_name" && -n "$image_datastore" && -n "$vm_datastore" ]] || \
    die "Proxmox node and datastore settings are incomplete"

  ssh "${ssh_options[@]}" "$PROXMOX_HOST" bash -s -- \
    "$node_name" "$image_datastore" "$vm_datastore" "$cleanup" <<'REMOTE'
set -Eeuo pipefail
node=$1
image_datastore=$2
vm_datastore=$3
cleanup=$4
user='github-runners-iac@pve'
role='GithubRunnersIac'
pool='github-runners'
privileges='Datastore.Allocate Datastore.AllocateSpace Datastore.AllocateTemplate Datastore.Audit Pool.Allocate Pool.Audit Sys.AccessNetwork Sys.Audit Sys.Modify VM.Allocate VM.Audit VM.Clone VM.Config.CDROM VM.Config.CPU VM.Config.Cloudinit VM.Config.Disk VM.Config.HWType VM.Config.Memory VM.Config.Network VM.Config.Options VM.GuestAgent.Audit VM.Migrate VM.PowerMgmt'

if ! pveum user list --output-format json | jq -e --arg user "$user" '.[] | select(.userid == $user)' >/dev/null; then
  pveum user add "$user" --comment 'OpenTofu identity for GitHub runner VMs'
fi
if pveum role list --output-format json | jq -e --arg role "$role" '.[] | select(.roleid == $role)' >/dev/null; then
  pveum role modify "$role" --privs "$privileges"
else
  pveum role add "$role" --privs "$privileges"
fi
if ! pvesh get /pools --output-format json | jq -e --arg pool "$pool" '.[] | select(.poolid == $pool)' >/dev/null; then
  pvesh create /pools --poolid "$pool" --comment 'GitHub Actions runner VMs'
fi

desired_paths=("/pool/$pool" "/nodes/$node" "/storage/$image_datastore" "/storage/$vm_datastore")
for path in "${desired_paths[@]}"; do
  pveum acl modify "$path" --users "$user" --roles "$role" --propagate 1
done
if [[ "$cleanup" == cleanup ]]; then
  mapfile -t current_paths < <(pveum acl list --output-format json | jq -r \
    --arg user "$user" --arg role "$role" '.[] | select(.ugid == $user and .roleid == $role) | .path')
  for path in "${current_paths[@]}"; do
    keep=false
    for desired_path in "${desired_paths[@]}"; do [[ "$path" == "$desired_path" ]] && keep=true; done
    [[ "$keep" == true ]] || pveum acl delete "$path" --users "$user" --roles "$role"
  done
fi
REMOTE
}

ensure_proxmox_token() {
  local credentials_file="$repo_root/secrets/proxmox.env"
  local token_json token_id token_value
  install -d -m 0700 "$(dirname -- "$credentials_file")"
  [[ -s "$credentials_file" ]] && return 0

  log "creating a dedicated Proxmox API token for managed runner VMs"
  token_json=$(ssh "${ssh_options[@]}" "$PROXMOX_HOST" bash -s <<'REMOTE'
set -Eeuo pipefail
user='github-runners-iac@pve'
token_name='provider'
if pveum user token list "$user" --output-format json | jq -e --arg token "$token_name" '.[] | select(.tokenid == $token)' >/dev/null; then
  pveum user token remove "$user" "$token_name"
fi
pveum user token add "$user" "$token_name" --privsep 0 --output-format json
REMOTE
  )

  token_id=$(jq -r '."full-tokenid"' <<< "$token_json")
  token_value=$(jq -r .value <<< "$token_json")
  [[ -n "$token_id" && "$token_id" != null && -n "$token_value" && "$token_value" != null ]] || \
    die "Proxmox did not return a usable API token"
  umask 077
  printf 'PROXMOX_VE_API_TOKEN=%q\n' "${token_id}=${token_value}" > "$credentials_file"
  chmod 0600 "$credentials_file"
  log "stored the bootstrap token in ignored secrets/proxmox.env"
}

render_inventory() {
  local nodes_file=$1
  local output_file=$2
  [[ -s "$nodes_file" ]] || die "node output is missing: $nodes_file"

  jq --arg k3s_version "$K3S_VERSION" \
    --arg k3s_install_url "https://raw.githubusercontent.com/k3s-io/k3s/${K3S_VERSION/+/%2B}/install.sh" \
    --arg k3s_install_sha256 "$K3S_INSTALL_SHA256" \
    --arg helm_version "$HELM_VERSION" \
    --arg helm_sha256 "$HELM_SHA256" \
    --arg arc_chart_version "$ARC_CHART_VERSION" \
    --arg pod_cidr "$POD_CIDR" \
    --arg service_cidr "$SERVICE_CIDR" \
    --arg runner_timezone "$TIMEZONE" \
    --argjson operator_ssh_public_keys "$(awk 'NF && $1 !~ /^#/' "$repo_root/config/authorized_keys" | jq -Rsc 'split("\n") | map(select(length > 0))')" '
    def names_for($role):
      to_entries | map(select(.value.role == $role)) | map(.key) | sort;
    . as $nodes |
    ($nodes | names_for("server")) as $servers |
    ($nodes | names_for("agent")) as $agents |
    ($nodes | to_entries | map(select(.value.role == "server" and .value.primary)) | map(.key)) as $primaries |
    ($nodes | with_entries(.value = (.value + {
      ansible_user: "root", ansible_python_interpreter: "/usr/bin/python3"
    }))) as $hostvars |
    if (($servers | length) != 1 and ($servers | length) != 3) then error("K3s requires 1 or 3 servers")
    elif ($primaries | length) != 1 then error("K3s requires exactly one primary server")
    else ($primaries[0]) as $primary | {
      all: {
        vars: {
          k3s_version: $k3s_version,
          k3s_install_url: $k3s_install_url,
          k3s_install_sha256: $k3s_install_sha256,
          helm_version: $helm_version,
          helm_sha256: $helm_sha256,
          arc_chart_version: $arc_chart_version,
          pod_cidr: $pod_cidr,
          service_cidr: $service_cidr,
          runner_timezone: $runner_timezone,
          operator_ssh_public_keys: $operator_ssh_public_keys,
          k3s_registration_address: $nodes[$primary].internal_ip
        },
        children: {
          k3s_servers: {hosts: ($hostvars | with_entries(select(.key as $key | $servers | index($key))))},
          k3s_primary: {hosts: {($primary): $hostvars[$primary]}},
          k3s_additional_servers: {hosts: ($hostvars | with_entries(select(.key as $key | ($servers - [$primary]) | index($key))))},
          k3s_agents: {hosts: ($hostvars | with_entries(select(.key as $key | $agents | index($key))))}
        }
      }
    } end
  ' "$nodes_file" > "$output_file"

}

verify_cluster() {
  local inventory_file=$1
  local primary record name address role service scale_record account target scope namespace scale_set registered_scale_set secret_name values_file public_allowed
  local -a hosts=()

  load_scale_set_records
  mapfile -t hosts < <(jq -r \
    '[.all.children.k3s_servers.hosts, .all.children.k3s_agents.hosts] | add | to_entries[] | "\(.key)|\(.value.ansible_host)|\(.value.role)"' \
    "$inventory_file")
  primary=$(jq -r '.all.children.k3s_primary.hosts | to_entries[0].value.ansible_host' "$inventory_file")

  for record in "${hosts[@]}"; do
    IFS='|' read -r name address role <<< "$record"
    log "checking node $name ($address)"
    nc -zvw2 "$address" 22 >/dev/null
    [[ "$role" == server ]] && service=k3s || service=k3s-agent
    ssh "${ssh_options[@]}" "root@$address" \
      "set -Eeuo pipefail
       systemctl is-system-running
       test -z \"\$(systemctl --failed --no-legend)\"
       systemctl is-active ssh nftables '$service'"
    if [[ "$platform" == proxmox ]]; then
      ssh "${ssh_options[@]}" "root@$address" \
        "set -Eeuo pipefail
         systemctl is-active wg-quick@arc-sg
         ip route get '$PROXMOX_MANAGEMENT_HOST' | grep -q 'dev eth0'
         curl -4fsS --retry 3 --retry-all-errors --connect-timeout 10 --max-time 30 \
           https://www.cloudflare.com/cdn-cgi/trace | grep -q '^loc=SG$'"
    fi
  done

  ssh "${ssh_options[@]}" "root@$primary" \
    "set -Eeuo pipefail
     kubectl wait --for=condition=Ready nodes --all --timeout=180s
     test \"\$(kubectl get nodes --no-headers | wc -l)\" -eq '${#hosts[@]}'
     k3s secrets-encrypt status
     helm status arc --namespace arc-systems >/dev/null"

  for scale_record in "${SCALE_SET_RECORDS[@]}"; do
    IFS='|' read -r account target scope namespace scale_set secret_name values_file <<< "$scale_record"
    registered_scale_set="$scale_set-$platform"
    ssh "${ssh_options[@]}" "root@$primary" bash -s -- \
      "$namespace" "$scale_set" "$registered_scale_set" "$ARC_RUNNER_IMAGE" <<'REMOTE'
set -Eeuo pipefail
helm status "$2" --namespace "$1" >/dev/null
kubectl get autoscalingrunnerset.actions.github.com "$3" --namespace "$1" >/dev/null
test "$(kubectl get autoscalingrunnerset.actions.github.com "$3" --namespace "$1" -o json | \
  jq -r '.spec.template.spec.containers[] | select(.name == "runner").image')" = "$4"
test "$(kubectl get autoscalingrunnerset.actions.github.com "$3" --namespace "$1" -o json | \
  jq -c '.spec.template.spec.containers[] | select(.name == "runner").command')" = '["/home/runner/run.sh"]'
for attempt in $(seq 1 60); do
  [[ $(kubectl get pod --namespace arc-systems -l "actions.github.com/scale-set-name=$3" -o name | wc -l) -gt 0 ]] && break
  sleep 2
done
kubectl wait --for=condition=Ready pod --namespace arc-systems \
  --selector "actions.github.com/scale-set-name=$3" --timeout=120s
REMOTE
  done

  load_allowed_accounts
  for account in "${ALLOWED_ACCOUNT_LIST[@]}"; do
    [[ $(gh api "/users/$account" --jq .type) == Organization ]] || continue
    public_allowed=$(gh api --paginate "/orgs/$account/actions/runner-groups?per_page=100" \
      --jq ".runner_groups[] | select(.name == \"$hardened_runner_group\") | .allows_public_repositories")
    [[ "$public_allowed" == false ]] || die "$account/$hardened_runner_group allows public repositories"
  done
  log "nodes, ARC listeners, and GitHub policies passed"
}

state_aws_args() {
  STATE_AWS_ARGS=(--region "$STATE_S3_REGION")
  [[ -z "${STATE_S3_ENDPOINT:-}" ]] || STATE_AWS_ARGS+=(--endpoint-url "$STATE_S3_ENDPOINT")
  STATE_SSE_ARGS=()
  if [[ "${STATE_S3_REQUIRE_SSE_C:-false}" == true ]]; then
    STATE_SSE_KEY_FILE=$(mktemp)
    printf '%s' "$AWS_SSE_CUSTOMER_KEY" | openssl base64 -d -A > "$STATE_SSE_KEY_FILE"
    [[ $(wc -c < "$STATE_SSE_KEY_FILE") -eq 32 ]] || die "AWS_SSE_CUSTOMER_KEY must decode to 32 bytes"
    STATE_SSE_ARGS+=(--sse-customer-algorithm AES256 --sse-customer-key "fileb://$STATE_SSE_KEY_FILE")
  fi
}

require_remote_state_config() {
  [[ "$STATE_BACKEND" == s3 ]] || die "set STATE_BACKEND=s3 in .env"
  : "${deployment_id:?state identity is required}"
  : "${STATE_S3_BUCKET:?STATE_S3_BUCKET is required}"
  : "${STATE_S3_REGION:?STATE_S3_REGION is required}"
  : "${AWS_ACCESS_KEY_ID:?AWS_ACCESS_KEY_ID must be injected at runtime}"
  : "${AWS_SECRET_ACCESS_KEY:?AWS_SECRET_ACCESS_KEY must be injected at runtime}"
  if [[ "$STATE_S3_REQUIRE_SSE_C" == true ]]; then
    : "${AWS_SSE_CUSTOMER_KEY:?AWS_SSE_CUSTOMER_KEY is required by this backend}"
  fi
}

write_backend_config() {
  local platform=$1
  local output_file=$2
  {
    printf 'bucket = %s\n' "$(jq -Rn --arg value "$STATE_S3_BUCKET" '$value')"
    printf 'key = %s\n' "$(jq -Rn --arg value "${STATE_S3_KEY_PREFIX%/}/$platform.tfstate" '$value')"
    printf 'region = %s\n' "$(jq -Rn --arg value "$STATE_S3_REGION" '$value')"
    if [[ -n "${STATE_S3_ENDPOINT:-}" ]]; then
      printf 'endpoints = { s3 = %s }\n' "$(jq -Rn --arg value "$STATE_S3_ENDPOINT" '$value')"
      printf '%s\n' 'skip_credentials_validation = true' 'skip_region_validation = true' \
        'skip_requesting_account_id = true' 'skip_s3_checksum = true'
    fi
    [[ "${STATE_S3_REQUIRE_SSE_C:-false}" == true ]] && printf '%s\n' 'encrypt = true'
    printf 'use_path_style = %s\n' "$STATE_S3_USE_PATH_STYLE"
  } > "$output_file"
}

probe_state_backend() {
  local versioning probe_key probe_body second_output version_id lock_safe=false
  local -a probe_versions=()
  need_command aws
  require_remote_state_config
  state_aws_args
  versioning=$(aws "${STATE_AWS_ARGS[@]}" s3api get-bucket-versioning \
    --bucket "$STATE_S3_BUCKET" --query Status --output text 2>/dev/null || true)
  if [[ "$versioning" != Enabled ]]; then
    log "enabling remote state bucket versioning"
    aws "${STATE_AWS_ARGS[@]}" s3api put-bucket-versioning \
      --bucket "$STATE_S3_BUCKET" --versioning-configuration Status=Enabled >/dev/null
    versioning=$(aws "${STATE_AWS_ARGS[@]}" s3api get-bucket-versioning \
      --bucket "$STATE_S3_BUCKET" --query Status --output text)
  fi
  [[ "$versioning" == Enabled ]] || die "bucket versioning is unavailable"

  probe_key=".github-runners-arc/lock-probe-$(tr -d '-' </proc/sys/kernel/random/uuid)"
  probe_body=$(mktemp)
  second_output=$(mktemp)
  aws "${STATE_AWS_ARGS[@]}" s3api put-object --bucket "$STATE_S3_BUCKET" \
    --key "$probe_key" --body "$probe_body" --if-none-match '*' "${STATE_SSE_ARGS[@]}" >/dev/null
  if ! aws "${STATE_AWS_ARGS[@]}" s3api put-object --bucket "$STATE_S3_BUCKET" \
    --key "$probe_key" --body "$probe_body" --if-none-match '*' "${STATE_SSE_ARGS[@]}" >"$second_output" 2>&1; then
    rg -q 'PreconditionFailed|412' "$second_output" && lock_safe=true
  fi
  mapfile -t probe_versions < <(aws "${STATE_AWS_ARGS[@]}" s3api list-object-versions \
    --bucket "$STATE_S3_BUCKET" --prefix "$probe_key" \
    --query "Versions[?Key=='$probe_key'].VersionId" --output text | tr '\t' '\n')
  for version_id in "${probe_versions[@]}"; do
    aws "${STATE_AWS_ARGS[@]}" s3api delete-object --bucket "$STATE_S3_BUCKET" \
      --key "$probe_key" --version-id "$version_id" >/dev/null
  done
  rm -f -- "$probe_body" "$second_output"
  [[ "$lock_safe" == true ]] || die "remote state locking is unsafe or unsupported"
  log "remote state versioning and atomic locking passed"
}

state_prefix_is_empty() {
  aws "${STATE_AWS_ARGS[@]}" s3api list-object-versions --bucket "$STATE_S3_BUCKET" \
    --prefix "${STATE_S3_KEY_PREFIX%/}/" --output json | \
    jq -e '([.Versions[]?, .DeleteMarkers[]?] | length) == 0' >/dev/null
}

platform_state_file_is_valid() {
  local state_file=$1
  local platform=$2

  jq -e --arg platform "$platform" --arg deployment_id "$deployment_id" '
    .lineage != null and (
      (
        .outputs.deployment_id.value == $deployment_id and
        (.outputs.nodes.value | type) == "object" and
        ([.outputs.nodes.value[]?.platform] | all(. == $platform))
      ) or
      ([.resources[]? |
        select(.mode == "managed" and .type == "terraform_data" and .name == "identity") |
        .instances[]?.attributes.input |
        select(.deployment_id == $deployment_id and .platform == $platform)
      ] | length) == 1
    )
  ' "$state_file" >/dev/null
}

platform_state_file_is_destroyed() {
  jq -e '
    .lineage != null and
    ([.resources[]?] | length) == 0 and
    ((.outputs // {}) | length) == 0
  ' "$1" >/dev/null
}

verify_state_identity() {
  local allow_create=$1
  local identity_key="${STATE_S3_KEY_PREFIX%/}/identity.json"
  local identity_file
  identity_file=$(mktemp)

  if aws "${STATE_AWS_ARGS[@]}" s3api get-object --bucket "$STATE_S3_BUCKET" \
      --key "$identity_key" "${STATE_SSE_ARGS[@]}" "$identity_file" >/dev/null 2>&1; then
    if ! jq -e --arg deployment_id "$deployment_id" \
        '.version == 1 and .deployment_id == $deployment_id' "$identity_file" >/dev/null; then
      rm -f -- "$identity_file"
      die "remote state identity does not match STATE_S3_KEY_PREFIX"
    fi
  elif [[ "$allow_create" == true ]]; then
    jq -n --arg deployment_id "$deployment_id" \
      '{version: 1, deployment_id: $deployment_id}' > "$identity_file"
    if ! aws "${STATE_AWS_ARGS[@]}" s3api put-object --bucket "$STATE_S3_BUCKET" \
        --key "$identity_key" --body "$identity_file" --if-none-match '*' "${STATE_SSE_ARGS[@]}" >/dev/null 2>&1; then
      aws "${STATE_AWS_ARGS[@]}" s3api get-object --bucket "$STATE_S3_BUCKET" \
        --key "$identity_key" "${STATE_SSE_ARGS[@]}" "$identity_file" >/dev/null
      if ! jq -e --arg deployment_id "$deployment_id" \
          '.version == 1 and .deployment_id == $deployment_id' "$identity_file" >/dev/null; then
        rm -f -- "$identity_file"
        die "remote state identity does not match STATE_S3_KEY_PREFIX"
      fi
    fi
  else
    rm -f -- "$identity_file"
    die "remote state identity is missing; bootstrap it from existing local state"
  fi
  rm -f -- "$identity_file"
}

platform_state_initialized() {
  local platform=$1
  aws "${STATE_AWS_ARGS[@]}" s3api head-object --bucket "$STATE_S3_BUCKET" \
    --key "${STATE_S3_KEY_PREFIX%/}/$platform.initialized" "${STATE_SSE_ARGS[@]}" >/dev/null 2>&1
}

mark_platform_state_initialized() {
  local platform=$1
  local marker_file
  platform_state_initialized "$platform" && return
  marker_file=$(mktemp)
  if ! aws "${STATE_AWS_ARGS[@]}" s3api put-object --bucket "$STATE_S3_BUCKET" \
      --key "${STATE_S3_KEY_PREFIX%/}/$platform.initialized" --body "$marker_file" \
      --if-none-match '*' "${STATE_SSE_ARGS[@]}" >/dev/null 2>&1; then
    rm -f -- "$marker_file"
    platform_state_initialized "$platform" || die "remote $platform state marker could not be created"
    return
  fi
  rm -f -- "$marker_file"
}

migrate_state() {
  local platform=$1
  local tofu="$repo_root/.tools/bin/tofu"
  local source_dir="$repo_root/terraform/$platform"
  local state_dir="$repo_root/.state/$platform"
  local state_file="$state_dir/terraform.tfstate"
  local work_dir="$state_dir/state-migration"
  local backend_config="$state_dir/backend.candidate.hcl"
  local remote_state remote_error remote_serial remote_resources local_lineage remote_lineage local_serial

  [[ -s "$state_file" ]] || die "local state does not exist: $state_file"
  if ! platform_state_file_is_valid "$state_file" "$platform" && \
      ! platform_state_file_is_destroyed "$state_file"; then
    die "Local state does not belong to the $platform runner platform"
  fi
  mkdir -p "$state_dir" "$repo_root/.tools/tofu-plugin-cache"
  export TF_PLUGIN_CACHE_DIR="$repo_root/.tools/tofu-plugin-cache"
  write_backend_config "$platform" "$backend_config"
  rm -rf -- "$work_dir"
  mkdir -p "$work_dir"
  cp "$source_dir"/*.tf "$source_dir/environment.tfvars" "$source_dir/.terraform.lock.hcl" "$work_dir/"
  cp "$repo_root/terraform/backends/s3.tf" "$work_dir/backend.tf"
  "$tofu" -chdir="$work_dir" init -input=false -backend-config="$backend_config"
  remote_state=$(mktemp)
  remote_error=$(mktemp)
  if ! "$tofu" -chdir="$work_dir" state pull > "$remote_state" 2> "$remote_error"; then
    if rg -q 'No state file was found' "$remote_error"; then
      printf '%s\n' '{}' > "$remote_state"
    else
      cat "$remote_error" >&2
      rm -f -- "$remote_state" "$remote_error"
      die "remote state could not be read"
    fi
  fi
  rm -f -- "$remote_error"
  local_lineage=$(jq -r .lineage "$state_file")
  local_serial=$(jq -r .serial "$state_file")
  remote_lineage=$(jq -r '.lineage // empty' "$remote_state")
  remote_serial=$(jq -r '.serial // 0' "$remote_state")
  if [[ -n "$remote_lineage" && "$local_lineage" == "$remote_lineage" && \
      "$local_serial" == "$remote_serial" ]]; then
    mark_platform_state_initialized "$platform"
    touch "$state_dir/local-state-migrated"
    rm -f -- "$remote_state"
    log "completed prior state migration; local recovery copy retained at $state_file"
    return
  fi
  remote_resources=$(jq -r '[.resources[]?] | length' "$remote_state")
  if [[ "$remote_serial" -ne 0 || "$remote_resources" -ne 0 ]]; then
    rm -f -- "$remote_state"
    die "remote state is not empty"
  fi

  rm -rf -- "$work_dir"
  mkdir -p "$work_dir"
  cp "$source_dir"/*.tf "$source_dir/environment.tfvars" "$source_dir/.terraform.lock.hcl" "$work_dir/"
  cp "$repo_root/terraform/backends/s3.tf" "$work_dir/backend.tf"
  cp "$state_file" "$work_dir/terraform.tfstate"
  "$tofu" -chdir="$work_dir" init -input=false -migrate-state -force-copy -backend-config="$backend_config"
  "$tofu" -chdir="$work_dir" state pull > "$remote_state"
  remote_lineage=$(jq -r .lineage "$remote_state")
  remote_serial=$(jq -r .serial "$remote_state")
  [[ "$local_lineage" == "$remote_lineage" && "$local_serial" == "$remote_serial" ]] || \
    die "remote state verification failed; local state was retained"
  mark_platform_state_initialized "$platform"
  touch "$state_dir/local-state-migrated"
  rm -f -- "$remote_state"
  log "state migrated; local recovery copy retained at $state_file"
}

validate_repo() {
  local tofu="$repo_root/.tools/bin/tofu"
  local ansible_playbook="$repo_root/.tools/ansible/bin/ansible-playbook"
  local script platform validation_dir
  for script in "$repo_root/runnerctl" "$repo_root"/scripts/*.sh; do bash -n "$script"; done
  load_control_repository
  [[ "$ARC_RUNNER_BASE_IMAGE" == *@sha256:* && "$ARC_RUNNER_IMAGE" == *@sha256:* ]] || \
    die "runner images must be digest-pinned"
  ipv4_network_cidr "PROXMOX_MANAGEMENT_CIDR" "${PROXMOX_MANAGEMENT_CIDR:-}" >/dev/null
  validate_cluster_cidrs
  ssh-keygen -l -f "$repo_root/config/authorized_keys" >/dev/null
  load_deployment_id
  load_scale_set_records
  "$tofu" fmt -check -recursive "$repo_root/terraform"
  for platform in proxmox hetzner; do
    "$tofu" -chdir="$repo_root/terraform/$platform" init -backend=false -input=false >/dev/null
    "$tofu" -chdir="$repo_root/terraform/$platform" validate
  done
  validation_dir=$(mktemp -d)
  printf '%s\n' '{"node":{"ansible_host":"127.0.0.1","internal_ip":"10.0.0.10","role":"server","primary":true,"platform":"test","resource_id":"test"}}' > "$validation_dir/nodes.json"
  render_inventory "$validation_dir/nodes.json" "$validation_dir/inventory.json"
  ANSIBLE_CONFIG="$repo_root/ansible/ansible.cfg" \
    "$ansible_playbook" -i "$validation_dir/inventory.json" "$repo_root/ansible/site.yml" --syntax-check
  rm -rf -- "$validation_dir"
  if rg -n --hidden --glob '!.git/**' --glob '!.state/**' --glob '!.tools/**' \
    --glob '!secrets/**' 'BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY' "$repo_root"; then
    die "private-key material found in source"
  fi
  log "configuration, shell, OpenTofu, Ansible, and secret scans passed"
}
