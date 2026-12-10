.PHONY: help self onboard-dev onboard-dev-mac-os-tahoe check-container container-resize fix-container-image deps artifact verify-artifact clean-artifact format lint quality info

self:
	cat Makefile

help: self

# Building this Nerves system
# ---------------------------
# No prebuilt artifacts are published, so the system is built locally with
# `mix nerves.artifact.build`, which runs Buildroot in a container (about an
# hour). On macOS with Podman that needs three workarounds for Nerves
# 2.0.0-pre.x, all wrapped by the targets below:
#
#   1. GNU tar first on PATH. macOS tar treats `--exclude=./buildroot` as "any
#      path ending in buildroot" and drops nerves_system_br/patches/buildroot,
#      so Buildroot is built unpatched (stock Erlang 26, then nerves_heart
#      fails with ".../erlang/erts-/bin/heart: No such file or directory").
#   2. A container VM with at least 4 GiB of memory (8 GiB recommended).
#   3. /workspace inside the Nerves build image owned by the `nerves` user.
#      Podman builds the image with a root-owned /workspace; Nerves copies that
#      ownership to its work volume and the build stops with
#      "touch: cannot touch '/workspace/build/case.sensitive': Permission denied".
#
# Typical use:  make onboard-dev && make artifact && make verify-artifact

APP := heimdallr_nerves_system_rpi3
VERSION := $(shell cat VERSION)
CONTAINER_TOOL ?= podman
CONTAINER_MIN_MEMORY_MB ?= 4096
CONTAINER_MEMORY_MB ?= 8192
ARTIFACT_DIR ?= $(HOME)/.nerves/dl/$(APP)-$(VERSION)
WORK_VOLUME := nerves-work-$(APP)

# GNU tar ahead of macOS tar, only when Homebrew's gnu-tar is installed.
GNU_TAR_BIN := $(shell brew --prefix gnu-tar 2>/dev/null)/libexec/gnubin
ifneq ($(wildcard $(GNU_TAR_BIN)/tar),)
export PATH := $(GNU_TAR_BIN):$(PATH)
endif

export NERVES_CONTAINER_TOOL := $(CONTAINER_TOOL)

onboard-dev:
	@if [ "$$(uname)" = "Darwin" ]; then \
		$(MAKE) onboard-dev-mac-os-tahoe; \
	else \
		echo "Linux: install docker or podman, then run 'make artifact'."; \
	fi

onboard-dev-mac-os-tahoe:
	@echo "Setting up Nerves system development on macOS..."
	mix archive.install hex nerves_bootstrap 1.17.4 --force
	brew install gnu-tar squashfs podman
	@echo "Now run 'make check-container'."

# Fail early when the container VM is too small or GNU tar is missing.
check-container:
	@if [ "$$(uname)" = "Darwin" ] && [ ! -x "$(GNU_TAR_BIN)/tar" ]; then \
		echo "ERROR: GNU tar not found. Run 'make onboard-dev' (brew install gnu-tar)."; \
		exit 1; \
	fi
	@if [ "$(CONTAINER_TOOL)" = "podman" ] && [ "$$(uname)" = "Darwin" ]; then \
		MEM=$$(podman machine inspect --format '{{.Resources.Memory}}' 2>/dev/null); \
		if [ -z "$$MEM" ]; then \
			echo "ERROR: no Podman machine. Run 'podman machine init --memory $(CONTAINER_MEMORY_MB)' and 'podman machine start'."; \
			exit 1; \
		fi; \
		if [ "$$MEM" -lt "$(CONTAINER_MIN_MEMORY_MB)" ]; then \
			echo "ERROR: Podman machine has $$MEM MiB; the build needs $(CONTAINER_MIN_MEMORY_MB)+."; \
			echo "Run 'make container-resize' (this stops every running container)."; \
			exit 1; \
		fi; \
		podman info >/dev/null 2>&1 || { echo "ERROR: Podman machine is not running. Run 'podman machine start'."; exit 1; }; \
		echo "Podman machine: $$MEM MiB, running."; \
	fi
	@echo "Free disk on host: $$(df -h $(HOME) | awk 'NR==2 {print $$4}') (the build needs roughly 15-25 GB)."

# Stops the Podman machine and every container in it, then restarts it with
# more memory. Containers are not restarted automatically.
container-resize:
	@echo "Stopping the Podman machine: all running containers will stop."
	podman machine stop
	podman machine set --memory $(CONTAINER_MEMORY_MB)
	podman machine start
	@echo "Restart your own containers with 'podman start <name>'."

# Make /workspace in every local Nerves build image owned by the nerves user.
# Safe to repeat: images that are already correct are left alone. The image
# only exists after the first `mix nerves.artifact.build` attempt.
fix-container-image:
	@IMAGES=$$($(CONTAINER_TOOL) images --format '{{.Repository}}:{{.Tag}}' | grep 'nerves-artifact:' || true); \
	if [ -z "$$IMAGES" ]; then \
		echo "No nerves-artifact image yet; nothing to fix."; \
	fi; \
	for IMG in $$IMAGES; do \
		OWNER=$$($(CONTAINER_TOOL) run --rm --entrypoint stat "$$IMG" -c '%U' /workspace); \
		if [ "$$OWNER" = "nerves" ]; then \
			echo "$$IMG: /workspace already owned by nerves."; \
		else \
			echo "$$IMG: /workspace owned by $$OWNER, fixing..."; \
			printf 'FROM %s\nUSER root\nRUN chown -R nerves:nerves /workspace\nUSER nerves\n' "$$IMG" \
				| $(CONTAINER_TOOL) build -t "$$IMG" -f - . >/dev/null; \
			if $(CONTAINER_TOOL) volume inspect $(WORK_VOLUME) >/dev/null 2>&1; then \
				echo "Removing work volume $(WORK_VOLUME) created with the wrong owner."; \
				$(CONTAINER_TOOL) volume rm $(WORK_VOLUME); \
			fi; \
		fi; \
	done

deps:
	mix deps.get

# Build the system artifact. On the first run Nerves creates its build image
# and the build may stop on the /workspace permission error; the image is then
# fixed and the build is started once more.
# Note: the retry calls plain `make`, not $$(MAKE): a recipe line that mentions
# $$(MAKE) is executed even by `make -n`, which would start a real build.
artifact: check-container deps fix-container-image
	@echo "Building $(APP) $(VERSION) (about an hour)..."
	@mix nerves.artifact.build || { \
		if [ "$(CONTAINER_TOOL)" = "podman" ] && \
			$(CONTAINER_TOOL) images --format '{{.Repository}}:{{.Tag}}' | grep 'nerves-artifact:' | \
			while read IMG; do $(CONTAINER_TOOL) run --rm --entrypoint stat "$$IMG" -c '%U' /workspace; done | grep -qv '^nerves$$'; then \
			echo "Build image has a root-owned /workspace; fixing and retrying once."; \
			make fix-container-image && mix nerves.artifact.build; \
		else \
			exit 1; \
		fi; \
	}
	@$(MAKE) verify-artifact

# Check the newest built archive: socat enabled, system name, Erlang patched
# in, and the socat binary present in the root filesystem.
# Output is captured first and grep reads all of it (no `grep -q`): closing a
# pipe early makes echo and tar print write errors where SIGPIPE is ignored,
# as on GitHub Actions runners.
verify-artifact:
	@T=$$(ls -t $(ARTIFACT_DIR)/$(APP)-portable-$(VERSION)-*.tar.gz 2>/dev/null | head -1); \
	if [ -z "$$T" ]; then echo "ERROR: no archive in $(ARTIFACT_DIR)"; exit 1; fi; \
	N=$$(basename "$$T" .tar.gz); \
	echo "Archive: $$T"; \
	CONFIG=$$(tar -xzOf "$$T" "$$N/.config") || { echo "ERROR: cannot read .config from the archive"; exit 1; }; \
	FILES=$$(tar -xzOf "$$T" "$$N/images/rootfs.tar" | tar -tf -) || { echo "ERROR: cannot list rootfs.tar"; exit 1; }; \
	has() { printf '%s\n' "$$1" | grep -E "$$2" >/dev/null; }; \
	has "$$CONFIG" '^BR2_PACKAGE_SOCAT=y$$' || { echo "ERROR: socat is not enabled in .config"; exit 1; }; \
	has "$$CONFIG" '^BR2_NERVES_SYSTEM_NAME="$(APP)"$$' || { echo "ERROR: wrong BR2_NERVES_SYSTEM_NAME"; exit 1; }; \
	has "$$CONFIG" '^BR2_PACKAGE_ERLANG_29=y$$' || { echo "ERROR: Erlang 29 not selected; Nerves Buildroot patches were probably not applied (GNU tar missing?)"; exit 1; }; \
	has "$$FILES" '(^|/)usr/bin/socat$$' || { echo "ERROR: usr/bin/socat is not in rootfs.tar"; exit 1; }; \
	echo "OK: socat enabled and present, system name and Erlang version correct."

# Throw away the container work volume (the whole Buildroot build tree).
# Use this when a build is broken beyond `mix nerves.artifact.clean`.
clean-artifact:
	@if $(CONTAINER_TOOL) volume inspect $(WORK_VOLUME) >/dev/null 2>&1; then \
		$(CONTAINER_TOOL) volume rm $(WORK_VOLUME); \
	else \
		echo "No work volume $(WORK_VOLUME)."; \
	fi

format:
	mix format

# REUSE licence check, as CI runs it. Plain `uvx reuse lint` cannot start on
# macOS without an encoding-detection module, hence the extra.
lint:
	uvx --from 'reuse[charset-normalizer]' reuse lint

quality:
	mix format --check-formatted
	$(MAKE) lint

info:
	@echo "========================================="
	@echo "System:         $(APP) $(VERSION)"
	@echo "Container tool: $(CONTAINER_TOOL)"
	@echo "Artifact dir:   $(ARTIFACT_DIR)"
	@echo "tar:            $$(command -v tar) ($$(tar --version | head -1))"
	@echo "========================================="
	@ls -la $(ARTIFACT_DIR) 2>/dev/null || echo "No artifact built yet."
