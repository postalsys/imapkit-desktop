# The Linux build container (linux/Dockerfile), sourced by the linux-*.sh scripts. LINUX_ARCH is arm64 (native on
# Apple silicon) or amd64 (through emulation, slow); a first argument arm64 or amd64 of the script sets it and is
# taken off the script's arguments.
# LINUX_NATIVE=1 runs the commands here instead of in Docker, for CI jobs that already run in a debian:13 container
# with the packages of the Dockerfile.
if [ "${1:-}" = arm64 ] || [ "${1:-}" = amd64 ]; then
    LINUX_ARCH=$1
    shift
fi
LINUX_ARCH=${LINUX_ARCH:-arm64}
case "$LINUX_ARCH" in
arm64 | amd64) ;;
*)
    echo "the architecture is arm64 or amd64, not $LINUX_ARCH" >&2
    exit 2
    ;;
esac
if [ -n "${LINUX_NATIVE:-}" ]; then
    LINUX_ARCH=$(dpkg --print-architecture)
fi
LINUX_IMAGE="imapkit-desktop-linux:$LINUX_ARCH"

# builds the image when the Dockerfile changed (Docker's cache makes it quick otherwise). LINUX_IMAGE_BUILT=1 when it
# is built already, as CI does with the GitHub Actions cache
linux_image() {
    [ -n "${LINUX_IMAGE_BUILT:-}" ] && return
    docker build --quiet --platform "linux/$LINUX_ARCH" \
        --build-arg NODE_VERSION="$(tr -d '[:space:]' <scripts/node-version)" \
        -t "$LINUX_IMAGE" -f linux/Dockerfile linux >/dev/null
}

# runs a shell command with the tree at $ROOT, in linux/: in the container (the tree at /src, the crates downloaded
# once into a volume, Cargo's output under build/ of the tree) or here with LINUX_NATIVE. Extra docker options in
# LINUX_DOCKER
linux_run() {
    if [ -n "${LINUX_NATIVE:-}" ]; then
        (cd linux && ROOT="$(cd .. && pwd)" CARGO_TARGET_DIR="$(cd .. && pwd)/build/cargo-linux-$LINUX_ARCH" \
            LINUX_ARCH="$LINUX_ARCH" bash -euo pipefail -c "$1")
        return
    fi
    linux_image
    local tty=-i
    [ -t 0 ] && [ -t 1 ] && tty=-it
    # shellcheck disable=SC2086
    docker run --rm "$tty" --platform "linux/$LINUX_ARCH" \
        -v "$PWD:/src" \
        -v "imapkit-desktop-cargo-registry-$LINUX_ARCH:/opt/cargo/registry" \
        -e ROOT=/src -e LINUX_ARCH="$LINUX_ARCH" \
        -e CARGO_TARGET_DIR="/src/build/cargo-linux-$LINUX_ARCH" -e CARGO_TERM_COLOR=always \
        ${LINUX_DOCKER:-} -w /src/linux "$LINUX_IMAGE" bash -euo pipefail -c "$1"
}
