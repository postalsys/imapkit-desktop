# The Linux build and test environment of ImapKit Desktop: Debian 13 (trixie), whose GTK 4 and libadwaita are the
# oldest the app supports, with their development files, a pinned stable Rust from rustup, Node.js from nodejs.org for
# the sidecar's npm install (the app bundles its own node, scripts/fetch-node.sh), and Xvfb with a D-Bus session for
# the headless UI end-to-end test (with a CJK font, so the samples with Chinese or Japanese text show it). scripts/
# linux-build.sh, linux-test.sh and linux-ui-e2e.sh run in it.
FROM debian:13

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential pkg-config ca-certificates curl xz-utils git libarchive-tools \
        libgtk-4-dev libadwaita-1-dev libwebkitgtk-6.0-dev librsvg2-common \
        xvfb xauth dbus dbus-x11 appstream desktop-file-utils \
        fonts-cantarell fonts-dejavu-core fonts-noto-cjk adwaita-icon-theme \
    && rm -rf /var/lib/apt/lists/*

# the pinned Rust of rust-toolchain.toml, for every user of the image (the scripts run it as the caller's uid)
ENV RUSTUP_HOME=/opt/rustup CARGO_HOME=/opt/cargo PATH=/opt/cargo/bin:/opt/node/bin:$PATH
COPY rust-toolchain.toml /tmp/rust-toolchain.toml
RUN version=$(sed -n 's/^channel = "\(.*\)"/\1/p' /tmp/rust-toolchain.toml) \
    && curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain "$version" \
        --component clippy --component rustfmt \
    && chmod -R a+rwX /opt/rustup /opt/cargo

# Node.js for npm (the sidecar's production dependencies). The version comes from scripts/node-version through
# scripts/linux-env.sh. Unpacked with bsdtar: GNU tar fails to create its files in an amd64 image under Rosetta
ARG NODE_VERSION=v24.22.1
RUN arch=$(dpkg --print-architecture | sed 's/amd64/x64/') \
    && mkdir -p /opt/node \
    && curl -sSfL -o /tmp/node.tar.xz "https://nodejs.org/dist/${NODE_VERSION}/node-${NODE_VERSION}-linux-${arch}.tar.xz" \
    && bsdtar -xf /tmp/node.tar.xz -C /opt/node --strip-components 1 \
    && rm /tmp/node.tar.xz \
    && node --version
