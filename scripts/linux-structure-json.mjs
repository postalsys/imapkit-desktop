// Writes the sidecar's messageStructure of every Structure fixture (shell/fixtures/structure/*.eml) as JSON, for the
// Linux app's golden Outline test (linux/src/structure.rs): the shell builds its rows from this data and must give
// the golden files. scripts/linux-test.sh runs it with a copy of the sidecar that has its dependencies.
//
//   node scripts/linux-structure-json.mjs <sidecar folder with node_modules> <out folder>
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL, fileURLToPath } from 'node:url';

const [sidecar, out] = process.argv.slice(2);
if (!sidecar || !out) {
    console.error('usage: node scripts/linux-structure-json.mjs <sidecar folder> <out folder>');
    process.exit(2);
}
const { messageStructure } = await import(pathToFileURL(path.join(path.resolve(sidecar), 'src', 'structure.js')).href);
const fixtures = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', 'shell', 'fixtures', 'structure');
fs.rmSync(out, { recursive: true, force: true });
fs.mkdirSync(out, { recursive: true });
for (const name of fs.readdirSync(fixtures).filter(file => file.endsWith('.eml'))) {
    const structure = await messageStructure(fs.readFileSync(path.join(fixtures, name)));
    fs.writeFileSync(path.join(out, name.slice(0, -4) + '.json'), JSON.stringify(structure));
}
