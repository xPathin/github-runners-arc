#!/usr/bin/env bash

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "$script_dir/lib.sh"

need_command gh
gh auth status >/dev/null
load_allowed_accounts

ensure_runner_group() {
  local organization=$1
  local group_id

  group_id=$(gh api "/orgs/$organization/actions/runner-groups" \
    --jq ".runner_groups[] | select(.name == \"$RUNNER_GROUP\") | .id" | head -n1)

  if [[ -z "$group_id" ]]; then
    log "creating $organization/$RUNNER_GROUP"
    gh api --method POST "/orgs/$organization/actions/runner-groups" \
      --raw-field name="$RUNNER_GROUP" \
      --raw-field visibility=all \
      -F allows_public_repositories=false \
      --jq '{id,name,visibility,allows_public_repositories}'
  else
    log "reconciling $organization/$RUNNER_GROUP"
    gh api --method PATCH "/orgs/$organization/actions/runner-groups/$group_id" \
      --raw-field name="$RUNNER_GROUP" \
      --raw-field visibility=all \
      -F allows_public_repositories=false \
      --jq '{id,name,visibility,allows_public_repositories}'
  fi
}

for account in "${ALLOWED_ACCOUNT_LIST[@]}"; do
  account_type=$(gh api "/users/$account" --jq .type)
  if [[ "$account_type" == Organization ]]; then
    ensure_runner_group "$account"
  else
    log "skipping runner-group configuration for personal account $account"
  fi
done

log "organization runner groups are ready and public repositories are disabled"
