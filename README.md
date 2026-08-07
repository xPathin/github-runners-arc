# GitHub ARC runners

Reproducible, scale-to-zero GitHub Actions runners on Proxmox or Hetzner Cloud.
OpenTofu owns the machines, Ansible owns Debian and k3s, and Helm owns GitHub's
Actions Runner Controller (ARC). Each job gets a new Docker-in-Docker runner pod;
the pod is deleted after the job.

The normal command is:

```bash
just setup --proxmox
```

It plans and applies infrastructure, configures k3s, reconciles GitHub access,
removes obsolete repository-managed scale sets, runs health checks, dispatches
the committed smoke workflow, and verifies that the runner count returns to zero.
Machine replacements are rejected. Deletions occur only for resources already in
OpenTofu state or Kubernetes namespaces explicitly labeled as managed by this
repository.

## Deployed runner targets

| GitHub target | `runs-on` label | Maximum jobs |
| --- | --- | ---: |
| `CargoClaimSolutions` | `arc-freightclaims-runners` | 2 |
| `ensombl` | `arc-ensombl-runners` | 2 |
| `xPathin/github-runners-arc` | `arc-xpathin-runners` | 1 |

All three have `minRunners: 0`. Organization runner groups reject public
repositories. The personal runner is limited to this private repository.

The Proxmox deployment currently adopts VM 102 at `10.115.2.3`. The complete
reconcile and Docker smoke workflow were verified on 2026-08-07:
[Actions run 31171461620](https://github.com/xPathin/github-runners-arc/actions/runs/31171461620).

## How the pieces fit

| Owner | Files | Responsibility |
| --- | --- | --- |
| OpenTofu | `terraform/proxmox`, `terraform/hetzner` | Machines, disks, networks, cloud firewall |
| Ansible | `ansible/site.yml` | Debian, SSH, nftables, k3s, Helm, ARC controller |
| Helm scripts | `config/values-*.yaml` | Ephemeral scale sets and GitHub App credentials |
| Reconciler | `runnerctl` | Safe ordering, adoption, verification, smoke test |

No inbound WAN forwarding is needed. ARC and job pods connect to GitHub over
outbound HTTPS. Proxmox SSH stays on the private network; Hetzner SSH is limited
to the IPv4 CIDRs in its `environment.tfvars`.

Hetzner's Cloud Firewall filters public traffic but not traffic on its private
Cloud Networks, so nftables enforces the node boundary there and provides the
same policy on Proxmox. Every node receives the configured operator SSH key, but
SSH sources are still restricted by `ssh_allowed_cidrs`; public SSH is not open
to every address.

## Prerequisites

On the operator workstation:

- Linux with `bash`, `curl`, `gh`, `jq`, `just`, `openssl`, `ssh`, `ssh-add`, `aws`, and `secret-tool`
- `gh auth status` succeeds for an account that administers the configured GitHub accounts
- the key named `Primary SSH Key` is loaded in `ssh-agent`
- key-only root SSH works to the Proxmox host for a Proxmox deployment
- `bws` is installed for the recommended secret path

The repository bootstraps pinned OpenTofu and `ansible-core` under ignored
`.tools/`; they do not need system-wide installation.

Run static validation at any time:

```bash
just validate
```

## One-time GitHub App setup

Create one GitHub App named `Ensombl Runners` under the `ensombl` organization.

1. Open `https://github.com/organizations/ensombl/settings/apps/new`.
2. Use `https://github.com/actions/actions-runner-controller` as the homepage.
3. Leave callback and setup URLs empty and disable webhooks.
4. Grant **Repository permissions → Administration → Read and write**.
5. Grant **Organization permissions → Self-hosted runners → Read and write**.
6. Allow installation by any account.
7. Create the App and generate one private key under **Private keys**.
8. Install it in `CargoClaimSolutions`, `ensombl`, and `xPathin`. For `xPathin`,
   grant access only to the private `github-runners-arc` repository.

The scripts discover installation IDs. Do not record them. `ALLOWED_ACCOUNTS` in
`config/deployment.env` is the capacity allowlist; an installation alone cannot
consume runners.

Access can later be revoked per account without affecting the other installations:

```bash
./runnerctl access suspend CargoClaimSolutions
./runnerctl access resume CargoClaimSolutions
./runnerctl access uninstall CargoClaimSolutions --confirm-uninstall
```

## Secret setup

Use Bitwarden Secrets Manager for runtime credentials. Do not put secrets in Git,
private or otherwise. Create a Secrets Manager project, give a machine account
read access, and put the project UUID in `config/secrets.env`.

Create these project secrets as applicable:

| Key | Used for |
| --- | --- |
| `GITHUB_APP_PRIVATE_KEY` | complete downloaded PEM contents |
| `PROXMOX_VE_API_TOKEN` | dedicated OpenTofu Proxmox token |
| `HCLOUD_TOKEN` | Hetzner Cloud infrastructure |
| `AWS_ACCESS_KEY_ID` | remote state bucket |
| `AWS_SECRET_ACCESS_KEY` | remote state bucket |
| `AWS_SSE_CUSTOMER_KEY` | Hetzner state encryption; base64-encoded 32-byte key |

Store only the Bitwarden machine access token in the workstation's OS keyring:

```bash
read -rsp 'Bitwarden machine access token: ' BWS_ACCESS_TOKEN
printf '%s' "$BWS_ACCESS_TOKEN" | secret-tool store \
  --label='GitHub runners Bitwarden access' \
  application github-runners-arc key BWS_ACCESS_TOKEN
unset BWS_ACCESS_TOKEN
```

Copy the existing ignored local values into those Bitwarden fields once, then
remove the local copies after confirming `just setup --proxmox` succeeds. When
`BWS_PROJECT_ID` is set, `runnerctl` reads the machine token from the keyring and
injects project secrets automatically. When it is blank, ignored `secrets/` files
are the bootstrap fallback.

## Infrastructure configuration

Edit only the platform you intend to use:

- Proxmox: `terraform/proxmox/environment.tfvars`
- Hetzner: `terraform/hetzner/environment.tfvars`

The Proxmox file contains the current VM as `adopted = true`; the first run imports
`proxmox/102` instead of recreating it. New VMs use the checksum-pinned Debian
cloud image. Proxmox credentials are a dedicated API identity; if its local
bootstrap token is absent, the reconciler creates it through the already-authorized
root SSH connection.

For Hetzner, replace the documentation-only `ssh_allowed_cidrs` value with the
operator's current public IPv4 `/32`. The reconciler refuses to apply the example
address. Set `HCLOUD_TOKEN` in Bitwarden, then run:

```bash
just setup --hetzner
```

That path is statically validated but cannot be live-applied without a billable
Hetzner project and token.

## One or three k3s servers

One server is the economical default. Use exactly three servers when control-plane
and embedded-etcd redundancy is needed; two is intentionally rejected.

- Hetzner: set `control_plane_count = 3` in its `environment.tfvars`.
- Proxmox: add two more `role = "server"` entries with unique VM IDs, IPs, MACs,
  and names to its `nodes` map.
- Add `role = "agent"` nodes for compute-only capacity.

Run the same setup command after editing. k3s uses the first server as its initial
registration address and distributes runtime API connections across the server
set. Terraform and Helm remove only previously managed nodes and scale sets that
were removed from configuration.

## State storage

Configuration and provider lock files belong in this private repository. OpenTofu
state does not: it can contain infrastructure metadata and must support concurrent
locking and recovery.

The initial deployment uses ignored local state. Before using a second workstation
or CI, move it to a private S3-compatible bucket that passes all of the following:

- bucket versioning enabled
- atomic conditional `PutObject` support for native OpenTofu locking
- encryption at rest
- credentials scoped to the one bucket/prefix

Hetzner Object Storage supports S3 and versioning, but does not encrypt objects at
rest by default. For Hetzner, enable bucket protection and versioning, set its HTTPS
endpoint in `config/state.env`, set `STATE_S3_REQUIRE_SSE_C=true`, and store a key
created with `openssl rand -base64 32` as `AWS_SSE_CUSTOMER_KEY` in Bitwarden.

Concrete Hetzner setup:

1. In Hetzner Console, create a private Object Storage bucket in the chosen
   location, enable its deletion protection, and generate S3 credentials.
2. Store the access and secret keys in Bitwarden under the names above.
3. Set `STATE_BACKEND=s3`, the bucket name, location (`nbg1`, `fsn1`, or `hel1`),
   endpoint, and SSE-C settings in `config/state.env`; examples are in that file.
4. Run `just state-probe`. It enables versioning when supported, verifies
   it, tests atomic locking, and removes its temporary object.

Cloudflare R2 supports the conditional write used for locking and encrypts objects,
but its current S3 API does not implement bucket versioning. It is therefore not
the recommended primary state backend. AWS S3 supports all required properties.

After filling `config/state.env`, test the actual provider rather than assuming
S3 compatibility:

```bash
just state-probe
```

The probe verifies versioning and attempts two conditional creates for the same
temporary key. It succeeds only when the second create receives the expected
precondition failure, then removes the probe object.

For this existing local state, migrate once:

```bash
just state-migrate --proxmox
```

Migration refuses a non-empty remote state, verifies lineage and serial after the
copy, and retains the local state as a recovery copy. Fresh deployments configured
for S3 from the start do not need migration.

## Routine operation

Reconcile everything and run the end-to-end test:

```bash
just setup --proxmox
```

Use a runner in another repository:

```yaml
jobs:
  build:
    runs-on: arc-ensombl-runners
    permissions:
      contents: read
    steps:
      - uses: actions/checkout@v4
      - run: cargo test
```

Increase `maxRunners` in the matching `config/values-*.yaml` only after checking
CPU and memory. Keep `minRunners: 0` for scale-to-zero. Use `actions/cache` or
BuildKit's GitHub Actions cache because ephemeral pods intentionally discard local
workspaces and Docker layers.

Useful inspection commands:

```bash
ssh root@10.115.2.3 kubectl get nodes
ssh root@10.115.2.3 kubectl get pods -A
ssh root@10.115.2.3 helm list -A
gh run list --repo xPathin/github-runners-arc --workflow arc-smoke-test.yml
```

Pinned k3s, Helm, ARC, OpenTofu, Ansible, and provider versions are in
`versions.env` and the committed provider lock files. Upgrade them deliberately,
then run `just validate` and a complete reconcile.

## Security boundary

- GitHub workflow code is untrusted code execution.
- Runner pods are privileged for Docker-in-Docker; the dedicated VM or cloud
  server is the kernel boundary.
- Root SSH is public-key-only.
- Kubernetes secrets are encrypted by k3s at rest.
- GitHub App installation IDs and short-lived tokens are discovered/generated at
  runtime; private keys are never logged.
- Public repositories cannot use the organization runner groups.
- No production secret should be exposed to a workflow merely because it uses a
  private runner.

Official references:

- [GitHub Actions Runner Controller](https://docs.github.com/en/actions/concepts/runners/actions-runner-controller)
- [ARC GitHub App authentication](https://docs.github.com/en/actions/how-tos/manage-runners/use-actions-runner-controller/authenticate-to-the-api)
- [K3s embedded-etcd HA](https://docs.k3s.io/datastore/ha-embedded)
- [Hetzner Cloud Firewall behavior](https://docs.hetzner.com/cloud/firewalls/faq/)
- [OpenTofu S3 backend](https://opentofu.org/docs/language/settings/backends/s3/)
- [OpenTofu state backends](https://opentofu.org/docs/language/state/backends/)
