# GitHub ARC runners

Ephemeral GitHub Actions runners on Proxmox or Hetzner. OpenTofu creates
machines; Ansible installs k3s; ARC creates one Docker runner pod per job.

## Use

Install `aws`, `bash`, `bws`, `curl`, `gh`, `jq`, `just`, `openssl`,
`secret-tool`, and `ssh`, then:

```bash
gh auth login
ssh-add
cp .env.example .env
just validate
```

Set up only the provider being managed:

```bash
just setup --proxmox
just setup --hetzner
```

Each setup reconciles infrastructure, runs one job on that provider, then
checks that runners return to zero.

## GitHub App

Create `Ensombl Runners` with webhooks disabled and these write permissions:

- Repository: Administration
- Organization: Self-hosted runners

Allow installation by any account. Install it on `CargoClaimSolutions`,
`ensombl`, and `xPathin`; limit `xPathin` to `github-runners-arc`.

`.env` contains the App ID and account allowlist. Installation IDs are found
automatically.

## Secrets

Use Bitwarden project `github-runners-arc` and machine account
`github-runners-operator`. Store only needed keys:

```text
GITHUB_APP_PRIVATE_KEY
PROXMOX_VE_API_TOKEN
HCLOUD_TOKEN
AWS_ACCESS_KEY_ID
AWS_SECRET_ACCESS_KEY
AWS_SSE_CUSTOMER_KEY
```

Store the machine token in the workstation keyring:

```bash
read -rsp 'Bitwarden token: ' BWS_ACCESS_TOKEN
printf '%s' "$BWS_ACCESS_TOKEN" | secret-tool store \
  --label='GitHub runners Bitwarden access' \
  application github-runners-arc key BWS_ACCESS_TOKEN
unset BWS_ACCESS_TOKEN
```

## State

`STATE_BACKEND=local` is for first bootstrap only. Before another operator or
provider is added, create a private versioned S3-compatible bucket and set:

```bash
STATE_BACKEND=s3
STATE_S3_BUCKET=xpathin-github-runners-state
STATE_S3_REGION=nbg1
STATE_S3_ENDPOINT=https://nbg1.your-objectstorage.com
STATE_S3_KEY_PREFIX=github-runners-arc
STATE_S3_USE_PATH_STYLE=false
STATE_S3_REQUIRE_SSE_C=true
```

Store bucket credentials and `openssl rand -base64 32` output under the
`AWS_*` keys above. Next setup migrates local state and verifies versioning and
locking.

## Providers

Proxmox settings live in `terraform/proxmox/environment.tfvars`. Key-only root
SSH must work to the Proxmox host. No inbound application ports are needed.

For Hetzner:

1. Create project `github-runners`.
2. Create API token `github-runners-opentofu` and store it as `HCLOUD_TOKEN`.
3. Add Object Storage credentials as the `AWS_*` secrets above.
4. Replace the example SSH CIDR in `terraform/hetzner/environment.tfvars`.
5. Run `just setup --hetzner`.

## Move providers

Both may run together. Move only after target setup passes:

```bash
just setup --hetzner
just destroy --proxmox --confirm
```

Workflow labels stay stable:

```text
CargoClaimSolutions       arc-freightclaims-runners
ensombl                   arc-ensombl-runners
xPathin/github-runners-arc arc-xpathin-runners
```

## GitHub App access

```bash
./runnerctl access status CargoClaimSolutions
./runnerctl access suspend CargoClaimSolutions
./runnerctl access resume CargoClaimSolutions
./runnerctl access uninstall CargoClaimSolutions --confirm-uninstall
```

Runners are privileged Docker-in-Docker pods. Do not expose them to public
repositories or give runner jobs production credentials.
