// The content of a part for the inspector of the Structure view: Raw as BODY[n] gives it, Decoded as BINARY[n] gives
// it, text decoded with its charset, the four image types by their signature, hex for the rest, at most 1 MB
import assert from 'node:assert';
import { describe, it } from 'node:test';
import { messagePart, messageParts, renderContent, hexRows, imageType, readsAsText, MAX_CONTENT } from '../src/part-content.js';

const PNG = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==', 'base64');
const mime = lines => Buffer.from(['From: a@example.com', 'Subject: test', 'MIME-Version: 1.0'].concat(lines, '').join('\r\n'), 'latin1');
// a single part message, the body without a line break after it
const single = (headers, body) => Buffer.from(['From: a@example.com', 'Subject: test'].concat(headers, '', body).join('\r\n'), 'latin1');

describe('the content of a part', () => {
    it('decodes base64 and quoted-printable like BINARY, and keeps the encoded form in Raw', async () => {
        const qp = single(['Content-Type: text/plain; charset=utf-8', 'Content-Transfer-Encoding: quoted-printable'], 'Th=C3=A4nks, a so=\r\nft break');
        const raw = await messagePart(qp, '1', false);
        assert.deepStrictEqual([raw.fetch, raw.decoded, raw.kind, raw.text], ['BODY[1]', false, 'text', 'Th=C3=A4nks, a so=\r\nft break']);
        const decoded = await messagePart(qp, '1', true);
        assert.deepStrictEqual(
            [decoded.fetch, decoded.decoded, decoded.kind, decoded.charset, decoded.text],
            ['BINARY[1]', true, 'text', 'utf-8', 'Thänks, a soft break']
        );
        assert.strictEqual(decoded.size, Buffer.byteLength('Thänks, a soft break'));
        const b64 = single(['Content-Type: text/plain; charset=utf-8', 'Content-Transfer-Encoding: base64'], Buffer.from('Tere õhtust').toString('base64'));
        assert.strictEqual((await messagePart(b64, '1', true)).text, 'Tere õhtust');
    });

    it('decodes text with its charset', async () => {
        const latin = single(['Content-Type: text/plain; charset=iso-8859-1', 'Content-Transfer-Encoding: 8bit'], 'õun ja äär');
        for (const decoded of [false, true]) {
            const part = await messagePart(latin, '1', decoded);
            assert.deepStrictEqual([part.charset, part.text], ['iso-8859-1', 'õun ja äär']);
        }
        const sjis = single(['Content-Type: text/plain; charset=shift_jis', 'Content-Transfer-Encoding: base64'], Buffer.from([0x82, 0xa0]).toString('base64'));
        assert.strictEqual((await messagePart(sjis, '1', true)).text, 'あ');
        // a charset nobody knows reads as UTF-8, and no charset is UTF-8 (US-ASCII reads the same)
        const unknown = single(['Content-Type: text/plain; charset=x-nobody-knows'], 'plain');
        assert.strictEqual((await messagePart(unknown, '1', true)).text, 'plain');
        assert.strictEqual((await messagePart(single(['Content-Type: text/plain'], 'x'), '1', true)).charset, 'utf-8');
    });

    it('gives HTML as source text, never as a document', async () => {
        const html = single(['Content-Type: text/html; charset=utf-8'], '<script>alert(1)</script><img src="cid:x">');
        const part = await messagePart(html, '1', true);
        assert.deepStrictEqual([part.kind, part.text], ['text', '<script>alert(1)</script><img src="cid:x">']);
    });

    it('gives PNG, JPEG, GIF and WebP images as base64 with the type their octets have', async () => {
        const image = (type, octets) => single([`Content-Type: ${type}`, 'Content-Transfer-Encoding: base64'], octets.toString('base64'));
        const png = await messagePart(image('image/png', PNG), '1', true);
        assert.deepStrictEqual([png.kind, png.imageType, png.size], ['image', 'image/png', PNG.length]);
        assert.ok(Buffer.from(png.base64, 'base64').equals(PNG));
        // a PNG sent as image/jpeg is a PNG
        assert.strictEqual((await messagePart(image('image/jpeg', PNG), '1', true)).imageType, 'image/png');
        assert.strictEqual(imageType(Buffer.from([0xff, 0xd8, 0xff, 0xe0])), 'image/jpeg');
        assert.strictEqual(imageType(Buffer.from('GIF89a....')), 'image/gif');
        assert.strictEqual(imageType(Buffer.from('RIFF\x00\x00\x00\x00WEBPVP8 ', 'latin1')), 'image/webp');
        // SVG, TIFF and an image whose octets are no image are hex
        for (const [type, octets] of [
            ['image/svg+xml', Buffer.from('<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>\x00')],
            ['image/tiff', Buffer.from([0x49, 0x49, 0x2a, 0x00, 0x08, 0x00])],
            ['image/png', Buffer.from([0x00, 0x01, 0x02])]
        ]) {
            const part = await messagePart(image(type, octets), '1', true);
            assert.strictEqual(part.kind, 'hex', type);
            assert.strictEqual(part.base64, undefined);
        }
        // the image's own part only: an image/* type is needed
        assert.strictEqual((await messagePart(image('application/octet-stream', PNG), '1', true)).kind, 'hex');
        // Raw of a base64 image is the base64 text
        assert.strictEqual((await messagePart(image('image/png', PNG), '1', false)).kind, 'text');
    });

    it('gives anything else as hex rows of 16 octets', async () => {
        const octets = Buffer.from([...Array(20).keys()].map(n => n + 0x3e));
        assert.deepStrictEqual(hexRows(octets), [
            {
                offset: 0,
                hex: '3e 3f 40 41 42 43 44 45 46 47 48 49 4a 4b 4c 4d',
                text: '>?@ABCDEFGHIJKLM',
                line: '00000000  3e 3f 40 41 42 43 44 45 46 47 48 49 4a 4b 4c 4d  >?@ABCDEFGHIJKLM'
            },
            // a short row's text stays in the column of the others
            { offset: 16, hex: '4e 4f 50 51', text: 'NOPQ', line: '00000010  4e 4f 50 51' + ' '.repeat(36) + '  NOPQ' }
        ]);
        assert.deepStrictEqual(
            hexRows(Buffer.from([0x00, 0x7f, 0x80, 0x0a])).map(row => [row.hex, row.text]),
            [['00 7f 80 0a', '....']]
        );
        const binary = single(['Content-Type: application/octet-stream', 'Content-Transfer-Encoding: base64'], 'AAECAwQFBgcICQoLDA0ODxAR');
        const part = await messagePart(binary, '1', true);
        assert.deepStrictEqual([part.kind, part.size, part.rows.length, part.rows[1].hex], ['hex', 18, 2, '10 11']);
        // decoded octets that are UTF-8 text without control characters are text
        const status = single(['Content-Type: message/delivery-status'], 'Action: failed\r\nStatus: 5.1.1');
        assert.deepStrictEqual(
            [(await messagePart(status, '1', true)).kind, (await messagePart(status, '1', true)).text],
            ['text', 'Action: failed\r\nStatus: 5.1.1']
        );
    });

    it('gives the caption of the content in the words of the tables', async () => {
        const binary = single(['Content-Type: image/png', 'Content-Transfer-Encoding: base64'], PNG.toString('base64'));
        assert.strictEqual((await messagePart(binary, '1', true)).caption, `BINARY[1], ${PNG.length} bytes, image/png`);
        const big = single(['Content-Type: text/plain'], 'x'.repeat(2048));
        assert.strictEqual((await messagePart(big, '1', false)).caption, 'BODY[1], 2.0 KB, text/plain');
    });

    it('describes a message once while its parts are read, again when the message or its place changes', () => {
        const message = mime(['Content-Type: text/plain', '', 'x']);
        const parts = messageParts(message, { mailbox: 'INBOX', uid: 1 });
        // a copy of the same source, as the control API gives it every time
        assert.strictEqual(messageParts(Buffer.from(message), { mailbox: 'INBOX', uid: 1 }), parts);
        assert.notStrictEqual(messageParts(message, { mailbox: 'INBOX', uid: 2 }), parts);
        const again = messageParts(message, { mailbox: 'INBOX', uid: 1 });
        assert.notStrictEqual(again, parts);
        assert.deepStrictEqual(
            again.map(part => part.section),
            parts.map(part => part.section)
        );
        // the same place with another source: the message was replaced
        assert.notStrictEqual(messageParts(mime(['Content-Type: text/html', '', 'x']), { mailbox: 'INBOX', uid: 1 }), again);
    });

    it('reads text without control characters as text', () => {
        assert.strictEqual(readsAsText(Buffer.from('a\tb\r\nc\f')), true);
        assert.strictEqual(readsAsText(Buffer.from('a\x00b')), false);
        assert.strictEqual(readsAsText(Buffer.from('a\x1bb')), false);
        assert.strictEqual(readsAsText(Buffer.from([0xf5])), true);
        assert.strictEqual(readsAsText(Buffer.from([0xf5]), true), false);
    });

    it('gives a multipart and an embedded message as BODY gives them, decoded or not', async () => {
        const raw = mime(['Content-Type: multipart/mixed; boundary="b"', '', '--b', 'Content-Type: message/rfc822', '', 'Subject: inner', '', 'body', '--b--']);
        for (const decoded of [false, true]) {
            const text = await messagePart(raw, 'TEXT', decoded);
            assert.deepStrictEqual([text.fetch, text.decoded, text.kind], ['BODY[TEXT]', false, 'text']);
            assert.match(text.text, /^--b\r\nContent-Type: message\/rfc822/);
            const message = await messagePart(raw, '1', decoded);
            assert.deepStrictEqual([message.fetch, message.text], ['BODY[1]', 'Subject: inner\r\n\r\nbody']);
        }
        assert.strictEqual((await messagePart(raw, '1.1', true)).fetch, 'BINARY[1.1]');
    });

    it('fails a part with an unknown transfer encoding like BINARY does, and gives its Raw form', async () => {
        const raw = single(['Content-Type: application/octet-stream', 'Content-Transfer-Encoding: x-uuencode'], 'begin 644 a\r\nend');
        await assert.rejects(
            messagePart(raw, '1', true),
            err => err.code === 'UNKNOWN-CTE' && /"x-uuencode", BINARY\[1\] fails with NO \[UNKNOWN-CTE\]/.test(err.message)
        );
        assert.strictEqual((await messagePart(raw, '1', false)).text, 'begin 644 a\r\nend');
    });

    it('refuses parts the message does not have', async () => {
        const raw = mime(['Content-Type: multipart/mixed; boundary="b"', '', '--b', 'Content-Type: text/plain', '', 'x', '--b--']);
        for (const part of ['2', '1.1', '', '0', '1.MIME', 'HEADER', '1]', '1) (BODY[]', '../1', null, 3, { part: '1' }]) {
            await assert.rejects(
                messagePart(raw, part, false),
                err => err.code === 'NONEXISTENT' && /has no part .*, its parts are TEXT, 1$/.test(err.message),
                String(part)
            );
        }
        // the section of a single part message is 1, it has no TEXT part of its own
        await assert.rejects(messagePart(Buffer.from('Subject: x\r\n\r\nHi\r\n'), 'TEXT', false), /its parts are 1$/);
    });

    it('caps the content at 1 MB', async () => {
        const big = Buffer.alloc(MAX_CONTENT + 10, 'a');
        const raw = single(['Content-Type: text/plain; charset=utf-8'], big.toString('latin1'));
        const part = await messagePart(raw, '1', true);
        assert.deepStrictEqual([part.kind, part.size, part.truncated, part.text.length], ['text', MAX_CONTENT + 10, true, MAX_CONTENT]);
        const small = await messagePart(single(['Content-Type: text/plain'], 'x'), '1', true);
        assert.strictEqual(small.truncated, false);
        // a cut never splits a UTF-8 character
        const euro = Buffer.concat([Buffer.alloc(MAX_CONTENT - 1, 'a'), Buffer.from('€')]);
        const cut = renderContent(euro, { type: 'text/plain', parameters: { charset: 'utf-8' }, binary: true });
        assert.strictEqual(cut.text, 'a'.repeat(MAX_CONTENT - 1));
        // hex stops at the cap, an image over it is no image
        const hex = renderContent(Buffer.alloc(MAX_CONTENT + 1), { type: 'application/octet-stream', binary: true });
        assert.deepStrictEqual([hex.kind, hex.rows.length, hex.truncated], ['hex', MAX_CONTENT / 16, true]);
        const image = renderContent(Buffer.concat([PNG, Buffer.alloc(MAX_CONTENT)]), { type: 'image/png', binary: true });
        assert.deepStrictEqual([image.kind, image.truncated, image.base64], ['hex', true, undefined]);
    });
});
