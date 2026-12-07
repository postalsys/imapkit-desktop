import assert from 'node:assert';
import { describe, it } from 'node:test';
import { headerFields, sourceStructure } from '../src/structure.js';

const MIXED = Buffer.from(
    [
        'From: Andris <andris@example.com>',
        'Subject: =?UTF-8?Q?Tere?=',
        ' and more',
        'MIME-Version: 1.0',
        'Content-Type: multipart/mixed; boundary="b1"',
        '',
        '--b1',
        'Content-Type: text/plain; charset=utf-8',
        'Content-Transfer-Encoding: 7bit',
        '',
        'Hello',
        '--b1',
        'Content-Type: application/pdf; name="a.pdf"',
        'Content-Disposition: attachment; filename="a.pdf"',
        'Content-Transfer-Encoding: base64',
        '',
        'JVBERg==',
        '--b1--',
        ''
    ].join('\r\n')
);

describe('the Structure view', () => {
    it('unfolds the header fields and keeps their order and encoding', () => {
        assert.deepStrictEqual(headerFields(MIXED).slice(0, 2), [
            { name: 'From', value: 'Andris <andris@example.com>' },
            { name: 'Subject', value: '=?UTF-8?Q?Tere?= and more' }
        ]);
        assert.deepStrictEqual(headerFields(Buffer.from('Subject: only headers\n')), [{ name: 'Subject', value: 'only headers' }]);
        assert.deepStrictEqual(headerFields(Buffer.from('\r\nbody: not a header\r\n')), []);
    });

    it('describes a message that is in no mailbox with section numbers', () => {
        const { bodystructure, structure, headers } = sourceStructure(MIXED);
        assert.match(bodystructure, /^\(\("TEXT" "PLAIN"/);
        assert.match(bodystructure, /"MIXED"/);
        assert.strictEqual(structure.type, 'multipart/mixed');
        assert.strictEqual(structure.part, '');
        assert.deepStrictEqual(
            structure.parts.map(part => [part.part, part.type, part.encoding, part.disposition, part.filename]),
            [
                ['1', 'text/plain', '7bit', null, null],
                ['2', 'application/pdf', 'base64', 'attachment', 'a.pdf']
            ]
        );
        assert.strictEqual(headers.length, 4);
    });

    it('numbers a single part message as section 1', () => {
        const { structure } = sourceStructure(Buffer.from('Subject: plain\r\n\r\nHi\r\n'));
        assert.strictEqual(structure.part, '1');
        assert.strictEqual(structure.type, 'text/plain');
        assert.strictEqual(structure.lines, 1);
    });
});
