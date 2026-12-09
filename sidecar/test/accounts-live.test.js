// Account changes without a restart (docs/protocol.md, Accounts): added, changed and removed accounts apply to the
// running server through ImapKit's control API and are saved, a removed account's sessions get BYE and the others
// stay, the default account receives mail that names no account, Add several, users files, and the table at 1,000
// accounts
import { describe, it, before, after } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import nodemailer from 'nodemailer';
import { ImapFlow } from 'imapflow';
import { freePort, startSidecar } from './helpers.js';

const USERS = [
    { username: 'testuser', password: 'testpass' },
    { username: 'alice', password: 'alicepass' }
];

// a logged in ImapFlow client, or the error of the login
async function login(port, user, pass) {
    const client = new ImapFlow({ host: '127.0.0.1', port, secure: false, tls: { rejectUnauthorized: false }, auth: { user, pass }, logger: false });
    client.on('error', () => false);
    await client.connect();
    return client;
}

const canLogin = async (port, user, pass) => {
    try {
        await (await login(port, user, pass)).logout();
        return true;
    } catch {
        return false;
    }
};

const savedConfig = dataDir => JSON.parse(fs.readFileSync(path.join(dataDir, 'config.json'), 'utf8'));

describe('live account changes', () => {
    let dataDir;
    let sidecar;
    let ports;

    before(async () => {
        dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'imapkit-desktop-live-'));
        sidecar = startSidecar(dataDir);
        ports = { imapPort: await freePort(), imapsPort: 0, smtpPort: await freePort() };
        await sidecar.call('start', { config: Object.assign({ host: '127.0.0.1', users: USERS }, ports) });
    });

    after(() => {
        sidecar.child.stdin.end();
        fs.rmSync(dataDir, { recursive: true, force: true });
    });

    it('lists the accounts for the table, the first one is the default', async () => {
        const list = await sidecar.call('accountList');
        assert.equal(list.total, 2);
        assert.equal(list.defaultAccount, 'testuser');
        assert.deepEqual(list.accounts, [
            { user: 'testuser', password: 'testpass', messages: null, sessions: 0, default: true },
            { user: 'alice', password: 'alicepass', messages: null, sessions: 0, default: false }
        ]);
        assert.equal((await sidecar.call('getConfig')).defaultAccount, 'testuser');
    });

    it('adds an account that logs in at once, saved, without a restart', async () => {
        const statusEvents = sidecar.events.filter(item => item.event === 'status').length;
        const { version } = await sidecar.call('accountList');
        const result = await sidecar.call('addAccount', { username: 'bob@example.com', password: 'bobpass' });
        assert.ok(result.version > version);
        await sidecar.waitFor(item => item.event === 'accounts' && item.data.version === result.version);
        assert.ok(await canLogin(ports.imapPort, 'bob@example.com', 'bobpass'));
        assert.deepEqual(savedConfig(dataDir).users.at(-1), { username: 'bob@example.com', password: 'bobpass' });
        assert.equal((await sidecar.call('status')).running, true);
        assert.equal(sidecar.events.filter(item => item.event === 'status').length, statusEvents);
        await assert.rejects(sidecar.call('addAccount', { username: 'bob@example.com', password: 'x' }), /already exists/);
        await assert.rejects(sidecar.call('addAccount', { username: 'b o b', password: 'x' }), /no spaces/);
        await assert.rejects(sidecar.call('addAccount', { username: 'carol', password: '' }), /needs a password/);
    });

    it('changes a password for the next login', async () => {
        await sidecar.call('updateAccount', { user: 'bob@example.com', password: 'newpass' });
        assert.equal(await canLogin(ports.imapPort, 'bob@example.com', 'bobpass'), false);
        assert.ok(await canLogin(ports.imapPort, 'bob@example.com', 'newpass'));
        assert.equal(savedConfig(dataDir).users.at(-1).password, 'newpass');
    });

    it('renames an account with its mailboxes, its sessions get BYE', async () => {
        await sidecar.call('createMailbox', { account: 'bob@example.com', path: 'Kept' });
        const client = await login(ports.imapPort, 'bob@example.com', 'newpass');
        const closed = new Promise(resolve => client.once('close', resolve));
        const result = await sidecar.call('updateAccount', { user: 'bob@example.com', username: 'robert@example.com' });
        assert.deepEqual([result.user, result.disconnected], ['robert@example.com', 1]);
        await closed;
        const paths = (await sidecar.call('mailboxes', { account: 'robert@example.com' })).map(mailbox => mailbox.path);
        assert.ok(paths.includes('Kept'));
        assert.ok(await canLogin(ports.imapPort, 'robert@example.com', 'newpass'));
        assert.equal(await canLogin(ports.imapPort, 'bob@example.com', 'newpass'), false);
    });

    it('tells how many sessions a removal disconnects, then disconnects only those', async () => {
        const alice = await login(ports.imapPort, 'alice', 'alicepass');
        const alice2 = await login(ports.imapPort, 'alice', 'alicepass');
        const tester = await login(ports.imapPort, 'testuser', 'testpass');
        const closed = Promise.all([alice, alice2].map(client => new Promise(resolve => client.once('close', resolve))));
        const question = await sidecar.call('accountSessions', { users: ['alice', 'robert@example.com'] });
        assert.deepEqual(question, { accounts: 2, sessions: 2, title: 'Remove 2 accounts?', text: '2 connected sessions are disconnected.' });
        const counters = await sidecar.waitFor(
            item => item.event === 'accountCounters' && item.data.accounts.some(row => row.user === 'alice' && row.sessions === 2)
        );
        assert.equal(typeof counters.data.version, 'number');

        const result = await sidecar.call('removeAccounts', { users: ['alice', 'robert@example.com'] });
        assert.deepEqual([result.removed, result.disconnected, result.text], [2, 2, 'Removed 2 accounts, disconnected 2 sessions.']);
        await closed;
        // the other account's session stays
        await tester.noop();
        assert.equal(tester.usable, true);
        await tester.logout();
        assert.equal(await canLogin(ports.imapPort, 'alice', 'alicepass'), false);
        assert.deepEqual(
            savedConfig(dataDir).users.map(user => user.username),
            ['testuser']
        );
        await assert.rejects(sidecar.call('removeAccounts', { users: ['testuser'] }), /At least one account is required/);
        await assert.rejects(sidecar.call('removeAccounts', { users: ['nobody'] }), /There is no account nobody/);
        await assert.rejects(sidecar.call('accountSessions', { users: 'testuser' }), /users is a list/);
    });

    it('delivers mail that names no account to the default account, which moves on when it is removed', async () => {
        await sidecar.call('addAccount', { username: 'dora', password: 'd' });
        await sidecar.call('addAccount', { username: 'emil', password: 'e' });
        assert.equal((await sidecar.call('setDefaultAccount', { user: 'dora' })).defaultAccount, 'dora');
        assert.equal(savedConfig(dataDir).defaultAccount, 'dora');
        const transport = nodemailer.createTransport({ host: '127.0.0.1', port: ports.smtpPort, secure: false, tls: { rejectUnauthorized: false } });
        await transport.sendMail({ from: 'x@example.com', to: 'nobody@example.com', subject: 'For the default', text: 'Hi' });
        const subjects = async account => (await sidecar.call('messages', { account, path: 'INBOX' })).map(message => message.subject);
        assert.ok((await subjects('dora')).includes('For the default'));
        // the default account is also the account of requests that name none
        assert.ok((await subjects()).includes('For the default'));
        const row = (await sidecar.call('accountList')).accounts.find(account => account.user === 'dora');
        assert.equal(row.default, true);
        assert.ok(row.messages > 0);
        const removed = await sidecar.call('removeAccounts', { users: ['dora'] });
        assert.equal(removed.defaultAccount, 'emil');
        assert.equal((await sidecar.call('accountList')).defaultAccount, 'emil');
    });

    it('adds several accounts, skipping the ones that exist', async () => {
        const preview = await sidecar.call('previewAccounts', { pattern: 'load{n}', count: 12, start: 0, pad: true });
        assert.deepEqual(preview, { first: 'load00', last: 'load11', count: 12, existing: 0, text: '' });
        // padded to the width of the last number, 11
        const same = await sidecar.call('addAccounts', { pattern: 'load{n}', count: 5, start: 7, pad: true, password: 'shared' });
        assert.deepEqual([same.created, same.skipped], [5, 0]);
        assert.ok(await canLogin(ports.imapPort, 'load08', 'shared'));
        const again = await sidecar.call('previewAccounts', { pattern: 'load{n}', count: 12, start: 0, pad: true });
        assert.deepEqual([again.existing, again.text], [5, '5 of them already exist and are skipped.']);
        const generated = await sidecar.call('addAccounts', { pattern: 'load{n}', count: 12, start: 0, pad: true });
        assert.deepEqual([generated.created, generated.skipped, generated.text], [7, 5, 'Added 7 accounts, skipped 5 that already exist.']);
        const rows = (await sidecar.call('accountList', { filter: 'LOAD' })).accounts;
        assert.equal(rows.length, 12);
        const passwords = rows.filter(account => account.user < 'load07').map(account => account.password);
        assert.equal(new Set(passwords).size, 7);
        assert.ok(await canLogin(ports.imapPort, 'load06', passwords.at(-1)));
        await assert.rejects(sidecar.call('addAccounts', { pattern: 'x{n}', count: 10001 }), /from 1 to 10,000/);
        await assert.rejects(sidecar.call('addAccounts', { pattern: 'x', count: 1 }), /needs \{n\}/);
    });

    it('gives the credentials of some accounts or all of them', async () => {
        assert.deepEqual(await sidecar.call('accountCredentials', { users: ['load07', 'load08'] }), { text: 'load07:shared\nload08:shared' });
        const all = (await sidecar.call('accountCredentials')).text.split('\n');
        assert.equal(all.length, (await sidecar.call('accountList')).total);
        assert.equal(all[0], 'testuser:testpass');
    });

    it('exports a users file and imports it to add or replace', async () => {
        const csv = path.join(dataDir, 'export.csv');
        assert.deepEqual(await sidecar.call('exportUsers', { file: csv, users: ['testuser', 'emil'] }), { exported: 2 });
        assert.equal(fs.readFileSync(csv, 'utf8'), 'user,password\ntestuser,testpass\nemil,e\n');
        const json = path.join(dataDir, 'all.json');
        const total = (await sidecar.call('accountList')).total;
        assert.equal((await sidecar.call('exportUsers', { file: json })).exported, total);
        await assert.rejects(sidecar.call('exportUsers', { file: 'relative.csv' }), /absolute path/);

        const file = path.join(dataDir, 'import.csv');
        fs.writeFileSync(file, 'user,password\nemil,changed\nfrank,f\n');
        const added = await sidecar.call('importUsers', { file, mode: 'add' });
        assert.deepEqual([added.created, added.updated, added.removed, added.text], [1, 1, 0, 'Added 1 account, changed the password of 1 account.']);
        assert.equal((await sidecar.call('accountList')).total, total + 1);
        assert.ok(await canLogin(ports.imapPort, 'emil', 'changed'));

        const tester = await login(ports.imapPort, 'testuser', 'testpass');
        const closed = new Promise(resolve => tester.once('close', resolve));
        const replaced = await sidecar.call('importUsers', { file, mode: 'replace' });
        assert.deepEqual([replaced.created, replaced.updated, replaced.removed, replaced.disconnected], [0, 0, total - 1, 1]);
        await closed;
        const list = await sidecar.call('accountList');
        assert.deepEqual(
            list.accounts.map(account => account.user),
            ['emil', 'frank']
        );
        assert.equal(list.defaultAccount, 'emil');
        assert.deepEqual(savedConfig(dataDir).users, [
            { username: 'emil', password: 'changed' },
            { username: 'frank', password: 'f' }
        ]);

        // the JSON export of before brings the accounts back
        await sidecar.call('importUsers', { file: json, mode: 'replace' });
        assert.equal((await sidecar.call('accountList')).total, total);

        fs.writeFileSync(file, 'user,password\nok,1\n"broken,2\n');
        await assert.rejects(sidecar.call('importUsers', { file, mode: 'add' }), /Line 3: Unterminated quote/);
        await assert.rejects(sidecar.call('importUsers', { file, mode: 'merge' }), /mode is add or replace/);
        assert.equal((await sidecar.call('accountList')).total, total);
    });

    it('saves account changes while the server is stopped, the start takes them', async () => {
        await sidecar.call('stop');
        await sidecar.call('addAccount', { username: 'offline', password: 'o' });
        await sidecar.call('removeAccounts', { users: ['load07'] });
        assert.ok(savedConfig(dataDir).users.some(user => user.username === 'offline'));
        // the shells leave the accounts out of the settings they start with
        await sidecar.call('start', { config: Object.assign({ host: '127.0.0.1' }, ports) });
        assert.ok(await canLogin(ports.imapPort, 'offline', 'o'));
        assert.equal(await canLogin(ports.imapPort, 'load07', 'shared'), false);
    });
});

describe('the default account of older settings', () => {
    it('is the first account', async () => {
        const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'imapkit-desktop-default-'));
        fs.writeFileSync(path.join(dataDir, 'config.json'), JSON.stringify({ users: [{ username: 'zed', password: 'z' }, ...USERS] }));
        const sidecar = startSidecar(dataDir);
        try {
            assert.equal((await sidecar.call('hello')).config.defaultAccount, 'zed');
            assert.equal((await sidecar.call('accountList')).defaultAccount, 'zed');
        } finally {
            sidecar.child.stdin.end();
            fs.rmSync(dataDir, { recursive: true, force: true });
        }
    });
});

describe('1,000 accounts', () => {
    let dataDir;
    let sidecar;
    let ports;

    before(async () => {
        dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'imapkit-desktop-scale-'));
        sidecar = startSidecar(dataDir);
        ports = { imapPort: await freePort(), imapsPort: 0, smtpPort: 0 };
        await sidecar.call('start', { config: Object.assign({ host: '127.0.0.1', users: USERS.slice(0, 1) }, ports) });
    });

    after(() => {
        sidecar.child.stdin.end();
        fs.rmSync(dataDir, { recursive: true, force: true });
    });

    it('adds, lists and filters them quickly without opening a mailbox', async () => {
        let started = performance.now();
        const added = await sidecar.call('addAccounts', { pattern: 'user{n}@example.com', count: 999, start: 1, pad: true });
        assert.equal(added.created, 999);
        assert.ok(performance.now() - started < 3000, 'adding 999 accounts took ' + (performance.now() - started) + ' ms');

        started = performance.now();
        const list = await sidecar.call('accountList');
        const listed = performance.now() - started;
        assert.equal(list.accounts.length, 1000);
        assert.ok(listed < 500, 'listing took ' + listed + ' ms');
        // listing builds no store: only the account the start opened has a message count (its welcome message)
        assert.deepEqual(
            list.accounts.filter(account => account.messages !== null).map(account => account.user),
            ['testuser']
        );

        started = performance.now();
        const filtered = await sidecar.call('accountList', { filter: 'user07', sort: 'user', ascending: false });
        const filtering = performance.now() - started;
        assert.ok(filtering < 500, 'filtering took ' + filtering + ' ms');
        assert.equal(filtered.total, 1000);
        assert.equal(filtered.accounts.length, 10);
        assert.deepEqual([filtered.accounts[0].user, filtered.accounts.at(-1).user], ['user079@example.com', 'user070@example.com']);

        // nor does the older accounts method: the accounts not opened are described from their starting mailboxes
        started = performance.now();
        const summaries = await sidecar.call('accounts');
        assert.ok(performance.now() - started < 500, 'accounts took ' + (performance.now() - started) + ' ms');
        assert.equal(summaries.length, 1000);
        assert.deepEqual(summaries[1], {
            user: 'user001@example.com',
            address: 'user001@example.com',
            sessions: 0,
            messages: 1,
            draftsPath: 'Drafts',
            trashPath: 'Trash'
        });
        assert.deepEqual(
            (await sidecar.call('accountList')).accounts.filter(account => account.messages !== null).map(account => account.user),
            ['testuser']
        );

        // saving builds no store either: the stored mailboxes are only the ones of used accounts
        await sidecar.call('stop');
        const saved = JSON.parse(fs.readFileSync(path.join(dataDir, 'storage.json'), 'utf8'));
        assert.ok(Object.keys(saved.accounts).length <= 1);
        assert.equal((await sidecar.call('accountList')).accounts.filter(account => account.messages !== null).length, 1);
    });
});
