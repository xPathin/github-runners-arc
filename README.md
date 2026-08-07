# GitHub ARC runners

Reproducible Proxmox deployment for ephemeral GitHub Actions runners. A dedicated Debian VM runs a single-node k3s cluster and GitHub's Actions Runner Controller (ARC). ARC scales job containers from zero, gives each job a clean Docker-in-Docker environment, and deletes the runner afterward.

## Current deployment

| Item | Value |
| --- | --- |
| Proxmox | `root@10.115.1.1` |
| Router and DNS | `root@10.115.0.1` |
| VM | ID `102`, `github-runners` |
| Runner node | `root@github-runners.lan` / `root@10.115.2.3` |
| VM resources | 12 vCPU, 24 GiB RAM, 200 GiB SSD-backed disk |
| OS image | Debian 13 build `20260803-2559`, SHA-512 pinned |
| Kubernetes | k3s `v1.36.3+k3s1` |
| Helm | `v3.21.3`, SHA-256 pinned |
| ARC charts | `0.14.2` |
| Controller namespace | `arc-systems` |
| CargoClaimSolutions namespace | `arc-freightclaims` |
| ensombl namespace | `arc-ensombl` |
| xPathin test namespace | `arc-github-runners-arc` |
| GitHub runner group | `private-runners` in each organization; public repositories disabled |

Runner targets:

- `arc-freightclaims-runners` for `CargoClaimSolutions`
- `arc-ensombl-runners` for `ensombl`
- `arc-xpathin-runners` for the private `xPathin/github-runners-arc` repository

All use `minRunners: 0` and Docker-in-Docker mode. The organization scale sets allow two concurrent jobs each; the personal test repository allows one.

## Repository layout

```text
config/
  deployment.env             Non-secret infrastructure configuration
  nftables.conf              VM firewall policy
  values-ensombl.yaml        ensombl ARC scale-set values
  values-freightclaims.yaml  CargoClaimSolutions ARC scale-set values
  values-github-runners-arc.yaml  Personal repository test scale set
.github/workflows/
  arc-smoke-test.yml         Manually dispatched end-to-end runner test
scripts/
  provision-vm.sh            Proxmox VM and router reservation
  bootstrap-node.sh          Debian, k3s, Helm, firewall, ARC controller
  configure-github.sh        Private-only runner groups for organization accounts
  install-scale-sets.sh      Encrypted GitHub App import and scale sets
  manage-installation.sh     Status, suspend, resume, or uninstall per account
  verify.sh                  End-to-end state and policy verification
secrets/                     Local-only, gitignored credentials
versions.env                 Pinned artifact and software versions
Makefile                     Runbook entry points
```

## Prerequisites

- Key-only SSH access to `root@10.115.1.1` and `root@10.115.0.1`
- The keyring's `Primary SSH Key` loaded in the local SSH agent
- `gh` authenticated as `xPathin` and authorized for `CargoClaimSolutions` and `ensombl`
- `ssh`, `scp`, `curl`, `jq`, `openssl`, `nc`, and `make`

The provisioning script refuses to reuse VM ID 102 if it belongs to a different VM. It does not delete or replace an existing VM.

## Create the shared GitHub App

Create one app owned by `ensombl`:

1. Open https://github.com/organizations/ensombl/settings/apps/new.
2. Name it `Ensombl Runners`.
3. Set the homepage to `https://github.com/actions/actions-runner-controller`.
4. Leave callback and setup URLs empty.
5. Disable webhooks.
6. Set **Repository permissions → Administration → Read and write**. ARC requires this for repository-scoped runners; install the App only on the personal repositories that should receive runners.
7. Set **Organization permissions → Self-hosted runners → Read and write** for organization-scoped runners. Metadata read-only is automatic.
8. Select **Any account**, then create the app.
9. Record its numeric App ID.
10. Under **Private keys**, generate one private key.
11. Install the App into `ensombl`, `CargoClaimSolutions`, and the `xPathin` personal account. On `xPathin`, select only the private `github-runners-arc` repository.

When adding the repository permission to an existing App, GitHub asks installation owners to approve the new permission. Approve it for each installation; repository access can remain limited to selected repositories.

One App ID and private key serve every allowlisted account. GitHub creates a separate installation for each account, but the scripts discover the installation IDs and account types from the App API. You do not record or maintain IDs.

Only the comma-separated accounts in `ALLOWED_ACCOUNTS` in `config/deployment.env` receive runner scale sets. This allowlist is deliberate: because the App is installable by any account, blindly serving every discovered installation would let an unknown installer consume this machine's runner capacity. Every allowlisted account must have at least one matching `config/values-*.yaml` file; unallowlisted or unconfigured installations are rejected.

Organization targets use one organization-scoped scale set and `private-runners`. GitHub does not provide personal-account-wide runners, so a personal account target must name a repository in `githubConfigUrl` and uses a repository-scoped scale set. Multiple personal repositories therefore need multiple values files, while reusing the same App installation.

## Configure credentials safely

Never commit the PEM, even though this repository is private. Put the downloaded key in the ignored directory and retain a recovery copy in a password manager:

```bash
cd ~/Project/github-runners-arc
mv ~/Downloads/EXACT_DOWNLOADED_FILENAME.pem secrets/ensombl-runners.pem
chmod 600 secrets/ensombl-runners.pem
cp secrets/apps.env.example secrets/apps.env
chmod 600 secrets/apps.env
```

Fill in `secrets/apps.env`:

```dotenv
GITHUB_APP_ID=123456
GITHUB_APP_PEM=secrets/ensombl-runners.pem
```

The App ID is not a credential; the PEM is. At registration time the installer signs a short-lived App JWT, lists the App's installations, and resolves exactly one active installation for each allowlisted account. It streams the PEM through SSH into a temporary file under `/run`, creates namespaced Kubernetes secrets, and removes the temporary file. k3s secret encryption protects the stored Kubernetes secret at rest.

## Apply the deployment

For a clean build:

```bash
cd ~/Project/github-runners-arc
make provision
make bootstrap
make github
make register
make verify
```

Or run the complete sequence:

```bash
make setup
```

The scripts are convergent where practical:

- Existing VM 102 is accepted only when its name is `github-runners`.
- The pinned Debian image is checksum-verified before import.
- Package installation, k3s, Helm, namespaces, firewall policy, and Helm releases can be reapplied.
- Organization runner groups are reconciled with public-repository access disabled.
- GitHub App installation IDs are discovered from `ALLOWED_ACCOUNTS`.
- Each values file is rejected unless its account is allowlisted, and every allowlisted account must have a values file.
- Kubernetes GitHub App secrets are updated without printing key material.

## Use the runners

CargoClaimSolutions workflow:

```yaml
jobs:
  build:
    runs-on: arc-freightclaims-runners
    steps:
      - run: nproc
```

ensombl workflow:

```yaml
runs-on: arc-ensombl-runners
```

Personal repository workflow:

```yaml
runs-on: arc-xpathin-runners
```

The committed `.github/workflows/arc-smoke-test.yml` is a manual end-to-end smoke test. Dispatch it with:

```bash
gh workflow run arc-smoke-test.yml --repo xPathin/github-runners-arc
gh run watch --repo xPathin/github-runners-arc
```

Its core job is:

```yaml
name: ARC smoke test

on:
  workflow_dispatch:

permissions: {}

jobs:
  smoke:
    runs-on: arc-xpathin-runners
    timeout-minutes: 10
    steps:
      - name: Verify runner and Docker
        run: |
          nproc
          free -h
          docker version
          docker run --rm hello-world
```

The matching namespace gains a runner pod while the job runs. The pod is removed when the job completes.

## Network and security boundary

- No WAN port forward is required or configured. ARC and runners initiate outbound HTTPS connections on TCP 443.
- Root SSH accepts only the keyring's `Primary SSH Key`; password and keyboard-interactive authentication are disabled.
- TCP 22 is accepted only from `10.115.0.0/16`.
- Kubernetes ports 6443 and 10250 are blocked from the LAN and accepted only from the node and pod networks.
- `github-runners.lan` is reserved as `10.115.2.3` by the router.
- Public repositories cannot use either organization's `private-runners` group.
- The personal scale set is repository-scoped to the private `xPathin/github-runners-arc` repository.
- ARC Docker-in-Docker runners are privileged inside Kubernetes. The dedicated VM provides the kernel boundary from Proxmox and other guests.

GitHub Actions workflows execute arbitrary code. Protect workflow changes, minimize job token permissions, and do not expose production credentials merely because the runners are private.

## Operations

Check the complete deployment:

```bash
make verify
```

Inspect the controller and runners:

```bash
ssh root@github-runners.lan
systemctl is-active k3s nftables ssh qemu-guest-agent
kubectl get nodes
kubectl get pods -A
helm list -A
k3s secrets-encrypt status
```

Watch ephemeral runners:

```bash
kubectl get pods -n arc-freightclaims --watch
kubectl get pods -n arc-ensombl --watch
kubectl get pods -n arc-github-runners-arc --watch
```

Inspect logs:

```bash
kubectl logs -n arc-systems deployment/arc-gha-rs-controller --tail=200
kubectl get pods -n arc-freightclaims
kubectl logs -n arc-freightclaims POD_NAME --all-containers --tail=200
```

## Revoke one account's access

Check an installation without exposing credentials:

```bash
./scripts/manage-installation.sh status CargoClaimSolutions
./scripts/manage-installation.sh status ensombl
./scripts/manage-installation.sh status xPathin
```

Temporarily block access for one account:

```bash
./scripts/manage-installation.sh suspend CargoClaimSolutions
./scripts/manage-installation.sh resume CargoClaimSolutions
```

Permanently uninstall from one account:

```bash
./scripts/manage-installation.sh uninstall CargoClaimSolutions --confirm-uninstall
```

Suspension and uninstallation affect only the selected account installation. They do not revoke other installations or delete the GitHub App.

## Scaling and performance

Edit `maxRunners` in the corresponding values file and rerun `make register`. Keep `minRunners: 0` for scale-to-zero; use `minRunners: 1` when avoiding cold-start latency matters more than idle resources.

Ephemeral runners discard their workspace and Docker layers after every job. Use `actions/cache` for package-manager caches and BuildKit's GitHub Actions cache backend (`cache-from` and `cache-to` with `type=gha`) so fast hardware does not repeatedly perform cold downloads.

If concurrent jobs cause memory pressure, lower `maxRunners` in the affected values files. If jobs queue while CPU and memory remain comfortable, increase one scale set gradually.

## Updates and recovery

Debian security update timers are enabled. k3s, Helm, and ARC are pinned in `versions.env` and upgraded deliberately. Update checksums and versions in one commit, apply the controller first, apply both scale sets second, and run `make verify`.

The VM starts automatically with Proxmox. Back up VM 102 through Proxmox. A rebuild still requires the GitHub App PEM from the external recovery copy; all other inputs are in this repository.

Official references:

- https://docs.github.com/en/actions/concepts/runners/actions-runner-controller
- https://docs.github.com/en/actions/how-tos/manage-runners/use-actions-runner-controller/authenticate-to-the-api
- https://docs.github.com/en/actions/how-tos/manage-runners/use-actions-runner-controller/deploy-runner-scale-sets
- https://docs.github.com/en/apps/using-github-apps/installing-a-github-app-from-a-third-party
- https://docs.github.com/en/apps/maintaining-github-apps/suspending-a-github-app-installation
