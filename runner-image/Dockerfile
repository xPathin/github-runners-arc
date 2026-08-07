ARG RUNNER_BASE_IMAGE=ghcr.io/actions/actions-runner@sha256:0cfdcc701ce933c6d243c6b0b2da767366dc9f2e99961d4c3754b0b78084cdda
FROM ${RUNNER_BASE_IMAGE}

USER root

ENV DEBIAN_FRONTEND=noninteractive
ENV LANG=en_US.UTF-8
ENV LC_ALL=en_US.UTF-8

RUN apt-get update \
    && apt-get install --yes --no-install-recommends \
      autoconf \
      automake \
      bc \
      build-essential \
      bzip2 \
      cmake \
      docker-compose-v2 \
      file \
      gh \
      git-lfs \
      gnupg \
      iproute2 \
      iputils-ping \
      jq \
      libatomic1 \
      locales \
      lsof \
      netcat-openbsd \
      ninja-build \
      npm \
      openssh-client \
      pkg-config \
      python3 \
      python3-pip \
      python3-venv \
      rsync \
      shellcheck \
      unzip \
      xz-utils \
      zip \
      zstd \
    && locale-gen en_US.UTF-8 \
    && git lfs install --system \
    && ln -s /home/runner/externals/node24/bin/node /usr/local/bin/node \
    && printf 'runner ALL=(ALL) NOPASSWD:ALL\n' > /etc/sudoers.d/runner \
    && chmod 0440 /etc/sudoers.d/runner \
    && apt-get clean \
    && find /var/lib/apt/lists -mindepth 1 -delete

RUN node --version \
    && npm --version \
    && git lfs version \
    && docker compose version \
    && docker buildx version \
    && python3 --version

USER runner
