// Runs the sidecar as the GUI does, over stdio, and talks to its servers with real IMAP and SMTP clients

import { describe, it, before, after } from 'node:test';
import assert from 'node:assert';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import nodemailer from 'nodemailer';
import { ImapFlow } from 'imapflow';
import { freePort, startSidecar } from './helpers.js';

describe('sidecar', () => {
    let dataDir;
    let sidecar;
    let ports;

    before(async () => {
        dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'imapkit-desktop-'));
        sidecar = startSidecar(dataDir);
        ports = { imapPort: await freePort(), imapsPort: await freePort(), smtpPort: await freePort() };
    });

    after(() => {
        sidecar.child.stdin.end();
        fs.rmSync(dataDir, { recursive: true, force: true });
    });

    it('starts IMAP, IMAPS and SMTP', async () => {
        const hello = await sidecar.call('hello');
        assert.strictEqual(hello.status.running, false);
        assert.strictEqual(hello.previewRules.blocked.length, 3);
        assert.strictEqual(hello.previewRules.remoteImages.length, 4);
        assert.strictEqual(hello.plugins, undefined);
        const status = await sidecar.call('start', { config: Object.assign({ host: '127.0.0.1' }, ports) });
        assert.deepStrictEqual(
            status,
            Object.assign({ state: 'running', detail: 'IMAP 127.0.0.1:' + ports.imapPort, running: true, host: '127.0.0.1', restPort: 0, oauthPort: 0 }, ports)
        );
        await sidecar.waitFor(event => event.event === 'status' && event.data.running);
    });

    it('delivers SMTP mail to INBOX and logs the SMTP session', async () => {
        const transport = nodemailer.createTransport({ host: '127.0.0.1', port: ports.smtpPort, secure: false, tls: { rejectUnauthorized: false } });
        await transport.sendMail({ from: 'alice@example.com', to: 'bob@example.com', subject: 'Hello over SMTP', text: 'Hi Bob!' });
        await sidecar.waitFor(event => event.event === 'store' && event.data.type === 'append');
        const smtpOpen = await sidecar.waitFor(event => event.event === 'session' && event.data.kind === 'smtp' && event.data.type === 'open');
        const trace = await sidecar.waitFor(event => event.event === 'trace' && event.data.id === smtpOpen.data.id && /^MAIL FROM/.test(event.data.text));
        // the shells name a session by its title: SMTP 1 for smtp-1
        assert.strictEqual(smtpOpen.data.title, 'SMTP ' + smtpOpen.data.number);
        assert.strictEqual(trace.data.title, smtpOpen.data.title);
        // the client upgraded with STARTTLS
        await sidecar.waitFor(event => event.event === 'session' && event.data.id === smtpOpen.data.id && event.data.type === 'update' && event.data.secure);

        const messages = await sidecar.call('messages', { path: 'INBOX' });
        const sent = messages.find(message => message.subject === 'Hello over SMTP');
        assert.ok(sent);
        assert.match(sent.from, /alice@example\.com/);
        const parsed = await sidecar.call('message', { path: 'INBOX', uid: sent.uid, markSeen: true });
        assert.strictEqual(parsed.text.trim(), 'Hi Bob!');
        assert.ok(parsed.flags.includes('\\Seen'));
    });

    it('serves the same mailboxes over IMAPS and traces the plaintext', async () => {
        const client = new ImapFlow({
            host: '127.0.0.1',
            port: ports.imapsPort,
            secure: true,
            tls: { rejectUnauthorized: false },
            auth: { user: 'testuser', pass: 'testpass' },
            logger: false
        });
        await client.connect();
        const status = await client.status('INBOX', { messages: true });
        assert.strictEqual(status.messages, 2);
        await client.logout();

        const login = await sidecar.waitFor(event => event.event === 'session' && event.data.kind === 'imap' && event.data.type === 'login');
        assert.strictEqual(login.data.secure, true);
        assert.strictEqual(login.data.user, 'testuser');
        assert.strictEqual(login.data.title, 'IMAP ' + login.data.number);
        await sidecar.waitFor(event => event.event === 'trace' && event.data.id === login.data.id && /STATUS INBOX/.test(event.data.text));
        await sidecar.waitFor(event => event.event === 'session' && event.data.id === login.data.id && event.data.type === 'close');
    });

    it('moves deleted messages to Trash, then expunges them there', async () => {
        const [first] = await sidecar.call('messages', { path: 'INBOX' });
        await sidecar.call('deleteMessages', { path: 'INBOX', uids: [first.uid] });
        const trash = await sidecar.call('messages', { path: 'Trash' });
        assert.strictEqual(trash.length, 1);
        await sidecar.call('deleteMessages', { path: 'Trash', uids: [trash[0].uid] });
        assert.strictEqual((await sidecar.call('messages', { path: 'Trash' })).length, 0);
    });

    it('keeps mail of a client that logged in to SMTP in the Outbox, with its envelope', async () => {
        const inboxBefore = (await sidecar.call('messages', { path: 'INBOX' })).length;
        const transport = nodemailer.createTransport({
            host: '127.0.0.1',
            port: ports.smtpPort,
            secure: false,
            tls: { rejectUnauthorized: false },
            auth: { user: 'testuser', pass: 'testpass' }
        });
        await transport.sendMail({ from: 'me@example.com', to: 'you@example.com', bcc: 'hidden@example.com', subject: 'Sent by a client', text: 'Hi' });
        await sidecar.waitFor(event => event.event === 'store' && event.data.type === 'outbox');

        assert.deepStrictEqual(await sidecar.call('outboxStatus'), { messages: 1, unseen: 1 });
        assert.strictEqual((await sidecar.call('messages', { path: 'INBOX' })).length, inboxBefore, 'nothing was delivered to INBOX');
        const [sent] = await sidecar.call('messages', { path: '\\Outbox' });
        assert.strictEqual(sent.subject, 'Sent by a client');
        const parsed = await sidecar.call('message', { path: '\\Outbox', uid: sent.uid });
        assert.deepStrictEqual(parsed.envelope, { from: 'me@example.com', to: ['you@example.com', 'hidden@example.com'] });
        assert.strictEqual(parsed.user, 'testuser');
        assert.deepStrictEqual(parsed.details, [
            { label: 'MAIL FROM', value: 'me@example.com' },
            { label: 'RCPT TO', value: 'you@example.com, hidden@example.com' },
            { label: 'Logged in as', value: 'testuser' }
        ]);
        assert.strictEqual(sent.emlName, 'Sent by a client.eml');
        // the Structure view of a message that is in no mailbox
        const outboxStructure = await sidecar.call('messageStructure', { path: '\\Outbox', uid: sent.uid });
        assert.strictEqual(outboxStructure.flat[0].type, 'text/plain');
        assert.ok(outboxStructure.headers.some(field => field.name === 'Subject' && field.value === 'Sent by a client'));
        // no IMAP command reaches the Outbox, its parts have content all the same
        assert.deepStrictEqual([outboxStructure.uid, outboxStructure.mailbox, outboxStructure.flat[0].command], [sent.uid, '\\Outbox', null]);
        const outboxPart = await sidecar.call('messagePart', { path: '\\Outbox', uid: sent.uid, part: outboxStructure.flat[0].section, decoded: true });
        assert.strictEqual(outboxPart.kind, 'text');
        assert.match(outboxPart.text, /\S/);
        // opening it marks it read, like in a mailbox
        await sidecar.call('message', { path: '\\Outbox', uid: sent.uid, markSeen: true });
        assert.deepStrictEqual(await sidecar.call('outboxStatus'), { messages: 1, unseen: 0 });

        // moving it out delivers it
        const moved = await sidecar.call('moveMessages', { path: '\\Outbox', uids: [sent.uid], target: 'INBOX' });
        assert.deepStrictEqual(await sidecar.call('outboxStatus'), { messages: 0, unseen: 0 });
        await sidecar.call('deleteMessages', { path: 'INBOX', uids: [moved.uids[0].targetUid] });
    });

    it('keeps the mailboxes through a restart', async () => {
        const before = (await sidecar.call('messages', { path: 'INBOX' })).length;
        await sidecar.call('addMessage', { path: 'INBOX', raw: 'Subject: Kept\r\n\r\nAcross the restart' });
        await sidecar.call('start', { config: Object.assign({ host: '127.0.0.1' }, ports) });
        const after = await sidecar.call('messages', { path: 'INBOX' });
        assert.strictEqual(after.length, before + 1);
        await sidecar.call('deleteMessages', { path: 'INBOX', uids: [after.find(message => message.subject === 'Kept').uid] });
    });

    it('keeps the mailboxes on disk after stop', async () => {
        await sidecar.call('stop');
        const saved = JSON.parse(fs.readFileSync(path.join(dataDir, 'storage.json'), 'utf8'));
        assert.strictEqual(saved.accounts.testuser.INBOX.messages.length, 1);
        // a stopped server can still be browsed
        assert.strictEqual((await sidecar.call('mailboxes')).length, 5);
        await assert.rejects(sidecar.call('nope'), /Unknown method nope/);
    });
});
