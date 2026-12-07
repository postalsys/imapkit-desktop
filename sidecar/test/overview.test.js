// The Overview of the shells (src/overview.js): the client settings and their text
import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { overview, clientHost } from '../src/overview.js';
import { DEFAULT_CONFIG } from '../src/defaults.js';

const running = { running: true, host: '127.0.0.1', imapPort: 1143, imapsPort: 1993, smtpPort: 1025, oauthPort: 0, restPort: 0 };
const values = (result, title) => Object.fromEntries(result.clientSettings.find(group => group.title === title).rows.map(row => [row.label, row.value]));

describe('clientHost', () => {
    it('names localhost for the loopback addresses and the computer for every interface', () => {
        for (const address of ['', '127.0.0.1', '::1', 'localhost']) assert.equal(clientHost(address, 'box'), 'localhost');
        assert.equal(clientHost('0.0.0.0', 'box'), 'box');
        assert.equal(clientHost('::', 'box'), 'box');
        assert.equal(clientHost('192.168.1.5', 'box'), '192.168.1.5');
    });
});

describe('overview', () => {
    it('gives the groups and rows stable ids', () => {
        const config = { ...DEFAULT_CONFIG, oauth: { ...DEFAULT_CONFIG.oauth, enabled: true } };
        const result = overview(config, { running: false });
        assert.deepEqual(Object.keys(result), ['accounts', 'account', 'clientSettings', 'text']);
        assert.deepEqual(
            result.clientSettings.map(group => [group.id, group.rows.map(row => row.id)]),
            [
                ['imap', ['server', 'port', 'security', 'imapsPort']],
                ['smtp', ['server', 'port', 'security', 'login']],
                ['account', ['username', 'password']],
                ['oauth', ['issuer', 'discovery', 'clientId', 'scopes', 'redirect']]
            ]
        );
    });

    it('gives the client settings of the first account', () => {
        const result = overview(DEFAULT_CONFIG, running);
        assert.deepEqual(values(result, 'Incoming mail (IMAP)'), { Server: 'localhost', Port: '1143', Security: 'STARTTLS', 'Or port': '1993 with SSL/TLS' });
        assert.deepEqual(values(result, 'Outgoing mail (SMTP)'), {
            Server: 'localhost',
            Port: '1025',
            Security: 'STARTTLS',
            Login: 'Any user name and password'
        });
        assert.deepEqual(values(result, 'Account'), { 'User name': 'testuser', Password: 'testpass' });
    });

    it('says SMTP needs a test account when it requires a login', () => {
        const result = overview({ ...DEFAULT_CONFIG, smtp: { requireAuth: true } }, running);
        assert.equal(values(result, 'Outgoing mail (SMTP)').Login, 'A test account');
    });

    it('leaves out what is turned off', () => {
        const result = overview({ ...DEFAULT_CONFIG, imapsPort: 0, smtpPort: 0 }, { running: false });
        assert.equal(
            result.clientSettings.some(group => group.title.startsWith('Outgoing')),
            false
        );
        assert.equal('Or port' in values(result, 'Incoming mail (IMAP)'), false);
    });

    it('keeps the values the server listens on while a restart is pending, with the new ones as pending', () => {
        const draft = { ...DEFAULT_CONFIG, imapPort: 2143, oauth: { ...DEFAULT_CONFIG.oauth, enabled: true } };
        const result = overview(draft, running, { pending: true, applied: DEFAULT_CONFIG });
        const imap = result.clientSettings.find(group => group.title === 'Incoming mail (IMAP)');
        const port = imap.rows.find(row => row.label === 'Port');
        assert.deepEqual([port.value, port.pending], ['1143', '2143']);
        assert.equal(imap.rows.find(row => row.label === 'Server').pending, undefined);
        // OAuth only comes with the restart: shown as pending, left out of Copy all
        const oauth = result.clientSettings.find(group => group.title.startsWith('OAuth'));
        assert.equal(oauth.pending, true);
        assert.match(result.text, /Port: 1143/);
        assert.doesNotMatch(result.text, /OAuth|2143/);
    });

    it('shows the account asked for, lists every account, and falls back to the first', () => {
        const config = {
            ...DEFAULT_CONFIG,
            users: [
                { username: 'alice', password: 'a1' },
                { username: 'bob', password: 'b2' }
            ]
        };
        const bob = overview(config, { running: false }, { account: 'bob' });
        assert.deepEqual(bob.accounts, ['alice', 'bob']);
        assert.equal(bob.account, 'bob');
        assert.deepEqual(values(bob, 'Account'), { 'User name': 'bob', Password: 'b2' });
        assert.match(bob.text, /User name: bob/);
        const gone = overview(config, { running: false }, { account: 'carol' });
        assert.equal(gone.account, 'alice');
        assert.equal(values(gone, 'Account')['User name'], 'alice');
        // a pending password change of the shown account is pending on its row
        const changed = { ...config, users: [config.users[0], { username: 'bob', password: 'new' }] };
        const pending = overview(changed, running, { pending: true, applied: config, account: 'bob' });
        const password = pending.clientSettings.find(group => group.id === 'account').rows.find(row => row.id === 'password');
        assert.deepEqual([password.value, password.pending], ['b2', 'new']);
        // an account only the unsaved settings have shows as coming with the restart
        const added = { ...config, users: [...config.users, { username: 'carol', password: 'c3' }] };
        const carol = overview(added, running, { pending: true, applied: config, account: 'carol' });
        const group = carol.clientSettings.find(other => other.id === 'account');
        assert.equal(group.pending, true);
        assert.deepEqual(
            group.rows.map(row => row.value),
            ['carol', 'c3']
        );
        assert.doesNotMatch(carol.text, /carol/);
    });

    it('marks the SMTP login row as a note, not a value to copy', () => {
        const result = overview(DEFAULT_CONFIG, { running: false });
        const login = result.clientSettings.find(group => group.title.startsWith('Outgoing')).rows.find(row => row.label === 'Login');
        assert.equal(login.note, true);
    });

    it('follows the settings while the server is stopped, with nothing pending', () => {
        const result = overview({ ...DEFAULT_CONFIG, imapPort: 2143 }, { running: false }, { pending: true });
        assert.equal(values(result, 'Incoming mail (IMAP)').Port, '2143');
        assert.ok(result.clientSettings.every(group => !group.pending && group.rows.every(row => !('pending' in row))));
    });

    it('adds the OAuth sign-in when it is on, with the issuer of the running server', () => {
        const config = { ...DEFAULT_CONFIG, oauth: { ...DEFAULT_CONFIG.oauth, enabled: true } };
        const result = overview(config, { running: false });
        assert.equal(values(result, 'OAuth 2.0 sign-in instead of the password').Discovery, 'http://localhost:8085/.well-known/openid-configuration');
        const live = overview(config, { ...running, oauthPort: 8085, oauthIssuer: 'http://127.0.0.1:8085' });
        assert.equal(values(live, 'OAuth 2.0 sign-in instead of the password').Issuer, 'http://127.0.0.1:8085');
    });

    it('matches the pending values on ids, not on the words', () => {
        const draft = { ...DEFAULT_CONFIG, smtpPort: 2025, users: [{ username: 'alice', password: 'secret' }] };
        const result = overview(draft, running, { pending: true, applied: DEFAULT_CONFIG });
        const pending = Object.fromEntries(
            result.clientSettings.flatMap(group => group.rows.filter(row => 'pending' in row).map(row => [`${group.id}.${row.id}`, row.pending]))
        );
        assert.deepEqual(pending, { 'smtp.port': '2025', 'account.username': 'alice', 'account.password': 'secret' });
    });

    it('names this computer when listening on every interface, and an IPv6 issuer in brackets', () => {
        const result = overview({ ...DEFAULT_CONFIG, host: '::' }, { running: false }, { hostname: 'box' });
        assert.equal(values(result, 'Incoming mail (IMAP)').Server, 'box');
        const live = overview(DEFAULT_CONFIG, { ...running, host: '0.0.0.0' }, { hostname: 'box' });
        assert.equal(values(live, 'Outgoing mail (SMTP)').Server, 'box');
        const v6 = overview({ ...DEFAULT_CONFIG, host: 'fd00::5', oauth: { ...DEFAULT_CONFIG.oauth, enabled: true } }, { running: false });
        assert.equal(values(v6, 'OAuth 2.0 sign-in instead of the password').Issuer, 'http://[fd00::5]:8085');
    });

    it('writes every group as text for Copy all', () => {
        const { text } = overview(DEFAULT_CONFIG, running);
        assert.match(text, /^Incoming mail \(IMAP\)\n {2}Server: localhost\n {2}Port: 1143\n/);
        assert.match(text, /\n\nAccount\n {2}User name: testuser\n {2}Password: testpass$/);
    });
});
