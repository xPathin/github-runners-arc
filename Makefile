PLATFORM ?= proxmox

.PHONY: setup validate state-probe state-migrate

setup:
	./runnerctl $(PLATFORM)

validate:
	./runnerctl validate

state-probe:
	./runnerctl state-probe

state-migrate:
	./runnerctl state-migrate $(PLATFORM)
