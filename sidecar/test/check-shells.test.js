// scripts/check-shells.sh: a change to what the three shells follow has to change each of them
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { OUTPUTS } from '../../scripts/gen-shells.mjs';

const script = join(dirname(fileURLToPath(import.meta.url)), '..', '..', 'scripts', 'check-shells.sh');
const skip = process.platform === 'win32' && 'needs bash';
const run = (files, env = {}) =>
    spawnSync('bash', [script], { input: files.join('\n') + '\n', env: { ...process.env, SHELLS_PARTIAL: '', ...env }, encoding: 'utf8' });

const passes = [
    ['a change of one shell only', ['host-win/src/main.cpp', 'sidecar/src/index.js']],
    ['the tables with all three shells', ['shell/ui.toml', 'host-win/src/app.cpp', 'mac/Sources/ImapKitDesktopKit/App.swift', 'linux/src/main.rs']],
    ['the protocol with all three shells', ['docs/protocol.md', 'host-win/src/sidecar.cpp', 'mac/Package.swift', 'linux/src/sidecar.rs']]
];
for (const [name, files] of passes) {
    test(`passes: ${name}`, { skip }, () => assert.equal(run(files).status, 0));
}

test('fails a table change without a shell and names the missing ones', { skip }, () => {
    const result = run(['shell/settings.toml', 'mac/Sources/ImapKitDesktopKit/Settings.swift']);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /shell\/settings\.toml/);
    assert.match(result.stderr, /host-win\/ linux\//);
    assert.doesNotMatch(result.stderr, /mac\//);
});

test('the protocol and the feature list count too', { skip }, () => {
    for (const file of ['docs/protocol.md', 'shell/features.json']) {
        const result = run([file, 'linux/src/main.rs']);
        assert.equal(result.status, 1, file);
        assert.match(result.stderr, /host-win\/ mac\//);
    }
});

test('the generated files do not count as a change of the shell', { skip }, () => {
    // what scripts/gen-shells.mjs writes into the shells, so a new output there that the script would count fails here
    const generated = OUTPUTS.map(([file]) => file).filter(file => !file.startsWith('shell/'));
    const result = run(['shell/ui.toml', ...generated]);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /host-win\/ mac\/ linux\//);
});

test('the shells: partial label lets it pass', { skip }, () => {
    const result = run(['shell/ui.toml'], { SHELLS_PARTIAL: 'true' });
    assert.equal(result.status, 0);
    assert.match(result.stdout, /shells: partial/);
});
