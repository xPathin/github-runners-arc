# Local bootstrap credentials

This directory is ignored except for documentation and examples. It is supported
only for initial setup or recovery; normal operation injects credentials from
Bitwarden Secrets Manager through `runnerctl`.

Possible local files are:

```text
apps.env
ensombl-runners.pem
proxmox.env
hetzner.env
```

Never commit them. A private GitHub repository is not a secret store.
