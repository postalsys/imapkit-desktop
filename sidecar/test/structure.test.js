import assert from 'node:assert';
import { describe, it } from 'node:test';
import { headerFields, partDetails, sourceStructure } from '../src/structure.js';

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
        // the first empty line ends the header, with CRLF or bare LF
        assert.deepStrictEqual(headerFields(Buffer.from('A: 1\r\n\r\nB: 2\n\nC: 3\n')), [{ name: 'A', value: '1' }]);
        assert.deepStrictEqual(headerFields(Buffer.from('A: 1\nB: 2\n\nC: 3\r\n\r\n')), [
            { name: 'A', value: '1' },
            { name: 'B', value: '2' }
        ]);
    });

    it('gives every part its depth and details, and the parts as a flat list in tree order', () => {
        const { structure, flat } = sourceStructure(MIXED);
        assert.deepStrictEqual(
            [structure.depth, structure.details, structure.parts.map(part => [part.depth, part.details])],
            [
                0,
                'boundary b1',
                [
                    [1, 'charset utf-8'],
                    [1, 'attachment, \u201ca.pdf\u201d']
                ]
            ]
        );
        assert.deepStrictEqual(
            flat.map(part => [part.part, part.depth, part.type, part.encoding, part.details]),
            [
                ['', 0, 'multipart/mixed', null, 'boundary b1'],
                ['1', 1, 'text/plain', '7bit', 'charset utf-8'],
                ['2', 1, 'application/pdf', 'base64', 'attachment, \u201ca.pdf\u201d']
            ]
        );
        assert.deepStrictEqual(Object.keys(flat[1]), ['part', 'depth', 'type', 'encoding', 'size', 'lines', 'details']);
    });

    it('joins the details in the order the shells show them', () => {
        const part = { disposition: 'inline', filename: 'x.png', id: '<x@y>', parameters: { charset: 'utf-8', boundary: 'b' } };
        assert.strictEqual(partDetails(part), 'inline, \u201cx.png\u201d, charset utf-8, boundary b, Content-ID <x@y>');
        assert.strictEqual(partDetails({}), '');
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
