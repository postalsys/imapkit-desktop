// scripts/feature-map.mjs and shell/features.json: every feature has its screenshots on every platform
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..', '..');
const script = join(root, 'scripts', 'feature-map.mjs');
const { features } = JSON.parse(readFileSync(join(root, 'shell', 'features.json'), 'utf8'));
const run = (...args) => spawnSync(process.execPath, [script, ...args], { encoding: 'utf8' });

test('the feature list is well formed', () => {
    const ids = features.map(feature => feature.id);
    assert.equal(new Set(ids).size, ids.length, 'the ids are unique');
    const shots = features.flatMap(feature => feature.shots);
    assert.equal(new Set(shots).size, shots.length, 'no shot belongs to two features');
    for (const feature of features) {
        assert.match(feature.id, /^[a-z]+(-[a-z]+)*$/);
        assert.ok(feature.title && feature.shots.length, feature.id);
        for (const shot of feature.shots) {
            assert.match(shot, /^(light|dark)-[a-z]+(-[a-z]+)*$/, `${feature.id}: ${shot}`);
        }
    }
});

test('passes a folder with every screenshot and fails one that lacks some, naming them', t => {
    const folder = mkdtempSync(join(tmpdir(), 'feature-map-'));
    t.after(() => rmSync(folder, { recursive: true, force: true }));
    for (const shot of features.flatMap(feature => feature.shots)) {
        writeFileSync(join(folder, `mac-${shot}.png`), '');
    }
    const passed = run('mac', folder);
    assert.equal(passed.status, 0, passed.stderr);
    // another platform's names do not count
    assert.equal(run('linux', folder).status, 1);

    const [feature] = features;
    rmSync(join(folder, `mac-${feature.shots[0]}.png`));
    const failed = run('mac', folder);
    assert.equal(failed.status, 1);
    assert.match(failed.stderr, new RegExp(`^  ${feature.id} .*mac-${feature.shots[0]}\\.png`, 'm'));
    assert.match(failed.stderr, /^mac: 1 of \d+ features/m);
});

test('refuses an unknown platform or a missing folder', () => {
    assert.equal(run('windows', root).status, 2);
    assert.equal(run('win', join(root, 'no-such-folder')).status, 1);
});
