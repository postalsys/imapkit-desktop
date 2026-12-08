#!/usr/bin/env node
// Checks that a platform's UI test took the screenshot of every feature (docs/cross-platform-plan.md, decision 7).
// The features and their screenshots are shell/features.json; a screenshot <shot> of platform <p> is <folder>/<p>-<shot>.png.
// Fails listing the features whose screenshots are missing. CI runs it right after each platform's UI test.
//
//   node scripts/feature-map.mjs <win|mac|linux> <folder>
import { existsSync, readFileSync, statSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const PLATFORMS = ['win', 'mac', 'linux'];
const [platform, folder] = process.argv.slice(2);
if (!PLATFORMS.includes(platform) || !folder) {
    console.error(`Usage: node scripts/feature-map.mjs <${PLATFORMS.join('|')}> <folder of the UI test's screenshots>`);
    process.exit(2);
}
if (!statSync(folder, { throwIfNoEntry: false })?.isDirectory()) {
    console.error(`${folder} is not a folder, did the ${platform} UI test run?`);
    process.exit(1);
}

const table = join(dirname(fileURLToPath(import.meta.url)), '..', 'shell', 'features.json');
const { features } = JSON.parse(readFileSync(table, 'utf8'));
const missing = features
    .map(feature => ({ ...feature, files: feature.shots.map(shot => `${platform}-${shot}.png`).filter(file => !existsSync(join(folder, file))) }))
    .filter(feature => feature.files.length);

if (missing.length) {
    console.error(`${platform}: ${missing.length} of ${features.length} features have no screenshot in ${folder}:`);
    for (const feature of missing) {
        console.error(`  ${feature.id} (${feature.title}): ${feature.files.join(', ')}`);
    }
    process.exit(1);
}
console.log(`${platform}: all ${features.length} features have their ${features.flatMap(feature => feature.shots).length} screenshots in ${folder}`);
