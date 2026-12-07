// What Help > Check for Updates tells: whether the latest GitHub release is newer, and where its installer is

// the download of each platform, without a version in its name: the Windows setup, the Mac disk image, and on Linux
// the package of the architecture, or the tarball when the app does not run from the package's place
export const SETUP_NAME = 'ImapKitDesktop-Setup.exe';

/**
 * The name of the release asset this platform installs from
 *
 * @param {String} [platform] process.platform
 * @param {String} [arch] process.arch
 * @param {String} [installedAt] the folder the sidecar runs from
 * @return {String}
 */
export function downloadName(platform = process.platform, arch = process.arch, installedAt = import.meta.dirname || '') {
    if (platform === 'darwin') {
        return 'ImapKitDesktop.dmg';
    }
    if (platform === 'linux') {
        return installedAt.startsWith('/usr/lib/')
            ? `ImapKitDesktop-${arch === 'arm64' ? 'arm64' : 'amd64'}.deb`
            : `ImapKitDesktop-linux-${arch === 'arm64' ? 'arm64' : 'x86_64'}.tar.gz`;
    }
    return SETUP_NAME;
}

/**
 * Compares two x.y.z versions
 *
 * @return {Number} positive when a is newer, negative when b is newer, 0 when equal
 */
export function compareVersions(a, b) {
    const parts = version => version.split('.').map(part => parseInt(part, 10) || 0);
    const [x, y] = [parts(a), parts(b)];
    for (let i = 0; i < 3; i++) {
        if ((x[i] || 0) !== (y[i] || 0)) {
            return (x[i] || 0) - (y[i] || 0);
        }
    }
    return 0;
}

/**
 * The update answer for the latest release of the GitHub API, null when there is no release yet
 *
 * @param {Object|null} release The release object of the GitHub API
 * @param {String} current The running version
 * @param {String} [asset] The download of this platform, downloadName()
 * @return {Object} `{ current, latest, newer, url, download }`: `url` is the release page, `download` the installer
 * itself (the release page when the release has no installer)
 */
export function releaseUpdate(release, current, asset = downloadName()) {
    if (!release) {
        return { current, latest: null, newer: false, url: null, download: null };
    }
    const latest = String(release.tag_name || '').replace(/^v/, '');
    const setup = (release.assets || []).find(item => item.name === asset);
    return {
        current,
        latest,
        newer: compareVersions(latest, current) > 0,
        url: release.html_url,
        download: setup ? setup.browser_download_url : release.html_url
    };
}
