default:
    @just --list

# Reconcile a platform and run the smoke test
setup platform:
    ./runnerctl {{ quote(platform) }}

# Validate source configuration without changing infrastructure
validate:
    ./runnerctl validate

# Test remote-state versioning and locking
state-probe:
    ./runnerctl state-probe

# Move a platform's local state to the configured remote backend
state-migrate platform:
    ./runnerctl state-migrate {{ quote(platform) }}
