#!/usr/bin/env bash

set -Eeuo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

# shellcheck source=../versions.sh
source "$repo_root/versions.sh"

ssh_options=(
  -o BatchMode=yes
  -o ConnectTimeout=10
  -o StrictHostKeyChecking=accept-new
)

log() {
  printf '[github-runners] %s\n' "$*"
}

die() {
  printf '[github-runners] ERROR: %s\n' "$*" >&2
  exit 1
}

need_command() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

declare -a ALLOWED_ACCOUNT_LIST=()
declare -a SCALE_SET_RECORDS=()
declare -a VERIFIED_SCALE_SET_RECORDS=()
hardened_runner_group=private-runners

load_deployment_id() {
  IFS= read -r deployment_id < "$repo_root/config/deployment-id"
  [[ "$deployment_id" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$ ]] || \
    die "config/deployment-id must contain a UUID"
}

cleanup_temp_secrets() {
  [[ -z "${GITHUB_APP_PEM_TEMP:-}" ]] || rm -f -- "$GITHUB_APP_PEM_TEMP"
  [[ -z "${STATE_SSE_KEY_FILE:-}" ]] || rm -f -- "$STATE_SSE_KEY_FILE"
  [[ -z "${PROXMOX_WIREGUARD_CONFIG_FILE:-}" ]] || rm -f -- "$PROXMOX_WIREGUARD_CONFIG_FILE"
}

ipv4_cidr_range() {
  local name=$1 cidr=$2 address prefix octet value mask
  local -a octets=()

    [[ "$cidr" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || \
      die "$name must be an IPv4 CIDR"
    address=${cidr%/*}
    prefix=${cidr#*/}
    IFS=. read -r -a octets <<< "$address"
    for octet in "${octets[@]}"; do ((10#$octet <= 255)) || die "$name must be an IPv4 CIDR"; done
    ((prefix <= 32)) || die "$name must be an IPv4 CIDR"
    value=$(((10#${octets[0]} << 24) | (10#${octets[1]} << 16) | (10#${octets[2]} << 8) | 10#${octets[3]}))
    mask=$((prefix == 0 ? 0 : (0xffffffff << (32 - prefix)) & 0xffffffff))
  printf '%s %s\n' "$((value & mask))" "$(((value & mask) | (0xffffffff ^ mask)))"
}

ipv4_network_cidr() {
  local name=$1 cidr=$2 network prefix
  read -r network _ < <(ipv4_cidr_range "$name" "$cidr")
  prefix=${cidr#*/}
  printf '%d.%d.%d.%d/%d\n' \
    "$(((network >> 24) & 255))" \
    "$(((network >> 16) & 255))" \
    "$(((network >> 8) & 255))" \
    "$((network & 255))" \
    "$prefix"
}

cidr_ranges_overlap() {
  (($1 <= $4 && $3 <= $2))
}

validate_cluster_cidrs() {
  local pod_start pod_end service_start service_end provider_start provider_end provider_cidr

  read -r pod_start pod_end < <(ipv4_cidr_range POD_CIDR "${POD_CIDR:-}")
  read -r service_start service_end < <(ipv4_cidr_range SERVICE_CIDR "${SERVICE_CIDR:-}")
  ! cidr_ranges_overlap "$pod_start" "$pod_end" "$service_start" "$service_end" || \
    die "POD_CIDR and SERVICE_CIDR must not overlap"

  while IFS= read -r provider_cidr; do
    read -r provider_start provider_end < <(ipv4_cidr_range "provider network" "$provider_cidr")
    ! cidr_ranges_overlap "$pod_start" "$pod_end" "$provider_start" "$provider_end" || \
      die "POD_CIDR overlaps provider network $provider_cidr"
    ! cidr_ranges_overlap "$service_start" "$service_end" "$provider_start" "$provider_end" || \
      die "SERVICE_CIDR overlaps provider network $provider_cidr"
  done < <(awk -F'"' '$1 ~ /^(network_cidr|subnet_cidr|[[:space:]]*cloud_init_ip)[[:space:]]*=/ { print $2 }' \
    "$repo_root/terraform/proxmox/environment.tfvars" "$repo_root/terraform/hetzner/environment.tfvars")
}

load_control_repository() {
  local owner
  if [[ -z "${CONTROL_REPOSITORY:-}" ]]; then
    need_command gh
    CONTROL_REPOSITORY=$(cd "$repo_root" && gh repo view --json nameWithOwner --jq .nameWithOwner)
  fi
  [[ "$CONTROL_REPOSITORY" == */* ]] || die "CONTROL_REPOSITORY must be OWNER/REPOSITORY"
  owner=${CONTROL_REPOSITORY%%/*}
  ARC_RUNNER_IMAGE="ghcr.io/${owner,,}/github-runners-ubuntu-24.04@$ARC_RUNNER_IMAGE_DIGEST"
}

load_allowed_accounts() {
  local raw_entry account normalized account_csv
  local -a raw_entries=()
  local -A seen=()

  load_control_repository
  ALLOWED_ACCOUNT_LIST=()
  account_csv=${ALLOWED_ACCOUNTS:-}
  if [[ -n "$account_csv" ]]; then
    IFS=',' read -r -a raw_entries <<< "$account_csv"
  fi

  for raw_entry in "${raw_entries[@]}"; do
    account=${raw_entry#"${raw_entry%%[![:space:]]*}"}
    account=${account%"${account##*[![:space:]]}"}
    [[ "$account" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,38}$ ]] && \
      [[ "$account" != *- ]] || die "invalid account in ALLOWED_ACCOUNTS: $account"

    normalized=${account,,}
    [[ -z "${seen[$normalized]:-}" ]] || die "duplicate account in ALLOWED_ACCOUNTS: $account"
    seen[$normalized]=1
    ALLOWED_ACCOUNT_LIST+=("$account")
  done

  [[ "${#ALLOWED_ACCOUNT_LIST[@]}" -gt 0 ]] || die "ALLOWED_ACCOUNTS must contain at least one account"
}

canonical_allowed_account() {
  local requested=$1
  local account

  load_allowed_accounts
  for account in "${ALLOWED_ACCOUNT_LIST[@]}"; do
    if [[ "${account,,}" == "${requested,,}" ]]; then
      printf '%s' "$account"
      return 0
    fi
  done
  return 1
}

load_scale_set_records() {
  local values_file profile github_url target account normalized scale_set secret_name scope runner_group min_runners
  local -A configured_targets=()
  local control_scale_set=false

  load_allowed_accounts
  SCALE_SET_RECORDS=()

  while IFS= read -r values_file; do
    "$repo_root/.tools/ansible/bin/python" -c \
      'import sys, yaml; assert isinstance(yaml.safe_load(open(sys.argv[1])), dict)' \
      "$values_file" 2>/dev/null || die "invalid YAML in $values_file"
    github_url=$(awk '$1 == "githubConfigUrl:" { print $2 }' "$values_file")
    [[ "$github_url" != current-repository ]] || github_url="https://github.com/$CONTROL_REPOSITORY"
    scale_set=$(awk '$1 == "runnerScaleSetName:" { print $2 }' "$values_file")
    secret_name=$(awk '$1 == "githubConfigSecret:" { print $2 }' "$values_file")
    [[ "$github_url" == https://github.com/* ]] || die "invalid githubConfigUrl in $values_file"
    target=${github_url#https://github.com/}
    target=${target%/}
    account=${target%%/*}
    if [[ "$target" == */* ]]; then
      scope=repository
      [[ "$target" != */*/* ]] || die "invalid repository target in $values_file: $target"
    else
      scope=organization
    fi
    [[ -n "$scale_set" && -n "$secret_name" ]] || die "missing scale-set fields in $values_file"

    profile=$(basename -- "$values_file")
    profile=${profile#values-}
    profile=${profile%.yaml}
    [[ "$profile" =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "invalid scale-set profile: $profile"
    [[ "$profile" != systems ]] || die "reserved scale-set profile: $profile"
    if [[ "$profile" == control ]]; then
      [[ "$target" == "$CONTROL_REPOSITORY" && "$scale_set" == arc-control-runners ]] || \
        die "$values_file must target current-repository as arc-control-runners"
      min_runners=$(awk '$1 == "minRunners:" { print $2 }' "$values_file")
      [[ "$min_runners" == 0 ]] || die "$values_file must set minRunners to 0"
      control_scale_set=true
    fi

    runner_group=$(awk '$1 == "runnerGroup:" { print $2 }' "$values_file")
    if [[ "$scope" == organization ]]; then
      [[ "$runner_group" == "$hardened_runner_group" ]] || \
        die "$values_file must use hardened runner group $hardened_runner_group"
    else
      [[ -z "$runner_group" ]] || die "$values_file cannot set a runner group for a repository"
    fi

    if ! canonical_allowed_account "$account" >/dev/null; then
      die "$values_file targets $account, which is not in ALLOWED_ACCOUNTS"
    fi
    account=$(canonical_allowed_account "$account")
    normalized=${target,,}
    [[ -z "${configured_targets[$normalized]:-}" ]] || die "multiple scale-set files target $target"
    configured_targets[$normalized]=1
    SCALE_SET_RECORDS+=("$account|$target|$scope|arc-$profile|$scale_set|$secret_name|$values_file")
  done < <(find "$repo_root/config" -maxdepth 1 -type f -name 'values-*.yaml' -print | sort)

  [[ "$control_scale_set" == true ]] || die "config/values-control.yaml is required"

}

load_app_credentials() {
  local credentials_file=${RUNNER_SECRETS_FILE:-$repo_root/secrets/apps.env}
  if [[ -f "$credentials_file" ]]; then
    # shellcheck disable=SC1090
    source "$credentials_file"
  elif [[ -z "${GITHUB_APP_ID:-}" ]]; then
    die "missing $credentials_file and GITHUB_APP_ID is not present in the environment"
  fi

  : "${GITHUB_APP_ID:?GITHUB_APP_ID is required}"
  [[ "$GITHUB_APP_ID" =~ ^[0-9]+$ ]] || die "GITHUB_APP_ID must be numeric"

  if [[ -n "${GITHUB_APP_PRIVATE_KEY:-}" ]]; then
    GITHUB_APP_PEM=$(mktemp "${TMPDIR:-/tmp}/github-runners-app.XXXXXX.pem")
    GITHUB_APP_PEM_TEMP=$GITHUB_APP_PEM
    chmod 0600 "$GITHUB_APP_PEM"
    printf '%s\n' "$GITHUB_APP_PRIVATE_KEY" > "$GITHUB_APP_PEM"
    unset GITHUB_APP_PRIVATE_KEY
  else
    : "${GITHUB_APP_PEM:?GITHUB_APP_PEM or GITHUB_APP_PRIVATE_KEY is required}"

    if [[ "$GITHUB_APP_PEM" != /* ]]; then
      GITHUB_APP_PEM="$repo_root/$GITHUB_APP_PEM"
    fi
  fi
  [[ -f "$GITHUB_APP_PEM" ]] || die "GitHub App PEM not found: $GITHUB_APP_PEM"
}

base64url() {
  openssl base64 -A | tr '+/' '-_' | tr -d '='
}

github_app_jwt() {
  local issued_at expires_at header payload unsigned_token signature

  issued_at=$(($(date +%s) - 60))
  expires_at=$((issued_at + 540))
  header=$(printf '%s' '{"alg":"RS256","typ":"JWT"}' | base64url)
  payload=$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' \
    "$issued_at" "$expires_at" "$GITHUB_APP_ID" | base64url)
  unsigned_token="${header}.${payload}"
  signature=$(printf '%s' "$unsigned_token" | \
    openssl dgst -sha256 -sign "$GITHUB_APP_PEM" | base64url)
  printf '%s.%s' "$unsigned_token" "$signature"
}

github_app_installations() {
  local app_jwt page response count
  app_jwt=$(github_app_jwt)
  {
    for ((page = 1; ; page++)); do
      response=$(curl -fsSL \
        -H 'Accept: application/vnd.github+json' \
        -H "Authorization: Bearer $app_jwt" \
        -H "X-GitHub-Api-Version: $GITHUB_API_VERSION" \
        "https://api.github.com/app/installations?per_page=100&page=$page")
      jq -c '.[]' <<< "$response"
      count=$(jq 'length' <<< "$response")
      ((count == 100)) || break
    done
  } | jq -s '.'
}

github_app_installation_id() {
  local account=$1
  local suspension_mode=${2:-active}
  local selection count
  local -a installation_ids=()

  if [[ "$suspension_mode" == any ]]; then
    selection='.[] | select((.account.login | ascii_downcase) == ($account | ascii_downcase)) | .id'
  else
    selection='.[] | select((.account.login | ascii_downcase) == ($account | ascii_downcase) and .suspended_at == null) | .id'
  fi

  mapfile -t installation_ids < <(github_app_installations | \
    jq -r --arg account "$account" "$selection")
  count=${#installation_ids[@]}
  [[ "$count" -eq 1 ]] || die "expected one $suspension_mode installation for $account; found $count"
  printf '%s' "${installation_ids[0]}"
}

github_app_installation_token() {
  local installation_id=$1 app_jwt
  app_jwt=$(github_app_jwt)
  curl -fsSL --request POST \
    -H 'Accept: application/vnd.github+json' \
    -H "Authorization: Bearer $app_jwt" \
    -H "X-GitHub-Api-Version: $GITHUB_API_VERSION" \
    "https://api.github.com/app/installations/$installation_id/access_tokens" | jq -er .token
}

installation_has_repository() {
  local installation_id=$1 target=$2 token page response count
  token=$(github_app_installation_token "$installation_id")
  for ((page = 1; ; page++)); do
    response=$(curl -fsSL \
      -H 'Accept: application/vnd.github+json' \
      -H "Authorization: Bearer $token" \
      -H "X-GitHub-Api-Version: $GITHUB_API_VERSION" \
      "https://api.github.com/installation/repositories?per_page=100&page=$page")
    if jq -e --arg target "$target" \
        '.repositories[] | select((.full_name | ascii_downcase) == ($target | ascii_downcase))' \
        <<< "$response" >/dev/null; then
      unset token
      return 0
    fi
    count=$(jq '.repositories | length' <<< "$response")
    ((count == 100)) || break
  done
  unset token
  return 1
}

wait_for_ssh() {
  local target=$1
  local attempts=${2:-30}
  local attempt

  for ((attempt = 1; attempt <= attempts; attempt++)); do
    if ssh "${ssh_options[@]}" "$target" true >/dev/null 2>&1; then
      return 0
    fi
    sleep 4
  done

  die "SSH did not become ready: $target"
}

configure_github() {
  local account account_type organization group_id
  need_command gh
  gh auth status >/dev/null
  load_allowed_accounts
  for account in "${ALLOWED_ACCOUNT_LIST[@]}"; do
    account_type=$(gh api "/users/$account" --jq .type)
    if [[ "$account_type" != Organization ]]; then
      log "skipping runner-group configuration for personal account $account"
      continue
    fi
    organization=$account
    group_id=$(gh api --paginate "/orgs/$organization/actions/runner-groups?per_page=100" \
      --jq ".runner_groups[] | select(.name == \"$hardened_runner_group\") | .id" | head -n1)
    if [[ -z "$group_id" ]]; then
      log "creating $organization/$hardened_runner_group"
      gh api --method POST "/orgs/$organization/actions/runner-groups" \
        --raw-field name="$hardened_runner_group" --raw-field visibility=all \
        -F allows_public_repositories=false >/dev/null
    else
      log "reconciling $organization/$hardened_runner_group"
      gh api --method PATCH "/orgs/$organization/actions/runner-groups/$group_id" \
        --raw-field name="$hardened_runner_group" --raw-field visibility=all \
        -F allows_public_repositories=false >/dev/null
    fi
  done
  log "organization runner groups are private-repository-only"
}

import_app_secret() {
  local namespace=$1 secret_name=$2 installation_id=$3
  log "updating the GitHub App credential in $namespace"
  ssh "${ssh_options[@]}" "$RUNNER_HOST" \
    "set -Eeuo pipefail
     kubectl create namespace '$namespace' --dry-run=client -o yaml | kubectl apply -f -
     kubectl label namespace '$namespace' app.kubernetes.io/part-of=arc app.kubernetes.io/managed-by=github-runners-arc --overwrite
     umask 077
     key_file=\$(mktemp /run/ensombl-runners.XXXXXX.pem)
     trap 'rm -f \"\$key_file\"' EXIT
     tee \"\$key_file\" >/dev/null
     kubectl create secret generic '$secret_name' --namespace '$namespace' \
       --from-literal=github_app_id='$GITHUB_APP_ID' \
       --from-literal=github_app_installation_id='$installation_id' \
       --from-file=github_app_private_key=\"\$key_file\" \
       --dry-run=client -o yaml | kubectl apply -f -" < "$GITHUB_APP_PEM"
}

verify_installation_access() {
  local account=$1 target=$2 scope=$3 installation_id=$4 required_permission installation
  [[ "$scope" == organization ]] && required_permission=organization_self_hosted_runners || required_permission=administration
  installation=$(github_app_installations | jq -c --arg account "$account" \
    --argjson installation_id "$installation_id" \
    '.[] | select(.id == $installation_id and (.account.login | ascii_downcase) == ($account | ascii_downcase) and .suspended_at == null)')
  [[ -n "$installation" ]] || die "no active GitHub App installation found for $account"
  [[ $(jq -r --arg permission "$required_permission" '.permissions[$permission] // "none"' <<< "$installation") == write ]] || \
    die "$account requires GitHub App $required_permission permission set to write"
  if [[ "$scope" == repository ]] && ! installation_has_repository "$installation_id" "$target"; then
    die "GitHub App installation for $account cannot access $target"
  fi
}

preflight_github() {
  local record account target scope namespace scale_set secret_name values_file installation_id
  load_app_credentials
  load_scale_set_records
  VERIFIED_SCALE_SET_RECORDS=()
  for record in "${SCALE_SET_RECORDS[@]}"; do
    IFS='|' read -r account target scope namespace scale_set secret_name values_file <<< "$record"
    installation_id=$(github_app_installation_id "$account")
    verify_installation_access "$account" "$target" "$scope" "$installation_id"
    VERIFIED_SCALE_SET_RECORDS+=("$record|$installation_id")
  done
  log "GitHub App installations and repository access passed"
}

install_scale_sets() {
  local record account target scope namespace scale_set registered_scale_set secret_name values_file installation_id
  local values_name
  local -a desired_releases=()
  for command in ssh curl jq openssl; do need_command "$command"; done
  [[ "$ARC_RUNNER_IMAGE" == *@sha256:* ]] || die "ARC runner image must be digest-pinned"
  [[ "${#VERIFIED_SCALE_SET_RECORDS[@]}" -gt 0 ]] || die "GitHub App preflight was not run"
  wait_for_ssh "$RUNNER_HOST" 10
  ssh "${ssh_options[@]}" "$RUNNER_HOST" 'install -d -m 0700 /root/arc'

  for record in "${VERIFIED_SCALE_SET_RECORDS[@]}"; do
    IFS='|' read -r account target scope namespace scale_set secret_name values_file installation_id <<< "$record"
    registered_scale_set="$scale_set-$platform"
    import_app_secret "$namespace" "$secret_name" "$installation_id"
    values_name=$(basename -- "$values_file")
    ssh "${ssh_options[@]}" "$RUNNER_HOST" \
      "umask 077; cat > '/root/arc/$values_name'" < "$values_file"
    log "reconciling scale set $scale_set for $target"
    ssh "${ssh_options[@]}" "$RUNNER_HOST" bash -s -- \
      "$scale_set" "$ARC_CHART_VERSION" "$namespace" "/root/arc/$values_name" \
      "$registered_scale_set" "arc-platform-$platform" "https://github.com/$target" \
      "$ARC_RUNNER_IMAGE" <<'REMOTE'
set -Eeuo pipefail
current_scale_set=$(helm get values "$1" -n "$3" --all -o json 2>/dev/null | jq -r '.runnerScaleSetName // empty' || true)
if [[ -n "$current_scale_set" && "$current_scale_set" != "$5" ]] && \
    kubectl get autoscalingrunnerset.actions.github.com "$current_scale_set" -n "$3" >/dev/null 2>&1; then
  kubectl patch autoscalingrunnerset.actions.github.com "$current_scale_set" -n "$3" \
    --type merge -p '{"spec":{"minRunners":0,"maxRunners":0}}' >/dev/null
  current=1
  for attempt in $(seq 1 360); do
    current=$(kubectl get autoscalingrunnerset.actions.github.com "$current_scale_set" -n "$3" \
      -o jsonpath='{.status.currentRunners}')
    [[ "${current:-0}" -eq 0 ]] && break
    sleep 5
  done
  [[ "${current:-0}" -eq 0 ]] || { echo "runner jobs did not drain: $3/$current_scale_set" >&2; exit 1; }
fi
helm upgrade --install "$1" \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
  --version "$2" --namespace "$3" --values "$4" \
  --set-string "runnerScaleSetName=$5" \
  --set-string "githubConfigUrl=$7" \
  --set-string "template.spec.containers[0].name=runner" \
  --set-string "template.spec.containers[0].image=$8" \
  --set-json 'template.spec.containers[0].command=["/home/runner/run.sh"]' \
  --set-json "scaleSetLabels=[\"$1\",\"$6\"]" \
  --wait --timeout 5m
REMOTE
    desired_releases+=("$namespace/$scale_set")
  done

  ssh "${ssh_options[@]}" "$RUNNER_HOST" bash -s -- "${desired_releases[@]}" <<'REMOTE'
set -Eeuo pipefail
declare -A desired=() desired_namespaces=()
for record in "$@"; do desired["$record"]=1; desired_namespaces["${record%%/*}"]=1; done
namespace_list=$(kubectl get ns -o json | jq -r '.items[] | select(
  .metadata.labels["app.kubernetes.io/managed-by"] == "github-runners-arc" or
  .metadata.labels["app.kubernetes.io/part-of"] == "arc") | .metadata.name')
mapfile -t namespaces < <(printf '%s' "$namespace_list")
for namespace in "${namespaces[@]}"; do
  release_list=$(helm list -n "$namespace" -q)
  mapfile -t releases < <(printf '%s' "$release_list")
  for release in "${releases[@]}"; do
    [[ -n "${desired[$namespace/$release]:-}" ]] && continue
    scale_set=$(helm get values "$release" -n "$namespace" --all -o json | jq -r '.runnerScaleSetName')
    if kubectl get autoscalingrunnerset.actions.github.com "$scale_set" -n "$namespace" >/dev/null 2>&1; then
      kubectl patch autoscalingrunnerset.actions.github.com "$scale_set" -n "$namespace" \
        --type merge -p '{"spec":{"minRunners":0,"maxRunners":0}}' >/dev/null
      for attempt in $(seq 1 360); do
        current=$(kubectl get autoscalingrunnerset.actions.github.com "$scale_set" -n "$namespace" \
          -o jsonpath='{.status.currentRunners}')
        [[ "${current:-0}" -eq 0 ]] && break
        sleep 5
      done
      [[ "${current:-0}" -eq 0 ]] || { echo "runner jobs did not drain: $namespace/$release" >&2; exit 1; }
    fi
    helm uninstall "$release" -n "$namespace" --wait --timeout 5m
  done
  remaining_releases=$(helm list -n "$namespace" -q)
  [[ -n "${desired_namespaces[$namespace]:-}" || -n "$remaining_releases" ]] || \
    kubectl delete ns "$namespace" --wait --timeout=5m
done
REMOTE

  for record in "${VERIFIED_SCALE_SET_RECORDS[@]}"; do
    IFS='|' read -r account target scope namespace scale_set secret_name values_file installation_id <<< "$record"
    registered_scale_set="$scale_set-$platform"
    ssh "${ssh_options[@]}" "$RUNNER_HOST" bash -s -- "$registered_scale_set" <<'REMOTE'
set -Eeuo pipefail
for attempt in $(seq 1 60); do
  [[ $(kubectl get pod -n arc-systems -l "actions.github.com/scale-set-name=$1" -o name | wc -l) -gt 0 ]] && break
  sleep 2
done
kubectl wait --for=condition=Ready pod -n arc-systems \
  --selector "actions.github.com/scale-set-name=$1" --timeout=120s
REMOTE
  done
  log "allowlisted runner scale sets are registered"
}

drain_and_remove_scale_sets() {
  local primary=$1
  log "draining $platform runner scale sets"
  ssh "${ssh_options[@]}" "root@$primary" bash -s <<'REMOTE'
set -Eeuo pipefail
namespace_list=$(kubectl get ns -o json | jq -r '.items[] | select(
  .metadata.labels["app.kubernetes.io/managed-by"] == "github-runners-arc" or
  .metadata.labels["app.kubernetes.io/part-of"] == "arc") | .metadata.name')
mapfile -t namespaces < <(printf '%s' "$namespace_list")
for namespace in "${namespaces[@]}"; do
  scale_set_list=$(kubectl get autoscalingrunnersets.actions.github.com -n "$namespace" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
  mapfile -t scale_sets < <(printf '%s' "$scale_set_list")
  for scale_set in "${scale_sets[@]}"; do
    kubectl patch autoscalingrunnerset.actions.github.com "$scale_set" -n "$namespace" \
      --type merge -p '{"spec":{"minRunners":0,"maxRunners":0}}' >/dev/null
  done
done

for attempt in $(seq 1 360); do
  current=$(kubectl get autoscalingrunnersets.actions.github.com -A -o json | \
    jq '[.items[].status.currentRunners // 0] | add // 0')
  [[ "$current" -eq 0 ]] && break
  sleep 5
done
[[ "$current" -eq 0 ]] || { echo 'runner jobs did not drain within 30 minutes' >&2; exit 1; }

for namespace in "${namespaces[@]}"; do
  release_list=$(helm list -n "$namespace" -q)
  mapfile -t releases < <(printf '%s' "$release_list")
  for release in "${releases[@]}"; do
    helm uninstall "$release" -n "$namespace" --wait --timeout 5m
  done
done
REMOTE
}

manage_installation() {
  local action=${1:-status} target=${2:-} confirmation=${3:-}
  local account installation_id app_jwt api_url
  local -a headers
  load_app_credentials
  account=$(canonical_allowed_account "$target") || \
    die "usage: ./runnerctl access {status|suspend|resume|uninstall} ACCOUNT [--confirm-uninstall]"
  installation_id=$(github_app_installation_id "$account" any)
  app_jwt=$(github_app_jwt)
  api_url="https://api.github.com/app/installations/${installation_id}"
  headers=(-H 'Accept: application/vnd.github+json' -H "Authorization: Bearer $app_jwt" -H "X-GitHub-Api-Version: $GITHUB_API_VERSION")
  case "$action" in
    status) curl -fsSL "${headers[@]}" "$api_url" | jq '{account: .account.login, suspended_at, permissions}' ;;
    suspend) curl -fsSL -X PUT "${headers[@]}" "$api_url/suspended"; log "$account suspended" ;;
    resume) curl -fsSL -X DELETE "${headers[@]}" "$api_url/suspended"; log "$account resumed" ;;
    uninstall)
      [[ "$confirmation" == --confirm-uninstall ]] || die "uninstall requires --confirm-uninstall"
      curl -fsSL -X DELETE "${headers[@]}" "$api_url"; log "$account uninstalled"
      ;;
    *) die "unknown access action: $action" ;;
  esac
}
