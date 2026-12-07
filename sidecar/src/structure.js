// The Structure view of Messages: a message the way IMAP describes it to a client. ImapKit gives the BODYSTRUCTURE
// as a FETCH sends it and the same data as a tree of parts with their section numbers (control.getMessage with
// structure), so the view never differs from what a client reads. Every message is described by a server of its own
// that holds only that message, the same for a mailbox and the Outbox (which is not a mailbox): the structure depends
// on the source alone. The content of HTML parts (for their cid: references) comes from an in-memory IMAP session of
// that server, as BINARY gives it to a client.

import imapkit from 'imapkit';
import libmime from 'libmime';
import { readValue, toJson, fetchSections } from './imap-data.js';
import { STRUCTURE_PROBLEMS, MAX_DEPTH } from './problems.js';
import { plural } from './stats.js';
import { uiTables, words } from './ui-tables.js';
import { wireLines } from './wire-lines.js';

// the Content-Transfer-Encodings of RFC 2045 section 6.1
export const KNOWN_ENCODINGS = ['7bit', '8bit', 'binary', 'base64', 'quoted-printable'];
// the fields of an ENVELOPE (RFC 3501 section 7.4.2) in their order, with the header field names
const ENVELOPE_FIELDS = [
    ['date', 'Date'],
    ['subject', 'Subject'],
    ['from', 'From'],
    ['sender', 'Sender'],
    ['reply-to', 'Reply-To'],
    ['to', 'To'],
    ['cc', 'Cc'],
    ['bcc', 'Bcc'],
    ['in-reply-to', 'In-Reply-To'],
    ['message-id', 'Message-ID']
];
const ADDRESS_FIELDS = new Set(['from', 'sender', 'reply-to', 'to', 'cc', 'bcc']);
// the characters of the `wire` slices of one message, in tree order
export const MAX_WIRE = 1024 * 1024;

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
        part.filename && `“${part.filename}”`,
        parameters.charset && `charset ${parameters.charset}`,
        parameters.boundary && `boundary ${parameters.boundary}`,
        part.id && `Content-ID ${part.id}`
    ]
        .filter(Boolean)
        .join(', ');
}

const isMultipart = part => part.type.startsWith('multipart/');
// a part that BINARY can decode (RFC 9051 section 6.4.5): not a multipart and not an embedded message
export const isLeaf = part => !isMultipart(part) && !(part.type === 'message/rfc822' && part.parts);
// a Content-ID or a cid: URL as the other compares to it (RFC 2392): without the angle brackets, percent-decoded
const contentId = id => String(id).trim().replace(/^<|>$/g, '');
function cidValue(url) {
    try {
        return decodeURIComponent(url);
    } catch {
        return url;
    }
}

/**
 * The cid: references of an HTML part, in their order, each once
 *
 * @param {Buffer} html Decoded content of the part
 * @return {Array} the Content-IDs referred to, percent-decoded
 */
export function cidReferences(html) {
    const found = new Set();
    for (const match of html.toString('latin1').matchAll(/\bcid:([^\s"'()<>\\]+)/gi)) {
        found.add(cidValue(match[1]));
    }
    return [...found];
}

/**
 * An address list of an ENVELOPE as one line: "Name <mailbox@host>" joined with ", ", groups as "Group: a, b;"
 *
 * @param {Array|null} list The address structures (RFC 3501 section 7.4.2)
 * @return {String|null} the addresses, null for NIL
 */
function addressLine(list) {
    if (!Array.isArray(list)) {
        return null;
    }
    const out = [];
    let group = null;
    for (const address of list) {
        const [name, , mailbox, host] = Array.isArray(address) ? address : [];
        if (host === null || host === undefined) {
            // a group starts with its name in the mailbox field and ends with a mailbox of NIL
            if (mailbox === null || mailbox === undefined) {
                if (group) {
                    out.push(group.name + ': ' + group.members.join(', ') + ';');
                }
                group = null;
            } else {
                group = { name: libmime.decodeWords(String(mailbox)), members: [] };
            }
            continue;
        }
        const email = (mailbox ?? '') + '@' + host;
        const text = name ? `${libmime.decodeWords(String(name))} <${email}>` : email;
        (group ? group.members : out).push(text);
    }
    if (group) {
        out.push(group.name + ': ' + group.members.join(', ') + ';');
    }
    return out.join(', ');
}

/**
 * The short line of an embedded message: its subject in quotes and its sender, `"Fwd: Hi", from Alice <a@b.c>`
 *
 * @param {Array} fields The envelope fields of envelopeFields()
 * @return {String} the line, empty when the envelope has neither
 */
export function envelopeSummary(fields) {
    const value = name => (fields.find(field => field.field === name) || {}).value;
    const subject = value('subject');
    const from = value('from');
    return [subject && `“${subject}”`, from && `from ${from}`].filter(Boolean).join(', ');
}

/**
 * The ENVELOPE of an embedded message as labeled fields, encoded words decoded
 *
 * @param {Array} envelope The ENVELOPE of the list
 * @return {Array} `[{ field, label, value }]` in the order of the ENVELOPE, value null for NIL
 */
export function envelopeFields(envelope) {
    return ENVELOPE_FIELDS.map(([field, label], index) => {
        const value = envelope[index];
        if (ADDRESS_FIELDS.has(field)) {
            return { field, label, value: addressLine(value) };
        }
        return { field, label, value: value === null ? null : field === 'subject' ? libmime.decodeWords(String(value)) : String(value) };
    });
}

// a parameter list of the BODYSTRUCTURE as an object with lower case keys, without a prototype
function parameterObject(list) {
    const result = Object.create(null);
    if (Array.isArray(list)) {
        for (let i = 0; i + 1 < list.length; i += 2) {
            result[String(list[i]).toLowerCase()] = list[i + 1] === null ? '' : String(list[i + 1]);
        }
    }
    return result;
}

/**
 * Where the extension data of a non-multipart part starts in its list: after the size for a basic part, after the
 * lines for text, after envelope, body and lines for an embedded message
 *
 * @param {Array} list The part's list
 * @return {Number} index of the md5
 */
function extensionStart(list) {
    if (Array.isArray(list[7]) && Array.isArray(list[8])) {
        return 10;
    }
    return String(list[0]).toUpperCase() === 'TEXT' ? 8 : 7;
}

// the file name of the disposition in the list of a part, null without one
function dispositionFilename(own, multipart) {
    // a multipart has its disposition after the parts, the subtype and the parameters
    const index = multipart ? own.findIndex(item => !Array.isArray(item)) + 2 : extensionStart(own) + 1;
    return Array.isArray(own[index]) ? (parameterObject(own[index][1]).filename ?? null) : null;
}

/**
 * The FETCH names of a part, the section of its ready command and whether a message part
 *
 * @param {Object} part A part of the structure tree
 * @param {Object} context `{ top, messageSection }`: the part is the top of the message; the section of the message
 *   whose body this part is ('' for the message itself), undefined when it is no body
 * @return {Object} `{ section, fetch }`
 */
function fetchNames(part, { top, messageSection }) {
    const prefix = messageSection ? messageSection + '.' : '';
    if (top) {
        // the message itself: its header and text, and section 1 when it is a single part
        const names = ['BODY[HEADER]', 'BODY[TEXT]'];
        return part.part ? { section: part.part, fetch: [`BODY[${part.part}]`].concat(names) } : { section: 'TEXT', fetch: names };
    }
    if (!part.part) {
        // a multipart that is the body of an embedded message: the message's TEXT
        return { section: prefix + 'TEXT', fetch: [`BODY[${prefix}TEXT]`] };
    }
    const fetch = [`BODY[${part.part}]`, `BODY[${part.part}.MIME]`];
    if (part.type === 'message/rfc822' && part.parts) {
        fetch.push(`BODY[${part.part}.HEADER]`, `BODY[${part.part}.TEXT]`);
    }
    return { section: part.part, fetch };
}

// a string of ImapKit's tree, which holds the octets of the message one character each, as UTF-8 text like the list
const utf8 = value => (typeof value === 'string' ? Buffer.from(value, 'latin1').toString('utf8') : value);
const utf8Part = part =>
    Object.assign({}, part, {
        parameters: Object.assign(Object.create(null), ...Object.entries(part.parameters).map(([key, value]) => ({ [utf8(key)]: utf8(value) }))),
        id: utf8(part.id),
        description: utf8(part.description),
        filename: utf8(part.filename)
    });

/**
 * Builds the BODYSTRUCTURE of a message and walks it: every part of ImapKit's tree next to its node of the list
 *
 * @param {Buffer} raw Message source
 * @return {Object} `{ bodystructure, list, root, parts, octets, listNode }`: the BODYSTRUCTURE as UTF-8 text, the list
 *   as JSON, the tree of described parts and the same parts in tree order (each with `parts` of described children
 *   and its `node` of the list), the BODYSTRUCTURE's octets and its readValue() node
 */
export function analyze(raw) {
    // a server is plain data until it listens, so this one never opens a socket
    const server = imapkit({ storage: { INBOX: { messages: [{ raw }] } } });
    const { bodystructure, structure } = server.control.getMessage('INBOX', 1, { raw: false, structure: true });
    // ImapKit's string holds the octets of the message, one character each
    const octets = Buffer.from(bodystructure, 'latin1');
    const listNode = readValue(octets);
    const parts = [];

    const visit = (octetPart, node, context) => {
        const part = utf8Part(octetPart);
        const items = node.items;
        const own = toJson(node);
        const { section, fetch } = fetchNames(part, context);
        const described = {
            part: part.part,
            section,
            depth: context.depth,
            type: part.type,
            parameters: part.parameters,
            id: part.id,
            description: part.description,
            encoding: part.encoding,
            size: part.size,
            lines: part.lines,
            disposition: part.disposition,
            filename: part.filename,
            details: partDetails(part),
            fetch,
            listPath: context.listPath,
            wire: octets.subarray(node.start, node.end).toString('utf8'),
            envelope: part.type === 'message/rfc822' && part.parts ? envelopeFields(own[7]) : null,
            // the section of the message the part belongs to, for its Content-IDs and cid: references
            scope: context.scope,
            dispositionFilename: dispositionFilename(own, isMultipart(part)),
            parent: context.parent,
            parts: null,
            node
        };
        // an embedded message says what it is in its details: its subject and sender, as the envelope rows below it
        if (described.envelope) {
            described.details = [envelopeSummary(described.envelope), described.details].filter(Boolean).join(', ');
        }
        parts.push(described);
        if (Array.isArray(part.parts)) {
            const message = part.type === 'message/rfc822';
            described.parts = part.parts.map((child, index) =>
                visit(child, message ? items[8] : items[index], {
                    depth: context.depth + 1,
                    listPath: context.listPath.concat(message ? 8 : index),
                    scope: message ? part.part : context.scope,
                    messageSection: message ? part.part : undefined,
                    parent: described,
                    top: false
                })
            );
        }
        return described;
    };

    const root = visit(structure, listNode, { depth: 0, listPath: [], scope: '', messageSection: '', parent: null, top: true });
    return { bodystructure: octets.toString('utf8'), list: toJson(listNode), root, parts, octets, listNode };
}

// the root of a multipart/related: the part its start parameter names, else its first part (RFC 2387 section 3.2)
function relatedRoot(related) {
    const start = related.parameters.start;
    const named = start ? related.parts.find(part => part.id && contentId(part.id) === contentId(start)) : null;
    return named || related.parts[0];
}

// When each problem applies: a rule gives false, true, or the details of the problem (a string, or a list for more
// than one), from the part and `{ ids, references }`, the Content-IDs and cid: references of the part's message
const PROBLEM_RULES = {
    no_charset: part => part.type.startsWith('text/') && !part.parameters.charset,
    inline_without_cid: part =>
        part.parent?.type === 'multipart/related' && !isMultipart(part) && !part.id && part.disposition !== 'attachment' && part !== relatedRoot(part.parent),
    unmatched_cid: (part, { ids }) => part.cids.filter(cid => !ids.has(cid)),
    // the root that the start parameter of its multipart/related names counts as referred to
    unused_cid: (part, { references }) =>
        !!part.id &&
        !references.has(contentId(part.id)) &&
        !(part.parent?.type === 'multipart/related' && part.parent.parameters.start && relatedRoot(part.parent) === part) &&
        contentId(part.id),
    name_only: part => !isMultipart(part) && !!part.parameters.name && !part.dispositionFilename,
    empty_part: part => !isMultipart(part) && part.size === 0,
    deep_nesting: part => part.depth === MAX_DEPTH + 1,
    unknown_encoding: part => !isMultipart(part) && !!part.encoding && !KNOWN_ENCODINGS.includes(part.encoding) && part.encoding,
    single_part_multipart: part => isMultipart(part) && part.parts.length === 1
};

/**
 * The problems of every part (problems.js), as `problems: [{ id, level, detail? }]` on each
 *
 * @param {Array} parts The parts of analyze(), with `cids` set on the HTML parts
 */
export function findProblems(parts) {
    // the Content-IDs and the cid: references of each message, an embedded message is a scope of its own
    const scopes = new Map();
    const scope = part => scopes.get(part.scope) || scopes.set(part.scope, { ids: new Set(), references: new Set() }).get(part.scope);
    for (const part of parts) {
        if (part.id) {
            scope(part).ids.add(contentId(part.id));
        }
        part.cids.forEach(cid => scope(part).references.add(cid));
    }
    for (const part of parts) {
        part.problems = Object.entries(PROBLEM_RULES).flatMap(([id, rule]) => {
            const found = rule(part, scope(part));
            const details = found === true ? [null] : [].concat(found || []);
            return details.map(detail => Object.assign({ id, level: STRUCTURE_PROBLEMS[id] }, detail ? { detail } : {}));
        });
    }
}

// the fields of a part the shells get, in this order, then `parent`, `children`, `end`, `share` and `label`
const PART_FIELDS = [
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
];

/**
 * The words of a problem with its detail (shell/ui.toml [structure_problems])
 *
 * @param {Object} problem `{ id, detail? }`
 * @return {String} "Unknown Content-Transfer-Encoding: x-uuencode"
 */
export function problemText(problem) {
    const text = uiTables().structureProblems[problem.id] || problem.id;
    return problem.detail ? `${text}: ${problem.detail}` : text;
}

/**
 * What a screen reader says for a part: "1.2.2, image/png, inline, logo.png, 12 bytes, base64", then its problems
 *
 * @param {Object} part A part with the `text` of its problems
 * @return {String}
 */
export function partLabel(part) {
    const level = problem => words(problem.level === 'warning' ? 'problem_warning' : 'problem_info');
    return [
        part.part || words('message_body'),
        part.type,
        part.disposition,
        part.filename,
        part.size !== null && plural(part.size, 'byte'),
        !isMultipart(part) && part.encoding,
        ...part.problems.map(problem => `${level(problem)}: ${problem.text}`)
    ]
        .filter(item => item || item === 0)
        .join(', ');
}

/**
 * The places of the parts in the tree, by their index in the flat list, and their share of the message's size
 *
 * @param {Array} parts The parts of analyze() in tree order
 * @return {Object} `{ tree, totalSize }`: per part `{ parent, children, end, share }`; the size of the message as its
 *   parts add up: the leaf parts, an embedded message as one part with its size
 */
function sizesAndTree(parts) {
    const index = new Map(parts.map((part, at) => [part, at]));
    const tree = parts.map(part => ({ parent: part.parent ? index.get(part.parent) : null, children: (part.parts || []).map(child => index.get(child)) }));
    const weight = new Array(parts.length).fill(0);
    // from the last part up, so every part is done before the part it is in
    for (let at = parts.length - 1; at >= 0; at--) {
        const { children } = tree[at];
        tree[at].end = children.length ? tree[children[children.length - 1]].end : at + 1;
        weight[at] = isMultipart(parts[at]) ? children.reduce((sum, child) => sum + weight[child], 0) : (parts[at].size ?? 0);
    }
    const totalSize = weight[0] || 0;
    tree.forEach((place, at) => (place.share = totalSize ? Math.min(1, weight[at] / totalSize) : 0));
    return { tree, totalSize };
}

/**
 * The structure the shells show
 *
 * @param {Buffer} raw Message source
 * @param {Object} [where] `{ uid, mailbox, command }`: where the message is, and whether it can be fetched with IMAP
 *   (not in the Outbox), for the ready command of each part
 * @return {Promise<Object>} `{ uid, mailbox, bodystructure, list, wireLines, flat, totalSize, problemCounts, headers }`,
 *   see docs/protocol.md
 */
export async function messageStructure(raw, { uid = null, mailbox = null, command = true } = {}) {
    const { bodystructure, list, parts, octets, listNode } = analyze(raw);
    // the cid: references of the HTML parts, from their content as BINARY gives it. A part with an unknown encoding
    // can not be decoded (NO [UNKNOWN-CTE] would fail the whole FETCH), its references stay unknown
    const html = parts.filter(part => part.type === 'text/html' && isLeaf(part) && KNOWN_ENCODINGS.includes(part.encoding || '7bit'));
    const content = await fetchSections(
        raw,
        html.map(part => `BINARY.PEEK[${part.section}]`)
    );
    for (const part of parts) {
        part.cids = html.includes(part) ? cidReferences(content.get(`BINARY[${part.section}]`) || Buffer.alloc(0)) : [];
        part.command = command && uid !== null ? `UID FETCH ${uid} (BODY.PEEK[${part.section}])` : null;
    }
    findProblems(parts);
    const problemCounts = { warning: 0, info: 0 };
    for (const problem of parts.flatMap(part => part.problems)) {
        problem.text = problemText(problem);
        problemCounts[problem.level]++;
    }
    // the slices nest, deep nesting makes them grow with the square of the depth: past the budget a part has none
    let budget = MAX_WIRE;
    for (const part of parts) {
        budget -= part.wire.length;
        part.wire = budget >= 0 ? part.wire : null;
    }
    const { tree, totalSize } = sizesAndTree(parts);
    const flat = parts.map((part, at) =>
        Object.assign(Object.fromEntries(PART_FIELDS.map(field => [field, part[field]])), tree[at], { label: partLabel(part) })
    );
    const lines = wireLines(octets, listNode, new Map(parts.map((part, at) => [part.node, at])));
    return { uid, mailbox, bodystructure, list, wireLines: lines, flat, totalSize, problemCounts, headers: headerFields(raw) };
}

/**
 * The structure of a message of a mailbox
 *
 * @param {Object} control The control API of the server, or of the account
 * @param {String} path Mailbox path
 * @param {Number} uid UID
 * @return {Promise<Object>} see messageStructure()
 */
export function mailboxStructure(control, path, uid) {
    return messageStructure(control.getMessage(path, uid).raw, { uid, mailbox: path });
}

/**
 * The structure of a message that is in no mailbox (the Outbox), which no IMAP command reaches
 *
 * @param {Buffer} raw Message source
 * @param {Object} [where] `{ uid, mailbox }`, the id of the Outbox message and the Outbox path
 * @return {Promise<Object>} see messageStructure()
 */
export function sourceStructure(raw, { uid = null, mailbox = null } = {}) {
    return messageStructure(raw, { uid, mailbox, command: false });
}

/**
 * The Outline rows of a structure as text, one line per part, the format of the golden files of the fixtures
 * (shell/fixtures/structure/README.md): number, depth, type, encoding, size, lines, details and problem ids, joined
 * with " | ", "-" for a field without a value
 *
 * @param {Object} structure The result of messageStructure()
 * @return {String} the lines, each ending with a line break
 */
export function outlineText(structure) {
    const field = value => (value === null || value === undefined || value === '' ? '-' : String(value));
    return structure.flat
        .map(part =>
            [part.part, part.depth, part.type, part.encoding, part.size, part.lines, part.details, part.problems.map(problem => problem.id).join(',')]
                .map(field)
                .join(' | ')
        )
        .map(line => line + '\n')
        .join('');
}
