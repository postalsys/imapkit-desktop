// The sample messages of Messages > Import sample messages: the fixtures of the Structure view
// (shell/fixtures/structure). A packaged app has them next to src/ as fixtures/ (scripts/stage-sidecar.sh and
// scripts/win-package.cmd copy them there), a checkout in the shell folder.

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const SAMPLE_DIRS = [path.join(here, '..', 'fixtures'), path.join(here, '..', '..', 'shell', 'fixtures', 'structure')];

/**
 * The sample messages, by file name
 *
 * @return {Array} `[{ name, raw }]`, the .eml files of the first folder that has them
 */
export function sampleMessages() {
    for (const dir of SAMPLE_DIRS) {
        let names;
        try {
            names = fs.readdirSync(dir).filter(name => name.endsWith('.eml'));
        } catch {
            continue;
        }
        if (names.length) {
            return names.sort().map(name => ({ name, raw: fs.readFileSync(path.join(dir, name)) }));
        }
    }
    throw new Error('The sample messages are missing from this installation');
}
