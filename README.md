# GitHub ARC runners

Ephemeral GitHub Actions runners on Proxmox or Hetzner Cloud. OpenTofu creates
the machines, Ansible configures Debian and k3s, and GitHub Actions Runner
Controller creates a fresh Docker runner pod for each job.

There are three operator commands:

```bash
just setup --proxmox
just setup --hetzner
just validate
```

To remove a platform after its jobs have drained:

```bash
just destroy --proxmox --confirm
```

`setup` also checks remote-state versioning and locking, migrates existing local
state when necessary, runs a Docker smoke workflow on the selected platform, and
verifies that its runners return to zero.

## Names to use

Use these names unless a provider requires a globally unique suffix:

| Item | Name |
| --- | --- |
| GitHub App | `Ensombl Runners` |
| Bitwarden project | `github-runners-arc` |
| Bitwarden machine account | `github-runners-operator` |
| Hetzner project | `github-runners` |
| Hetzner API token | `github-runners-opentofu` |
| Hetzner Object Storage key | `github-runners-state` |
| Hetzner bucket | `xpathin-github-runners-state` |
| SSH key | `Primary SSH Key` |
| Organization runner group | `private-runners` |

If the bucket name is unavailable, append a short random suffix. Do not rename
the Bitwarden secret keys listed below.

## 1. Install workstation tools

The workstation needs Linux, `aws`, `bash`, `bws`, `curl`, `gh`, `jq`, `just`,
`openssl`, `secret-tool`, `ssh`, and `ssh-add`.

Authenticate GitHub and load the operator key:

```bash
gh auth login
ssh-add
```

The repository bootstraps pinned OpenTofu and Ansible versions under ignored
`.tools/` on first use.

## 2. Create the GitHub App

This is already complete for the current installation. For a fresh installation:

1. In the `ensombl` organization, open **Settings → Developer settings → GitHub
   Apps → New GitHub App**.
2. Name it `Ensombl Runners`.
3. Set the homepage to
   `https://github.com/actions/actions-runner-controller`.
4. Leave callback and setup URLs empty and disable webhooks.
5. Grant **Repository permissions → Administration → Read and write**.
6. Grant **Organization permissions → Self-hosted runners → Read and write**.
7. Allow installation by any account.
8. Generate one private key under **Private keys**.
9. Install the App in `CargoClaimSolutions`, `ensombl`, and `xPathin`. For
   `xPathin`, grant only the private `github-runners-arc` repository.
10. Put the App ID in `config/deployment.env` as `GITHUB_APP_ID`.

Installation IDs are discovered automatically. `ALLOWED_ACCOUNTS` in
`config/deployment.env` is the allowlist.

## 3. Create the Bitwarden project

In Bitwarden Secrets Manager:

1. Create project `github-runners-arc`.
2. Create machine account `github-runners-operator`.
3. Give it read/write access to that project during initial setup.
4. Generate a machine access token.
5. Create the following project secrets:

| Secret key | Value |
| --- | --- |
| `GITHUB_APP_PRIVATE_KEY` | Complete GitHub App PEM contents |
| `PROXMOX_VE_API_TOKEN` | Dedicated Proxmox API token |
| `HCLOUD_TOKEN` | Hetzner read/write API token |
| `AWS_ACCESS_KEY_ID` | Object Storage access key |
| `AWS_SECRET_ACCESS_KEY` | Object Storage secret key |
| `AWS_SSE_CUSTOMER_KEY` | Output of `openssl rand -base64 32` |

Store the Bitwarden machine token in the workstation keyring, not in Git:

```bash
read -rsp 'Bitwarden machine access token: ' BWS_ACCESS_TOKEN
printf '%s' "$BWS_ACCESS_TOKEN" | secret-tool store \
  --label='GitHub runners Bitwarden access' \
  application github-runners-arc key BWS_ACCESS_TOKEN
unset BWS_ACCESS_TOKEN
```

Put the non-secret Bitwarden project UUID in `config/secrets.env`:

```bash
BWS_PROJECT_ID=00000000-0000-0000-0000-000000000000
```

After initial population, the machine account only needs read access.

## 4. Create remote state storage

In Hetzner Console:

1. Create project `github-runners`.
2. Create private Object Storage bucket `xpathin-github-runners-state`.
3. Enable deletion protection and bucket versioning.
4. Create Object Storage credentials named `github-runners-state`.
5. Store those credentials in Bitwarden under the exact `AWS_*` names above.

Set `config/state.env` for the bucket location. For Nuremberg:

```bash
STATE_BACKEND=s3
STATE_S3_BUCKET=xpathin-github-runners-state
STATE_S3_REGION=nbg1
STATE_S3_ENDPOINT=https://nbg1.your-objectstorage.com
STATE_S3_KEY_PREFIX=github-runners-arc
STATE_S3_USE_PATH_STYLE=false
STATE_S3_REQUIRE_SSE_C=true
```

The bucket stores separate `proxmox.tfstate` and `hetzner.tfstate` objects. They
must stay separate because they describe different provider resources.

## 5. Set up Proxmox

The current Proxmox values are already in
`terraform/proxmox/environment.tfvars`. For another host, change the endpoint,
storage, bridge, DNS, addresses, and node map there.

Ensure `Primary SSH Key` is loaded and key-only root SSH works to the Proxmox
host, then run:

```bash
just setup --proxmox
```

If no dedicated Proxmox API token exists, the setup creates one through the
authorized root SSH connection and stores it under ignored `secrets/` for initial
bootstrap. Move that token into Bitwarden afterward.

## 6. Set up Hetzner

In the `github-runners` Hetzner project:

1. Create read/write API token `github-runners-opentofu`.
2. Store it in Bitwarden as `HCLOUD_TOKEN`.
3. Replace the example `ssh_allowed_cidrs` in
   `terraform/hetzner/environment.tfvars` with the operator's public IPv4 `/32`.
4. Run:

```bash
just setup --hetzner
```

No inbound application ports or router forwarding are needed. ARC and runners
connect to GitHub over outbound HTTPS. SSH is key-only. Hetzner's Cloud Firewall
filters public traffic; nftables also protects the private Cloud Network, which
the Hetzner firewall does not filter.

## Moving between providers

Both platforms may run at the same time. Each has a provider-specific internal
scale-set name but exposes the same stable workflow labels:

| GitHub target | Workflow label |
| --- | --- |
| `CargoClaimSolutions` | `arc-freightclaims-runners` |
| `ensombl` | `arc-ensombl-runners` |
| `xPathin/github-runners-arc` | `arc-xpathin-runners` |

To move from Proxmox to Hetzner:

```bash
just setup --hetzner
just destroy --proxmox --confirm
```

The first command provisions Hetzner and dispatches a smoke job specifically to
Hetzner. The destroy command first drains Proxmox's scale sets, lets running jobs
finish, removes their GitHub registrations, and then deletes the platform.

Until the destroy command is run, rollback is simply:

```bash
just setup --proxmox
```

## Routine use

Workflows continue to use stable labels regardless of provider:

```yaml
jobs:
  build:
    runs-on: arc-ensombl-runners
    steps:
      - uses: actions/checkout@v4
      - run: cargo test
```

Runners use Docker-in-Docker and are privileged. Treat every workflow as
untrusted code execution and keep production credentials out of runner jobs.
Organization runner groups reject public repositories.

GitHub App access can be managed independently for each allowlisted account:

```bash
./runnerctl access status CargoClaimSolutions
./runnerctl access suspend CargoClaimSolutions
./runnerctl access resume CargoClaimSolutions
./runnerctl access uninstall CargoClaimSolutions --confirm-uninstall
```

Official references:

- [GitHub Actions Runner Controller](https://docs.github.com/en/actions/concepts/runners/actions-runner-controller)
- [Deploying ARC runner scale sets](https://docs.github.com/en/actions/how-tos/manage-runners/use-actions-runner-controller/deploy-runner-scale-sets)
- [Hetzner Cloud Firewall behavior](https://docs.hetzner.com/cloud/firewalls/faq/)
- [OpenTofu S3 backend](https://opentofu.org/docs/language/settings/backends/s3/)
