# Build environment for the ESP32 OTA reference implementation.
#
# Espressif's official ESP-IDF image already contains the ESP-IDF tools,
# the Python environment and QEMU (qemu-system-xtensa) with its libraries.
# We pin one ESP-IDF version so every laptop builds the same binaries.
ARG IDF_VERSION=v6.0.3
FROM espressif/idf:${IDF_VERSION}

# Small extras used by the factory scripts.
RUN apt-get update \
    && apt-get install -y --no-install-recommends jq xxd python3-venv \
    && rm -rf /var/lib/apt/lists/*

# Memfault CLI, for publishing releases (release/memfault.sh). It gets its own
# Python environment so its packages cannot clash with ESP-IDF's.
ARG MEMFAULT_CLI_VERSION=1.12.1
RUN python3 -m venv /opt/memfault-cli \
    && /opt/memfault-cli/bin/pip install --no-cache-dir "memfault-cli==${MEMFAULT_CLI_VERSION}" \
    && ln -s /opt/memfault-cli/bin/memfault /usr/local/bin/memfault

# AWS CLI, for the AWS IoT trial (release/aws.sh, factory identity). Its own
# Python environment for the same reason. Credentials come from a mounted
# ~/.aws profile at run time, never from the image.
ARG AWS_CLI_VERSION=1.45.0
RUN python3 -m venv /opt/aws-cli \
    && /opt/aws-cli/bin/pip install --no-cache-dir "awscli==${AWS_CLI_VERSION}" \
    && ln -s /opt/aws-cli/bin/aws /usr/local/bin/aws

# The component manager caches into $IDF_TOOLS_PATH/root_managed_components
# (/opt/esp, owned by root). The Makefile runs as the host user, so make it
# writable for any UID.
RUN mkdir -p "$IDF_TOOLS_PATH/root_managed_components" \
    && chmod 1777 "$IDF_TOOLS_PATH/root_managed_components"

# ESP-IDF's git submodules (e.g. openthread) are owned by root, and builds run
# as the host user, so git warns about "dubious ownership" during cmake.
RUN git config --system --add safe.directory '*'

# The repository is mounted here by the Makefile.
WORKDIR /project

# Let git work inside the mounted repository even when the container user
# differs from the owner of the files.
ENV IDF_GIT_SAFE_DIR=/project

# The base image's entrypoint sources $IDF_PATH/export.sh, so idf.py,
# esptool and qemu-system-xtensa are on PATH in every command.
