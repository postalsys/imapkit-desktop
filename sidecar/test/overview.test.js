// The Overview of the shells (src/overview.js): services, client settings and their text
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
    it('lists the services of the running server with their security', () => {
        const result = overview(DEFAULT_CONFIG, running);
        assert.deepEqual(
            result.services.map(service => [service.name, service.address, service.detail]),
            [
                ['IMAP', '127.0.0.1:1143', 'STARTTLS'],
                ['IMAPS', '127.0.0.1:1993', 'SSL/TLS'],
                ['SMTP', '127.0.0.1:1025', 'STARTTLS']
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
        assert.deepEqual(
            result.services.map(service => service.id),
            ['imap']
        );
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
        assert.equal(result.services[0].address, '127.0.0.1:1143');
        // OAuth only comes with the restart: shown as pending, left out of Copy all
        const oauth = result.clientSettings.find(group => group.title.startsWith('OAuth'));
        assert.equal(oauth.pending, true);
        assert.match(result.text, /Port: 1143/);
        assert.doesNotMatch(result.text, /OAuth|2143/);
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

    it('adds the OAuth sign-in and the REST API when they are on', () => {
        const config = { ...DEFAULT_CONFIG, oauth: { ...DEFAULT_CONFIG.oauth, enabled: true }, rest: { ...DEFAULT_CONFIG.rest, enabled: true } };
        const result = overview(config, { running: false });
        assert.deepEqual(
            result.services.slice(3).map(service => service.address),
            ['http://localhost:8085', 'http://127.0.0.1:8143/v1/']
        );
        assert.equal(values(result, 'OAuth 2.0 sign-in instead of the password').Discovery, 'http://localhost:8085/.well-known/openid-configuration');
    });

    it('names this computer when listening on every interface, with IPv6 in brackets', () => {
        const result = overview({ ...DEFAULT_CONFIG, host: '::' }, { running: false }, { hostname: 'box' });
        assert.equal(values(result, 'Incoming mail (IMAP)').Server, 'box');
        assert.equal(result.services[0].address, '[::]:1143');
    });

    it('writes every group as text for Copy all', () => {
        const { text } = overview(DEFAULT_CONFIG, running);
        assert.match(text, /^Incoming mail \(IMAP\)\n {2}Server: localhost\n {2}Port: 1143\n/);
        assert.match(text, /\n\nAccount\n {2}User name: testuser\n {2}Password: testpass$/);
    });
});
