// The problems the Structure view points out in a message, with their level. The words of each are in shell/ui.toml
// ([structure_problems]); scripts/gen-shells.mjs refuses tables that miss one or name one that is not here.
// Kept free of imports, so the generator can read it.

export const STRUCTURE_PROBLEMS = {
    // a text part without a charset parameter: US-ASCII by RFC 2045 section 5.2, rarely what the sender meant
    no_charset: 'info',
    // a part of a multipart/related, other than its root, that is not an attachment and has no Content-ID: the HTML
    // can not refer to it (RFC 2387)
    inline_without_cid: 'warning',
    // a cid: URL in an HTML part that no Content-ID of the message matches (RFC 2392)
    unmatched_cid: 'warning',
    // a Content-ID that no cid: URL refers to
    unused_cid: 'info',
    // a file name only in the name parameter of the Content-Type, not in the Content-Disposition (RFC 2183)
    name_only: 'info',
    // a part with no content (size 0)
    empty_part: 'info',
    // a part nested deeper than MAX_DEPTH levels, where clients start to give up
    deep_nesting: 'warning',
    // a Content-Transfer-Encoding that RFC 2045 does not define: BINARY fails with NO [UNKNOWN-CTE]
    unknown_encoding: 'warning',
    // a multipart with a single part
    single_part_multipart: 'info'
};

// parts deeper than this get deep_nesting; the words of deep_nesting name the number, gen-shells checks it
export const MAX_DEPTH = 10;
// messagePart gives at most this many octets of a part (part-content.js); the words part_truncated name it in MB,
// gen-shells checks it
export const MAX_CONTENT = 1024 * 1024;
