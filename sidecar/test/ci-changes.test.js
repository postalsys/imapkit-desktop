// scripts/ci-changes.sh: which platform jobs of CI a change runs
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const script = join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'scripts', 'ci-changes.sh');
const run = (files, args = [], env = {}) =>
    Object.fromEntries(
        // with --all or the full-ci label the script reads no input, writing to it could fail with EPIPE
        execFileSync('bash', [script, ...args], {
            input: args.length || env.FULL_CI === 'true' ? '' : files.join('\n') + '\n',
            env: { ...process.env, FULL_CI: '', ...env }
        })
            .toString()
            .trim()
            .split('\n')
            .map(line => line.split('='))
    );
const none = { windows: 'false', mac: 'false', linux: 'false' };
const all = { windows: 'true', mac: 'true', linux: 'true' };

const cases = [
    ['documentation runs no platform', ['docs/design.md', 'README.md'], none],
    ['the settings of Prettier run no platform', ['.prettierrc.json', '.prettierignore', 'package-lock.json'], none],
    ['the root package.json runs all three, the builds take its version', ['package.json'], all],
    ['the formatter settings of a shell run its platform', ['host-win/.clang-format', 'mac/.swift-format'], { ...none, windows: 'true', mac: 'true' }],
    ['the screenshot scripts run no platform', ['scripts/review-shots.sh', 'scripts/docs-screenshots.sh'], none],
    ['the feature map runs all three', ['scripts/feature-map.mjs', 'shell/features.json'], all],
    ['a Windows file runs Windows', ['host-win/src/main.cpp', 'scripts/win-ui-test.sh'], { ...none, windows: 'true' }],
    ['a Mac file runs the Mac', ['mac/Sources/ImapKitDesktopKit/App.swift'], { ...none, mac: 'true' }],
    ['a Linux file runs Linux', ['linux/src/main.rs', 'scripts/linux-build.sh'], { ...none, linux: 'true' }],
    ['two platforms run both', ['mac/Package.swift', 'linux/Cargo.toml'], { ...none, mac: 'true', linux: 'true' }],
    ['the sidecar runs all three', ['sidecar/src/index.js'], all],
    ['the tables run all three', ['shell/ui.toml'], all],
    ['the workflow runs all three', ['.github/workflows/ci.yml'], all]
];

for (const [name, files, expected] of cases) {
    test(name, { skip: process.platform === 'win32' && 'needs bash' }, () => assert.deepEqual(run(files), expected));
}

test('--all and the full-ci label run all three', { skip: process.platform === 'win32' && 'needs bash' }, () => {
    assert.deepEqual(run(['docs/a.md'], ['--all']), all);
    assert.deepEqual(run(['docs/a.md'], [], { FULL_CI: 'true' }), all);
});
