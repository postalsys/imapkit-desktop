// The answer of Help > Check for Updates

import { describe, it } from 'node:test';
import assert from 'node:assert';
import { compareVersions, releaseUpdate, downloadName, SETUP_NAME } from '../src/update.js';

describe('check for updates', () => {
    const release = {
        tag_name: 'v0.3.0',
        html_url: 'https://github.com/postalsys/imapkit-desktop/releases/tag/v0.3.0',
        assets: [
            { name: 'hashes.txt', browser_download_url: 'https://example.com/hashes.txt' },
            { name: 'ImapKitDesktop-Setup.exe', browser_download_url: 'https://example.com/ImapKitDesktop-Setup.exe' }
        ]
    };

    it('offers the installer of a newer release for download', () => {
        assert.deepStrictEqual(releaseUpdate(release, '0.2.0', SETUP_NAME), {
            current: '0.2.0',
            latest: '0.3.0',
            newer: true,
            url: release.html_url,
            download: 'https://example.com/ImapKitDesktop-Setup.exe'
        });
        assert.strictEqual(releaseUpdate(release, '0.3.0').newer, false);
    });

    it('falls back to the release page without an installer, and handles no release at all', () => {
        assert.strictEqual(releaseUpdate({ ...release, assets: [] }, '0.2.0').download, release.html_url);
        assert.deepStrictEqual(releaseUpdate(null, '0.2.0'), { current: '0.2.0', latest: null, newer: false, url: null, download: null });
    });

    it('offers each platform its own download', () => {
        assert.strictEqual(downloadName('win32', 'x64', 'C:\\Program Files'), 'ImapKitDesktop-Setup.exe');
        assert.strictEqual(downloadName('darwin', 'arm64', '/Applications/ImapKit Desktop.app/Contents/Resources/sidecar/src'), 'ImapKitDesktop.dmg');
        assert.strictEqual(downloadName('linux', 'x64', '/usr/lib/imapkit-desktop/sidecar/src'), 'ImapKitDesktop-amd64.deb');
        assert.strictEqual(downloadName('linux', 'arm64', '/usr/lib/imapkit-desktop/sidecar/src'), 'ImapKitDesktop-arm64.deb');
        assert.strictEqual(downloadName('linux', 'x64', '/home/a/.local/lib/imapkit-desktop/sidecar/src'), 'ImapKitDesktop-linux-x86_64.tar.gz');
        const dmg = { ...release, assets: [...release.assets, { name: 'ImapKitDesktop.dmg', browser_download_url: 'https://example.com/ImapKitDesktop.dmg' }] };
        assert.strictEqual(releaseUpdate(dmg, '0.2.0', 'ImapKitDesktop.dmg').download, 'https://example.com/ImapKitDesktop.dmg');
    });

    it('compares versions by number', () => {
        assert.ok(compareVersions('0.10.0', '0.9.1') > 0);
        assert.strictEqual(compareVersions('1.0', '1.0.0'), 0);
    });
});
