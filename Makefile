# ESP32 OTA reference implementation: one command per step.
# Every target runs inside the Docker image, so only Docker is needed on the host.
#
#   make image                    build the Docker image (once)
#   make shell                    open a shell in the container
#   make keys                     create the development Secure Boot signing key (once)
#   make build                    build bootloader, partition table and firmware
#   make factory SERIAL=SIM-0001  provision a new simulated device
#   make run SERIAL=SIM-0001      boot that device in QEMU (Ctrl-] to exit)
#   make release VERSION=1.0.1    build a release image (and publish it, for a platform)
#   make ota-test                 end-to-end update, rollback (and signature) test, no cloud
#   make ota-failure-test         interrupted downloads and power cuts during an install
#   make ota-soak CYCLES=50       repeated update cycles on several devices, with a report
#   make ota-rollout-test         staged rollout: cohort, percentage, pause, fleet view
#   make rollout PERCENT=50       change the local test server's rollout (also PAUSE=1,
#                                 RESUME=1, TO=<cohort>); make cohort NAME=beta SERIALS="..."
#   make fleet                    print the local test server's fleet view
#   make local-cert               create the local test server's certificate (once)
#   make new-device SERIAL=...    delete a simulated device so it can be provisioned again
#   make clean                    delete build output
#
# PROFILE picks the security setup: qemu (default, no Secure Boot) or
#   qemu-secure (Secure Boot V2, signed images).
# PLATFORM picks the OTA platform adapter: none (default), local (test server
#   on this machine) or memfault.
# Use the same PROFILE and PLATFORM for build, factory, run and release, e.g.
#   make factory PROFILE=qemu-secure PLATFORM=memfault SERIAL=MF-0001

IDF_VERSION ?= v6.0.3
IMAGE       ?= ota-platforms/esp-idf:$(IDF_VERSION)
SERIAL      ?= SIM-0001
PROFILE     ?= qemu
PLATFORM    ?= none

# Each PROFILE/PLATFORM pair builds into its own folder.
ifeq ($(PLATFORM),none)
BUILD_NAME := $(PROFILE)
else
BUILD_NAME := $(PROFILE)-$(PLATFORM)
endif

PROJECT_DIR := firmware/esp32-ota
DEFAULTS    := sdkconfig.defaults;sdkconfig.$(PROFILE)
ifneq ($(PLATFORM),none)
DEFAULTS    := $(DEFAULTS);sdkconfig.platform-$(PLATFORM)
endif

# idf.py arguments for a build folder: $(call idf_args,<build name>,<extra defaults>)
idf_args = -C $(PROJECT_DIR) -B /project/build/$(1) \
           -D SDKCONFIG=/project/build/$(1)/sdkconfig \
           -D SDKCONFIG_DEFAULTS="$(DEFAULTS)$(2)" \
           -D OTA_PLATFORM=$(PLATFORM)

# Development Secure Boot signing key. Never committed (keys/ is in .gitignore).
SIGNING_KEY := keys/dev_secure_boot_signing_key.pem

# Platform settings: project keys and CLI credentials. Never committed.
# Needed by platforms that have a release/<platform>.env.example.
PLATFORM_ENV := keys/$(PLATFORM).env
PLATFORM_ENV_EXAMPLE := release/$(PLATFORM).env.example

# Local test server certificate, for the 10.0.2.2 address QEMU uses for this machine.
LOCAL_CERT := keys/local_ota_server.crt
LOCAL_KEY  := keys/local_ota_server.key

# Interactive flags only when a terminal is attached (so CI can run targets too).
TTY := $(shell [ -t 0 ] && echo -it)

# Run as the host user so build files are not owned by root.
# AWS credentials: the host's ~/.aws, read-only, with the profile in AWS_PROFILE
# (only if the folder exists). Nothing is copied into the image or the repo.
AWS_PROFILE ?= default
AWS_REGION  ?= ap-south-1
AWS_MOUNT := $(if $(wildcard $(HOME)/.aws),-v "$(HOME)/.aws":/tmp/.aws:ro -e AWS_PROFILE=$(AWS_PROFILE) -e AWS_REGION=$(AWS_REGION))
DOCKER_RUN := docker run --rm $(TTY) $(AWS_MOUNT) \
              -v "$(CURDIR)":/project -w /project \
              -u $(shell id -u):$(shell id -g) -e HOME=/tmp \
              $(IMAGE)
# The same, with the local test server's port published, so the fleet view
# opens at https://localhost:8070/fleet on this machine.
DOCKER_RUN_SERVER := $(subst docker run --rm,docker run --rm -p 8070:8070,$(DOCKER_RUN))

.PHONY: image shell keys local-cert check-inputs build factory run release ota-test test-builds ota-failure-test ota-soak ota-rollout-test rollout cohort fleet new-device clean

image:
	docker build --build-arg IDF_VERSION=$(IDF_VERSION) -t $(IMAGE) docker

shell:
	$(DOCKER_RUN) bash

# Creates the key once and never overwrites it: devices provisioned with a key
# only boot firmware signed with that same key.
keys:
	@if [ -f $(SIGNING_KEY) ]; then \
		echo "$(SIGNING_KEY) already exists, keeping it"; \
	else \
		mkdir -p keys && \
		$(DOCKER_RUN) python -m espsecure generate-signing-key --version 2 --scheme rsa3072 $(SIGNING_KEY) && \
		chmod 600 $(SIGNING_KEY); \
	fi

# Test-only certificate; the device embeds it to trust the local test server.
local-cert:
	@if [ -f $(LOCAL_CERT) ]; then \
		echo "$(LOCAL_CERT) already exists, keeping it"; \
	else \
		mkdir -p keys && \
		$(DOCKER_RUN) openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
			-days 3650 -subj "/CN=10.0.2.2" -addext "subjectAltName=IP:10.0.2.2" \
			-keyout $(LOCAL_KEY) -out $(LOCAL_CERT) && \
		chmod 600 $(LOCAL_KEY); \
	fi

check-inputs:
	@test -d $(PROJECT_DIR)/platforms/$(PLATFORM) || { echo "Unknown PLATFORM=$(PLATFORM)"; exit 1; }
	@if [ "$(PROFILE)" = "qemu-secure" ] && [ ! -f $(SIGNING_KEY) ]; then \
		echo "No signing key at $(SIGNING_KEY). Run: make keys"; exit 1; \
	fi
	@if [ -f $(PLATFORM_ENV_EXAMPLE) ] && [ ! -f $(PLATFORM_ENV) ]; then \
		echo "No $(PLATFORM_ENV). Copy $(PLATFORM_ENV_EXAMPLE) to $(PLATFORM_ENV) and fill it in."; exit 1; \
	fi
	@if [ "$(PLATFORM)" = "local" ] && [ ! -f $(LOCAL_CERT) ]; then \
		echo "No $(LOCAL_CERT). Run: make local-cert"; exit 1; \
	fi

build: check-inputs
	$(DOCKER_RUN) idf.py $(call idf_args,$(BUILD_NAME),) build

# The secure profile's factory check also boots an unsigned image to prove it is
# refused, so it needs the plain qemu build as well.
factory: build
ifeq ($(PROFILE),qemu-secure)
	$(MAKE) build PROFILE=qemu PLATFORM=none
endif
	$(DOCKER_RUN) bash factory/provision.sh $(SERIAL) $(PROFILE) $(PLATFORM)

# With PLATFORM=local the test server runs in the same container, so the
# device can reach it at 10.0.2.2. Publish to it from another terminal with
# make release PLATFORM=local VERSION=... while the device runs.
QEMU_CMD = idf.py $(call idf_args,$(BUILD_NAME),) qemu \
	--flash-file /project/devices/$(SERIAL)/flash.bin \
	--efuse-file /project/devices/$(SERIAL)/efuse.bin \
	monitor
run:
	@test -f devices/$(SERIAL)/flash.bin || { echo "No device $(SERIAL). Run: make factory SERIAL=$(SERIAL)"; exit 1; }
ifeq ($(PLATFORM),local)
	$(DOCKER_RUN_SERVER) bash -c 'python3 release/local_server.py 2>/tmp/server.log & $(QEMU_CMD)'
else
	$(DOCKER_RUN) $(QEMU_CMD)
endif

# Builds VERSION into build/<name>-release-<VERSION>. BAD=1 builds a firmware
# whose self-test always fails, to test rollback. For a platform, also
# publishes it (see release/<platform>.sh); ROLLOUT sets the percentage of
# the cohort that gets it (default 100). PUBLISH=0 builds without publishing.
VERSION ?=
PUBLISH ?= 1
BAD     ?= 0
ROLLOUT ?= 100
COHORT  ?= default
ifeq ($(BAD),1)
RELEASE_NAME := $(BUILD_NAME)-release-$(VERSION)-bad
RELEASE_EXTRA := ;sdkconfig.test-bad-release
else
RELEASE_NAME := $(BUILD_NAME)-release-$(VERSION)
RELEASE_EXTRA :=
endif
release: check-inputs
	@test -n "$(VERSION)" || { echo "Set VERSION, e.g. make release VERSION=1.0.1"; exit 1; }
	$(DOCKER_RUN) idf.py $(call idf_args,$(RELEASE_NAME),$(RELEASE_EXTRA)) -D PROJECT_VER=$(VERSION) build
ifneq ($(PLATFORM),none)
ifeq ($(PUBLISH),1)
	$(DOCKER_RUN) bash release/$(PLATFORM).sh build/$(RELEASE_NAME) $(VERSION) $(COHORT) $(ROLLOUT)
endif
endif

# Builds the factory firmware and three releases, then runs the test.
ota-test:
	$(MAKE) build PLATFORM=local
	$(MAKE) release PLATFORM=local PUBLISH=0 VERSION=1.0.1
	$(MAKE) release PLATFORM=local PUBLISH=0 VERSION=1.0.2 BAD=1
ifeq ($(PROFILE),qemu-secure)
	$(MAKE) build PROFILE=qemu PLATFORM=none
	$(MAKE) release PROFILE=qemu PLATFORM=local PUBLISH=0 VERSION=1.0.3
endif
	$(DOCKER_RUN) bash factory/ota_cycle_test.sh $(PROFILE)

# Builds the factory firmware and one release; every other version the tests
# need is made from that release by changing its version (and signing it).
test-builds:
	$(MAKE) build PLATFORM=local
	$(MAKE) release PLATFORM=local PUBLISH=0 VERSION=1.0.1
ifeq ($(PROFILE),qemu-secure)
	$(MAKE) build PROFILE=qemu PLATFORM=none
endif

ota-failure-test: test-builds
	$(DOCKER_RUN) bash factory/ota_failure_test.sh $(PROFILE)

# DEVICES simulated devices, CYCLES releases. BAD_EVERY=n makes every nth
# release a bad one (must roll back); DROP_EVERY=n drops the first download
# of every nth cycle (must retry). Results in devices/soak-<profile>/.
DEVICES    ?= 3
CYCLES     ?= 10
BAD_EVERY  ?= 0
DROP_EVERY ?= 0
ota-soak: test-builds
ifneq ($(BAD_EVERY),0)
	$(MAKE) release PLATFORM=local PUBLISH=0 VERSION=1.0.2 BAD=1
endif
	$(DOCKER_RUN) bash factory/ota_soak_test.sh $(PROFILE) $(DEVICES) $(CYCLES) $(BAD_EVERY) $(DROP_EVERY)

# Staged rollout on the local test server (SEIII-744): two devices, a beta
# cohort, a percentage rollout, a paused rollout and the fleet view.
ota-rollout-test: test-builds
	$(DOCKER_RUN) bash factory/ota_rollout_test.sh $(PROFILE)

# Changes who the local test server offers the current release to.
PERCENT ?=
TO      ?=
PAUSE   ?= 0
RESUME  ?= 0
rollout:
	@test -n "$(PERCENT)$(TO)" -o "$(PAUSE)$(RESUME)" != 00 || { echo "Set PERCENT=, TO=<cohort>, PAUSE=1 or RESUME=1"; exit 1; }
ifneq ($(TO),)
	$(DOCKER_RUN) python3 release/local_rollout.py cohort $(TO)
endif
ifneq ($(PERCENT),)
	$(DOCKER_RUN) python3 release/local_rollout.py percent $(PERCENT)
endif
ifeq ($(PAUSE),1)
	$(DOCKER_RUN) python3 release/local_rollout.py pause
endif
ifeq ($(RESUME),1)
	$(DOCKER_RUN) python3 release/local_rollout.py resume
endif

NAME    ?=
SERIALS ?=
cohort:
	@test -n "$(NAME)" -a -n "$(SERIALS)" || { echo 'Set NAME and SERIALS, e.g. make cohort NAME=beta SERIALS="SIM-0001 SIM-0002"'; exit 1; }
	$(DOCKER_RUN) python3 release/local_rollout.py set-cohort $(NAME) $(SERIALS)

fleet:
	$(DOCKER_RUN) python3 release/local_rollout.py show

new-device:
	rm -rf devices/$(SERIAL) factory/records/$(SERIAL).json

clean:
	rm -rf build
