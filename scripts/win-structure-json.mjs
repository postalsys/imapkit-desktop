// The sidecar's messageStructure of every Structure fixture (shell/fixtures/structure) as JSON files in a folder, for
// the Windows shell's unit test (host-win/tests/structure_test.cpp), which builds its Outline rows from them and
// compares them with the golden files. Run by scripts/win-build.cmd: node scripts/win-structure-json.mjs <folder>
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const root = path.join(path.dirname(fileURLToPath(import.meta.url)), '..');
const { messageStructure } = await import(pathToFileURL(path.join(root, 'sidecar', 'src', 'structure.js')).href);
const fixtures = path.join(root, 'shell', 'fixtures', 'structure');
const out = process.argv[2];
fs.mkdirSync(out, { recursive: true });
for (const name of fs.readdirSync(fixtures).filter(file => file.endsWith('.eml'))) {
    const result = await messageStructure(fs.readFileSync(path.join(fixtures, name)));
    fs.writeFileSync(path.join(out, name.slice(0, -4) + '.json'), JSON.stringify(result));
}
