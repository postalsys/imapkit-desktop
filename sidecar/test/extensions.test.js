// The Extensions section's catalog (src/extensions.js)
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { GROUPS, IMPLIES, CONFLICTS, PRESETS, impliedBy, extensionsView } from '../src/extensions.js';

const require = createRequire(import.meta.url);
// read the way src/index.js reads it, the file is not one of the package's exports
const help = JSON.parse(fs.readFileSync(path.join(path.dirname(require.resolve('imapkit/package.json')), 'dist', 'plugin-help.json'), 'utf8'));
const names = GROUPS.flatMap(group => group.extensions.map(extension => extension.name));

describe('the extension catalog', () => {
    it('lists every plugin of ImapKit once', () => {
        assert.deepEqual([...names].sort(), Object.keys(help).sort());
        assert.equal(new Set(names).size, names.length);
    });

    it('names only known plugins in what loads what, the conflicts and the presets', () => {
        const known = new Set(names);
        for (const [name, others] of Object.entries(IMPLIES)) for (const other of [name, ...others]) assert.ok(known.has(other), other);
        for (const [name, other] of Object.entries(CONFLICTS)) assert.ok(known.has(name) && known.has(other) && CONFLICTS[other] === name);
        for (const preset of PRESETS) for (const name of preset.extensions) assert.ok(known.has(name), `${preset.id}: ${name}`);
    });

    it('has a summary and a page for every extension, without dashes', () => {
        for (const group of GROUPS)
            for (const extension of group.extensions) {
                assert.ok(extension.summary && extension.doc, extension.name);
                assert.doesNotMatch(extension.summary, /[–—]/);
            }
    });

    it('tells what a selection loads besides, LITERAL- not with LITERAL+', () => {
        assert.deepEqual(impliedBy(['QRESYNC']), { ENABLE: 'QRESYNC', CONDSTORE: 'QRESYNC' });
        assert.ok('LITERALMINUS' in impliedBy(['IMAP4REV2']));
        assert.ok(!('LITERALMINUS' in impliedBy(['IMAP4REV2', 'LITERALPLUS'])));
    });

    it('describes the selection for the section', () => {
        const view = extensionsView(['QRESYNC', 'LITERALPLUS', 'LITERALMINUS'], help);
        const find = name => view.groups.flatMap(group => group.extensions).find(extension => extension.name === name);
        assert.equal(find('QRESYNC').selected, true);
        assert.equal(find('CONDSTORE').loadedBy, 'QRESYNC');
        assert.equal(find('LITERALPLUS').conflictsWith, 'LITERALMINUS');
        assert.equal(find('IDLE').selected, false);
        assert.match(find('COMPRESS').url, /^https:\/\/imapkit\.com\/docs\/extensions\/authentication-and-transport#compressdeflate$/);
        assert.match(find('ACL').help, /RFC4314/);
    });

    it('writes the note under an extension and its search text', () => {
        const view = extensionsView(['QRESYNC', 'LITERALPLUS', 'LITERALMINUS'], help);
        const find = name => view.groups.flatMap(group => group.extensions).find(extension => extension.name === name);
        assert.equal(find('CONDSTORE').note, 'Loaded by QRESYNC.');
        assert.equal(find('LITERALPLUS').note, 'Can not run together with LITERALMINUS, the server refuses to start.');
        assert.equal(find('IDLE').note, null);
        const utf8 = find('UTF8-ACCEPT');
        assert.ok(utf8.search.includes('utf8=accept') && utf8.search.includes('utf8-accept') && utf8.search.includes('utf-8 in headers'));
        assert.equal(utf8.search, utf8.search.toLowerCase());
        assert.ok(find('ACL').search.includes('rfc4314'));
    });

    it('loads in Everything every extension that can run together', () => {
        const everything = PRESETS.find(preset => preset.id === 'everything').extensions;
        assert.deepEqual(names.filter(name => !everything.includes(name)).sort(), ['LITERALMINUS', 'LOGINDISABLED', 'SAVELIMIT']);
        for (const name of everything) assert.ok(!everything.includes(CONFLICTS[name]), name);
    });
});
