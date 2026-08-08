# GitHub ARC runners

Ephemeral GitHub Actions runners on Proxmox or Hetzner. OpenTofu creates
machines; Ansible installs k3s; ARC creates one Docker runner pod per job.
Runner pods use the pinned Ubuntu 24.04 image built by this repository.

## Use

On a Linux x86_64 workstation, install `aws`, `bash`, `bws`, `curl`, `gh`, `git`,
`jq`, `just`, `nc`, `openssl`,
`python3` with venv support (`python3-venv` on Debian/Ubuntu), `rg`,
`ssh`, and `unzip`, then:

Add each operator's public key to `config/authorized_keys`. Load a matching
private key in the SSH agent, then:

```bash
gh auth login --scopes admin:org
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

## Runner image

ARC pulls the runner image anonymously, so its GHCR package must be public.
Under a new repository owner, run the **Runner image** workflow, make the
`github-runners-ubuntu-24.04` package public, then copy its published digest to
`ARC_RUNNER_IMAGE_DIGEST` in `versions.sh` before setup.

## GitHub App

Create `Ensombl Runners` with webhooks disabled and these write permissions:

- Repository: Administration
- Organization: Self-hosted runners

Allow installation by any account. Install it on every account listed in
`ALLOWED_ACCOUNTS`. For personal accounts, grant access only to repositories
that need runners.

`.env` contains the App ID and account allowlist. Installation IDs are
discovered.

## Secrets

Use Bitwarden project `github-runners-arc` and machine account
`github-runners-operator`. Store only needed keys:

```text
GITHUB_APP_PRIVATE_KEY
PROXMOX_VE_API_TOKEN
PROXMOX_WIREGUARD_CONFIG
HCLOUD_TOKEN
AWS_ACCESS_KEY_ID
AWS_SECRET_ACCESS_KEY
AWS_SSE_CUSTOMER_KEY
```

Set the Bitwarden machine token as `BWS_ACCESS_TOKEN` in `.env`.

## Remote state

`STATE_BACKEND=local` supports a single-workstation bootstrap. A new deployment
may instead start directly with S3. Keep `STATE_S3_KEY_PREFIX` unchanged:

1. In Hetzner project, open **Object Storage → Create Bucket**.
2. Select Nuremberg, choose a unique bucket name, and set visibility to
   **Private**.
3. Open **Security → S3 Credentials → Generate credentials** and use
   description `github-runners-state`.
4. Before closing the credential window, create these secrets in Bitwarden
   project `github-runners-arc`:

| Hetzner value | Bitwarden key |
| --- | --- |
| Access key | `AWS_ACCESS_KEY_ID` |
| Secret key | `AWS_SECRET_ACCESS_KEY` |
| Output of `openssl rand -base64 32` | `AWS_SSE_CUSTOMER_KEY` |

The Hetzner secret key cannot be shown again. After saving all three values,
set `.env`:

```bash
STATE_BACKEND=s3
STATE_S3_BUCKET=your-unique-bucket-name
STATE_S3_REGION=nbg1
STATE_S3_ENDPOINT=https://nbg1.your-objectstorage.com
STATE_S3_KEY_PREFIX=github-runners-arc
STATE_S3_USE_PATH_STYLE=false
STATE_S3_REQUIRE_SSE_C=true
```

Next setup migrates local state and verifies versioning and locking.

## Providers

Proxmox settings live in `terraform/proxmox/environment.tfvars`. Key-only root
SSH must work to the Proxmox host. Setup creates a dedicated `github-runners`
pool and scopes the API identity to it and the configured datastores.

For Hetzner:

1. Create project `github-runners`.
2. Open **Security → API Tokens → Generate API token**.
3. Use description `github-runners-opentofu` and permission **Read & Write**.
4. Before closing the window, create Bitwarden secret `HCLOUD_TOKEN` with the
   displayed token.
5. Complete **Remote state** above.
6. Run `just setup --hetzner`.

The Hetzner firewall permits port 22 from any address. SSH remains root,
public-key-only, using `config/authorized_keys`.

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
current repository        arc-control-runners
```

## GitHub App access

```bash
./runnerctl access status CargoClaimSolutions
./runnerctl access suspend CargoClaimSolutions
./runnerctl access resume CargoClaimSolutions
./runnerctl access uninstall CargoClaimSolutions --confirm-uninstall
```

Organization runners are private-repository-only. The control runner deliberately
serves this public repository's manual smoke workflow; do not add pull-request
triggers or run untrusted code on it.
