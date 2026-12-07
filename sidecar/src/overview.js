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
 * The overview: the services, the email client settings in groups of label and value rows, and all of them as text.
 * While the server runs, the services and the client settings are what it listens on now, and with `pending` the
 * rows that the restart changes carry their new value
 *
 * @param {Object} config The settings (the saved ones, or the ones the shell is about to apply)
 * @param {Object} status The status of the server, `{ running, host, imapPort, ... }`
 * @param {Object} [options] `{ pending, applied, hostname }`: `config` waits for a restart, `applied` is the settings
 *   the server runs with, `hostname` for tests
 * @return {Object} `{ running, services: [{ id, name, address, detail }], clientSettings: [{ title, rows: [{ label, value }] }], text }`
 */
export function overview(config, status, options = {}) {
    const running = !!status.running;
    // the ports of the running server, or of the settings: the services follow the server while it runs, the client
    // settings the settings the shell shows unless they are the running ones
    const ports = live => {
        const pick = key => (live ? status[key] : config[key]) || 0;
        const oauth = config.oauth || {};
        const rest = config.rest || {};
        const listen = (live ? status.host : config.host) || '127.0.0.1';
        return {
            listen,
            host: clientHost(listen, options.hostname),
            imap: pick('imapPort'),
            imaps: pick('imapsPort'),
            smtp: pick('smtpPort'),
            oauthPort: live ? status.oauthPort : oauth.enabled ? oauth.port : 0,
            restPort: live ? status.restPort : rest.enabled ? rest.port : 0
        };
    };
    const issuerOf = (p, live) => (live && status.oauthIssuer) || (p.oauthPort ? `http://${withPort(p.host, p.oauthPort)}` : null);

    const now = ports(running);
    const services = [
        now.imap && { id: 'imap', name: 'IMAP', address: withPort(now.listen, now.imap), detail: 'STARTTLS' },
        now.imaps && { id: 'imaps', name: 'IMAPS', address: withPort(now.listen, now.imaps), detail: 'SSL/TLS' },
        now.smtp && { id: 'smtp', name: 'SMTP', address: withPort(now.listen, now.smtp), detail: 'STARTTLS' },
        now.oauthPort && { id: 'oauth', name: 'OAuth', address: issuerOf(now, running), detail: 'OpenID Connect' },
        now.restPort && { id: 'rest', name: 'REST API', address: (running && status.restUrl) || `http://${withPort(now.listen, now.restPort)}/v1/`, detail: '' }
    ].filter(Boolean);

    // while the server runs, the client settings are what it listens on now; a setting that changes at the restart
    // shows as `pending` on its row (the value after the restart), a group that only comes with it as pending
    const draft = ports(false);
    const settingsNow = running ? groupsOf(options.applied || config, now, issuerOf(now, true)) : groupsOf(config, draft, issuerOf(draft, false));
    const clientSettings = running && options.pending ? withPending(settingsNow, groupsOf(config, draft, issuerOf(draft, false))) : settingsNow;

    const text = clientSettings
        .filter(group => !group.pending)
        .map(group => [group.title, ...group.rows.map(row => `  ${row.label}: ${row.value}`)].join('\n'))
        .join('\n\n');
    return { running, services, clientSettings, text };
}

/**
 * The email client settings of some settings at some ports
 *
 * @param {Object} config The settings (users, smtp.requireAuth)
 * @param {Object} p The client host and the ports, `{ host, imap, imaps, smtp }`
 * @param {String|null} issuer The OAuth issuer, null without OAuth
 * @return {Array} `[{ title, rows: [{ label, value }] }]`
 */
function groupsOf(config, p, issuer) {
    const { host, imap, imaps, smtp } = p;
    const user = (config.users || [])[0];
    const requireAuth = !!(config.smtp && config.smtp.requireAuth);
    return [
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
                { label: 'Login', value: requireAuth ? 'A test account' : 'Any user name and password', note: true }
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
}

/**
 * The settings now with what the restart changes: `pending` on a row whose value changes, and the groups that only
 * come with the restart marked `pending`
 *
 * @param {Array} now The client settings now
 * @param {Array} after The client settings after the restart
 * @return {Array} the client settings
 */
function withPending(now, after) {
    const changed = now.map(group => {
        const next = after.find(other => other.title === group.title);
        const rows = group.rows.map(row => {
            const value = next && next.rows.find(other => other.label === row.label);
            return value && value.value !== row.value ? { ...row, pending: value.value } : row;
        });
        return { ...group, rows };
    });
    const added = after.filter(group => !now.some(other => other.title === group.title)).map(group => ({ ...group, pending: true }));
    return changed.concat(added);
}
