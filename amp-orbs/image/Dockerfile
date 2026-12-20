FROM docker.io/library/rust:1.97.0-trixie@sha256:b92b8c8574f8f3b207fcb0912fb3e2de4041580b5934d90312d53938c9a038a9 AS builder
RUN apt-get update && apt-get install -y --no-install-recommends musl-tools binutils cmake \
    && find /var/lib/apt/lists -mindepth 1 -delete \
    && rustup target add x86_64-unknown-linux-musl
WORKDIR /src
COPY runtime/ ./
RUN cargo test --locked \
    && cargo build --release --locked --target x86_64-unknown-linux-musl \
    && bin=target/x86_64-unknown-linux-musl/release/ghostrack-amp-runtime \
    && readelf -h "$bin" | grep 'Advanced Micro Devices X86-64' \
    && readelf -l "$bin" > /tmp/elf-program-headers \
    && ! grep -q INTERP /tmp/elf-program-headers \
    && install -m 0755 "$bin" /ghostrack-amp-runtime

FROM docker.io/library/debian:13@sha256:9c6e381421d0f48d1b8133e573f33c185ee16cbf505eda9c4a8a4791b25ea8a6 AS debian

FROM debian AS base
ARG AMP_VERSION
ARG AMP_SHA256
RUN apt-get update && apt-get install -y --no-install-recommends ca-certificates curl gzip util-linux \
    && apt-get clean \
    && find /var/lib/apt/lists -mindepth 1 -delete
COPY image/amp-pin.env /tmp/amp-pin.env
RUN pinned_version="$AMP_VERSION" pinned_sha="$AMP_SHA256" \
    && . /tmp/amp-pin.env \
    && version="${pinned_version:-$AMP_VERSION}" sha="${pinned_sha:-$AMP_SHA256}" \
    && printf '%s\n' "$version" | grep -Ex '0\.0\.[0-9]+-g[0-9a-f]+' \
    && printf '%s\n' "$sha" | grep -Ex '[0-9a-f]{64}' \
    && install -d /usr/local/share/ghostrack-amp \
    && printf 'AMP_VERSION=%s\nAMP_SHA256=%s\n' "$version" "$sha" > /usr/local/share/ghostrack-amp/amp-pin.env \
    && url="https://static.ampcode.com/cli/$version/amp-linux-x64.gz" \
    && printf 'Amp %s\nSHA-256 (uncompressed) %s\nUpstream binary %s\n' "$version" "$sha" "$url" > /usr/local/share/ghostrack-amp/AMP
COPY image/ghostrack-amp-start image/ghostrack-amp-install /usr/local/sbin/
COPY --from=builder /ghostrack-amp-runtime /usr/local/bin/ghostrack-amp-runtime
COPY image/debian-sources /usr/local/share/ghostrack-amp/debian-sources

FROM base AS coordinator
COPY image/ghostrack-amp-dispatch /usr/local/bin/ghostrack-amp-dispatch
# sshd for an operator's login. The platform writes its Ed25519 host key at
# creation: the keys Debian's postinst makes here would be shared by every
# container. No SFTP server (scp -O works; the package stays for
# openssh-server's dependency, only its binary is removed) and no per-login
# records.
RUN apt-get update && apt-get install -y --no-install-recommends openssh-server systemd-standalone-sysusers \
    && apt-get clean \
    && find /var/lib/apt/lists -mindepth 1 -delete \
    && find /etc/ssh -maxdepth 1 -name 'ssh_host_*' -delete \
    && rm /usr/lib/openssh/sftp-server \
    && for record in wtmp btmp lastlog; do ln -sfn /dev/null "/var/log/$record"; done \
    && rm -r /var/lib/wtmpdb \
    && ln -s /dev/null /var/lib/wtmpdb \
    && /bin/sh /usr/local/share/ghostrack-amp/debian-sources
COPY --chmod=0644 image/sshd-ghostrack-amp.conf /etc/ssh/sshd_config.d/ghostrack-amp.conf
USER 0:0
WORKDIR /root
ENTRYPOINT ["/usr/local/sbin/ghostrack-amp-start", "coordinator"]

FROM base AS orb-cli
RUN timeout --kill-after=2s 85s /usr/local/sbin/ghostrack-amp-install orb

FROM base AS orb
RUN apt-get update && apt-get install -y --no-install-recommends \
        bash coreutils git nodejs tmux curl gh ripgrep openssh-client sudo \
    && apt-get clean \
    && find /var/lib/apt/lists -mindepth 1 -delete \
    && install -d -m 0700 /usr/local/lib/ghostrack-amp \
    && groupadd --gid 1000 user \
    && useradd --create-home --uid 1000 --gid 1000 --shell /bin/bash user \
    && printf 'Defaults:user env_keep += "GHOSTRACK_CORE_ORIGIN"\nuser ALL=(ALL:ALL) NOPASSWD: ALL\n' > /etc/sudoers.d/90-ghostrack-orb \
    && chmod 0440 /etc/sudoers.d/90-ghostrack-orb \
    && visudo -c \
    && /bin/sh /usr/local/share/ghostrack-amp/debian-sources
COPY --from=orb-cli /usr/local/bin/amp /usr/local/bin/amp
COPY --from=orb-cli /usr/local/lib/ghostrack-amp/orb-ready /usr/local/lib/ghostrack-amp/orb-ready
COPY image/ghostrack-amp-orb /usr/local/bin/ghostrack-amp-orb
ENV HOME=/home/user
USER 1000:1000
WORKDIR /home/user
ENTRYPOINT ["/usr/local/bin/ghostrack-amp-orb"]
