// The Structure view of Messages: a message the way IMAP describes it to a client. ImapKit gives the BODYSTRUCTURE
// as a FETCH sends it and the same data as a tree of parts with their section numbers (control.getMessage with
// structure), so the view never differs from what a client reads. The Outbox is not a mailbox; its messages are
// described by a server of their own that holds only that message.

import imapkit from 'imapkit';

/**
 * The header fields of a message source, unfolded, in their order
 *
 * @param {Buffer} raw Message source
 * @return {Array} `[{ name, value }]`, values as they are in the source (encoded words stay encoded)
 */
export function headerFields(raw) {
    // only the header is read, not the body after it
    const ends = [raw.indexOf('\n\r\n'), raw.indexOf('\n\n')].filter(index => index >= 0);
    const header = ends.length ? raw.subarray(0, Math.min(...ends) + 1) : raw;
    const fields = [];
    for (const line of header.toString('utf8').split(/\r?\n/)) {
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
 * The structure of a message of a mailbox
 *
 * @param {Object} control The control API of the server, or of the account
 * @param {String} path Mailbox path
 * @param {Number} uid UID
 * @return {Object} `{ bodystructure, structure, headers }`
 */
export function mailboxStructure(control, path, uid) {
    const { raw, bodystructure, structure } = control.getMessage(path, uid, { structure: true });
    return { bodystructure, structure, headers: headerFields(raw) };
}

/**
 * The structure of a message that is in no mailbox (the Outbox)
 *
 * @param {Buffer} raw Message source
 * @return {Object} `{ bodystructure, structure, headers }`
 */
export function sourceStructure(raw) {
    // a server is plain data until it listens, so this one never opens a socket
    const server = imapkit({ storage: { INBOX: { messages: [{ raw }] } } });
    const { bodystructure, structure } = server.control.getMessage('INBOX', 1, { raw: false, structure: true });
    return { bodystructure, structure, headers: headerFields(raw) };
}
