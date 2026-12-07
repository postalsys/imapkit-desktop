// The shared tables of the shells (shell/ui.toml, written as shell/generated/ui.json by scripts/gen-shells.mjs): the
// sidecar takes the words of the text it composes for the Structure view from them, so every shell says the same. A
// packaged app has the file next to src/ as ui.json (scripts/stage-sidecar.sh and scripts/win-package.cmd copy it
// there), a checkout in shell/generated.

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const TABLE_FILES = [path.join(here, '..', 'ui.json'), path.join(here, '..', '..', 'shell', 'generated', 'ui.json')];

let tables = null;

/**
 * The tables, read on first use
 *
 * @return {Object} `{ words, structureHints, structureProblems, ... }` of shell/generated/ui.json
 */
export function uiTables() {
    if (!tables) {
        const file = TABLE_FILES.find(name => fs.existsSync(name));
        if (!file) {
            throw new Error('The tables of the shells (ui.json) are missing from this installation');
        }
        tables = JSON.parse(fs.readFileSync(file, 'utf8'));
    }
    return tables;
}

/**
 * Words of the tables with their {name} placeholders filled in
 *
 * @param {String} id A key of [words]
 * @param {Object} [values] The values by placeholder name
 * @return {String}
 */
export function words(id, values = {}) {
    const text = uiTables().words[id];
    if (typeof text !== 'string') {
        throw new Error('The tables have no words ' + id);
    }
    return text.replace(/\{(\w+)\}/g, (match, name) => (Object.hasOwn(values, name) ? String(values[name]) : match));
}
