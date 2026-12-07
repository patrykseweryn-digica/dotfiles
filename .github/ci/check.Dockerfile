FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
ENV UV_INSTALL_DIR=/usr/local/bin \
    UV_NO_MODIFY_PATH=1 \
    UV_TOOL_DIR=/opt/dotfiles-ci/uv-tools \
    UV_TOOL_BIN_DIR=/usr/local/bin \
    UV_CACHE_DIR=/opt/dotfiles-ci/uv-cache \
    UV_PYTHON_INSTALL_DIR=/opt/dotfiles-ci/uv-python \
    PREK_HOME=/opt/dotfiles-ci/prek-home

SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Base system packages required by scripts/test.sh and repository smoke tests.
# hadolint ignore=DL3008
RUN apt-get -o Acquire::Retries=5 -o APT::Update::Error-Mode=any update \
    && apt-get -o Acquire::Retries=5 install -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        jq \
        libatomic1 \
        make \
        python3 \
        ripgrep \
        rsync \
        shellcheck \
        unzip \
        xz-utils \
        zsh \
    && rm -rf /var/lib/apt/lists/*

# Install current Node LTS matching config/mise/config.toml policy.
COPY config/mise/config.toml /tmp/mise-config.toml
RUN set -eux; \
    policy="$(sed -n 's/^node = "\([^"]*\)"$/\1/p' /tmp/mise-config.toml)"; \
    test "$policy" = "lts"; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
        amd64) node_arch="x64" ;; \
        arm64) node_arch="arm64" ;; \
        *) echo "Unsupported architecture: $arch" >&2; exit 1 ;; \
    esac; \
    node_version="$(curl -fsSL https://nodejs.org/dist/index.json \
        | jq -r '[.[] | select(.lts != false)][0].version')"; \
    tarball="node-${node_version}-linux-${node_arch}.tar.xz"; \
    curl -fsSLO "https://nodejs.org/dist/${node_version}/${tarball}"; \
    curl -fsSLO "https://nodejs.org/dist/${node_version}/SHASUMS256.txt"; \
    grep "  ${tarball}\$" SHASUMS256.txt | sha256sum -c -; \
    tar -xJf "${tarball}" -C /usr/local --strip-components=1; \
    rm -f "${tarball}" SHASUMS256.txt /tmp/mise-config.toml; \
    node --version; \
    npm --version

# Install uv, prek, rust-just (matching .agents/tool-versions.json), and herdr.
COPY .agents/tool-versions.json /tmp/tool-versions.json
RUN set -eux; \
    mkdir -p "$UV_TOOL_DIR" "$UV_CACHE_DIR" "$UV_PYTHON_INSTALL_DIR" "$PREK_HOME"; \
    curl -LsSf https://astral.sh/uv/install.sh | sh; \
    uv tool install prek; \
    just_version="$(jq -r '.tools[] | select(.package == "rust-just") | .channel' /tmp/tool-versions.json)"; \
    if [ "$just_version" = "latest" ]; then \
        uv tool install rust-just; \
    else \
        uv tool install "rust-just==${just_version}"; \
    fi; \
    curl -fsSL https://herdr.dev/install.sh -o /tmp/herdr-install.sh; \
    HERDR_INSTALL_DIR=/usr/local/bin sh /tmp/herdr-install.sh; \
    rm -f /tmp/herdr-install.sh /tmp/tool-versions.json; \
    while IFS= read -r directory; do \
        [ -n "$directory" ] && chmod -v go-w "$directory"; \
    done < <(zsh -fc 'autoload -Uz compaudit; compaudit' || true); \
    chmod -R a+rX /opt/dotfiles-ci

# Pre-warm prek hook environments (shellcheck-py) so CI skips cold setup.
COPY .pre-commit-config.yaml /tmp/prek-warmup/.pre-commit-config.yaml
RUN set -eux; \
    git init -q /tmp/prek-warmup; \
    prek -C /tmp/prek-warmup prepare-hooks; \
    rm -rf /tmp/prek-warmup; \
    chmod -R a+rwX "$PREK_HOME" "$UV_CACHE_DIR"

# Pre-warm Pi dev dependencies matching config/pi/package-lock.json.
COPY config/pi/package.json config/pi/package-lock.json /opt/dotfiles-ci/pi/
RUN set -eux; \
    npm --prefix /opt/dotfiles-ci/pi ci --ignore-scripts --no-audit --no-fund; \
    cat /opt/dotfiles-ci/pi/package.json /opt/dotfiles-ci/pi/package-lock.json \
        | cksum > /opt/dotfiles-ci/pi/node_modules/.dotfiles-lock-sum; \
    chmod -R a+rX /opt/dotfiles-ci/pi
