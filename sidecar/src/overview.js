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
 * The overview: the email client settings in groups of label and value rows, and all of them as text. While the
 * server runs, the client settings are what it listens on now, and with `pending` the rows that the restart changes
 * carry their new value
 *
 * @param {Object} config The settings (the saved ones, or the ones the shell is about to apply)
 * @param {Object} status The status of the server, `{ running, host, imapPort, ... }`
 * @param {Object} [options] `{ pending, applied, hostname }`: `config` waits for a restart, `applied` is the settings
 *   the server runs with, `hostname` for tests
 * @return {Object} `{ accounts, account, clientSettings: [{ id, title, pending?, rows: [{ id, label, value, pending?, note? }] }], text }`:
 *   `accounts` the user names of the test accounts, `account` the one whose user name and password the Account group
 *   shows (`options.account` when it is one of them, else the first)
 */
export function overview(config, status, options = {}) {
    const running = !!status.running;
    // where a client connects: to the server as it listens now, or as the settings say
    const ports = live => {
        const source = live ? status : config;
        const host = clientHost(source.host || '127.0.0.1', options.hostname);
        const oauthPort = live ? status.oauthPort : config.oauth && config.oauth.enabled ? config.oauth.port : 0;
        return {
            host,
            imap: source.imapPort || 0,
            imaps: source.imapsPort || 0,
            smtp: source.smtpPort || 0,
            issuer: (live && status.oauthIssuer) || (oauthPort ? `http://${withPort(host, oauthPort)}` : null)
        };
    };

    // while the server runs, the client settings are what it listens on now; a setting that changes at the restart
    // shows as `pending` on its row (the value after the restart), a group that only comes with it as pending
    const users = config.users || [];
    // the user of that name in a list of users, the first one when it is not there
    const pick = (list = [], name) => list.find(user => user.username === name) || list[0];
    const chosen = pick(users, options.account);
    const account = chosen ? chosen.username : null;
    const configNow = running ? options.applied || config : config;
    const settingsNow = groupsOf(configNow, ports(running), pick(configNow.users, account));
    const afterRestart = running && options.pending ? groupsOf(config, ports(false), chosen) : null;
    let clientSettings = afterRestart ? withPending(settingsNow, afterRestart) : settingsNow;
    // an account picked that only the unsaved settings have: its group comes with the restart, it renames no other
    const applied = (options.applied && options.applied.users) || users;
    if (afterRestart && options.account === account && !applied.some(user => user.username === account)) {
        const added = afterRestart.find(group => group.id === 'account');
        clientSettings = clientSettings.map(group => (group.id === 'account' ? { ...added, pending: true } : group));
    }

    const text = clientSettings
        .filter(group => !group.pending)
        .map(group => [group.title, ...group.rows.map(row => `  ${row.label}: ${row.value}`)].join('\n'))
        .join('\n\n');
    return { accounts: users.map(user => user.username), account, clientSettings, text };
}

/**
 * The email client settings of some settings at some ports
 *
 * @param {Object} config The settings (smtp.requireAuth)
 * @param {Object} p The client host, the ports and the OAuth issuer, `{ host, imap, imaps, smtp, issuer }`
 * @param {Object} [user] The account the Account group shows, `{ username, password }`, no group without one
 * @return {Array} `[{ id, title, rows: [{ id, label, value }] }]`
 */
function groupsOf(config, p, user) {
    const { host, imap, imaps, smtp, issuer } = p;
    const requireAuth = !!(config.smtp && config.smtp.requireAuth);
    return [
        {
            id: 'imap',
            title: 'Incoming mail (IMAP)',
            rows: [
                { id: 'server', label: 'Server', value: host },
                { id: 'port', label: 'Port', value: String(imap) },
                { id: 'security', label: 'Security', value: 'STARTTLS' },
                imaps && { id: 'imapsPort', label: 'Or port', value: `${imaps} with SSL/TLS` }
            ].filter(Boolean)
        },
        smtp && {
            id: 'smtp',
            title: 'Outgoing mail (SMTP)',
            rows: [
                { id: 'server', label: 'Server', value: host },
                { id: 'port', label: 'Port', value: String(smtp) },
                { id: 'security', label: 'Security', value: 'STARTTLS' },
                { id: 'login', label: 'Login', value: requireAuth ? 'A test account' : 'Any user name and password', note: true }
            ]
        },
        user && {
            id: 'account',
            title: 'Account',
            rows: [
                { id: 'username', label: 'User name', value: user.username },
                { id: 'password', label: 'Password', value: user.password }
            ]
        },
        issuer && {
            id: 'oauth',
            title: 'OAuth 2.0 sign-in instead of the password',
            rows: [
                { id: 'issuer', label: 'Issuer', value: issuer },
                { id: 'discovery', label: 'Discovery', value: `${issuer}/.well-known/openid-configuration` },
                { id: 'clientId', label: 'Client ID', value: 'imapkit' },
                { id: 'scopes', label: 'Scopes', value: 'openid email offline_access mail' },
                { id: 'redirect', label: 'Redirect', value: 'PKCE S256, to 127.0.0.1 or localhost on any port' }
            ]
        }
    ].filter(Boolean);
}

/**
 * The settings now with what the restart changes: `pending` on a row whose value changes, and the groups that only
 * come with the restart marked `pending`. Groups and rows are matched on their ids
 *
 * @param {Array} now The client settings now
 * @param {Array} after The client settings after the restart
 * @return {Array} the client settings
 */
function withPending(now, after) {
    const changed = now.map(group => {
        const next = after.find(other => other.id === group.id);
        const rows = group.rows.map(row => {
            const value = next && next.rows.find(other => other.id === row.id);
            return value && value.value !== row.value ? { ...row, pending: value.value } : row;
        });
        return { ...group, rows };
    });
    const added = after.filter(group => !now.some(other => other.id === group.id)).map(group => ({ ...group, pending: true }));
    return changed.concat(added);
}
