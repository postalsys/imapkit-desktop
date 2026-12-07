// The Overview of the shells (docs/design.md): where the server listens and what to enter in an email client, as
// values the shells show and copy as they are. Computed here once for the three shells, from the settings and the
// status of the running server.
import os from 'node:os';

const LOOPBACK = new Set(['', '127.0.0.1', '::1', 'localhost']);
const ANY = new Set(['0.0.0.0', '::']);

/**
 * The host name an email client connects to: localhost for the loopback addresses, this computer's name when the
 * server listens on every interface, else the address itself
 *
 * @param {String} address The address the server listens on
 * @param {String} [hostname] The name of this computer
 * @return {String}
 */
export function clientHost(address, hostname = os.hostname()) {
    if (LOOPBACK.has(address || '')) {
        return 'localhost';
    }
    return ANY.has(address) ? hostname : address;
}

// an address with a port, the IPv6 form in brackets
const withPort = (host, port) => (host.includes(':') ? `[${host}]:${port}` : `${host}:${port}`);

/**
 * The overview: the services, the email client settings in groups of label and value rows, and all of them as text
 *
 * @param {Object} config The settings (the saved ones, or the ones the shell is about to apply)
 * @param {Object} status The status of the server, `{ running, host, imapPort, ... }`
 * @param {Object} [options] `{ hostname }` for tests
 * @return {Object} `{ running, services: [{ id, name, address, detail }], clientSettings: [{ title, rows: [{ label, value }] }], text }`
 */
export function overview(config, status, options = {}) {
    // the running server's ports, unless the shell shows settings it has not applied yet
    const live = !!status.running && !options.pending;
    const pick = key => (live ? status[key] : config[key]) || 0;
    const listen = (live ? status.host : config.host) || '127.0.0.1';
    const host = clientHost(listen, options.hostname);
    const imap = pick('imapPort');
    const imaps = pick('imapsPort');
    const smtp = pick('smtpPort');
    const oauth = config.oauth || {};
    const rest = config.rest || {};
    const oauthPort = live ? status.oauthPort : oauth.enabled ? oauth.port : 0;
    const restPort = live ? status.restPort : rest.enabled ? rest.port : 0;
    const issuer = (live && status.oauthIssuer) || (oauthPort ? `http://${withPort(host, oauthPort)}` : null);

    const services = [
        imap && { id: 'imap', name: 'IMAP', address: withPort(listen, imap), detail: 'STARTTLS' },
        imaps && { id: 'imaps', name: 'IMAPS', address: withPort(listen, imaps), detail: 'SSL/TLS' },
        smtp && { id: 'smtp', name: 'SMTP', address: withPort(listen, smtp), detail: 'STARTTLS' },
        oauthPort && { id: 'oauth', name: 'OAuth', address: issuer, detail: 'OpenID Connect' },
        restPort && { id: 'rest', name: 'REST API', address: (live && status.restUrl) || `http://${withPort(listen, restPort)}/v1/`, detail: '' }
    ].filter(Boolean);

    const user = (config.users || [])[0];
    const requireAuth = !!(config.smtp && config.smtp.requireAuth);
    const clientSettings = [
        {
            title: 'Incoming mail (IMAP)',
            rows: [
                { label: 'Server', value: host },
                { label: 'Port', value: String(imap) },
                { label: 'Security', value: 'STARTTLS' },
                imaps && { label: 'Or port', value: `${imaps} with SSL/TLS` }
            ].filter(Boolean)
        },
        smtp && {
            title: 'Outgoing mail (SMTP)',
            rows: [
                { label: 'Server', value: host },
                { label: 'Port', value: String(smtp) },
                { label: 'Security', value: 'STARTTLS' },
                { label: 'Login', value: requireAuth ? 'A test account' : 'Any user name and password' }
            ]
        },
        user && {
            title: 'Account',
            rows: [
                { label: 'User name', value: user.username },
                { label: 'Password', value: user.password }
            ]
        },
        issuer && {
            title: 'OAuth 2.0 sign-in instead of the password',
            rows: [
                { label: 'Issuer', value: issuer },
                { label: 'Discovery', value: `${issuer}/.well-known/openid-configuration` },
                { label: 'Client ID', value: 'imapkit' },
                { label: 'Scopes', value: 'openid email offline_access mail' },
                { label: 'Redirect', value: 'PKCE S256, to 127.0.0.1 or localhost on any port' }
            ]
        }
    ].filter(Boolean);

    const text = clientSettings.map(group => [group.title, ...group.rows.map(row => `  ${row.label}: ${row.value}`)].join('\n')).join('\n\n');
    return { running: !!status.running, services, clientSettings, text };
}
