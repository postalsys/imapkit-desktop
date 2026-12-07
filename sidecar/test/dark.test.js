// Messages in a dark window (src/dark.js): which look a message gets, which text is lightened, and the preferences
// that choose it, over the protocol
import { describe, it, before, after } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { darkLook, luminance, tooDark, markDarkText, lookHead, MARK } from '../src/dark.js';
import { previewDocument } from '../src/messages.js';
import { startSidecar, freePort } from './helpers.js';

describe('darkLook', () => {
    const cases = [
        ['plain text', '', 'dark'],
        ['written in a mail program', '<p>Hi <b>there</b></p>', 'dark'],
        ['a transparent background', '<div style="background:transparent">x</div>', 'dark'],
        ['a bgcolor attribute', '<table bgcolor="#f4f4f4"><tr><td>x</td></tr></table>', 'light'],
        ['a CSS background in a style attribute', '<div style="padding:4px;background-color:#fff">x</div>', 'light'],
        ['a CSS background in a style element', '<style>.card{background:#eef}</style><div class="card">x</div>', 'light'],
        ['a background image', '<td background="bg.png">x</td>', 'light'],
        ['its own dark styles', '<style>@media (prefers-color-scheme: dark){body{background:#000}}</style><div style="background:#fff">x</div>', 'own'],
        ['the words only, in the text', '<p>prefers-color-scheme: dark is a media query</p>', 'dark'],
        ['CSS in the text, not in markup', '<p>Use background: #fff for the card</p>', 'dark'],
        ['a background in single quotes', "<div style='background:#fafafa'>x</div>", 'light'],
        ['upper case markup', '<TABLE BGCOLOR="#EEE"><TR><TD>x</TD></TR></TABLE>', 'light']
    ];
    for (const [name, html, look] of cases) {
        it(`${name}: ${look}`, () => assert.equal(darkLook(html), look));
    }
});

describe('dark text', () => {
    it('measures luminance of the CSS color forms', () => {
        assert.equal(luminance('#000'), 0);
        assert.equal(luminance('#ffffff'), 1);
        assert.ok(Math.abs(luminance('rgb(128, 128, 128)') - 0.2159) < 0.001);
        assert.equal(luminance('navy'), luminance('#000080'));
        assert.equal(luminance('currentColor'), null);
    });

    it('lightens black, navy and dark gray, not red, blue or gray', () => {
        for (const color of ['#000', '#222222', 'navy', 'black', 'rgb(40,40,40) !important']) assert.ok(tooDark(color), color);
        for (const color of ['#ff0000', '#1a73e8', 'gray', '#777', 'inherit']) assert.ok(!tooDark(color), color);
    });

    it('marks elements whose own color is too dark, and leaves others as they are', () => {
        const html = '<p style="color:#111">a</p><p style="color:#c00">b</p><font color="black">c</font><span style="font-weight:bold">d</span>';
        const marked = markDarkText(html);
        assert.match(marked, new RegExp(`<p style="color:#111" ${MARK}[^>]*>a`));
        assert.match(marked, /<p style="color:#c00">b/);
        assert.match(marked, new RegExp(`<font color="black" ${MARK}[^>]*>c`));
        assert.match(marked, /<span style="font-weight:bold">d/);
    });

    it('returns markup without dark colors unchanged', () => {
        const html = '<p>Hi<br>there</p><!-- a comment -->';
        assert.equal(markDarkText(html), html);
    });

    it('does not read colors in the text of the message', () => {
        const html = '<p>set color: #000 in CSS</p>';
        assert.equal(markDarkText(html), html);
    });
});

describe('preview documents', () => {
    const policy = /^<!doctype html><html><head><meta charset="utf-8"><meta http-equiv="Content-Security-Policy"/;

    it('keeps the policy first in every look', () => {
        for (const parsed of [{ html: '<p>x</p>' }, { html: '<div bgcolor="#fff">x</div>' }, { textAsHtml: '<p>x</p>' }]) {
            assert.match(previewDocument(parsed), policy);
        }
    });

    it('lets plain text and simple HTML go dark, with the dark text marked', () => {
        const doc = previewDocument({ html: '<p style="color:#000">x</p>' });
        assert.match(doc, /<meta name="color-scheme" content="light dark">/);
        assert.match(doc, /@media \(prefers-color-scheme:dark\)/);
        assert.match(doc, new RegExp(MARK));
        assert.match(previewDocument({ textAsHtml: '<p>x</p>' }), /@media \(prefers-color-scheme:dark\)/);
    });

    it('keeps designed messages light', () => {
        assert.match(previewDocument({ html: '<table bgcolor="#eee"><tr><td>x</td></tr></table>' }), /<meta name="color-scheme" content="light">/);
    });

    it('marks a dark color in a single quoted style', () => {
        assert.match(previewDocument({ html: "<p style='color: #000'>x</p>" }), new RegExp(MARK));
    });

    it('gives the folded history a dark look too', () => {
        assert.match(lookHead('dark'), /details\.imapkit-desktop-history>summary\{color/);
    });
});

describe('preferences over the protocol', () => {
    let dataDir;
    let sidecar;

    before(() => {
        dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'imapkit-desktop-'));
        sidecar = startSidecar(dataDir);
    });

    after(() => {
        sidecar.child.stdin.end();
        fs.rmSync(dataDir, { recursive: true, force: true });
    });

    it('starts with the system appearance and messages following it', async () => {
        const hello = await sidecar.call('hello');
        assert.deepEqual(hello.preferences, { appearance: 'system', messagesAsSent: false, readingPane: 'right', showFolders: true });
    });

    it('saves preferences apart from the settings, and refuses unknown values', async () => {
        assert.deepEqual(await sidecar.call('setPreferences', { appearance: 'dark' }), {
            appearance: 'dark',
            messagesAsSent: false,
            readingPane: 'right',
            showFolders: true
        });
        assert.deepEqual(JSON.parse(fs.readFileSync(path.join(dataDir, 'preferences.json'), 'utf8')), {
            appearance: 'dark',
            messagesAsSent: false,
            readingPane: 'right',
            showFolders: true
        });
        assert.equal((await sidecar.call('getConfig')).appearance, undefined);
        await assert.rejects(sidecar.call('setPreferences', { appearance: 'sepia' }), /appearance is one of/);
        await assert.rejects(sidecar.call('setPreferences', { messagesAsSent: 'yes' }), /true or false/);
        await assert.rejects(sidecar.call('setPreferences', { readingPane: 'left' }), /readingPane is one of right, bottom, off/);
        await assert.rejects(sidecar.call('setPreferences', { showFolders: 1 }), /showFolders is true or false/);
        assert.equal((await sidecar.call('setPreferences', { readingPane: 'bottom', showFolders: false })).readingPane, 'bottom');
        await sidecar.call('setPreferences', { readingPane: 'right', showFolders: true });
        assert.deepEqual((await sidecar.call('hello')).preferences, { appearance: 'dark', messagesAsSent: false, readingPane: 'right', showFolders: true });
    });

    it('keeps the preferences when the server starts with new settings', async () => {
        const ports = { imapPort: await freePort(), imapsPort: 0, smtpPort: 0 };
        await sidecar.call('start', { config: Object.assign({ host: '127.0.0.1' }, ports) });
        assert.equal((await sidecar.call('hello')).preferences.appearance, 'dark');
        await sidecar.call('stop');
    });

    it('sends both looks whatever the preference, the shell picks one', async () => {
        await sidecar.call('setPreferences', { messagesAsSent: true });
        const { uid } = await sidecar.call('addMessage', {
            path: 'INBOX',
            raw: 'Subject: dark\r\nContent-Type: text/html\r\n\r\n<p style="color:#000">x</p>\r\n'
        });
        assert.match((await sidecar.call('message', { path: 'INBOX', uid })).previewHtml, new RegExp(MARK));
    });
});
