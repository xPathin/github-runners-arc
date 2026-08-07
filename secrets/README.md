# Local credentials

This directory is ignored except for this documentation and the example file.

Create `apps.env` from `apps.env.example` and put the downloaded GitHub App key at `ensombl-runners.pem`. Neither file may be committed.

Expected local files:

```text
secrets/apps.env
secrets/ensombl-runners.pem
```

Keep the recoverable copy of the PEM in a password manager. A private GitHub repository is not a secret store.
