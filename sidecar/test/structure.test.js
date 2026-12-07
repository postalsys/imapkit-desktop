import assert from 'node:assert';
import { describe, it } from 'node:test';
import { headerFields, partDetails, sourceStructure, messageStructure, cidReferences, envelopeFields, MAX_WIRE } from '../src/structure.js';
import { STRUCTURE_PROBLEMS } from '../src/problems.js';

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

    it('gives every part its depth and details, and the parts as a flat list in tree order', async () => {
        const { structure, flat } = await sourceStructure(MIXED);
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
        assert.deepStrictEqual(Object.keys(flat[1]), [
            'part',
            'section',
            'depth',
            'type',
            'parameters',
            'id',
            'description',
            'encoding',
            'size',
            'lines',
            'disposition',
            'filename',
            'details',
            'fetch',
            'command',
            'cids',
            'envelope',
            'problems',
            'listPath',
            'wire'
        ]);
    });

    it('joins the details in the order the shells show them', () => {
        const part = { disposition: 'inline', filename: 'x.png', id: '<x@y>', parameters: { charset: 'utf-8', boundary: 'b' } };
        assert.strictEqual(partDetails(part), 'inline, \u201cx.png\u201d, charset utf-8, boundary b, Content-ID <x@y>');
        assert.strictEqual(partDetails({}), '');
    });

    it('describes a message that is in no mailbox with section numbers', async () => {
        const { bodystructure, structure, headers } = await sourceStructure(MIXED);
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

    it('numbers a single part message as section 1', async () => {
        const { structure } = await sourceStructure(Buffer.from('Subject: plain\r\n\r\nHi\r\n'));
        assert.strictEqual(structure.part, '1');
        assert.strictEqual(structure.type, 'text/plain');
        assert.strictEqual(structure.lines, 1);
    });

    it('gives the BODYSTRUCTURE as nested JSON, and each part its slice and path in it', async () => {
        const { list, flat, bodystructure } = await sourceStructure(MIXED);
        assert.deepStrictEqual(list, [
            ['TEXT', 'PLAIN', ['CHARSET', 'utf-8'], null, null, '7BIT', 5, 0, null, null, null],
            ['APPLICATION', 'PDF', ['NAME', 'a.pdf'], null, null, 'BASE64', 8, null, ['ATTACHMENT', ['FILENAME', 'a.pdf']], null],
            'MIXED',
            ['BOUNDARY', 'b1'],
            null,
            null
        ]);
        assert.deepStrictEqual(
            flat.map(part => part.listPath),
            [[], [0], [1]]
        );
        assert.strictEqual(flat[0].wire, bodystructure);
        assert.strictEqual(flat[2].wire, '("APPLICATION" "PDF" ("NAME" "a.pdf") NIL NIL "BASE64" 8 NIL ("ATTACHMENT" ("FILENAME" "a.pdf")) NIL)');
    });

    it('keeps the slices of a deeply nested message within a budget, in tree order', async () => {
        let body = 'Content-Type: text/plain; charset=utf-8\r\n\r\nx\r\n';
        for (let level = 300; level >= 1; level--) {
            body = `Content-Type: multipart/mixed; boundary="b${level}"\r\n\r\n--b${level}\r\n${body}--b${level}--\r\n`;
        }
        const { flat, bodystructure } = await sourceStructure(Buffer.from('Subject: deep\r\n' + body));
        assert.strictEqual(flat[0].wire, bodystructure);
        const given = flat.findIndex(part => part.wire === null);
        assert.ok(given > 0, 'the budget runs out');
        assert.ok(flat.slice(given).every(part => part.wire === null));
        assert.ok(flat.slice(0, given).reduce((sum, part) => sum + part.wire.length, 0) <= MAX_WIRE);
    });

    it('reads 8-bit strings of the BODYSTRUCTURE as UTF-8, literals too', async () => {
        const raw = Buffer.from('Content-Type: text/plain; charset=utf-8; name="õun.txt"\r\n\r\nx\r\n');
        const { list, bodystructure, structure } = await sourceStructure(raw);
        assert.deepStrictEqual(list[2], ['CHARSET', 'utf-8', 'NAME', 'õun.txt']);
        // the literal counts octets
        assert.match(bodystructure, /\{8\}\r\nõun\.txt/);
        assert.strictEqual(structure.filename, 'õun.txt');
    });

    it('names the FETCH items of every part and gives the ready command', async () => {
        const raw = mime([
            'Content-Type: multipart/mixed; boundary="o"',
            '',
            '--o',
            'Content-Type: text/plain; charset=utf-8',
            '',
            'Hi',
            '--o',
            'Content-Type: message/rfc822',
            '',
            'Subject: inner',
            'Content-Type: multipart/alternative; boundary="i"',
            '',
            '--i',
            'Content-Type: text/plain; charset=utf-8',
            '',
            'a',
            '--i',
            'Content-Type: text/html; charset=utf-8',
            '',
            '<p>a</p>',
            '--i--',
            '--o--'
        ]);
        const result = await messageStructure(raw, { uid: 12, mailbox: 'INBOX' });
        assert.strictEqual(result.uid, 12);
        assert.strictEqual(result.mailbox, 'INBOX');
        assert.deepStrictEqual(
            result.flat.map(part => [part.part, part.section, part.fetch, part.command]),
            [
                ['', 'TEXT', ['BODY[HEADER]', 'BODY[TEXT]'], 'UID FETCH 12 (BODY.PEEK[TEXT])'],
                ['1', '1', ['BODY[1]', 'BODY[1.MIME]'], 'UID FETCH 12 (BODY.PEEK[1])'],
                ['2', '2', ['BODY[2]', 'BODY[2.MIME]', 'BODY[2.HEADER]', 'BODY[2.TEXT]'], 'UID FETCH 12 (BODY.PEEK[2])'],
                ['', '2.TEXT', ['BODY[2.TEXT]'], 'UID FETCH 12 (BODY.PEEK[2.TEXT])'],
                ['2.1', '2.1', ['BODY[2.1]', 'BODY[2.1.MIME]'], 'UID FETCH 12 (BODY.PEEK[2.1])'],
                ['2.2', '2.2', ['BODY[2.2]', 'BODY[2.2.MIME]'], 'UID FETCH 12 (BODY.PEEK[2.2])']
            ]
        );
        const single = await messageStructure(Buffer.from('Subject: x\r\n\r\nHi\r\n'), { uid: 3, mailbox: 'Sent' });
        assert.deepStrictEqual(single.flat[0].fetch, ['BODY[1]', 'BODY[HEADER]', 'BODY[TEXT]']);
        assert.strictEqual(single.flat[0].command, 'UID FETCH 3 (BODY.PEEK[1])');
        // no IMAP command reaches the Outbox
        const outbox = await sourceStructure(raw, { uid: 4, mailbox: '\\Outbox' });
        assert.deepStrictEqual([outbox.uid, outbox.mailbox, outbox.flat[1].command], [4, '\\Outbox', null]);
    });

    it('gives the ENVELOPE of an embedded message as labeled fields', async () => {
        const raw = mime([
            'Content-Type: message/rfc822',
            '',
            'Date: Mon, 07 Dec 2026 10:00:00 +0000',
            'Subject: =?UTF-8?Q?T=C3=A4na?=',
            'From: "Jüri" <juri@example.com>',
            'To: Team: a@example.com, B <b@example.com>;, c@example.com',
            'Message-ID: <m@example.com>',
            'In-Reply-To: <p@example.com>',
            '',
            'body'
        ]);
        const { structure } = await sourceStructure(raw);
        assert.deepStrictEqual(structure.envelope, [
            { field: 'date', label: 'Date', value: 'Mon, 07 Dec 2026 10:00:00 +0000' },
            { field: 'subject', label: 'Subject', value: 'Täna' },
            { field: 'from', label: 'From', value: 'Jüri <juri@example.com>' },
            { field: 'sender', label: 'Sender', value: 'Jüri <juri@example.com>' },
            { field: 'reply-to', label: 'Reply-To', value: 'Jüri <juri@example.com>' },
            { field: 'to', label: 'To', value: 'Team: a@example.com, B <b@example.com>;, c@example.com' },
            { field: 'cc', label: 'Cc', value: null },
            { field: 'bcc', label: 'Bcc', value: null },
            { field: 'in-reply-to', label: 'In-Reply-To', value: '<p@example.com>' },
            { field: 'message-id', label: 'Message-ID', value: '<m@example.com>' }
        ]);
        assert.strictEqual(structure.parts[0].envelope, null);
        assert.strictEqual(envelopeFields(Array(10).fill(null))[2].value, null);
    });

    it('finds the cid: references of HTML parts, percent-decoded and each once', async () => {
        assert.deepStrictEqual(cidReferences(Buffer.from('<img src="cid:a@b"><img src=cid:a%40b><div style="background:url(cid:c)">cid:d\'')), [
            'a@b',
            'c',
            'd'
        ]);
        assert.deepStrictEqual(cidReferences(Buffer.from('<p>no references, cidx:y</p>')), []);
        // the references come from the decoded content: quoted-printable splits them with soft line breaks
        const raw = mime(['Content-Type: text/html; charset=utf-8', 'Content-Transfer-Encoding: quoted-printable', '', '<img src=3D"cid:lo=', 'go@x">']);
        const { structure } = await sourceStructure(raw);
        assert.deepStrictEqual(structure.cids, ['logo@x']);
    });
});

// a message from header and body lines
const mime = lines => Buffer.from(['From: a@example.com', 'Subject: test', 'MIME-Version: 1.0'].concat(lines, '').join('\r\n'));
// the problem ids of each part of a message, by section
async function problemsOf(lines) {
    const { flat } = await sourceStructure(mime(lines));
    return Object.fromEntries(flat.map(part => [part.section, part.problems.map(problem => problem.id + (problem.detail ? ':' + problem.detail : ''))]));
}
const related = parts => ['Content-Type: multipart/related; boundary="r"', ''].concat(...parts.map(part => ['--r'].concat(part)), '--r--');
const HTML = cid => ['Content-Type: text/html; charset=utf-8', '', `<img src="cid:${cid}">`];
const PNG = (...headers) => ['Content-Type: image/png', 'Content-Transfer-Encoding: base64', ...headers, '', 'iVBORw0KGgo='];

describe('the problems of the Structure view', () => {
    it('gives every problem its level', async () => {
        const { flat } = await sourceStructure(mime(['Content-Type: text/plain', '', 'x']));
        assert.deepStrictEqual(flat[0].problems, [{ id: 'no_charset', level: 'info' }]);
        assert.deepStrictEqual(Object.keys(STRUCTURE_PROBLEMS).sort(), [
            'deep_nesting',
            'empty_part',
            'inline_without_cid',
            'name_only',
            'no_charset',
            'single_part_multipart',
            'unknown_encoding',
            'unmatched_cid',
            'unused_cid'
        ]);
    });

    it('no_charset: a text part without a charset', async () => {
        assert.deepStrictEqual(await problemsOf(['Content-Type: text/plain', '', 'x']), { 1: ['no_charset'] });
        assert.deepStrictEqual(await problemsOf(['Content-Type: text/calendar; method=REQUEST', '', 'x']), { 1: ['no_charset'] });
        assert.deepStrictEqual(await problemsOf(['Content-Type: text/plain; charset=us-ascii', '', 'x']), { 1: [] });
        assert.deepStrictEqual(await problemsOf(['Content-Type: application/json', '', '{}']), { 1: [] });
    });

    it('inline_without_cid: a part of a multipart/related other than its root without a Content-ID', async () => {
        assert.deepStrictEqual(await problemsOf(related([HTML('a@x'), PNG('Content-ID: <a@x>'), PNG()])), {
            TEXT: [],
            1: [],
            2: [],
            3: ['inline_without_cid']
        });
        // an attachment needs none, and the root is the part that start names
        assert.deepStrictEqual(
            await problemsOf(
                ['Content-Type: multipart/related; boundary="r"; start="<h@x>"', ''].concat(
                    ['--r'],
                    PNG('Content-ID: <a@x>'),
                    ['--r', 'Content-Type: text/html; charset=utf-8', 'Content-ID: <h@x>', '', '<img src="cid:a@x">'],
                    ['--r'],
                    PNG('Content-Disposition: attachment; filename="a.png"'),
                    ['--r--']
                )
            ),
            { TEXT: [], 1: [], 2: [], 3: [] }
        );
    });

    it('unmatched_cid: a cid: reference that no part matches', async () => {
        assert.deepStrictEqual(await problemsOf(related([HTML('gone@x'), PNG('Content-ID: <a@x>')])), {
            TEXT: [],
            1: ['unmatched_cid:gone@x'],
            2: ['unused_cid:a@x']
        });
    });

    it('unused_cid: a Content-ID that nothing refers to', async () => {
        assert.deepStrictEqual(await problemsOf(['Content-Type: text/plain; charset=utf-8', 'Content-ID: <t@x>', '', 'x']), { 1: ['unused_cid:t@x'] });
        assert.deepStrictEqual(await problemsOf(related([HTML('a@x'), PNG('Content-ID: <a@x>')])), { TEXT: [], 1: [], 2: [] });
    });

    it('matches Content-IDs within one message, an embedded message is a scope of its own', async () => {
        const problems = await problemsOf(
            ['Content-Type: multipart/mixed; boundary="o"', ''].concat(
                ['--o'],
                HTML('inner@x'),
                ['--o', 'Content-Type: message/rfc822', ''],
                ['Subject: inner', 'Content-Type: multipart/related; boundary="r"', ''],
                ['--r'],
                HTML('inner@x'),
                ['--r'],
                PNG('Content-ID: <inner@x>'),
                ['--r--', '--o--']
            )
        );
        assert.deepStrictEqual(problems['1'], ['unmatched_cid:inner@x']);
        assert.deepStrictEqual([problems['2.1'], problems['2.2']], [[], []]);
    });

    it('name_only: a file name only in the name parameter', async () => {
        assert.deepStrictEqual(await problemsOf(['Content-Type: application/pdf; name="a.pdf"', '', 'x']), { 1: ['name_only'] });
        assert.deepStrictEqual(
            await problemsOf(['Content-Type: application/pdf; name="a.pdf"', 'Content-Disposition: attachment; filename="a.pdf"', '', 'x']),
            { 1: [] }
        );
    });

    it('empty_part: a part of size 0', async () => {
        assert.deepStrictEqual(
            await problemsOf([
                'Content-Type: multipart/mixed; boundary="e"',
                '',
                '--e',
                'Content-Type: application/octet-stream',
                '',
                '--e',
                'Content-Type: application/octet-stream',
                '',
                'x',
                '--e--'
            ]),
            { TEXT: [], 1: ['empty_part'], 2: [] }
        );
    });

    it('deep_nesting: the parts deeper than 10 levels', async () => {
        const lines = [];
        for (let level = 1; level <= 11; level++) {
            lines.push(
                `Content-Type: multipart/mixed; boundary="n${level}"`,
                '',
                `--n${level}`,
                'Content-Type: text/plain; charset=utf-8',
                '',
                'x',
                `--n${level}`
            );
        }
        lines.push('Content-Type: text/plain; charset=utf-8', '', 'deepest');
        for (let level = 11; level >= 1; level--) {
            lines.push(`--n${level}--`);
        }
        const { flat } = await sourceStructure(mime(lines));
        const flagged = flat.filter(part => part.problems.some(problem => problem.id === 'deep_nesting'));
        assert.deepStrictEqual(
            flagged.map(part => part.depth),
            [11, 11]
        );
        assert.deepStrictEqual(flagged[0].problems, [{ id: 'deep_nesting', level: 'warning' }]);
        assert.strictEqual(Math.max(...flat.map(part => part.depth)), 11);
    });

    it('unknown_encoding: a Content-Transfer-Encoding RFC 2045 does not define', async () => {
        assert.deepStrictEqual(await problemsOf(['Content-Type: application/octet-stream', 'Content-Transfer-Encoding: x-uuencode', '', 'x']), {
            1: ['unknown_encoding:x-uuencode']
        });
        for (const encoding of ['7bit', '8bit', 'binary', 'base64', 'quoted-printable']) {
            assert.deepStrictEqual(
                await problemsOf(['Content-Type: application/octet-stream', `Content-Transfer-Encoding: ${encoding}`, '', 'eA==']),
                { 1: [] },
                encoding
            );
        }
    });

    it('single_part_multipart: a multipart with one part', async () => {
        assert.deepStrictEqual(
            await problemsOf(['Content-Type: multipart/mixed; boundary="s"', '', '--s', 'Content-Type: text/plain; charset=utf-8', '', 'x', '--s--']),
            { TEXT: ['single_part_multipart'], 1: [] }
        );
    });
});
