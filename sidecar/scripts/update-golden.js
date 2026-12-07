// Rewrites the golden Outline files of the Structure fixtures (shell/fixtures/structure/<name>.outline.txt) from what
// the sidecar gives now: `npm run update-golden`. Review the diff, the files are what every shell's rows must match
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { messageStructure, outlineText } from '../src/structure.js';

const dir = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', '..', 'shell', 'fixtures', 'structure');
for (const file of fs.readdirSync(dir).filter(name => name.endsWith('.eml'))) {
    const golden = path.join(dir, file.replace(/\.eml$/, '.outline.txt'));
    fs.writeFileSync(golden, outlineText(await messageStructure(fs.readFileSync(path.join(dir, file)))));
    console.log(path.relative(process.cwd(), golden));
}
