SHELL := /usr/bin/env bash

.PHONY: provision bootstrap github register verify setup

provision:
	./scripts/provision-vm.sh

bootstrap:
	./scripts/bootstrap-node.sh

github:
	./scripts/configure-github.sh

register:
	./scripts/install-scale-sets.sh

verify:
	./scripts/verify.sh

setup: provision bootstrap github register verify
