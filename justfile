default:
    @just --list

# Reconcile a platform and run the smoke test
setup platform:
    ./runnerctl {{ quote(platform) }}

# Validate source configuration without changing infrastructure
validate:
    ./runnerctl validate

# Drain runners and delete a platform
destroy platform confirmation:
    ./runnerctl destroy {{ quote(platform) }} {{ quote(confirmation) }}
