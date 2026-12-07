// The BODYSTRUCTURE as Wire mode of the Structure view lays it out, so the shells only draw it: one part per block,
// the parts of a multipart one level in with its subtype and extension fields closing it on a line of their own, a
// leaf part on one line, and an embedded message with its envelope, its body and its closing fields on lines of their
// own. The positional fields have their names as inlay hints (shell/ui.toml [structure_hints]): every field after
// the parameters, the parameters when they are NIL. The text of every piece but the hints is the BODYSTRUCTURE as
// the server sent it, in order, so the pieces joined give it back exactly. See docs/protocol.md, Wire lines.

import { uiTables } from './ui-tables.js';

// the hints of a leaf part's fields from the parameters (the third) on (RFC 3501 section 9, body-type-1part and
// body-ext-1part): an embedded message and a text part have their own fields after the size
const LEAF_HINTS = {
    basic: ['params', 'id', 'description', 'encoding', 'size', 'md5', 'disposition', 'language', 'location'],
    text: ['params', 'id', 'description', 'encoding', 'size', 'lines', 'md5', 'disposition', 'language', 'location'],
    message: ['params', 'id', 'description', 'encoding', 'size', 'envelope', 'body', 'lines', 'md5', 'disposition', 'language', 'location']
};
// the hints of a multipart's fields from the parameters on (body-ext-mpart), which follow its subtype
const MULTIPART_HINTS = ['params', 'disposition', 'language', 'location'];
// the index of the envelope and the body in the list of an embedded message
const ENVELOPE = 7;
const BODY = 8;

/**
 * The color family of a media type, a key of [colors.structure]
 *
 * @param {String} type The media type or its major type
 * @return {String} text, image, audio_video, application, message or multipart
 */
function typeFamily(type) {
    const major = String(type || '')
        .split('/')[0]
        .toLowerCase();
    if (major === 'audio' || major === 'video') {
        return 'audio_video';
    }
    return ['text', 'image', 'message', 'multipart'].includes(major) ? major : 'application';
}

/**
 * Lays out the BODYSTRUCTURE
 *
 * @param {Buffer} octets The BODYSTRUCTURE as the server sent it
 * @param {Object} listNode Its readValue() node
 * @param {Map} partOf The index of the part (in the flat list) by its node
 * @return {Array} `[{ indent, part, opens, closes, pieces: [{ text, kind, family? }] }]`
 */
export function wireLines(octets, listNode, partOf) {
    const hintWords = uiTables().structureHints;
    const lines = [];
    const text = (start, end) => octets.toString('utf8', start, end);
    const newLine = (indent, part, opens = false) => {
        const line = { indent, part, opens, closes: false, pieces: [] };
        lines.push(line);
        return line;
    };
    const push = (line, piece) => piece.text && line.pieces.push(piece);
    const hint = (line, name) => name && push(line, { text: hintWords[name] + ': ', kind: 'hint' });
    // the octets between two values: a space, at the end of the line when a line breaks there
    const between = (line, from, to) => push(line, { text: text(from, to), kind: 'space' });
    // the octets after the last value of a list and its closing bracket
    const closeList = (line, node) => {
        between(line, node.items.length ? node.items[node.items.length - 1].end : node.start + 1, node.end - 1);
        push(line, { text: ')', kind: 'bracket' });
    };
    // the hint of the field at `index` of a part's list, the first of `names` at `from`: the parameters are named
    // only when NIL
    const hintOf = (items, names, from) => index =>
        index === from && !(items[index].kind === 'atom' && /^NIL$/i.test(items[index].value)) ? null : names[index - from];

    const value = (line, node, family) => {
        if (node.kind === 'list') {
            push(line, { text: '(', kind: 'bracket' });
            node.items.forEach((item, index) => {
                between(line, index ? node.items[index - 1].end : node.start + 1, item.start);
                value(line, item);
            });
            closeList(line, node);
            return;
        }
        const piece = { text: text(node.start, node.end), kind: 'string' };
        if (node.kind === 'atom') {
            piece.kind = /^NIL$/i.test(node.value) ? 'nil' : /^\d+$/.test(node.value) ? 'number' : 'string';
        } else if (family) {
            Object.assign(piece, { kind: 'type', family });
        }
        push(line, piece);
    };

    // the fields from `from` to `to` (exclusive) on a line, each with its hint, after the octets before it but the
    // first, which the caller puts where the line breaks
    const fields = (line, node, from, to, hintAt, family) => {
        for (let index = from; index < to; index++) {
            if (index > from) {
                between(line, node.items[index - 1].end, node.items[index].start);
            }
            hint(line, hintAt(index));
            value(line, node.items[index], family && family(index));
        }
    };
    const close = (line, node) => {
        closeList(line, node);
        line.closes = true;
    };

    const layout = (node, indent, lead) => {
        const part = partOf.has(node) ? partOf.get(node) : null;
        const first = newLine(indent, part, true);
        if (lead) {
            hint(first, lead);
        }
        if (node.kind !== 'list') {
            // not a part: a value that is no list (only in broken data)
            value(first, node);
            return;
        }
        push(first, { text: '(', kind: 'bracket' });
        const items = node.items;
        const children = items.findIndex(item => item.kind !== 'list');
        const count = children < 0 ? items.length : children;
        if (count > 0) {
            // a multipart: its parts, each after the octets before it
            between(first, node.start + 1, items[0].start);
            for (let index = 0; index < count; index++) {
                if (index) {
                    between(lines[lines.length - 1], items[index - 1].end, items[index].start);
                }
                layout(items[index], indent + 1);
            }
            if (count < items.length) {
                between(lines[lines.length - 1], items[count - 1].end, items[count].start);
            }
            const tail = newLine(indent + 1, part);
            fields(tail, node, count, items.length, hintOf(items, MULTIPART_HINTS, count + 1), index => index === count && 'multipart');
            close(tail, node);
            return;
        }
        const family = typeFamily(items[0]?.kind === 'string' ? items[0].value.toString('utf8') : '');
        const message = items.length > BODY && items[ENVELOPE].kind === 'list' && partOf.has(items[BODY]);
        const names = hintOf(items, LEAF_HINTS[message ? 'message' : family === 'text' ? 'text' : 'basic'], 2);
        const types = index => index < 2 && family;
        if (!message) {
            fields(first, node, 0, items.length, names, types);
            close(first, node);
            return;
        }
        // an embedded message: the fields up to the size, the envelope, the body, then the rest closing it
        fields(first, node, 0, ENVELOPE, names, types);
        between(first, items[ENVELOPE - 1].end, items[ENVELOPE].start);
        const envelope = newLine(indent + 1, part);
        fields(envelope, node, ENVELOPE, BODY, names);
        between(envelope, items[ENVELOPE].end, items[BODY].start);
        layout(items[BODY], indent + 1, 'body');
        if (items.length > BODY + 1) {
            between(lines[lines.length - 1], items[BODY].end, items[BODY + 1].start);
        }
        const tail = newLine(indent + 1, part);
        fields(tail, node, BODY + 1, items.length, names);
        close(tail, node);
    };

    layout(listNode, 0);
    return lines;
}
