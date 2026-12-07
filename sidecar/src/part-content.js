// The content of one part of a message for the inspector of the Structure view, as a client gets it: Raw is what
// BODY[n] gives, Decoded what BINARY[n] gives (RFC 3516), both from an in-memory IMAP session of ImapKit. The content
// is untrusted and comes back as data the shells show natively, never as a document to render:
//
//   text     decoded to UTF-8 with the part's charset; HTML is source text like any other
//   image    PNG, JPEG, GIF and WebP only, told by their first octets, as base64 with the type the octets have
//   hex      anything else, as rows of 16 octets
//
// At most MAX_CONTENT octets are returned, `truncated` tells when there were more.

import charset from 'libmime/lib/charset.js';
import { analyze, isLeaf } from './structure.js';
import { fetchSections } from './imap-data.js';
import { MAX_CONTENT } from './problems.js';
import { byteSize } from './stats.js';
import { words } from './ui-tables.js';

export { MAX_CONTENT };
// a section the Structure view gives a part: a part number, TEXT, or the TEXT of an embedded message
const SECTION = /^(?:[1-9]\d{0,8}(?:\.[1-9]\d{0,8})*(?:\.TEXT)?|TEXT)$/;
// the encodings that leave the octets as they are (RFC 2045 section 6.2)
const IDENTITY = ['7bit', '8bit', 'binary'];
// the image types the shells decode, by their signature
const IMAGE_SIGNATURES = [
    ['image/png', buffer => buffer.subarray(0, 8).equals(Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]))],
    ['image/jpeg', buffer => buffer[0] === 0xff && buffer[1] === 0xd8 && buffer[2] === 0xff],
    ['image/gif', buffer => /^GIF8[79]a/.test(buffer.toString('latin1', 0, 6))],
    ['image/webp', buffer => buffer.toString('latin1', 0, 4) === 'RIFF' && buffer.toString('latin1', 8, 12) === 'WEBP']
];

/**
 * The image type of some octets, from their signature
 *
 * @param {Buffer} octets Content
 * @return {String|null} image/png, image/jpeg, image/gif or image/webp, null for anything else
 */
export function imageType(octets) {
    const found = IMAGE_SIGNATURES.find(([, test]) => test(octets));
    return found ? found[0] : null;
}

/**
 * The octets as rows of 16, the way a hex viewer shows them
 *
 * @param {Buffer} octets Content
 * @return {Array} `[{ offset, hex, text, line }]`: the offset of the row, its octets as two hex digits each joined
 *   with spaces, as printable ASCII with "." for the rest, and the three as the row a hex viewer shows,
 *   "%08x  hex  text" with the hex of a short row padded
 */
export function hexRows(octets) {
    const rows = [];
    for (let offset = 0; offset < octets.length; offset += 16) {
        const row = octets.subarray(offset, offset + 16);
        const hex = [...row].map(octet => octet.toString(16).padStart(2, '0')).join(' ');
        const text = [...row].map(octet => (octet >= 0x20 && octet < 0x7f ? String.fromCharCode(octet) : '.')).join('');
        rows.push({ offset, hex, text, line: `${offset.toString(16).padStart(8, '0')}  ${hex.padEnd(47)}  ${text}` });
    }
    return rows;
}

// the end of the last whole UTF-8 sequence, so a cut does not split a character
function utf8Boundary(octets) {
    for (let back = 1; back <= Math.min(3, octets.length); back++) {
        const octet = octets[octets.length - back];
        if ((octet & 0xc0) !== 0x80) {
            // a lead octet: keep it when its sequence is complete
            const length = octet >= 0xf0 ? 4 : octet >= 0xe0 ? 3 : octet >= 0xc0 ? 2 : 1;
            return length > back ? octets.subarray(0, octets.length - back) : octets;
        }
    }
    return octets;
}

/**
 * True for octets that read as text: no control characters but tab, line breaks and form feed, and with `strict`
 * valid UTF-8 as well
 *
 * @param {Buffer} octets Content
 * @param {Boolean} [strict] Invalid UTF-8 is no text
 * @return {Boolean}
 */
export function readsAsText(octets, strict = false) {
    if (/[\x00-\x08\x0b\x0e-\x1f\x7f]/.test(octets.toString('latin1'))) {
        return false;
    }
    try {
        new TextDecoder('utf-8', { fatal: strict }).decode(octets);
        return true;
    } catch {
        return false;
    }
}

/**
 * Turns the octets of a section into what the inspector shows
 *
 * @param {Buffer} octets The section as FETCH gave it
 * @param {Object} part `{ type, encoding, parameters }` of the part, and `binary`: the octets are BINARY's (decoded),
 *   `leaf`: the part is no multipart or embedded message
 * @return {Object} `{ kind, size, truncated }` with `text` and `charset`, `imageType` and `base64`, or `rows`
 */
export function renderContent(octets, { type, encoding, parameters = {}, binary = false, leaf = true }) {
    const truncated = octets.length > MAX_CONTENT;
    const cut = octets.subarray(0, MAX_CONTENT);
    const whole = truncated ? utf8Boundary(cut) : cut;
    const result = { size: octets.length, truncated };
    const text = (value, name) => Object.assign(result, { kind: 'text', charset: name, text: value });
    // no charset is US-ASCII (RFC 2045 section 5.2), which UTF-8 reads the same, and 8-bit text in practice is UTF-8
    const declared = String(parameters.charset || 'utf-8').toLowerCase();
    const withCharset = () => {
        const label = charset.normalizeCharset(declared);
        return text(charset.decode(label === 'UTF-8' ? whole : cut, label), declared);
    };
    const textual = type.startsWith('text/') && !cut.includes(0);
    if (binary) {
        if (textual) {
            return withCharset();
        }
        const image = type.startsWith('image/') && !truncated ? imageType(octets) : null;
        if (image) {
            return Object.assign(result, { kind: 'image', imageType: image, base64: octets.toString('base64') });
        }
        // a delivery status, an armored signature: decoded octets that are UTF-8 text show as text
        if (readsAsText(whole, true)) {
            return text(whole.toString('utf8'), 'utf-8');
        }
        return Object.assign(result, { kind: 'hex', rows: hexRows(cut) });
    }
    if (leaf && textual && IDENTITY.includes(encoding || '7bit')) {
        return withCharset();
    }
    // base64 and quoted-printable are ASCII; a multipart or an embedded message reads as UTF-8 text in practice, its
    // parts in other charsets with replacement characters
    if (readsAsText(whole)) {
        return text(whole.toString('utf8'), 'utf-8');
    }
    return Object.assign(result, { kind: 'hex', rows: hexRows(cut) });
}

// the parts of the message messagePart read last, so moving between its parts or toggling Raw and Decoded does not
// describe it again: `{ mailbox, uid, raw, parts }`
let lastMessage = null;

/**
 * The parts of a message as analyze() gives them, from the last call when it was the same message
 *
 * @param {Buffer} raw Message source
 * @param {Object} [where] `{ mailbox, uid }`
 * @return {Array} the parts
 */
export function messageParts(raw, { mailbox = null, uid = null } = {}) {
    const last = lastMessage;
    if (last && last.mailbox === mailbox && last.uid === uid && last.raw.equals(raw)) {
        return last.parts;
    }
    const { parts } = analyze(raw);
    lastMessage = { mailbox, uid, raw, parts };
    return parts;
}

/**
 * The content of a part, Raw or Decoded
 *
 * @param {Buffer} raw Message source
 * @param {String} section A `section` of messageStructure()
 * @param {Boolean} decoded Decoded (BINARY) rather than Raw (BODY). BINARY applies to leaf parts only, a multipart
 *   or an embedded message comes as BODY gives it either way
 * @param {Object} [where] `{ mailbox, uid }`, where the message is: with the source they tell the message again
 * @return {Promise<Object>} `{ section, type, fetch, decoded, caption }` and the fields of renderContent()
 */
export async function messagePart(raw, section, decoded, where = {}) {
    const name = typeof section === 'string' ? section : '';
    const parts = messageParts(raw, where);
    const part = SECTION.test(name) ? parts.find(entry => entry.section === name) : null;
    if (!part) {
        const known = parts.map(entry => entry.section);
        throw Object.assign(
            new Error(
                'The message has no part ' +
                    JSON.stringify(String(section ?? '')).slice(0, 40) +
                    ', its parts are ' +
                    known.slice(0, 20).join(', ') +
                    (known.length > 20 ? ' and more' : '')
            ),
            { code: 'NONEXISTENT' }
        );
    }
    const binary = !!decoded && isLeaf(part);
    const item = (binary ? 'BINARY' : 'BODY') + `[${part.section}]`;
    let octets;
    try {
        octets = (await fetchSections(raw, [item.replace('[', '.PEEK[')])).get(item) || Buffer.alloc(0);
    } catch (err) {
        if (err.code === 'UNKNOWN-CTE') {
            throw Object.assign(
                new Error(
                    `The part has the unknown Content-Transfer-Encoding ${JSON.stringify(part.encoding.slice(0, 40))}, ${item} fails with NO [UNKNOWN-CTE]`
                ),
                {
                    code: 'UNKNOWN-CTE'
                }
            );
        }
        throw err;
    }
    return Object.assign(
        {
            section: part.section,
            type: part.type,
            fetch: item,
            decoded: binary,
            caption: words('inspector_caption', { fetch: item, size: byteSize(octets.length), type: part.type })
        },
        renderContent(octets, { type: part.type, encoding: part.encoding, parameters: part.parameters, binary, leaf: isLeaf(part) })
    );
}
