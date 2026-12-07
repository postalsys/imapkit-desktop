// The Structure view of Messages: a message the way IMAP describes it to a client. ImapKit gives the BODYSTRUCTURE
// as a FETCH sends it and the same data as a tree of parts with their section numbers (control.getMessage with
// structure), so the view never differs from what a client reads. The Outbox is not a mailbox; its messages are
// described by a server of their own that holds only that message.

import imapkit from 'imapkit';

/**
 * The header fields of a message source, unfolded, in their order. One scan that stops at the empty line after the
 * header, the body is never looked at
 *
 * @param {Buffer} raw Message source
 * @return {Array} `[{ name, value }]`, values as they are in the source (encoded words stay encoded)
 */
export function headerFields(raw) {
    const fields = [];
    for (let start = 0; start < raw.length;) {
        const newline = raw.indexOf(0x0a, start);
        const end = newline < 0 ? raw.length : newline;
        const line = raw.toString('utf8', start, end > start && raw[end - 1] === 0x0d ? end - 1 : end);
        start = end + 1;
        if (!line) {
            // the empty line ends the header
            break;
        }
        if (/^[ \t]/.test(line) && fields.length) {
            // a folded line continues the field above it (RFC 5322 section 2.2.3)
            fields[fields.length - 1].value += ' ' + line.trim();
            continue;
        }
        const colon = line.indexOf(':');
        if (colon > 0) {
            fields.push({ name: line.slice(0, colon).trim(), value: line.slice(colon + 1).trim() });
        }
    }
    return fields;
}

/**
 * What else a developer looks for in a part, as one line: the disposition, the file name, the charset, the boundary
 * of a multipart and the Content-ID
 *
 * @param {Object} part A part of the structure tree
 * @return {String} the items joined with ", ", empty when there are none
 */
export function partDetails(part) {
    const parameters = part.parameters || {};
    return [
        part.disposition,
        part.filename && `\u201c${part.filename}\u201d`,
        parameters.charset && `charset ${parameters.charset}`,
        parameters.boundary && `boundary ${parameters.boundary}`,
        part.id && `Content-ID ${part.id}`
    ]
        .filter(Boolean)
        .join(', ');
}

/**
 * The structure the shells show: every part of the tree with its `depth` and `details`, and the same parts as a flat
 * list in tree order, for the lists that draw the tree as indented rows
 *
 * @param {Object} found `{ raw, bodystructure, structure }` of control.getMessage()
 * @return {Object} `{ bodystructure, structure, flat, headers }`
 */
function describe({ raw, bodystructure, structure }) {
    const flat = [];
    const visit = (part, depth) => {
        const details = partDetails(part);
        flat.push({ part: part.part, depth, type: part.type, encoding: part.encoding, size: part.size, lines: part.lines, details });
        return { ...part, depth, details, parts: Array.isArray(part.parts) ? part.parts.map(child => visit(child, depth + 1)) : part.parts };
    };
    return { bodystructure, structure: visit(structure, 0), flat, headers: headerFields(raw) };
}

/**
 * The structure of a message of a mailbox
 *
 * @param {Object} control The control API of the server, or of the account
 * @param {String} path Mailbox path
 * @param {Number} uid UID
 * @return {Object} `{ bodystructure, structure, flat, headers }`
 */
export function mailboxStructure(control, path, uid) {
    return describe(control.getMessage(path, uid, { structure: true }));
}

/**
 * The structure of a message that is in no mailbox (the Outbox)
 *
 * @param {Buffer} raw Message source
 * @return {Object} `{ bodystructure, structure, flat, headers }`
 */
export function sourceStructure(raw) {
    // a server is plain data until it listens, so this one never opens a socket
    const server = imapkit({ storage: { INBOX: { messages: [{ raw }] } } });
    const { bodystructure, structure } = server.control.getMessage('INBOX', 1, { raw: false, structure: true });
    return describe({ raw, bodystructure, structure });
}
