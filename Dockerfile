# SPDX-License-Identifier: AGPL-3.0-or-later
# SPDX-FileCopyrightText: 2026 Lukáš Ježek <https://github.com/jezeklu>
# Client: only system libraries and Tailscale, Orca comes from the host AppImage at runtime.
# Server: tools for the projects, Orca lives in the home directory, see server/bin/orca-update.
FROM debian:trixie-slim AS base
RUN apt-get update && apt-get upgrade -y \
    && apt-get install -y --no-install-recommends curl ca-certificates \
    && curl -fsSLo /usr/share/keyrings/tailscale-archive-keyring.gpg \
      https://pkgs.tailscale.com/stable/debian/trixie.noarmor.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/debian trixie main" \
      > /etc/apt/sources.list.d/tailscale.list \
    && apt-get update && apt-get install -y --no-install-recommends \
      tailscale iproute2 iptables openssh-client git jq less nano \
      libgtk-3-0t64 libnss3 libnspr4 libasound2t64 libgbm1 libdrm2 \
      libatk-bridge2.0-0t64 libatspi2.0-0t64 libcups2t64 libdbus-1-3 \
      libxcomposite1 libxdamage1 libxrandr2 libxkbcommon0 \
      libwayland-client0 libwayland-cursor0 libwayland-egl1 fonts-dejavu-core \
    && rm -rf /var/lib/apt/lists/* \
    && useradd -m -s /bin/bash -u 30100 dev
# The only UTF-8 locale built into glibc. Without LANG, Orca sets en_US.UTF-8 in its terminals,
# which the image lacks: shells warn and vim falls back to Latin-1.
ENV LANG=C.UTF-8
COPY image/bin/ /usr/local/bin/
# The image is shared through registries, so it carries the license.
COPY LICENSE /usr/share/doc/orca-pods/LICENSE

FROM base AS server
ARG UV_VERSION=0.13.7
ARG UV_SHA256=c5221ff41b7892bfc223543883600125f6a47fe845093e0f5bdff4f359196d83
ARG MISE_VERSION=2026.10.19
ARG MISE_SHA256=3162760f40b6b5f706c60641e4ef5ee7322bc6c54f72fc26a7111b337aa18d9d
ARG COMPOSE_VERSION=5.8.0
ARG COMPOSE_SHA256=b8840f5008c447f41fce0a57ae3adeab42c89b1eb6e6012524bcabbfb4ffbaf6
RUN curl -fsSLo /usr/share/keyrings/githubcli-archive-keyring.gpg \
      https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update && apt-get install -y --no-install-recommends \
      gh glab mc htop ripgrep build-essential python3 xvfb xauth dbus-x11 procps \
      unzip xz-utils file openssl libxss1 libxfixes3 vim bash-completion \
      podman passt uidmap nftables acl netavark aardvark-dns crun libcap2-bin podman-docker shellcheck \
    && curl -fsSL --retry 5 "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-x86_64-unknown-linux-gnu.tar.gz" -o /tmp/uv.tar.gz \
    && echo "$UV_SHA256  /tmp/uv.tar.gz" | sha256sum -c - \
    && tar xzf /tmp/uv.tar.gz --strip-components=1 -C /usr/local/bin \
    && curl -fsSL --retry 5 "https://github.com/jdx/mise/releases/download/v$MISE_VERSION/mise-v$MISE_VERSION-linux-x64" -o /usr/local/bin/mise \
    && echo "$MISE_SHA256  /usr/local/bin/mise" | sha256sum -c - && chmod +x /usr/local/bin/mise \
    # Podman looks for its compose provider here, so "docker compose" and "podman compose" both find it.
    && mkdir -p /usr/local/lib/docker/cli-plugins \
    && curl -fsSL --retry 5 "https://github.com/docker/compose/releases/download/v$COMPOSE_VERSION/docker-compose-linux-x86_64" -o /usr/local/lib/docker/cli-plugins/docker-compose \
    && echo "$COMPOSE_SHA256  /usr/local/lib/docker/cli-plugins/docker-compose" | sha256sum -c - \
    && chmod +x /usr/local/lib/docker/cli-plugins/docker-compose \
    && ln -s /usr/local/lib/docker/cli-plugins/docker-compose /usr/local/bin/docker-compose \
    && NODE=$(curl -fsSL https://nodejs.org/dist/index.json | jq -r '[.[] | select(.version | startswith("v26."))][0].version') \
    && curl -fsSL "https://nodejs.org/dist/$NODE/node-$NODE-linux-x64.tar.xz" -o "/tmp/node-$NODE-linux-x64.tar.xz" \
    && curl -fsSL "https://nodejs.org/dist/$NODE/SHASUMS256.txt" | grep " node-$NODE-linux-x64.tar.xz$" | (cd /tmp && sha256sum -c -) \
    && mkdir /opt/node && tar xJf "/tmp/node-$NODE-linux-x64.tar.xz" --strip-components=1 -C /opt/node \
    && export PATH="/opt/node/bin:$PATH" \
    && npm install -g --prefix /usr/local pnpm @anthropic-ai/claude-code @openai/codex opencode-ai \
    # Libraries for every Playwright browser, projects test with Firefox and WebKit too. They follow
    # the Playwright of the image build, a project with a much newer one may need more.
    && npx -y playwright install-deps \
    && rm -rf /var/lib/apt/lists/* /tmp/* /root/.npm /root/.cache \
    && mkdir -p /secrets \
    # DEPRECATED(host-gitconfig): scripts before v0.4.0 mount ~/.gitconfig of the host here, see DEPRECATED.md.
    && mkdir -p /etc/orca-pods && touch /etc/orca-pods/host.gitconfig \
    && echo 'eval "$(mise activate bash)"' >> /etc/bash.bashrc \
    && echo '. /usr/local/lib/orca-pods/secrets-env.sh' >> /etc/bash.bashrc \
    # Containers inside the server run without no-new-privileges, so no file may be setuid or setgid
    # or carry file capabilities, such as the PTP helper of GStreamer that the WebKit libraries bring.
    # newuidmap and newgidmap get file capabilities instead.
    && find / -xdev -type f -perm /6000 -exec chmod ug-s {} + \
    && find / -xdev -type f -exec getcap {} + | awk '{ print $1 }' | xargs -r setcap -r \
    && setcap cap_setuid=ep /usr/bin/newuidmap && setcap cap_setgid=ep /usr/bin/newgidmap
COPY server/bin/ /usr/local/bin/
COPY server/gitconfig /etc/gitconfig
COPY server/profile.sh /etc/profile.d/orca-pods.sh
COPY server/lib/secrets-env.sh /usr/local/lib/orca-pods/secrets-env.sh
COPY server/mise.toml /etc/mise/config.toml
COPY server/containers.conf /etc/containers/containers.conf
COPY server/registries.conf /etc/containers/registries.conf.d/50-orca-pods.conf
ENV PATH=/home/dev/.local/bin:/home/dev/.local/share/mise/shims:/opt/node/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ENV PNPM_HOME=/home/dev/.local/share/pnpm
CMD ["/usr/local/bin/orca-server-init"]

# Last, so a plain build keeps producing the client.
FROM base AS client
# PulseAudio client library, Chromium needs it for the opt-in audio socket (PODS_AUDIO).
RUN apt-get update && apt-get install -y --no-install-recommends libpulse0 \
    && rm -rf /var/lib/apt/lists/*
CMD ["tailscaled", "--statedir=/state"]
