// Messages in a dark window. The preview documents carry both looks and the web view picks one by
// `prefers-color-scheme`, which every shell sets from the app's appearance (light for "Show messages as sent"), so a
// change needs no reload. What a message looks like in the dark is decided here, as Inbox Classic does it
// (pe-html dark.rs):
//
// - a message that brings its own dark styles is shown as it asks;
// - one that paints no backgrounds (what people write in their mail programs, plain text) is shown dark, the text
//   colors that would be too dark to read there marked to be lightened;
// - one with backgrounds of its own (newsletters, receipts) is left light, as it was designed, as Apple Mail does.
//
// Only markup is read (style elements, style attributes, bgcolor and background attributes), never the text of the
// message, and nothing is fetched to decide.
import { parse as parseHtml } from 'node-html-parser';

// the colors of a dark message
const DARK = { background: '#1e1f22', text: '#e3e3e3', link: '#8ab4f8', quiet: '#2b2d31', edge: '#4a4d55' };
export const MARK = 'data-ikd-dark';

const STYLE_ELEMENTS = /<style\b[^>]*>([\s\S]*?)<\/style>/gi;
// the value of a style attribute, quoted either way
const STYLE_ATTRIBUTES = /<[a-z][^>]*?\sstyle\s*=\s*(?:"([^"]*)"|'([^']*)')/gi;
const BACKGROUND_ATTRIBUTE = /<[a-z][^>]*\s(?:bgcolor|background)\s*=/i;
const BACKGROUND_DECLARATION = /background(?:-color|-image)?\s*:\s*([^;}]+)/gi;
// a background value that paints: not transparent, none, inherit, initial or fully transparent rgba
const paints = value => !/^\s*(transparent|none|inherit|initial|unset|rgba\([^)]*,\s*0\s*\))\s*(!important)?\s*$/i.test(value);

/**
 * How a message looks in a dark window
 *
 * @param {String} html The HTML of the message, empty for plain text
 * @return {String} `light`, `own` (its own dark styles) or `dark`
 */
export function darkLook(html) {
    if (!html) {
        return 'dark';
    }
    const styles = [...html.matchAll(STYLE_ELEMENTS)].map(match => match[1]);
    if (styles.some(css => /prefers-color-scheme\s*:\s*dark/i.test(css))) {
        return 'own';
    }
    if (BACKGROUND_ATTRIBUTE.test(html)) {
        return 'light';
    }
    const css = styles.concat([...html.matchAll(STYLE_ATTRIBUTES)].map(match => match[1] ?? match[2]));
    return css.some(text => [...text.matchAll(BACKGROUND_DECLARATION)].some(match => paints(match[1]))) ? 'light' : 'dark';
}

/**
 * Relative luminance of a CSS color (WCAG), null for a color it does not read
 *
 * @param {String} color #rgb, #rrggbb, rgb(), or a basic named color
 * @return {Number|null}
 */
export function luminance(color) {
    const rgb = parseColor(color);
    if (!rgb) {
        return null;
    }
    const [r, g, b] = rgb.map(v => {
        const c = v / 255;
        return c <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4;
    });
    return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

const NAMED = {
    black: [0, 0, 0],
    navy: [0, 0, 128],
    maroon: [128, 0, 0],
    green: [0, 128, 0],
    purple: [128, 0, 128],
    gray: [128, 128, 128],
    grey: [128, 128, 128],
    darkblue: [0, 0, 139],
    darkgreen: [0, 100, 0],
    darkred: [139, 0, 0],
    dimgray: [105, 105, 105],
    dimgrey: [105, 105, 105]
};

function parseColor(color) {
    const value = String(color)
        .trim()
        .toLowerCase()
        .replace(/\s*!important$/, '');
    let match;
    if ((match = /^#([0-9a-f])([0-9a-f])([0-9a-f])$/.exec(value))) {
        return match.slice(1).map(h => parseInt(h + h, 16));
    }
    if ((match = /^#([0-9a-f]{2})([0-9a-f]{2})([0-9a-f]{2})$/.exec(value))) {
        return match.slice(1).map(h => parseInt(h, 16));
    }
    if ((match = /^rgba?\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)/.exec(value))) {
        return match.slice(1).map(Number);
    }
    return NAMED[value] || null;
}

/**
 * Whether a text color is too dark to read on the dark background: luminance under 0.1, less than about 2.5 to 1 of
 * contrast (red and blue text stay as they are)
 */
export const tooDark = color => {
    const l = luminance(color);
    return l !== null && l < 0.1;
};

// the text colors an element sets: color in its style attribute, a font's color attribute
function colorsOf(element) {
    const colors = [];
    const style = element.getAttribute('style') || '';
    for (const match of style.matchAll(/(?:^|;)\s*color\s*:\s*([^;]+)/gi)) {
        colors.push(match[1]);
    }
    if (element.rawTagName?.toLowerCase() === 'font' && element.getAttribute('color')) {
        colors.push(element.getAttribute('color'));
    }
    return colors;
}

/**
 * Marks every element of `html` whose own text color would be too dark to read on a dark background, for the dark
 * style to lighten. Markup without such an element comes back unchanged
 *
 * @param {String} html
 * @return {String}
 */
export function markDarkText(html) {
    // parse only when a style attribute or a font sets a color too dark, the usual message has none
    const candidates = [...html.matchAll(STYLE_ATTRIBUTES)].flatMap(match =>
        [...(match[1] ?? match[2]).matchAll(/(?:^|;)\s*color\s*:\s*([^;]+)/gi)].map(color => color[1])
    );
    for (const match of html.matchAll(/<font\b[^>]*\scolor\s*=\s*["']?([^"'\s>]+)/gi)) {
        candidates.push(match[1]);
    }
    if (!candidates.some(tooDark)) {
        return html;
    }
    const root = parseHtml(html, { comment: true, blockTextElements: { script: true, style: true, pre: true, noscript: true } });
    for (const element of root.querySelectorAll('[style], font[color]')) {
        if (colorsOf(element).some(tooDark)) {
            element.setAttribute(MARK, '');
        }
    }
    return root.toString();
}

/**
 * The head of a preview document for a look: the color schemes it allows and the dark styles
 *
 * @param {String} look of darkLook()
 * @return {String} meta and style elements
 */
export function lookHead(look) {
    if (look === 'light') {
        // email HTML is written for a white page
        return '<meta name="color-scheme" content="light"><style>:root{color-scheme:light}html{background:#fff;color:#000}</style>';
    }
    if (look === 'own') {
        return '<meta name="color-scheme" content="light dark"><style>:root{color-scheme:light dark}</style>';
    }
    const { background, text, link, quiet, edge } = DARK;
    return (
        '<meta name="color-scheme" content="light dark"><style>:root{color-scheme:light dark}html{background:#fff;color:#000}' +
        `@media (prefers-color-scheme:dark){html,body{background:${background}!important;color:${text}!important}` +
        `a{color:${link}!important}[${MARK}]{color:${text}!important}` +
        `details.imapkit-desktop-history>summary{color:${text}!important;background:${quiet}!important;border-color:${edge}!important}}</style>`
    );
}
