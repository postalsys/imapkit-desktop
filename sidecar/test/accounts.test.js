// Test accounts with mailboxes of their own (ImapKit 6): the account parameter of the mailbox methods, incoming SMTP
// mail for the account a recipient names, the accounts and stats methods, and the storage file of an older version

import { describe, it, before, after } from 'node:test';
import assert from 'node:assert';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import nodemailer from 'nodemailer';
import { ImapFlow } from 'imapflow';
import { freePort, startSidecar } from './helpers.js';
import { accountStorage, sessionTitle } from '../src/mail-server.js';

const USERS = [
    { username: 'testuser', password: 'testpass' },
    { username: 'alice', password: 'alicepass' }
];

describe('test accounts', () => {
    let dataDir;
    let sidecar;
    let ports;

    before(async () => {
        dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'imapkit-desktop-accounts-'));
        sidecar = startSidecar(dataDir);
        ports = { imapPort: await freePort(), imapsPort: 0, smtpPort: await freePort() };
        await sidecar.call('start', { config: Object.assign({ host: '127.0.0.1', users: USERS }, ports) });
    });

    after(() => {
        sidecar.child.stdin.end();
        fs.rmSync(dataDir, { recursive: true, force: true });
    });

    it('gives every account mailboxes of its own', async () => {
        await sidecar.call('createMailbox', { account: 'alice', path: 'Projects' });
        const paths = async account => (await sidecar.call('mailboxes', account ? { account } : {})).map(mailbox => mailbox.path);
        assert.ok((await paths('alice')).includes('Projects'));
        assert.ok(!(await paths('testuser')).includes('Projects'));
        // without an account the first one is meant
        assert.deepStrictEqual(await paths(), await paths('testuser'));
        assert.deepStrictEqual(
            (await sidecar.call('accounts')).map(account => [account.user, account.address, account.draftsPath, account.trashPath]),
            [
                ['testuser', 'testuser@imapkit.local', 'Drafts', 'Trash'],
                ['alice', 'alice@imapkit.local', 'Drafts', 'Trash']
            ]
        );
    });

    it('delivers incoming mail to the account a recipient names', async () => {
        const transport = nodemailer.createTransport({ host: '127.0.0.1', port: ports.smtpPort, secure: false, tls: { rejectUnauthorized: false } });
        await transport.sendMail({ from: 'bob@example.com', to: 'alice@example.com', subject: 'For Alice', text: 'Hi' });
        const event = await sidecar.waitFor(item => item.event === 'store' && item.data.type === 'append');
        assert.strictEqual(event.data.account, 'alice');
        await transport.sendMail({ from: 'bob@example.com', to: 'nobody@example.com', subject: 'For anybody', text: 'Hi' });
        const subjects = async account => (await sidecar.call('messages', { account, path: 'INBOX' })).map(message => message.subject);
        assert.ok((await subjects('alice')).includes('For Alice'));
        assert.ok(!(await subjects('testuser')).includes('For Alice'));
        // a recipient that names no account goes to the first one
        assert.ok((await subjects('testuser')).includes('For anybody'));
    });

    it('shows IMAP sessions the mailboxes of their account and counts them', async () => {
        const client = new ImapFlow({
            host: '127.0.0.1',
            port: ports.imapPort,
            secure: false,
            tls: { rejectUnauthorized: false },
            auth: { user: 'alice', pass: 'alicepass' },
            logger: false
        });
        await client.connect();
        const list = await client.list();
        assert.ok(list.some(mailbox => mailbox.path === 'Projects'));
        const session = await sidecar.waitFor(item => item.event === 'session' && item.data.kind === 'imap' && item.data.user === 'alice');
        assert.strictEqual(session.data.store, 'alice');
        assert.ok((await sidecar.call('sessions')).every(item => item.title === item.kind.toUpperCase() + ' ' + item.number));
        await client.logout();
        const stats = await sidecar.call('stats');
        assert.ok(stats.commands.total > 0);
        assert.strictEqual(stats.logins, 1);
        // the GUI reads the server totals only
        assert.strictEqual(stats.accounts, undefined);
        assert.match(stats.line, /^IMAP: \d+ sessions?  \u00b7  1 login  \u00b7  \d+ commands \(\d+ NO, \d+ BAD\)  \u00b7  .*in \d.*, out \d/);
        const accounts = await sidecar.call('accounts');
        assert.ok(accounts.find(account => account.user === 'alice').messages >= 2);
    });

    it('exports and imports the mailboxes of one account', async () => {
        const file = path.join(dataDir, 'alice.json');
        await sidecar.call('exportStorage', { account: 'alice', file });
        const exported = JSON.parse(fs.readFileSync(file, 'utf8'));
        assert.ok(exported[''].folders.Projects);
        await sidecar.call('deleteMailbox', { account: 'alice', path: 'Projects' });
        await sidecar.call('importStorage', { account: 'alice', file });
        assert.ok((await sidecar.call('mailboxes', { account: 'alice' })).some(mailbox => mailbox.path === 'Projects'));
        assert.ok(!(await sidecar.call('mailboxes', { account: 'testuser' })).some(mailbox => mailbox.path === 'Projects'));
    });

    it('saves the mailboxes of every account', async () => {
        await sidecar.call('stop');
        const saved = JSON.parse(fs.readFileSync(path.join(dataDir, 'storage.json'), 'utf8'));
        assert.deepStrictEqual(Object.keys(saved.accounts), ['testuser', 'alice']);
        assert.ok(saved.accounts.alice[''].folders.Projects);
    });
});

describe('storage of older versions', () => {
    it('makes the shared mailboxes of ImapKit Desktop 0.4 the mailboxes of the first account', () => {
        const old = { INBOX: { messages: [] }, '': { folders: { Old: {} } } };
        assert.deepStrictEqual(accountStorage(old, USERS), { accounts: { testuser: old } });
        assert.deepStrictEqual(accountStorage({ accounts: { alice: old } }, USERS), { accounts: { alice: old } });
        assert.deepStrictEqual(accountStorage(null, USERS), { accounts: {} });
    });
});

describe('sessionTitle', () => {
    it('names a session the way the shells show it', () => {
        assert.deepStrictEqual(['imap-3', 'smtp-12', 'app', 'oauth', 'imap-x'].map(sessionTitle), ['IMAP 3', 'SMTP 12', 'app', 'oauth', 'imap-x']);
    });
});
