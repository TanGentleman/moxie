# Build targets are capability packs. The last stage is the default full image
# (Pi, Crush, gh, enforcer); `full-zig` (pack zig) adds Zig, zigpeek, Neovim
# and ZLS; `min` is Pi and Crush without enforcer or gh, so it skips the Zig
# build. Pi and Crush are the harnesses (run.sh --harness); every Pi pack has
# both. `agent` and `agent-gh` are intermediate stages, not packs. images.sh maps pack names to
# targets and tags. Keep the common pins here.
ARG PI_VERSION=1.10.0
ARG ZIG_VERSION=0.17.0
ARG ZIG_PUBKEY=RWSGOq2NVecA2UPNdBUZykf1CCb147pkmdtYxgb3Ti+JO/wCYvhbAb/U
ARG NVIM_VERSION=0.12.6
ARG NVIM_SHA256=8f1f64a0bdb97247034038c3823c6cbad5bdf9ecd5751b85494b71c3ee04c815
ARG ZLS_VERSION=0.17.0
ARG ZLS_SHA256=0d314f3cab30da770328e1b8c84ab89bb308e56dbc26a85ac82429ff02b44873
# The linux arm64 tarball's line in the release's checksums.txt.
ARG CRUSH_VERSION=1.0.0
ARG CRUSH_SHA256=5fa575b79f7546bf6a953b3077effd2026c30825ade12c0dfc67150eeff9ab3e

FROM node:24-bookworm-slim@sha256:115c0283a4266dd3efe6c0cd3841738842d8fd66fb8b4fd2eebbaee2ff7d27b8 AS base
ARG PI_VERSION

LABEL pi-container.pi-version="${PI_VERSION}"

RUN [ "$(uname -m)" = aarch64 ] || (echo "this image currently pins aarch64 only" >&2; exit 1)

RUN apt-get update \
    && apt-get install -y --no-install-recommends bash ca-certificates curl fd-find findutils git iptables jq minisign ripgrep unzip xz-utils \
    && ln -s /usr/bin/fdfind /usr/local/bin/fd \
    && rm -rf /var/lib/apt/lists/*

ENV PI_SKIP_VERSION_CHECK=1 GH_NO_UPDATE_NOTIFIER=1 GIT_TERMINAL_PROMPT=0
WORKDIR /workspace

FROM base AS zig
ARG ZIG_VERSION
ARG ZIG_PUBKEY

# Zig asks automated downloads to use its community mirrors and fall back to
# ziglang.org. Any source is fine: the tarball must carry the Zig signature,
# and the signed comment must name this file (no swapping in another release).
RUN name="zig-$(uname -m)-linux-${ZIG_VERSION}" && file="${name}.tar.xz" && cd /tmp \
    && fetch() { \
         rm -f "$file" "$file.minisig"; \
         curl -fsSL --connect-timeout 10 --max-time 300 -o "$file" "$1/$file?source=tan-toolchains" \
         && curl -fsSL --connect-timeout 10 --max-time 30 -o "$file.minisig" "$1/$file.minisig?source=tan-toolchains" \
         && comment=$(minisign -Vm "$file" -P "${ZIG_PUBKEY}" -Q) \
         && case "$comment" in "timestamp:"[0-9]*[[:space:]]"file:$file"[[:space:]]"hashed") ;; *) false ;; esac; \
       } \
    && mirrors=$(curl -fsSL --max-time 30 https://ziglang.org/download/community-mirrors.txt | shuf || true) \
    && ok=0 && for m in $mirrors "https://ziglang.org/download/${ZIG_VERSION}"; do \
         if fetch "$m"; then echo "zig: $file from $m"; ok=1; break; fi; \
         echo "zig: $m failed" >&2; \
       done \
    && [ "$ok" = 1 ] \
    && mkdir -p /opt/zig \
    && tar -xJf "${name}.tar.xz" -C /opt/zig --strip-components=1 \
    && rm "${name}".tar.xz* \
    && ln -s /opt/zig/zig /usr/local/bin/zig

# Cold `zig init` spends ~50s building compiler_rt and the build runner.
RUN tmp="$(mktemp -d)" \
    && cd "$tmp" \
    && zig init --minimal >/dev/null \
    && zig build >/dev/null \
    && cd / \
    && rm -rf "$tmp"

COPY zigpeek /tmp/zigpeek
RUN cd /tmp/zigpeek \
    && zig build test \
    && zig build --release=small \
    && install -m755 zig-out/bin/zigpeek /usr/local/bin/zigpeek \
    && cd / \
    && rm -rf /tmp/zigpeek
RUN HTTP_PROXY=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 \
    http_proxy=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 \
    zigpeek builtins get @intCast >/dev/null \
    && zigpeek get std.Io.Writer.print >/dev/null
COPY zigpeek/skills/zigpeek/SKILL.md /root/.agents/skills/zigpeek/SKILL.md

COPY enforcer /tmp/enforcer
RUN cd /tmp/enforcer \
    && zig build check \
    && zig build -Dtarget=aarch64-linux-musl --release=small \
    && install -m755 zig-out/bin/enforcer /usr/local/bin/enforcer \
    && cd / \
    && rm -rf /tmp/enforcer
RUN test "$(printf '{"prompt":"hello"}' | enforcer hook; echo $?)" = 0 \
    && test "$(printf '{"prompt":"ghp_abc"}' | enforcer hook 2>/dev/null; echo $?)" = 2 \
    && enforcer --help >/dev/null
# Exercise the extension write path in the image, including PI_CODING_AGENT_DIR.
RUN tmp=$(mktemp -d) \
    && mkdir -p "$tmp/agent" \
    && HOME="$tmp" PI_CODING_AGENT_DIR="$tmp/agent" enforcer on >/dev/null \
    && test -f "$tmp/agent/extensions/enforcer.ts" \
    && HOME="$tmp" PI_CODING_AGENT_DIR="$tmp/agent" enforcer off >/dev/null \
    && test ! -e "$tmp/agent/extensions/enforcer.ts" \
    && rm -rf "$tmp"
RUN [ "$(zig version)" = "$ZIG_VERSION" ] \
    || (echo "zig version mismatch: expected ${ZIG_VERSION}, got $(zig version)" >&2; exit 1)

FROM base AS nvim
ARG NVIM_VERSION
ARG NVIM_SHA256

RUN name="nvim-linux-arm64" && cd /tmp \
    && curl -fsSLO "https://github.com/neovim/neovim/releases/download/v${NVIM_VERSION}/${name}.tar.gz" \
    && printf '%s  %s\n' "${NVIM_SHA256}" "${name}.tar.gz" | sha256sum -c - \
    && tar -xzf "${name}.tar.gz" -C /opt \
    && rm "${name}.tar.gz" \
    && ln -s "/opt/${name}/bin/nvim" /usr/local/bin/nvim
RUN got="$(nvim --version | sed -n 's/^NVIM v//p')" \
    && [ "$got" = "$NVIM_VERSION" ] \
    || (echo "nvim version mismatch: expected ${NVIM_VERSION}, got ${got:-nothing}" >&2; exit 1)
RUN nvim --headless -c 'lua assert(vim.log.levels.INFO ~= nil)' -c q
RUN printf 'const std = @import("std");\n' > /tmp/nvim-filetype.zig \
    && (nvim --headless /tmp/nvim-filetype.zig -c 'set ft?' -c q 2>&1 | grep -q 'filetype=zig') \
    && rm /tmp/nvim-filetype.zig \
    || (rm -f /tmp/nvim-filetype.zig; echo "nvim did not detect filetype=zig" >&2; exit 1)

# Crush is one static Go binary; its release tarball is checked against the
# pinned checksum. The pack sets its env (crush_env below) so it never fetches
# the provider catalog or sends metrics; its update check goes to GitHub only,
# fails quietly behind the proxy, and has no switch.
FROM base AS crush
ARG CRUSH_VERSION
ARG CRUSH_SHA256
RUN name="crush_${CRUSH_VERSION}_Linux_arm64" && cd /tmp \
    && curl -fsSLO "https://github.com/charmbracelet/crush/releases/download/v${CRUSH_VERSION}/${name}.tar.gz" \
    && printf '%s  %s\n' "${CRUSH_SHA256}" "${name}.tar.gz" | sha256sum -c - \
    && tar -xzf "${name}.tar.gz" \
    && install -m755 "${name}/crush" /usr/local/bin/crush \
    && rm -rf "${name}" "${name}.tar.gz"
RUN crush --version 2>&1 | grep -qF "${CRUSH_VERSION}" \
    || (echo "crush version mismatch: expected ${CRUSH_VERSION}, got $(crush --version 2>&1)" >&2; exit 1)
# The embedded provider catalog has OpenRouter's models with no network: a
# dead proxy makes any request fail.
RUN tmp=$(mktemp -d) \
    && out=$(HOME="$tmp" CRUSH_DISABLE_PROVIDER_AUTO_UPDATE=1 CRUSH_DISABLE_METRICS=1 \
       OPENROUTER_API_KEY=sk-or-v1-placeholder HTTP_PROXY=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 \
       crush -c "$tmp" models inkling-2-small 2>&1 || true) \
    && rm -rf "$tmp" \
    && case $out in *thinkingmachines/inkling-2-small*) ;; \
         *) printf 'crush lists no thinkingmachines/inkling-2-small without network:\n%s\n' "$out" >&2; exit 1 ;; esac

FROM base AS zls
ARG ZIG_VERSION
ARG ZLS_VERSION
ARG ZLS_SHA256

# A ZLS built for another Zig silently mis-parses the project, so keep the pins together.
RUN [ "${ZLS_VERSION}" = "${ZIG_VERSION}" ] \
    || (echo "ZLS_VERSION (${ZLS_VERSION}) must match ZIG_VERSION (${ZIG_VERSION})" >&2; exit 1)
RUN name="zls-$(uname -m)-linux" && cd /tmp \
    && curl -fsSLO "https://github.com/zigtools/zls/releases/download/${ZLS_VERSION}/${name}.tar.xz" \
    && printf '%s  %s\n' "${ZLS_SHA256}" "${name}.tar.xz" | sha256sum -c - \
    && mkdir -p /opt/zls \
    && tar -xJf "${name}.tar.xz" -C /opt/zls \
    && rm "${name}.tar.xz" \
    && ln -s /opt/zls/zls /usr/local/bin/zls
RUN [ "$(zls --version)" = "$ZLS_VERSION" ] \
    || (echo "zls version mismatch: expected ${ZLS_VERSION}, got $(zls --version)" >&2; exit 1)

# enforcer is built with Zig but runs without it, so every pack but min has
# it.
FROM base AS core
COPY --from=zig /usr/local/bin/enforcer /usr/local/bin/enforcer
ENV PI_CONTAINER_CAPABILITIES="enforcer,netlock"

FROM core AS tools
ARG ZIG_VERSION
LABEL pi-container.zig-version="${ZIG_VERSION}"
COPY --from=zig /opt/zig /opt/zig
COPY --from=zig /usr/local/bin/zigpeek /usr/local/bin/zigpeek
COPY --from=zig /root/.agents/skills/zigpeek /root/.agents/skills/zigpeek
RUN ln -s /opt/zig/zig /usr/local/bin/zig
ENV PI_CONTAINER_CAPABILITIES="zig,zigpeek,enforcer,netlock"
ARG PI_CONTAINER_SOURCE_HASH=""
LABEL pi-container.source-hash="${PI_CONTAINER_SOURCE_HASH}"
CMD ["bash"]

FROM core AS agent
ARG PI_VERSION
ARG CRUSH_VERSION
RUN npm install -g --ignore-scripts "@earendil-works/pi-coding-agent@${PI_VERSION}"
COPY --from=crush /usr/local/bin/crush /usr/local/bin/crush
# crush_env, as in min.
ENV CRUSH_DISABLE_PROVIDER_AUTO_UPDATE=1 CRUSH_DISABLE_METRICS=1 DO_NOT_TRACK=1 \
    CRUSH_GLOBAL_CONFIG=/etc/pi-crush
RUN mkdir -p /etc/pi-crush
LABEL pi-container.crush-version="${CRUSH_VERSION}"
ENV PI_CONTAINER_PI_VERSION="${PI_VERSION}" \
    PI_CONTAINER_CRUSH_VERSION="${CRUSH_VERSION}" \
    PI_CONTAINER_CAPABILITIES="enforcer,netlock,pi,crush"
CMD ["pi"]

# No enforcer, so nothing here waits for the zig stage. base has iptables, so
# the egress lock still works.
FROM base AS min
ARG PI_VERSION
ARG CRUSH_VERSION
RUN npm install -g --ignore-scripts "@earendil-works/pi-coding-agent@${PI_VERSION}"
COPY --from=crush /usr/local/bin/crush /usr/local/bin/crush
# crush_env: no catalog fetch, no metrics; run.sh mounts the config it writes
# at /etc/pi-crush/crush.json.
ENV CRUSH_DISABLE_PROVIDER_AUTO_UPDATE=1 CRUSH_DISABLE_METRICS=1 DO_NOT_TRACK=1 \
    CRUSH_GLOBAL_CONFIG=/etc/pi-crush
RUN mkdir -p /etc/pi-crush
LABEL pi-container.crush-version="${CRUSH_VERSION}"
ENV PI_CONTAINER_PI_VERSION="${PI_VERSION}" \
    PI_CONTAINER_CRUSH_VERSION="${CRUSH_VERSION}" \
    PI_CONTAINER_CAPABILITIES="netlock,pi,crush"
CMD ["pi"]
# build.sh records what the pack was built from (pi_pack_source_hash), so
# run.sh can refuse an image older than the checkout.
ARG PI_CONTAINER_SOURCE_HASH=""
LABEL pi-container.source-hash="${PI_CONTAINER_SOURCE_HASH}"

FROM agent AS agent-gh
RUN apt-get update \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /usr/share/keyrings/githubcli.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update && apt-get install -y --no-install-recommends gh \
    && rm -rf /var/lib/apt/lists/*
# gh supplies GITHUB_TOKEN to git; rewrite SSH remotes to HTTPS so it applies.
RUN git config --system credential.https://github.com.helper '!gh auth git-credential' \
    && git config --system url.https://github.com/.insteadOf git@github.com: \
    && git config --system --add url.https://github.com/.insteadOf ssh://git@github.com/ \
    && git config --system safe.directory '*'
ENV PI_CONTAINER_CAPABILITIES="enforcer,netlock,pi,crush,gh"

FROM tools AS editor
ARG NVIM_VERSION
ARG ZLS_VERSION
LABEL pi-container.nvim-version="${NVIM_VERSION}" \
      pi-container.zls-version="${ZLS_VERSION}"
COPY --from=nvim /opt/nvim-linux-arm64 /opt/nvim-linux-arm64
COPY --from=zls /opt/zls /opt/zls
RUN ln -s /opt/nvim-linux-arm64/bin/nvim /usr/local/bin/nvim \
    && ln -s /opt/zls/zls /usr/local/bin/zls
ENV PI_CONTAINER_CAPABILITIES="zig,zigpeek,enforcer,netlock,nvim,zls"
ARG PI_CONTAINER_SOURCE_HASH=""
LABEL pi-container.source-hash="${PI_CONTAINER_SOURCE_HASH}"

# Opt-in: full plus the Zig toolchain, zigpeek and its skill (Pi and Crush
# both read ~/.agents/skills), Neovim and ZLS.
FROM agent-gh AS full-zig
ARG ZIG_VERSION
ARG NVIM_VERSION
ARG ZLS_VERSION
LABEL pi-container.zig-version="${ZIG_VERSION}" \
      pi-container.nvim-version="${NVIM_VERSION}" \
      pi-container.zls-version="${ZLS_VERSION}"
COPY --from=zig /opt/zig /opt/zig
COPY --from=zig /usr/local/bin/zigpeek /usr/local/bin/zigpeek
COPY --from=zig /root/.agents/skills/zigpeek /root/.agents/skills/zigpeek
COPY --from=nvim /opt/nvim-linux-arm64 /opt/nvim-linux-arm64
COPY --from=zls /opt/zls /opt/zls
RUN ln -s /opt/zig/zig /usr/local/bin/zig \
    && ln -s /opt/nvim-linux-arm64/bin/nvim /usr/local/bin/nvim \
    && ln -s /opt/zls/zls /usr/local/bin/zls
ENV PI_CONTAINER_CAPABILITIES="zig,zigpeek,enforcer,netlock,pi,crush,gh,nvim,zls"
CMD ["pi"]
ARG PI_CONTAINER_SOURCE_HASH=""
LABEL pi-container.source-hash="${PI_CONTAINER_SOURCE_HASH}"

# The default image, last so a plain `container build` produces it.
FROM agent-gh AS full
CMD ["pi"]
ARG PI_CONTAINER_SOURCE_HASH=""
LABEL pi-container.source-hash="${PI_CONTAINER_SOURCE_HASH}"
