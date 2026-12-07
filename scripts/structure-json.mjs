// Writes the sidecar's messageStructure of every Structure fixture (shell/fixtures/structure/*.eml) as JSON, one
// <name>.json per fixture, for the shells' golden tests: each builds its rows from this data and must give the golden
// files. The sidecar is the checkout's (sidecar/, with its dependencies installed) or the copy --sidecar names, which
// needs its dependencies and the tables (ui.json next to src/, as scripts/stage-sidecar.sh puts them).
//
//   node scripts/structure-json.mjs [--sidecar <folder>] <out folder>
//
// scripts/linux-test.sh and scripts/win-build.cmd run it; the Mac tests can read the folder the same way.
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL, fileURLToPath } from 'node:url';
import { parseArgs } from 'node:util';

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const usage = () => {
    console.error('usage: node scripts/structure-json.mjs [--sidecar <folder>] <out folder>');
    process.exit(2);
};
let values;
let positionals;
try {
    ({ values, positionals } = parseArgs({ options: { sidecar: { type: 'string' } }, allowPositionals: true }));
} catch {
    usage();
}
if (positionals.length !== 1) {
    usage();
}
const [out] = positionals;
const sidecar = path.resolve(values.sidecar || path.join(root, 'sidecar'));
const { messageStructure } = await import(pathToFileURL(path.join(sidecar, 'src', 'structure.js')).href);
const fixtures = path.join(root, 'shell', 'fixtures', 'structure');
fs.rmSync(out, { recursive: true, force: true });
fs.mkdirSync(out, { recursive: true });
for (const name of fs.readdirSync(fixtures).filter(file => file.endsWith('.eml'))) {
    const structure = await messageStructure(fs.readFileSync(path.join(fixtures, name)));
    fs.writeFileSync(path.join(out, name.slice(0, -4) + '.json'), JSON.stringify(structure));
}
