#!/usr/bin/env bash

set -Eeuo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)

# shellcheck source=../versions.env
source "$repo_root/versions.env"
# shellcheck source=../config/deployment.env
source "$repo_root/config/deployment.env"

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

load_allowed_accounts() {
  local raw_entry account normalized
  local -a raw_entries=()
  local -A seen=()

  ALLOWED_ACCOUNT_LIST=()
  IFS=',' read -r -a raw_entries <<< "${ALLOWED_ACCOUNTS:-}"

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
  local values_file profile github_url target account normalized scale_set secret_name scope
  local allowed_account
  local -A configured_accounts=()
  local -A configured_targets=()

  load_allowed_accounts
  SCALE_SET_RECORDS=()

  while IFS= read -r values_file; do
    github_url=$(awk '$1 == "githubConfigUrl:" { print $2 }' "$values_file")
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

    if ! canonical_allowed_account "$account" >/dev/null; then
      die "$values_file targets $account, which is not in ALLOWED_ACCOUNTS"
    fi
    account=$(canonical_allowed_account "$account")
    normalized=${target,,}
    [[ -z "${configured_targets[$normalized]:-}" ]] || die "multiple scale-set files target $target"
    configured_targets[$normalized]=1
    configured_accounts[${account,,}]=1
    SCALE_SET_RECORDS+=("$account|$target|$scope|arc-$profile|$scale_set|$secret_name|$values_file")
  done < <(find "$repo_root/config" -maxdepth 1 -type f -name 'values-*.yaml' -print | sort)

  for allowed_account in "${ALLOWED_ACCOUNT_LIST[@]}"; do
    normalized=${allowed_account,,}
    [[ -n "${configured_accounts[$normalized]:-}" ]] || \
      die "ALLOWED_ACCOUNTS includes $allowed_account but no config/values-*.yaml file targets it"
  done
}

load_app_credentials() {
  local credentials_file=${RUNNER_SECRETS_FILE:-$repo_root/secrets/apps.env}
  [[ -f "$credentials_file" ]] || die "missing $credentials_file; copy secrets/apps.env.example and fill it in"

  # shellcheck disable=SC1090
  source "$credentials_file"

  : "${GITHUB_APP_ID:?GITHUB_APP_ID is required}"
  : "${GITHUB_APP_PEM:?GITHUB_APP_PEM is required}"

  [[ "$GITHUB_APP_ID" =~ ^[0-9]+$ ]] || die "GITHUB_APP_ID must be numeric"

  if [[ "$GITHUB_APP_PEM" != /* ]]; then
    GITHUB_APP_PEM="$repo_root/$GITHUB_APP_PEM"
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
  local app_jwt
  app_jwt=$(github_app_jwt)
  curl -fsSL \
    -H 'Accept: application/vnd.github+json' \
    -H "Authorization: Bearer $app_jwt" \
    -H "X-GitHub-Api-Version: $GITHUB_API_VERSION" \
    'https://api.github.com/app/installations?per_page=100'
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
