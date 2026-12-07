// Default settings and the mailboxes a fresh server starts with

export const DEFAULT_PLUGINS = [
    'ENABLE',
    'ID',
    'IDLE',
    'NAMESPACE',
    'UNSELECT',
    'UIDPLUS',
    'MOVE',
    'CONDSTORE',
    'SPECIAL-USE',
    'LITERALPLUS',
    'SASL-IR',
    'AUTH-PLAIN',
    'STARTTLS'
];

export const APPEARANCES = ['system', 'light', 'dark'];

// where Messages shows the open message: beside the list, under it, or only in focus mode
export const READING_PANES = ['right', 'bottom', 'off'];

// the orders of the message list (the messages method's `sort`), the sort keys of shell/ui.toml
export const SORT_KEYS = ['date', 'sender', 'subject', 'size', 'flagged', 'unread'];

// preferences of the app, which apply at once: kept apart from the settings of the server (preferences.json,
// setPreferences), as changing them restarts nothing
export const DEFAULT_PREFERENCES = {
    // the appearance of the app, one of APPEARANCES
    appearance: 'system',
    // keeps message previews light in a dark window: the shells set the preview's color scheme to light
    messagesAsSent: false,
    // where Messages shows the open message, one of READING_PANES
    readingPane: 'right',
    // Messages shows the folder pane when the window is wide enough; off, the folders are only in the picker
    showFolders: true
};

export const DEFAULT_CONFIG = {
    host: '127.0.0.1',
    imapPort: 1143,
    // implicit TLS, 0 turns it off
    imapsPort: 1993,
    // 0 turns SMTP off
    smtpPort: 1025,
    users: [{ username: 'testuser', password: 'testpass' }],
    plugins: DEFAULT_PLUGINS,
    // quirk presets of imapkit, e.g. "m365-throttle"
    quirks: [],
    // script rules of imapkit in their JSON form
    script: [],
    // the ID response (RFC 2971): custom field values when enabled, ID NIL otherwise
    id: { enabled: false, values: {} },
    // limits for imapkit, null is no limit (see options.js)
    limits: { appendLimit: null, quotaStorage: null, quotaMessages: null, quotaSoft: false, messageLimit: null, maxLiteralSize: null },
    // the SMTP server: a required login, the largest message in bytes (null for any) and the rejected recipients
    smtp: { requireAuth: false, maxSize: null, rejectRecipients: [] },
    rest: { enabled: false, port: 8143, host: '127.0.0.1', token: '' },
    // the OAuth 2.0 / OpenID Connect provider of imapkit: the default consent (prompt, approve or deny), the access
    // token lifetime in seconds, refresh tokens without offline_access (like Google), and the clients
    oauth: {
        enabled: false,
        port: 8085,
        consent: 'prompt',
        tokenLifetime: 3600,
        alwaysRefresh: true,
        clients: [
            { id: 'imapkit', name: 'ImapKit test client', redirectUris: '', consent: 'default' },
            { id: 'imapkit-approve', name: 'ImapKit test client (always allows)', redirectUris: '', consent: 'approve' },
            { id: 'imapkit-deny', name: 'ImapKit test client (always denies)', redirectUris: '', consent: 'deny' }
        ]
    }
};

const welcome = [
    'From: ImapKit Desktop <mock@imapkit.local>',
    'To: Test User <testuser@imapkit.local>',
    'Subject: Welcome to ImapKit Desktop',
    'Date: ' + new Date().toUTCString().replace('GMT', '+0000'),
    'Message-ID: <welcome@imapkit.local>',
    'MIME-Version: 1.0',
    'Content-Type: text/html; charset=utf-8',
    '',
    '<p>This mailbox lives in the memory of <b>ImapKit Desktop</b>.</p>',
    '<p>Point an IMAP client to the IMAP port, or send mail to the SMTP port, and watch the sessions in the Connections view.</p>',
    ''
].join('\r\n');

/**
 * The storage of a fresh server, in the shape of the imapkit storage option
 *
 * @return {Object} storage
 */
export function defaultStorage() {
    return {
        INBOX: { messages: [{ raw: welcome, flags: [] }] },
        '': {
            folders: {
                Drafts: { 'special-use': '\\Drafts' },
                Sent: { 'special-use': '\\Sent' },
                Trash: { 'special-use': '\\Trash' },
                Junk: { 'special-use': '\\Junk' }
            }
        }
    };
}
