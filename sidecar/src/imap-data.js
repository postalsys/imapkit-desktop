// IMAP data as the sidecar reads it from ImapKit: the BODYSTRUCTURE list and FETCH responses of an in-memory session.
// Only what these two need is read (RFC 3501 section 9): lists, quoted strings, literals (and literal8 of RFC 3516),
// NIL, numbers and atoms. Strings stay octets (Buffers) until the caller decides how to show them.

import imapkit from 'imapkit';

const OPEN = 0x28;
const CLOSE = 0x29;
const QUOTE = 0x22;
const BACKSLASH = 0x5c;
const SPACE = 0x20;
const OPEN_BRACKET = 0x5b;
const CLOSE_BRACKET = 0x5d;
const LITERAL = /^~?\{(\d+)\}\r\n/;

/**
 * Reads one value of IMAP data
 *
 * @param {Buffer} data IMAP data, literals inline as on the wire
 * @param {Number} [start] Offset of the value
 * @return {Object} the node: `{ kind: 'list', items }`, `{ kind: 'string', value: Buffer }` or `{ kind: 'atom', value }`,
 *   each with its `start` and `end` offsets in `data`
 */
export function readValue(data, start = 0) {
    let pos = start;
    while (data[pos] === SPACE) {
        pos++;
    }
    const from = pos;
    if (pos >= data.length) {
        throw new Error('IMAP data ends where a value was expected');
    }
    if (data[pos] === OPEN) {
        const items = [];
        pos++;
        for (;;) {
            while (data[pos] === SPACE) {
                pos++;
            }
            if (pos >= data.length) {
                throw new Error('IMAP data ends inside a list');
            }
            if (data[pos] === CLOSE) {
                return { kind: 'list', items, start: from, end: pos + 1 };
            }
            const item = readValue(data, pos);
            items.push(item);
            pos = item.end;
        }
    }
    if (data[pos] === QUOTE) {
        const octets = [];
        for (pos++; pos < data.length && data[pos] !== QUOTE; pos++) {
            if (data[pos] === BACKSLASH) {
                pos++;
            }
            octets.push(data[pos]);
        }
        if (pos >= data.length) {
            throw new Error('IMAP data ends inside a quoted string');
        }
        return { kind: 'string', value: Buffer.from(octets), start: from, end: pos + 1 };
    }
    const literal = LITERAL.exec(data.toString('latin1', pos, Math.min(data.length, pos + 24)));
    if (literal) {
        const begin = pos + literal[0].length;
        const end = begin + Number(literal[1]);
        if (end > data.length) {
            throw new Error('IMAP data ends inside a literal');
        }
        return { kind: 'string', value: data.subarray(begin, end), start: from, end };
    }
    // an atom, with a section in brackets (BODY[1.MIME]) read as part of it
    let depth = 0;
    while (pos < data.length && (depth > 0 || (data[pos] !== SPACE && data[pos] !== OPEN && data[pos] !== CLOSE && data[pos] !== 0x0d))) {
        depth += data[pos] === OPEN_BRACKET ? 1 : data[pos] === CLOSE_BRACKET ? -1 : 0;
        pos++;
    }
    if (pos === from) {
        throw new Error('Unexpected character in IMAP data at ' + pos);
    }
    return { kind: 'atom', value: data.toString('latin1', from, pos), start: from, end: pos };
}

/**
 * A node of readValue() as plain JSON: lists are arrays, strings UTF-8 text, NIL null and numbers numbers
 *
 * @param {Object} node A node of readValue()
 * @return {*} the value
 */
export function toJson(node) {
    if (node.kind === 'list') {
        return node.items.map(toJson);
    }
    if (node.kind === 'string') {
        // 8-bit header values are UTF-8 in practice; anything else shows with replacement characters
        return node.value.toString('utf8');
    }
    if (/^NIL$/i.test(node.value)) {
        return null;
    }
    return /^\d+$/.test(node.value) ? Number(node.value) : node.value;
}

/**
 * The length of the first complete response in a buffer, literals included
 *
 * @param {Buffer} data Received data
 * @return {Number} the offset after its CRLF, -1 while it is incomplete
 */
function responseEnd(data) {
    let pos = 0;
    for (;;) {
        const newline = data.indexOf('\r\n', pos);
        if (newline < 0) {
            return -1;
        }
        const literal = /~?\{(\d+)\}$/.exec(data.toString('latin1', Math.max(pos, newline - 24), newline));
        if (!literal) {
            return newline + 2;
        }
        pos = newline + 2 + Number(literal[1]);
        if (pos > data.length) {
            return -1;
        }
    }
}

// a session gives up after this long, in memory nothing should take it
const SESSION_TIMEOUT = 30000;

/**
 * Runs commands in an in-memory IMAP session of a server that holds only one message, the way a client would, one
 * command at a time. The answers are exactly what a client gets
 *
 * @param {Buffer} raw Message source, UID 1 of INBOX
 * @param {Array} commands Commands without tags, run after LOGIN and EXAMINE INBOX
 * @return {Promise<Array>} the untagged responses of each command (Buffers); a NO or BAD rejects with an error that
 *   has the response code as `code`
 */
export function runSession(raw, commands) {
    const server = imapkit({ plugins: ['BINARY'], storage: { INBOX: { messages: [{ raw }] } } });
    const socket = server.connect();
    const queue = ['LOGIN testuser testpass', 'EXAMINE INBOX'].concat(commands);
    const results = [];
    let buffer = Buffer.alloc(0);
    let untagged = [];
    let greeted = false;
    let tag = 0;
    return new Promise((resolve, reject) => {
        const timer = setTimeout(() => finish(new Error('The IMAP session did not answer')), SESSION_TIMEOUT);
        const finish = err => {
            clearTimeout(timer);
            socket.removeAllListeners('data');
            socket.end();
            err ? reject(err) : resolve(results.slice(2));
        };
        const next = () => {
            if (results.length === queue.length) {
                return finish();
            }
            socket.write('A' + ++tag + ' ' + queue[results.length] + '\r\n');
        };
        socket.on('data', chunk => {
            buffer = Buffer.concat([buffer, chunk]);
            for (let end = responseEnd(buffer); end >= 0; end = responseEnd(buffer)) {
                const response = buffer.subarray(0, end);
                buffer = buffer.subarray(end);
                if (!greeted) {
                    greeted = true;
                    next();
                    continue;
                }
                const tagged = new RegExp('^A' + tag + ' (OK|NO|BAD)\\b ?(?:\\[([^\\]\\s]+)[^\\]]*\\] ?)?(.*)\\r\\n$').exec(response.toString('latin1'));
                if (!tagged) {
                    untagged.push(response);
                    continue;
                }
                if (tagged[1] !== 'OK') {
                    return finish(Object.assign(new Error(tagged[3] || tagged[1]), { code: tagged[2] || null }));
                }
                results.push(untagged);
                untagged = [];
                next();
            }
        });
        socket.on('error', finish);
    });
}

/**
 * Fetches body sections of the message of runSession()
 *
 * @param {Buffer} raw Message source
 * @param {Array} items FETCH items, like `BODY.PEEK[1.2]` or `BINARY.PEEK[1.2]`
 * @return {Promise<Map>} the octets by the item name of the response (`BODY[1.2]`, `BINARY[1.2]`)
 */
export async function fetchSections(raw, items) {
    const found = new Map();
    if (!items.length) {
        return found;
    }
    const [responses] = await runSession(raw, ['UID FETCH 1 (' + items.join(' ') + ')']);
    for (const response of responses) {
        const head = /^\* \d+ FETCH /.exec(response.toString('latin1', 0, 32));
        if (!head) {
            continue;
        }
        const { items: pairs } = readValue(response, head[0].length);
        for (let i = 0; i + 1 < pairs.length; i += 2) {
            const value = pairs[i + 1];
            found.set(pairs[i].value.toUpperCase(), value.kind === 'string' ? value.value : Buffer.alloc(0));
        }
    }
    return found;
}
