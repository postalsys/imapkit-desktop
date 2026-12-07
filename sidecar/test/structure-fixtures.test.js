// The fixture messages of the Structure view (shell/fixtures/structure): every one matches its golden Outline file,
// every part has FETCH names that match its section number and content that messagePart gives, and nothing of a
// message reaches the result as markup. `npm run update-golden` rewrites the golden files.
import assert from 'node:assert';
import fs from 'node:fs';
import path from 'node:path';
import { describe, it } from 'node:test';
import { fileURLToPath } from 'node:url';
import { messageStructure, outlineText } from '../src/structure.js';
import { messagePart } from '../src/part-content.js';
import { readValue, toJson } from '../src/imap-data.js';
import { STRUCTURE_PROBLEMS } from '../src/problems.js';

const dir = path.join(path.dirname(fileURLToPath(import.meta.url)), '..', '..', 'shell', 'fixtures', 'structure');
const names = fs
    .readdirSync(dir)
    .filter(name => name.endsWith('.eml'))
    .map(name => name.slice(0, -4));
const raw = name => fs.readFileSync(path.join(dir, name + '.eml'));

describe('the Structure fixtures', () => {
    it('are the messages the plan lists, with a golden file each', () => {
        assert.deepStrictEqual(names, [
            'calendar-invite',
            'deep-nesting',
            'delivery-report',
            'empty-part',
            'forward-chain',
            'missing-boundary',
            'mixed-alternative-related',
            'pgp-encrypted',
            'pgp-signed',
            'smime-signed',
            'unknown-encoding',
            'unmatched-cid',
            'utf8-headers'
        ]);
        const golden = fs.readdirSync(dir).filter(name => name.endsWith('.outline.txt'));
        assert.deepStrictEqual(
            golden,
            names.map(name => name + '.outline.txt')
        );
    });

    for (const name of names) {
        it(`${name} matches its golden Outline`, async () => {
            const expected = fs.readFileSync(path.join(dir, name + '.outline.txt'), 'utf8');
            assert.strictEqual(outlineText(await messageStructure(raw(name))), expected, `run npm run update-golden if ${name} changed on purpose`);
        });
    }

    it('show every problem in some fixture', async () => {
        const found = new Set();
        for (const name of names) {
            for (const part of (await messageStructure(raw(name))).flat) {
                part.problems.forEach(problem => found.add(problem.id));
            }
        }
        assert.deepStrictEqual([...found].sort(), Object.keys(STRUCTURE_PROBLEMS).sort());
    });

    it('give every part FETCH names of its section number, its slice of the list and content in both modes', async () => {
        for (const name of names) {
            const message = raw(name);
            const structure = await messageStructure(message, { uid: 7, mailbox: 'INBOX' });
            // prefix: the number the children of the part are numbered under, a body multipart has its message's
            const check = (part, expected, prefix) => {
                const where = `${name} ${part.section}`;
                assert.strictEqual(part.part, expected, where);
                assert.ok(part.fetch.includes(`BODY[${part.section}]`), where);
                if (part.part) {
                    assert.strictEqual(part.section, part.part, where);
                    assert.strictEqual(part.fetch[0], `BODY[${part.part}]`, where);
                }
                assert.strictEqual(part.command, `UID FETCH 7 (BODY.PEEK[${part.section}])`, where);
                // the list at the part's path is the part's wire text
                const node = part.listPath.reduce((list, index) => list[index], structure.list);
                assert.deepStrictEqual(node, toJson(readValue(Buffer.from(part.wire))), where);
                (part.parts || []).forEach((child, index) => {
                    const under = prefix ? prefix + '.' : '';
                    if (part.type === 'message/rfc822') {
                        // the body of a message: a multipart has no number, a single part is section 1 of the message
                        return child.type.startsWith('multipart/') ? check(child, '', part.part) : check(child, under + '1', under + '1');
                    }
                    check(child, under + (index + 1), under + (index + 1));
                });
            };
            const top = structure.structure;
            top.type.startsWith('multipart/') ? check(top, '', '') : check(top, '1', '1');
            for (const part of structure.flat) {
                for (const decoded of [false, true]) {
                    let content;
                    try {
                        content = await messagePart(message, part.section, decoded);
                    } catch (err) {
                        assert.ok(
                            decoded && err.code === 'UNKNOWN-CTE' && part.problems.some(problem => problem.id === 'unknown_encoding'),
                            `${name} ${part.section}`
                        );
                        continue;
                    }
                    assert.ok(['text', 'image', 'hex'].includes(content.kind));
                    if (!decoded && part.size !== null) {
                        // BODY[n] has the size the BODYSTRUCTURE gives
                        assert.strictEqual(content.size, part.size, `${name} ${part.section}`);
                    }
                }
            }
        }
    });
});

// markup in every place a message can put it
const PAYLOAD = '<script>alert(1)</script>';
const HOSTILE = Buffer.from(
    [
        `From: "${PAYLOAD}" <a@example.com>`,
        `Subject: ${PAYLOAD} =?UTF-8?Q?=3Cimg_src=3Dx_onerror=3Dalert(1)=3E?=`,
        'MIME-Version: 1.0',
        'Content-Type: multipart/mixed; boundary="<b>"',
        '',
        '--<b>',
        `Content-Type: text/html; charset="<i>"; name="${PAYLOAD}.html"`,
        `Content-ID: <${PAYLOAD}>`,
        `Content-Description: ${PAYLOAD}`,
        '',
        `<html><body>${PAYLOAD}<img src="cid:%3Cscript%3E"></body></html>`,
        '--<b>',
        'Content-Type: message/rfc822',
        '',
        `Subject: ${PAYLOAD}`,
        `From: ${PAYLOAD} <x@example.com>`,
        '',
        PAYLOAD,
        '--<b>--',
        ''
    ].join('\r\n')
);

// every string of a value with the keys on its way
function* strings(value, trail = []) {
    if (typeof value === 'string') {
        yield [trail.join('.'), value];
    } else if (value && typeof value === 'object') {
        for (const [key, item] of Object.entries(value)) {
            yield* strings(item, trail.concat(key));
        }
    }
}

describe('a message with markup everywhere', () => {
    it('reaches the structure as plain data: no document, no markup made from it', async () => {
        const result = await messageStructure(HOSTILE, { uid: 1, mailbox: 'INBOX' });
        for (const [where, text] of strings(result)) {
            assert.doesNotMatch(where, /html|document/i, 'no field is a document');
            assert.doesNotMatch(text, /<!doctype|<html|&lt;|&amp;/i, `${where} is no document and nothing was escaped for one`);
        }
        // the markup stays text where the message put it, exactly as it was
        assert.ok(result.headers.some(field => field.value.includes(PAYLOAD)));
        assert.ok(result.flat[1].parameters.name.startsWith(PAYLOAD));
        assert.strictEqual(result.flat[1].description, PAYLOAD);
        assert.strictEqual(result.flat[2].envelope[1].value, PAYLOAD);
        assert.deepStrictEqual(result.flat[1].cids, ['<script>']);
    });

    it('gives part content as text, never as a document to render', async () => {
        for (const section of ['TEXT', '1', '2', '2.1']) {
            for (const decoded of [false, true]) {
                const content = await messagePart(HOSTILE, section, decoded);
                assert.strictEqual(content.kind, 'text', section);
                assert.ok(content.text.includes(PAYLOAD), section);
                assert.ok(!Object.keys(content).some(key => /html|document/i.test(key)));
            }
        }
    });
});
