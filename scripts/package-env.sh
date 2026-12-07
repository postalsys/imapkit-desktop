# Shared by the package scripts (build-installer.sh, mac-package.sh, linux-package.sh) and release.sh, sourced from the
# root of the tree: the version, the names of the release assets and the check of the boot tests.
VERSION=$(node -p "require('./package.json').version")

fail() {
    echo "$*" >&2
    exit 1
}

# the names of release assets, from sidecar/src/update.js downloadName(), which Help > Check for Updates looks for:
#   asset_names windows | mac | deb:<amd64|arm64> | tar:<amd64|arm64> ...
asset_names() {
    node --input-type=module -e "
        import { downloadName } from './sidecar/src/update.js';
        const names = process.argv.slice(1).map(spec => {
            const [kind, arch] = spec.split(':');
            const linux = arch === 'arm64' ? 'arm64' : 'x64';
            const args = {
                windows: ['win32'],
                mac: ['darwin'],
                deb: ['linux', linux, '/usr/lib/imapkit-desktop/sidecar/src'],
                tar: ['linux', linux, '/home/user/.local/lib/imapkit-desktop/sidecar/src']
            }[kind];
            if (!args || (['deb', 'tar'].includes(kind) && !['amd64', 'arm64'].includes(arch))) {
                throw new Error('No release asset ' + spec);
            }
            return downloadName(...args);
        });
        console.log(names.join(' '));
    " "$@"
}

# the boot test's check of what a package's app answered to --version: expect_version <which app> <its answer>
expect_version() {
    [ "$2" = "ImapKit Desktop ${VERSION}" ] || fail "$1 says '$2', not ImapKit Desktop ${VERSION}"
    echo "$1: $2"
}
