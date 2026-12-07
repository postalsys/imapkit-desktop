// Message summaries for the message list, parsed messages and documents for the preview pane

import libmime from 'libmime';
import { simpleParser } from 'mailparser';
import emailContent from '@postalsys/email-content';
import { parse as parseHtml } from 'node-html-parser';
import addressparser from 'nodemailer/lib/addressparser/index.js';
import { darkLook, markDarkText, lookHead } from './dark.js';
import MailComposer from 'nodemailer/lib/mail-composer/index.js';
import { SORT_KEYS } from './defaults.js';

// The content rules of the preview's web view (WebKit content blockers, on the Mac and Linux): every load is blocked
// but the document itself (about:) and embedded data: URLs, with remote images allowed http and https images too.
// The document's own Content-Security-Policy says the same; the rules hold even if a message got past it. Keys in
// sorted order, so the JSON is the same as the shells built it
const allow = trigger => ({ action: { type: 'ignore-previous-rules' }, trigger });
const BLOCKED = [{ action: { type: 'block' }, trigger: { 'url-filter': '.*' } }, allow({ 'url-filter': '^data:' }), allow({ 'url-filter': '^about:' })];
export const PREVIEW_RULES = {
    blocked: BLOCKED,
    remoteImages: BLOCKED.concat(allow({ 'resource-type': ['image'], 'url-filter': '^https?://' }))
};

// the preview loads nothing from the network and runs no scripts, embedded images are data: URLs. Remote images
// load only when the user asks for them, a sender could tell from them when and where the message was read
const policy = remoteImages =>
    "default-src 'none'; img-src data: cid:" + (remoteImages ? ' http: https:' : '') + "; style-src 'unsafe-inline' data:; font-src data:";
// an image, a background or a CSS url() from the network
const REMOTE_IMAGE = /\b(?:src|background|srcset)\s*=\s*["']?\s*(?:https?:)?\/\/|url\(\s*["']?\s*(?:https?:)?\/\//i;
// plain text messages, which bring no styles of their own
const BASE_STYLE = '<style>body{font:10pt Arial,sans-serif;margin:8px;}pre{white-space:pre-wrap;word-wrap:break-word;}</style>';
// the toggle of the folded reply history, a <details> element that needs no script
const FOLD_STYLE =
    '<style>details.imapkit-desktop-history{margin-top:12px}details.imapkit-desktop-history>summary{display:inline-block;cursor:pointer;' +
    'font:8pt Tahoma,sans-serif;color:#444;background:#e8e8e8;border:1px solid #aaa;padding:1px 8px;list-style:none;user-select:none}' +
    'details.imapkit-desktop-history>summary::-webkit-details-marker{display:none}' +
    'details.imapkit-desktop-history[open]>summary{margin-bottom:8px}</style>';

// segment types that may fold, and those that must stay visible after the boundary
const VISIBLE_AFTER_BOUNDARY = new Set(['NEW_CONTENT', 'UNKNOWN']);
const HTML_ESCAPES = { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' };

const escapeHtml = text => text.replace(/[&<>"]/g, char => HTML_ESCAPES[char]);

/**
 * A complete HTML document for the preview pane. The Content-Security-Policy goes first, before anything of the
 * message: a browser keeps the policy of the first meta tag it parses, and a message can not move or hide a tag
 * that comes before it (looking for the <head> of the message could be fooled by comments, attributes or <header>).
 * Then the look in a dark window (dark.js) and the styles of the app
 *
 * @param {String} body The body, the message's HTML or text the app made
 * @param {Object} options `{ remoteImages, look, styles }`
 * @return {String} document
 */
const document = (body, { remoteImages = false, look, styles = '' }) =>
    '<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy" content="' +
    policy(remoteImages) +
    '">' +
    lookHead(look) +
    styles +
    '</head><body>' +
    body +
    '</body></html>';

/**
 * The document of a message for the preview pane
 *
 * @param {Object} parsed A message of mailparser
 * @param {Boolean} [remoteImages] true lets images from the network load
 * @param {Object} [fold] reply history to fold away, see findHistory()
 * @return {String} document
 */
export function previewDocument(parsed, remoteImages = false, fold = null) {
    const foldStyle = fold ? FOLD_STYLE : '';
    if (typeof parsed.html === 'string' && parsed.html) {
        const look = darkLook(parsed.html);
        const body = fold ? fold.visible + foldedHistory(fold) : parsed.html;
        return document(look === 'dark' ? markDarkText(body) : body, { remoteImages, look, styles: foldStyle });
    }
    const look = darkLook('');
    if (fold) {
        const pre = text => '<pre style="font:10pt Arial,sans-serif;margin:0">' + escapeHtml(text) + '</pre>';
        return document(pre(fold.visible) + foldedHistory({ label: fold.label, hidden: pre(fold.hidden) }), { look, styles: BASE_STYLE + foldStyle });
    }
    // mailparser escapes the text and turns links into anchors
    return document(parsed.textAsHtml || '', { look, styles: BASE_STYLE });
}

const foldedHistory = fold =>
    '<details class="imapkit-desktop-history"><summary>&#183;&#183;&#183; ' + escapeHtml(fold.label) + '</summary>' + fold.hidden + '</details>';

/**
 * Moves a cut of the HTML source to the start of an element, so that the history can be wrapped in an element of
 * its own: the first element that reaches past the cut and starts after every visible block
 *
 * @param {Object} node A node of node-html-parser
 * @param {Number} cut Offset where the history starts, by the text blocks
 * @param {Number} visibleEnd Offset where the last visible block ends
 * @return {Number} offset, -1 when history and visible text share a text node, and no cut works
 */
function elementBoundary(node, cut, visibleEnd) {
    for (const child of node.childNodes) {
        if (child.range[1] <= cut) {
            continue;
        }
        if (child.range[0] >= visibleEnd) {
            return child.range[0];
        }
        // the child holds visible content and reaches past the cut
        if (child.nodeType === 3) {
            return child.text.slice(cut - child.range[0]).trim() ? -1 : -2;
        }
        const inner = elementBoundary(child, cut, visibleEnd);
        if (inner !== -2) {
            return inner;
        }
    }
    // nothing at this level after the cut, the caller looks at the next sibling
    return -2;
}

/**
 * Finds where the reply history or the forwarded message starts, with @postalsys/email-content. The message is cut
 * there in its original form: the segments of the library are normalised and would lose the styles of the quote.
 * Only a boundary after which nothing but history follows is used, new content after it would end up hidden, and
 * hiding what the sender wrote is worse than showing old quotes
 *
 * @param {Object} parsed A message of mailparser
 * @return {Promise<Object|null>} `{ visible, hidden, label }` in the representation of the preview (HTML when the
 *   message has HTML, plain text otherwise), null when nothing is folded
 */
export async function findHistory(parsed) {
    const html = typeof parsed.html === 'string' && parsed.html ? parsed.html : null;
    let result;
    try {
        result = await emailContent.analyze({
            html: html || undefined,
            text: html ? undefined : parsed.text || undefined,
            subject: parsed.subject || undefined,
            from: parsed.from ? parsed.from.text : undefined
        });
    } catch {
        return null;
    }
    const segments = result.segments
        .concat(result.hiddenSegments)
        .filter(segment => segment.source && segment.source.kind === 'mime-part')
        .sort((a, b) => a.source.start - b.source.start);
    const representation = html ? 'html' : 'text';
    if (
        !segments.length ||
        segments.some(segment => segment.source.representation !== representation || segment.source.mimePart !== segments[0].source.mimePart)
    ) {
        return null;
    }
    const folds = segment => segment.visibility !== 'show' || segment.type === 'FORWARDED_CONTENT';
    const first = segments.findIndex(folds);
    if (first <= 0 || segments.slice(first).some(segment => !folds(segment) && VISIBLE_AFTER_BOUNDARY.has(segment.type))) {
        // nothing to fold, the whole message is history, or new content follows the history
        return null;
    }
    const source = html || result.canonicalText[segments[0].source.mimePart];
    if (typeof source !== 'string') {
        return null;
    }
    let start = segments[first].source.start;
    if (html) {
        // the library cuts between blocks of text, which can be inside a closing tag of the visible part
        start = elementBoundary(parseHtml(html), start, Math.max(...segments.slice(0, first).map(segment => segment.source.end)));
        if (start < 0) {
            // -1: history and visible text share a text node, -2: no element follows the visible content
            return null;
        }
    }
    const history = segments.slice(first);
    const forward = history.some(segment => segment.type === 'FORWARDED_CONTENT') && !history.some(segment => segment.type === 'REPLY_HISTORY');
    return { visible: source.slice(0, start), hidden: source.slice(start), label: forward ? 'Show forwarded message' : 'Show quoted text' };
}

/**
 * The message source as an HTML document in one `<pre>`, the sourceHtml of messageSource until every shell shows
 * sourceDocument() instead
 *
 * @param {Buffer} raw Message source
 * @return {String} document
 */
export function sourcePreDocument(raw) {
    return document('<pre style="font:9pt Courier New,monospace">' + escapeHtml(raw.toString('utf8')) + '</pre>', { look: 'dark', styles: BASE_STYLE });
}

// a hooked arrow, the mark at the start of every row a long line wraps onto
const WRAP_MARKER =
    "data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' width='10' height='10'%3E" +
    "%3Cpath d='M8 1v4H2m2-2L2 5l2 2' stroke='%23888' fill='none'/%3E%3C/svg%3E";
// the shells set the monospace font of the desktop with --mono (a font-family list) and --mono-size (a CSS length)
const SOURCE_STYLE =
    '<style>body{margin:8px}.src{font-family:var(--mono,ui-monospace,monospace);font-size:var(--mono-size,12px);line-height:1.45;counter-reset:l}' +
    '.src .l{position:relative;min-height:1.45em;padding-left:calc(var(--g) + 2ch);white-space:pre-wrap;overflow-wrap:anywhere}' +
    '.src.nowrap .l{white-space:pre;overflow-wrap:normal}' +
    '.src .l::before{counter-increment:l;content:counter(l);position:absolute;left:0;width:var(--g);text-align:right;opacity:.45;user-select:none}' +
    '.src .l::after{content:"";position:absolute;top:1.45em;bottom:0;left:calc(var(--g) + .5ch);width:1.2ch;' +
    `background:url("${WRAP_MARKER}") repeat-y 0 .3em/1.2ch 1.45em;opacity:.8}</style>`;

/**
 * The message source as an HTML document for the Source view: a `<div class="l">` for every line, numbered in a
 * gutter by a CSS counter, and with a dim hooked arrow at the start of the rows a long line wraps onto, so the real
 * line ends show. The text is escaped like in sourcePreDocument(); CRLF, CR and LF end a line, the last line break
 * of the source starts no line of its own
 *
 * @param {Buffer} raw Message source
 * @param {Object} [options] `{ wrap }`, false keeps every line on one row (the `nowrap` class on the `.src` element)
 * @return {String} document
 */
export function sourceDocument(raw, { wrap = true } = {}) {
    const lines = escapeHtml(raw.toString('utf8')).split(/\r\n|\r|\n/);
    if (lines.length > 1 && lines[lines.length - 1] === '') {
        lines.pop();
    }
    // the gutter is as wide as the highest line number, at least two digits
    const gutter = `<style>.src{--g:${Math.max(2, String(lines.length).length)}ch}</style>`;
    const body = lines.map(line => '<div class="l">' + line + '</div>').join('');
    return document(`<div class="src${wrap ? '' : ' nowrap'}">${body}</div>`, { look: 'dark', styles: SOURCE_STYLE + gutter });
}

const compareText = (a, b) => (a < b ? -1 : a > b ? 1 : 0);
// the orders of sortMessages(): compares two summaries by one column, from the lowest value
const collator = new Intl.Collator(undefined, { numeric: true, sensitivity: 'accent' });
const SORT_ORDERS = {
    // ISO dates in UTC compare as text, a message without a date is the oldest; the same date goes by UID
    date: (a, b) => compareText(a.received || '', b.received || '') || a.uid - b.uid,
    sender: (a, b) => collator.compare(a.fromName || a.from, b.fromName || b.from),
    subject: (a, b) => collator.compare(a.subject, b.subject),
    size: (a, b) => a.size - b.size,
    // flagged and unread messages are the higher values, first in the descending order
    flagged: (a, b) => Number(a.flags.includes('\\Flagged')) - Number(b.flags.includes('\\Flagged')),
    unread: (a, b) => Number(!a.flags.includes('\\Seen')) - Number(!b.flags.includes('\\Seen'))
};

/**
 * Sorts the message list by a column. Ties go newest first, then by the higher UID, in either direction (the date
 * itself breaks its ties by UID in its own direction)
 *
 * @param {Object[]} summaries Messages of summarize()
 * @param {String} [sort] One of SORT_KEYS (defaults.js), date by default
 * @param {Boolean} [ascending] From the lowest value; the default is from the highest (newest, largest, flagged or
 *   unread first, names from Z)
 * @return {Object[]} the summaries in order, a new array
 */
export function sortMessages(summaries, sort = 'date', ascending = false) {
    const order = SORT_ORDERS[sort];
    if (!order) {
        throw new Error('Unknown sort ' + sort + ', use one of ' + SORT_KEYS.join(', '));
    }
    return summaries.slice().sort((a, b) => (ascending ? order(a, b) : order(b, a)) || SORT_ORDERS.date(b, a));
}

/**
 * Reads the header block of a message source, without looking at the body
 *
 * @param {Buffer} raw Message source
 * @return {Object} the decoded From, To, Subject, Date and Content-Type headers (the first of repeated headers)
 */
function readHeaders(raw) {
    let end = raw.indexOf('\r\n\r\n');
    if (end < 0) {
        end = raw.indexOf('\n\n');
    }
    // 8-bit headers are UTF-8 in practice
    const headers = libmime.decodeHeaders(raw.subarray(0, end < 0 ? raw.length : end).toString('utf8'));
    const value = key => (headers[key] ? libmime.decodeWords(headers[key][0]) : '');
    return { from: value('from'), to: value('to'), subject: value('subject'), date: value('date'), contentType: value('content-type') };
}

/**
 * @param {String|Date} value A date header, an IMAP internal date or a Date
 * @return {String|null} ISO date, null when it does not parse
 */
function isoDate(value) {
    const date = value ? new Date(value) : null;
    return date && !isNaN(date.getTime()) ? date.toISOString() : null;
}

/**
 * Short form of a message for the message list
 *
 * @param {Object} message A message of control.listMessages() with `raw`
 * @return {Object} summary
 */
export function summarize(message) {
    const headers = readHeaders(message.raw);
    const [sender] = addressparser(headers.from);
    return {
        uid: message.uid,
        flags: message.flags,
        size: message.size,
        from: headers.from,
        // the name of the sender, or the address when there is no name, as a mail list shows it
        fromName: (sender && (sender.name || sender.address)) || headers.from,
        to: headers.to,
        subject: headers.subject,
        // the date of the message, or when it arrived
        received: isoDate(headers.date) || isoDate(message.internaldate),
        // files are attached in multipart/mixed, the images an HTML message shows are in multipart/related. Read from
        // the headers alone, the list does not parse every message
        hasAttachments: /^\s*multipart\/mixed\b/i.test(headers.contentType),
        // the file name of Save as .eml
        emlName: emlName(headers.subject)
    };
}

/**
 * The people of an address header as the reading pane lists them, the members of a group too
 *
 * @param {Object|Array} value An address header of mailparser
 * @return {Array} `[{ name, address }]`, names without quotes, '' for none
 */
const people = value =>
    []
        .concat(value || [])
        .flatMap(header => header.value || [])
        .flatMap(entry => entry.group || [entry])
        .map(entry => ({ name: (entry.name || '').replace(/"/g, '').trim(), address: entry.address || '' }));

const addressText = value =>
    value
        ? []
              .concat(value)
              .map(address => address.text)
              .join(', ')
        : '';

/**
 * @param {Object} attachment An attachment of mailparser
 * @return {Boolean} true for an image that the HTML of the message shows, rather than an attached file
 */
const isEmbedded = attachment => !!(attachment.related || (attachment.contentDisposition === 'inline' && attachment.cid));

/**
 * The parts the preview lists, the attached files first and then the embedded images
 *
 * @param {Object} parsed A message of mailparser
 * @return {Array} attachments of mailparser
 */
function listAttachments(parsed) {
    const attachments = parsed.attachments || [];
    return attachments.filter(attachment => !isEmbedded(attachment)).concat(attachments.filter(isEmbedded));
}

// a name without a path, without the characters Windows refuses and the dots and spaces it drops, '' when none is left
const cleanFilename = name =>
    String(name || '')
        .replace(/^.*[\\/]/, '')
        .replace(/[<>:"|?*\x00-\x1f]/g, '_')
        .replace(/^[.\s]+|[.\s]+$/g, '');

/**
 * A file name of an attachment that is safe to write into a folder: no path, no characters Windows refuses
 *
 * @param {String} name File name the sender gave
 * @param {Number} index Position of the attachment, for a name when there is none
 * @return {String} file name
 */
export function safeFilename(name, index) {
    return cleanFilename(name) || 'attachment-' + (index + 1);
}

/**
 * The file name a message is saved as: its subject made safe like safeFilename(), at most 120 characters,
 * "message" without a subject
 *
 * @param {String} subject The subject of the message
 * @return {String} file name ending in .eml
 */
export function emlName(subject) {
    // a slash in a subject is no folder: it becomes a space, not the end of a path
    const name = cleanFilename(String(subject || '').replace(/[\\/]/g, ' '))
        .slice(0, 120)
        .trim();
    return (name || 'message') + '.eml';
}

/**
 * Parses a message for the preview pane
 *
 * @param {Object} message A message of control.getMessage()
 * @param {Boolean} [remoteImages] true lets images from the network load in the preview
 * @return {Promise<Object>} headers, text, attachment list and the preview document. `fromName` and `fromAddress` are
 *   the sender's, `toList` and `ccList` the recipients as `[{ name, address }]`. `remoteImages` tells whether the
 *   HTML refers to images on the network, which the preview blocks unless they were asked for
 */
export async function parseMessage(message, remoteImages = false) {
    const parsed = await simpleParser(message.raw, { skipImageLinks: false });
    const [sender] = people(parsed.from);
    return {
        uid: message.uid,
        flags: message.flags,
        size: message.size,
        from: addressText(parsed.from),
        fromName: sender ? sender.name : '',
        fromAddress: sender ? sender.address : '',
        to: addressText(parsed.to),
        cc: addressText(parsed.cc),
        toList: people(parsed.to),
        ccList: people(parsed.cc),
        subject: parsed.subject || '',
        date: parsed.date ? parsed.date.toISOString() : null,
        text: parsed.text || '',
        attachments: listAttachments(parsed).map((attachment, index) => ({
            filename: safeFilename(attachment.filename, index),
            contentType: attachment.contentType,
            size: attachment.size,
            inline: isEmbedded(attachment)
        })),
        remoteImages: typeof parsed.html === 'string' && REMOTE_IMAGE.test(parsed.html),
        previewHtml: previewDocument(parsed, remoteImages, await findHistory(parsed))
    };
}

/**
 * Reads an attachment of a message
 *
 * @param {Object} message A message of control.getMessage()
 * @param {Number} index Position in the attachment list of parseMessage()
 * @return {Promise<Buffer>} the content
 */
export async function readAttachment(message, index) {
    const attachment = listAttachments(await simpleParser(message.raw))[index];
    if (!attachment) {
        throw new Error('The message has no attachment ' + index);
    }
    return attachment.content;
}

/**
 * Reads every attachment of a message, the embedded images too
 *
 * @param {Object} message A message of control.getMessage()
 * @return {Promise<Array>} `[{ filename, content }]` with safe and unique file names
 */
export async function readAttachments(message) {
    const used = new Set();
    return listAttachments(await simpleParser(message.raw)).map((attachment, index) => {
        let filename = safeFilename(attachment.filename, index);
        const dot = filename.lastIndexOf('.');
        const [base, ext] = dot > 0 ? [filename.slice(0, dot), filename.slice(dot)] : [filename, ''];
        for (let n = 2; used.has(filename.toLowerCase()); n++) {
            filename = base + ' (' + n + ')' + ext;
        }
        used.add(filename.toLowerCase());
        return { filename, content: attachment.content };
    });
}

/**
 * Builds a message source from the fields of the New Message form
 *
 * @param {Object} fields `{ from, to, cc, subject, text }`
 * @return {Promise<Buffer>} message source
 */
export function composeMessage(fields) {
    const mail = new MailComposer({
        from: fields.from,
        to: fields.to,
        cc: fields.cc || undefined,
        subject: fields.subject,
        text: fields.text,
        date: new Date()
    });
    return mail.compile().build();
}
