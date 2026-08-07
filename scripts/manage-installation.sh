#!/usr/bin/env bash

script_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=lib.sh
source "$script_dir/lib.sh"

need_command curl
need_command jq
need_command openssl
load_app_credentials

action=${1:-status}
target=${2:-}
confirmation=${3:-}

account=$(canonical_allowed_account "$target") || \
  die "usage: $0 {status|suspend|resume|uninstall} {allowed-account} [--confirm-uninstall]"

installation_id=$(github_app_installation_id "$account" any)
app_jwt=$(github_app_jwt)
api_url="https://api.github.com/app/installations/${installation_id}"
headers=(
  -H 'Accept: application/vnd.github+json'
  -H "Authorization: Bearer $app_jwt"
  -H "X-GitHub-Api-Version: $GITHUB_API_VERSION"
)

case "$action" in
  status)
    curl -fsSL "${headers[@]}" "$api_url" |
      jq '{id, account: .account.login, app_slug, suspended_at, permissions}'
    ;;
  suspend)
    log "suspending Ensombl Runners access to $account"
    curl -fsSL --request PUT "${headers[@]}" "$api_url/suspended"
    log "$account installation suspended"
    ;;
  resume)
    log "resuming Ensombl Runners access to $account"
    curl -fsSL --request DELETE "${headers[@]}" "$api_url/suspended"
    log "$account installation resumed"
    ;;
  uninstall)
    [[ "$confirmation" == --confirm-uninstall ]] || \
      die "uninstall is permanent; rerun with --confirm-uninstall or use suspend"
    log "uninstalling Ensombl Runners from $account"
    curl -fsSL --request DELETE "${headers[@]}" "$api_url"
    log "$account installation uninstall accepted"
    ;;
  *)
    die "unknown action: $action"
    ;;
esac
