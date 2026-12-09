#!/usr/bin/env node
// The sidecar of ImapKit Desktop. The native GUI starts it and talks to it with JSON lines over stdio:
//
//   GUI -> sidecar   {"id": 1, "method": "start", "params": {...}}
//   sidecar -> GUI   {"id": 1, "result": {...}}  or  {"id": 1, "error": {"message": "..."}}
//   sidecar -> GUI   {"event": "session", "data": {...}}   events are not numbered
//
// Methods and events are listed in docs/protocol.md. The settings and the mailboxes are saved in the data
// directory (--data-dir, by default %APPDATA%\ImapKitDesktop or ~/.imapkit-desktop), so they survive a restart.
// The servers start with the saved settings right away, unless --no-autostart is given.

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import readline from 'node:readline';
import { createRequire } from 'node:module';
import { parseArgs } from 'node:util';
import imapkit, { quirks, validateStorage } from 'imapkit';
import { MailServer, specialPath } from './mail-server.js';
import { Outbox, OUTBOX, envelopeDetails } from './outbox.js';
import { RawClient, clientPresets } from './raw-client.js';
import { releaseUpdate } from './update.js';
import addressparser from 'nodemailer/lib/addressparser/index.js';
import { summarize, sortMessages, parseMessage, sourceDocument, readAttachment, readAttachments, composeMessage, PREVIEW_RULES } from './messages.js';
import { extensionsView } from './extensions.js';
import { oauthView, decisionOf } from './oauth-view.js';
import { overview } from './overview.js';
import { statsLine } from './stats.js';
import { mailboxStructure, sourceStructure } from './structure.js';
import { messagePart } from './part-content.js';
import { sampleMessages } from './samples.js';
import { APPEARANCES, READING_PANES, DEFAULT_CONFIG, DEFAULT_PREFERENCES, defaultStorage } from './defaults.js';
import { accountsSection, ACCOUNT_ACTIONS } from './account-methods.js';

const require = createRequire(import.meta.url);
// kept in step with the version of the app (package.json at the root of the repository)
const VERSION = require('../package.json').version;

// mailbox changes are written at most this often, every write serializes all mailboxes
const SAVE_INTERVAL = 3000;

// the --help text of ImapKit's plugins, for the Extensions section
const pluginHelp = readJson(path.join(path.dirname(require.resolve('imapkit/package.json')), 'dist', 'plugin-help.json'), {});
// the quirk presets of ImapKit for Faults, with a title for people; "plugins" are extensions in the app
const QUIRK_TITLES = {
    'james-fetchgroup': 'Apache James: FetchGroup sections',
    'james-late-fetch': 'Apache James: late FETCH responses',
    'yahoo-quoted-sections': 'Yahoo: quoted body sections',
    'm365-throttle': 'Microsoft 365: throttling',
    'no-uidplus': 'No UIDPLUS',
    'no-move': 'No MOVE'
};
const QUIRKS = Object.keys(quirks).map(name => ({
    name,
    title: QUIRK_TITLES[name] || name,
    description: quirkDescription(quirks[name].description)
}));

// the description under the title: without the leading "Vendor:" the title already names, in the app's words
function quirkDescription(text) {
    const rest = text.replace(/^[^:]{1,40}: /, '').trim();
    // a sentence, like the other descriptions of the forms
    const sentence = /[.!?]$/.test(rest) ? rest : rest + '.';
    return (sentence.charAt(0).toUpperCase() + sentence.slice(1)).replace(/\bplugins\b/g, 'extensions');
}

const { values: args } = parseArgs({ options: { 'data-dir': { type: 'string' }, 'no-autostart': { type: 'boolean' } } });
const dataDir = args['data-dir'] || (process.env.APPDATA ? path.join(process.env.APPDATA, 'ImapKitDesktop') : path.join(os.homedir(), '.imapkit-desktop'));
const configFile = path.join(dataDir, 'config.json');
const storageFile = path.join(dataDir, 'storage.json');
const preferencesFile = path.join(dataDir, 'preferences.json');
const outboxFile = path.join(dataDir, 'outbox.json');

function readJson(file, fallback) {
    try {
        return JSON.parse(fs.readFileSync(file, 'utf8'));
    } catch {
        return fallback;
    }
}

function writeJson(file, value) {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    // write and rename, a crash never leaves half a file behind
    fs.writeFileSync(file + '.tmp', JSON.stringify(value));
    fs.renameSync(file + '.tmp', file);
}

const outbox = new Outbox(readJson(outboxFile, []));
const server = new MailServer(Object.assign({}, DEFAULT_CONFIG, readJson(configFile, {})), readJson(storageFile, null) || defaultStorage(), outbox);
// the Accounts section; an account change saves the settings, and the mailboxes when it renamed or removed some
const accounts = accountsSection(server, {
    saveConfig: () => writeJson(configFile, server.config),
    saveStorage: () => saveSoon(),
    send: message => send(message)
});
// the connection of the Client page
const rawClient = new RawClient(
    data => send({ event: 'client', data }),
    resume => process.stdout.once('drain', resume)
);

// false when the pipe to the GUI is full
function send(message) {
    return process.stdout.write(JSON.stringify(message) + '\n');
}

// mailbox changes are saved a moment later, a burst of changes is written once
let saveTimer = null;
function saveSoon() {
    if (!saveTimer) {
        saveTimer = setTimeout(saveNow, SAVE_INTERVAL);
    }
}
function saveNow() {
    clearTimeout(saveTimer);
    saveTimer = null;
    try {
        writeJson(storageFile, server.snapshot());
        writeJson(outboxFile, outbox);
    } catch (err) {
        send({ event: 'log', data: { level: 'error', message: 'Saving the mailboxes failed: ' + err.message } });
    }
}

for (const name of ['status', 'session', 'trace', 'store', 'log', 'oauth']) {
    server.on(name, data => send({ event: name, data }));
}
server.on('store', saveSoon);

// the counts of the sidebars, open sessions and unread mail in the Outbox, sent at most every 250 ms when they change
const openSessions = new Set();
let lastCounts = null;
let countsTimer = null;
const counts = () => ({ openSessions: openSessions.size, outboxUnread: outbox.unseen() });
function countsChanged() {
    if (countsTimer) {
        return;
    }
    countsTimer = setTimeout(() => {
        countsTimer = null;
        const now = counts();
        if (!lastCounts || now.openSessions !== lastCounts.openSessions || now.outboxUnread !== lastCounts.outboxUnread) {
            lastCounts = now;
            send({ event: 'counts', data: now });
        }
    }, 250);
}
server.on('session', event => {
    if (event.type === 'close') {
        openSessions.delete(event.id);
    } else {
        openSessions.add(event.id);
    }
    countsChanged();
});
// a stopped server has no sessions
server.on('status', status => {
    if (!status.running && openSessions.size) {
        openSessions.clear();
        countsChanged();
    }
});

outbox.on('change', changed => {
    countsChanged();
    // a flag change comes with the messages, the GUI updates its rows without a reload
    send({ event: 'store', data: changed ? { type: 'flags', path: OUTBOX, messages: changed } : { type: 'outbox', path: OUTBOX } });
    saveSoon();
});

/**
 * A message of a mailbox, or of the Outbox
 *
 * @param {String} mailbox Mailbox path, or OUTBOX
 * @param {Number} uid UID, or the id of an Outbox message
 * @return {Object} the message in the shape of control.getMessage()
 */
function messageOf(mailbox, uid) {
    return mailbox === OUTBOX ? outbox.get(uid) : server.control.getMessage(mailbox, uid);
}

/**
 * Replaces every mailbox, restarting the servers when they run (their sessions see a new server)
 *
 * @param {Object} storage Mailboxes in the shape of the imapkit storage option
 * @param {String} [account] Replaces the mailboxes of this test account only, every account's without it
 * @return {Promise<Object>} status
 */
async function replaceStorage(storage, account) {
    const wasRunning = server.running;
    await server.stop();
    server.setStorage(storage, account);
    saveNow();
    if (wasRunning) {
        await server.start(server.config);
    }
    send({ event: 'store', data: { type: 'reset', path: null } });
    accounts.changed();
    return server.status();
}

// the icons of shell/icons for the special folders, the rest are folder (and INBOX is mail_inbox)
const FOLDER_ICONS = {
    '\\Sent': 'send',
    '\\Drafts': 'drafts',
    '\\Trash': 'delete',
    '\\Junk': 'mail_prohibited',
    '\\Archive': 'archive',
    '\\All': 'archive'
};

/**
 * A mailbox as the folder tree shows it
 *
 * @param {Object} mailbox A mailbox of control.listMailboxes()
 * @return {Object} folder
 */
function folderInfo(mailbox) {
    const cut = mailbox.path.lastIndexOf(mailbox.delimiter);
    const specialUse = (mailbox.specialUse || [])[0] || null;
    return {
        path: mailbox.path,
        // INBOX is the one name the server keeps in upper case, a mail client shows it as Inbox
        name: mailbox.path === 'INBOX' ? 'Inbox' : mailbox.path.slice(cut + 1),
        parent: cut < 0 ? null : mailbox.path.slice(0, cut),
        delimiter: mailbox.delimiter,
        messages: mailbox.messages,
        unseen: mailbox.unseen,
        specialUse,
        icon: mailbox.path.toUpperCase() === 'INBOX' ? 'mail_inbox' : FOLDER_ICONS[specialUse] || 'folder',
        selectable: mailbox.selectable,
        // the GUI keeps INBOX in place, DELETE of INBOX is refused and RENAME of it moves its messages
        canRename: mailbox.path !== 'INBOX',
        canDelete: mailbox.path !== 'INBOX'
    };
}

// the order of the special folders, the way mail clients list them: Inbox first, then the folders of the mail
// workflow, the rest alphabetically after them
const FOLDER_ORDER = ['\\Drafts', '\\Templates', '\\Sent', '\\Archive', '\\Junk', '\\Trash', '\\All', '\\Flagged', '\\Important'];

/**
 * Orders folders for the folder tree: at every level Inbox, then the special folders, then the rest by name.
 * Subfolders come right after their parent, each folder gets its `depth` in the tree
 *
 * @param {Array} folders Folders of folderInfo()
 * @return {Array} folders
 */
function sortFolders(folders) {
    const rank = folder => {
        if (folder.path === 'INBOX') {
            return -1;
        }
        const index = FOLDER_ORDER.indexOf(folder.specialUse);
        return index < 0 ? FOLDER_ORDER.length : index;
    };
    const byParent = new Map();
    for (const folder of folders) {
        const siblings = byParent.get(folder.parent) || [];
        siblings.push(folder);
        byParent.set(folder.parent, siblings);
    }
    const sorted = [];
    const visit = (parent, depth) => {
        const siblings = (byParent.get(parent) || []).sort(
            (a, b) => rank(a) - rank(b) || a.name.localeCompare(b.name, undefined, { sensitivity: 'base', numeric: true })
        );
        for (const folder of siblings) {
            sorted.push(Object.assign(folder, { depth }));
            visit(folder.path, depth + 1);
        }
    };
    visit(null, 0);
    // folders whose parent is not listed (a \\Noselect level that LIST left out) go at the end at the top level,
    // nothing is lost
    return sorted.concat(folders.filter(folder => !sorted.includes(folder)).map(folder => Object.assign(folder, { depth: 0 })));
}

/**
 * The path of a new folder: top level without a parent, and next to INBOX for INBOX, which holds no folders here
 *
 * @param {String|null} parent Path of the parent folder
 * @param {String} name Name of the new folder
 * @return {String} path
 */
function childPath(parent, name) {
    if (!parent || parent === 'INBOX') {
        return name;
    }
    return parent + server.control.getMailbox(parent).delimiter + name;
}

// what each preference accepts
const PREFERENCE_CHECKS = {
    appearance: [value => APPEARANCES.includes(value), 'appearance is one of ' + APPEARANCES.join(', ')],
    messagesAsSent: [value => typeof value === 'boolean', 'messagesAsSent is true or false'],
    readingPane: [value => READING_PANES.includes(value), 'readingPane is one of ' + READING_PANES.join(', ')],
    showFolders: [value => typeof value === 'boolean', 'showFolders is true or false']
};

let preferences = Object.assign({}, DEFAULT_PREFERENCES, readJson(preferencesFile, {}));

/**
 * Settings the shell sends with the defaults under them. Account changes apply at once (see account-methods.js), so
 * settings without `users` keep the current accounts and the default account
 *
 * @param {Object} config Settings from a shell
 * @return {Object} settings
 */
function fullConfig(config) {
    return Object.assign({}, DEFAULT_CONFIG, { users: server.config.users, defaultAccount: server.config.defaultAccount }, config);
}

const methods = {
    hello: () => ({
        version: VERSION,
        dataDir,
        config: server.config,
        defaults: DEFAULT_CONFIG,
        preferences,
        counts: counts(),
        // the content rules of the preview's web view, without and with remote images
        previewRules: PREVIEW_RULES,
        quirks: QUIRKS,
        status: server.status()
    }),

    getConfig: () => server.config,

    // the Extensions section: the catalog with the selection's state, of `plugins` or the saved settings
    extensions: params => extensionsView(params.plugins || server.config.plugins || [], pluginHelp),

    // with `config`, the overview of settings the shell has not applied yet
    overview: params =>
        overview(params.config ? fullConfig(params.config) : server.config, server.status(), {
            pending: !!params.config,
            applied: server.config
        }),

    start: async params => {
        const config = params.config ? fullConfig(params.config) : server.config;
        // saved also when the start fails (a port in use), the settings are what the user entered
        writeJson(configFile, config);
        return server.start(config);
    },

    setPreferences: params => {
        const changed = {};
        for (const [key, [valid, message]] of Object.entries(PREFERENCE_CHECKS)) {
            if (params[key] !== undefined) {
                if (!valid(params[key])) {
                    throw Object.assign(new Error(message), { code: 'INVALID' });
                }
                changed[key] = params[key];
            }
        }
        preferences = Object.assign({}, preferences, changed);
        writeJson(preferencesFile, preferences);
        return preferences;
    },

    stop: async () => {
        const status = await server.stop();
        saveNow();
        return status;
    },

    status: () => server.status(),

    sessions: () => server.sessions(),

    disconnect: params => {
        server.disconnect(params.id);
        return true;
    },

    inject: params => {
        server.inject(params.id, params.data);
        return true;
    },

    mailboxes: () => sortFolders(server.control.listMailboxes().map(folderInfo)),

    // the test accounts, each with mailboxes of its own
    accounts: () => server.accounts(),

    // the load counters of imapkit: sessions, commands, bytes and latency, with the line the shells show
    stats: () => {
        if (!server.imap) {
            return null;
        }
        const stats = server.imap.control.stats({ accounts: false });
        return Object.assign(stats, { line: statsLine(stats) });
    },

    createMailbox: params => server.control.createMailbox(params.path || childPath(params.parent, params.name), { subscribed: true }),

    renameMailbox: params => {
        let newPath = params.newPath;
        if (!newPath) {
            const cut = params.path.lastIndexOf(server.control.getMailbox(params.path).delimiter);
            newPath = params.path.slice(0, cut + 1) + params.name;
        }
        server.control.renameMailbox(params.path, newPath);
        return { path: newPath };
    },

    deleteMailbox: params => server.control.deleteMailbox(params.path),

    messages: params => {
        const summaries = (params.path === OUTBOX ? outbox.list() : server.control.listMessages(params.path, { raw: true })).map(summarize);
        // in the order of the folder without a sort, until every shell asks for one
        return params.sort || params.ascending !== undefined ? sortMessages(summaries, params.sort, !!params.ascending) : summaries;
    },

    // the number of messages in the Outbox, for the folder tree
    outboxStatus: () => ({ messages: outbox.messages.length, unseen: outbox.unseen() }),

    // the counts of the sidebars, also sent as the counts event when they change
    counts: () => counts(),

    emptyOutbox: () => outbox.remove(outbox.messages.map(message => message.uid)),

    message: async params => {
        if (params.path === OUTBOX) {
            // with the SMTP envelope: the recipients of a Bcc are only there
            if (params.markSeen && outbox.setFlags([params.uid], ['\\Seen'], 'add').length) {
                logAction('Opened message ' + params.uid + ' of the Outbox, marked as read');
            }
            const message = outbox.get(params.uid);
            return Object.assign(await parseMessage(message, !!params.remoteImages), {
                envelope: message.envelope,
                user: message.user,
                details: envelopeDetails(message.envelope, message.user)
            });
        }
        const message = server.control.getMessage(params.path, params.uid);
        if (params.markSeen && !message.flags.includes('\\Seen')) {
            server.control.setFlags(params.path, [params.uid], ['\\Seen'], 'add');
            message.flags = message.flags.concat('\\Seen');
            logAction('Opened UID ' + params.uid + ' in ' + params.path + ', marked as read');
        }
        return parseMessage(message, !!params.remoteImages);
    },

    messageSource: params => {
        const { raw } = messageOf(params.path, params.uid);
        return { sourceDocument: sourceDocument(raw, { wrap: params.wrap !== false }) };
    },

    // the message the way IMAP describes it: the BODYSTRUCTURE, the tree of its parts and the header fields
    messageStructure: params =>
        params.path === OUTBOX
            ? sourceStructure(outbox.get(params.uid).raw, { uid: params.uid, mailbox: OUTBOX })
            : mailboxStructure(server.control, params.path, params.uid),

    // the content of one part, as BODY[n] (raw) or BINARY[n] (decoded) gives it
    messagePart: params => messagePart(messageOf(params.path, params.uid).raw, params.part, !!params.decoded, { mailbox: params.path, uid: params.uid }),

    setFlags: params =>
        params.path === OUTBOX
            ? outbox.setFlags(params.uids, params.flags, params.mode || 'set')
            : server.control.setFlags(params.path, params.uids, params.flags, params.mode || 'set'),

    moveMessages: params => {
        if (params.path !== OUTBOX) {
            return server.control.moveMessages(params.path, params.uids, params.target);
        }
        // out of the Outbox: delivered into the mailbox like an incoming message
        const uids = params.uids.map(uid => ({ uid, targetUid: server.control.addMessage(params.target, { raw: outbox.get(uid).raw }).uid }));
        outbox.remove(params.uids);
        return { uids };
    },

    deleteMessages: params => {
        if (params.path === OUTBOX) {
            return outbox.remove(params.uids);
        }
        const trash = specialPath(server.control.listMailboxes(), '\\Trash');
        if (trash && trash !== params.path) {
            return server.control.moveMessages(params.path, params.uids, trash);
        }
        return server.control.expungeMessages(params.path, params.uids);
    },

    addMessage: params => server.control.addMessage(params.path, { raw: Buffer.from(params.raw, params.encoding === 'base64' ? 'base64' : 'utf8') }),

    // adds .eml files to a mailbox, returns the new UIDs
    importMessages: params =>
        params.files.map(file =>
            params.path === OUTBOX
                ? outbox.add(fs.readFileSync(file), { from: '', to: [] }, null).uid
                : server.control.addMessage(params.path, { raw: fs.readFileSync(file) }).uid
        ),

    // adds the sample messages of the Structure view to a mailbox, returns the new UIDs
    importSamples: params =>
        sampleMessages().map(({ raw }) =>
            params.path === OUTBOX ? outbox.add(raw, { from: '', to: [] }, null).uid : server.control.addMessage(params.path, { raw }).uid
        ),

    composeMessage: async params => {
        const raw = await composeMessage(params);
        if (params.path === OUTBOX) {
            // as if a client sent it: the envelope has every recipient
            const addresses = text => addressparser(text || '', { flatten: true }).map(address => address.address);
            return outbox.add(raw, { from: addresses(params.from)[0] || '', to: addresses(params.to).concat(addresses(params.cc)) }, null);
        }
        return server.control.addMessage(params.path, { raw, flags: params.flags || [] });
    },

    saveMessage: params => {
        fs.writeFileSync(params.file, messageOf(params.path, params.uid).raw);
        return true;
    },

    saveAttachment: async params => {
        fs.writeFileSync(params.file, await readAttachment(messageOf(params.path, params.uid), params.index));
        return true;
    },

    // writes every attachment into a folder, existing files are not replaced. Returns the names written
    saveAttachments: async params => {
        const written = [];
        for (const { filename, content } of await readAttachments(messageOf(params.path, params.uid))) {
            let name = filename;
            for (let n = 2; fs.existsSync(path.join(params.dir, name)); n++) {
                const dot = filename.lastIndexOf('.');
                name = dot > 0 ? filename.slice(0, dot) + ' (' + n + ')' + filename.slice(dot) : filename + ' (' + n + ')';
            }
            fs.writeFileSync(path.join(params.dir, name), content);
            written.push(name);
        }
        return written;
    },

    // the mailboxes of the account of the request, in the shape of the imapkit storage option
    exportStorage: params => {
        fs.writeFileSync(params.file, JSON.stringify(server.control.snapshot(), null, 2));
        return true;
    },

    importStorage: params => {
        const storage = JSON.parse(fs.readFileSync(params.file, 'utf8'));
        // a broken file fails here with the path of the problem, before the current mailboxes are replaced
        validateStorage(storage);
        return replaceStorage(storage, server.currentAccount());
    },

    // reads script rules from a JSON file (a rule or a list of rules), the GUI keeps them in the settings
    readScript: params => {
        const rules = [].concat(JSON.parse(fs.readFileSync(params.file, 'utf8')));
        // imapkit checks the rules when a server is built with them
        imapkit({ script: rules });
        return rules;
    },

    reset: () => replaceStorage(defaultStorage()),

    // the latest published release on GitHub, asked for from Help > Check for Updates only
    checkUpdate: async () => {
        const res = await fetch('https://api.github.com/repos/postalsys/imapkit-desktop/releases/latest', {
            headers: { Accept: 'application/vnd.github+json', 'User-Agent': 'ImapKit-Desktop/' + VERSION },
            signal: AbortSignal.timeout(15000)
        });
        if (res.status === 404) {
            return releaseUpdate(null, VERSION);
        }
        if (!res.ok) {
            throw new Error('GitHub answered ' + res.status);
        }
        return releaseUpdate(await res.json(), VERSION);
    },

    // the OAuth provider while it runs
    oauthState: () => server.oauthState(),

    // the OAuth section of the shells (src/oauth-view.js)
    oauthView: () => oauthView(server.oauthState()),

    // the outcome of the next sign-in, e.g. "deny", { error: "temporarily_unavailable" } or "wrong-state"
    oauthQueue: params =>
        server.oauthControl.queueOAuthDecision({ decision: typeof params.decision === 'string' ? decisionOf(params.decision) : params.decision }),

    oauthClearQueue: () => server.oauthControl.clearOAuthDecisions(),

    // lets the access tokens expire now (params `{ user, client, token }` choose), the next login with one fails
    oauthExpire: params => server.oauthControl.expireOAuthTokens(params || {}),

    oauthRevoke: params => server.oauthControl.revokeOAuthTokens(params || {}),

    clientPresets: () => clientPresets(server.config),

    clientConnect: params => rawClient.connect(params),

    clientSend: params => rawClient.send(params),

    clientDisconnect: () => rawClient.disconnect(),

    // the Accounts section: changes apply to the running server at once and are saved, see account-methods.js
    ...accounts.methods
};

/**
 * Writes a change made in the GUI to the protocol log, as the line of a session named "app", so the log shows what
 * changed the mailboxes between the commands of the clients
 *
 * @param {String} text What was done
 */
function logAction(text) {
    send({ event: 'trace', data: { id: 'app', title: 'app', direction: 'ui', text: text + '\r\n', time: new Date().toISOString() } });
}

const where = mailbox => (mailbox === OUTBOX ? 'the Outbox' : mailbox);
// "UID 5", "UIDs 5, 6" or "12 messages"
const which = (mailbox, uids) => {
    const label = mailbox === OUTBOX ? 'message' : 'UID';
    if (uids.length > 5) {
        return uids.length + ' messages';
    }
    return label + (uids.length === 1 ? ' ' : 's ') + uids.join(', ');
};
const FLAG_NAMES = { '\\Seen': ['read', 'unread'], '\\Flagged': ['flagged', 'not flagged'] };

// the log line of a change made with a method, from its parameters and result, null for nothing to log
const ACTIONS = {
    start: () => 'Started the server',
    stop: () => 'Stopped the server',
    disconnect: params => 'Disconnected ' + params.id,
    inject: params => 'Sent to ' + params.id + ': ' + String(params.data).trim(),
    createMailbox: (params, result) => 'Created the folder ' + ((result && result.path) || params.path || childPath(params.parent, params.name)),
    renameMailbox: (params, result) => 'Renamed the folder ' + params.path + ' to ' + result.path,
    deleteMailbox: params => 'Deleted the folder ' + params.path,
    setFlags: (params, result) => {
        const changed = (Array.isArray(result) ? result : []).map(message => message.uid);
        if (!changed.length) {
            return null;
        }
        const names = params.flags.length === 1 && FLAG_NAMES[params.flags[0]];
        if (names && (params.mode === 'add' || params.mode === 'remove')) {
            return 'Marked ' + which(params.path, changed) + ' in ' + where(params.path) + ' as ' + names[params.mode === 'add' ? 0 : 1];
        }
        return 'Set the flags of ' + which(params.path, changed) + ' in ' + where(params.path) + ' (' + params.mode + ' ' + params.flags.join(' ') + ')';
    },
    moveMessages: params =>
        (params.path === OUTBOX ? 'Delivered ' : 'Moved ') + which(params.path, params.uids) + ' from ' + where(params.path) + ' to ' + params.target,
    deleteMessages: (params, result) =>
        result && result.uidvalidity
            ? 'Moved ' + which(params.path, params.uids) + ' from ' + where(params.path) + ' to the Trash'
            : 'Deleted ' + which(params.path, params.uids) + ' from ' + where(params.path),
    addMessage: (params, result) => 'Added UID ' + result.uid + ' to ' + params.path,
    importMessages: (params, result) => 'Imported ' + result.length + ' message' + (result.length === 1 ? '' : 's') + ' into ' + where(params.path),
    importSamples: (params, result) => 'Imported ' + result.length + ' sample messages into ' + where(params.path),
    composeMessage: params => 'Wrote a new message into ' + where(params.path),
    importStorage: () => 'Replaced the mailboxes with an imported file',
    reset: () => 'Reset the mailboxes to the defaults',
    oauthQueue: params =>
        'Queued the outcome of the next OAuth sign-in: ' + (typeof params.decision === 'string' ? params.decision : 'error ' + params.decision.error),
    oauthClearQueue: () => 'Cleared the queued OAuth sign-in outcomes',
    oauthExpire: (params, result) => 'Let ' + result.expired + ' OAuth access token' + (result.expired === 1 ? '' : 's') + ' expire',
    oauthRevoke: (params, result) => 'Revoked ' + result.revoked + ' OAuth token' + (result.revoked === 1 ? '' : 's'),
    ...ACCOUNT_ACTIONS
};

async function handle(line) {
    let request;
    try {
        request = JSON.parse(line);
    } catch {
        return send({ event: 'log', data: { level: 'error', message: 'Invalid request: ' + line.slice(0, 200) } });
    }
    const method = Object.hasOwn(methods, request.method) ? methods[request.method] : null;
    try {
        if (!method) {
            throw new Error('Unknown method ' + request.method);
        }
        const params = request.params || {};
        // the mailbox methods work on the account the request names, or on the first test account
        server.account = typeof params.account === 'string' ? params.account : null;
        const count = request.method === 'emptyOutbox' ? outbox.messages.length : 0;
        const result = (await method(params)) ?? null;
        const describe = Object.hasOwn(ACTIONS, request.method) ? ACTIONS[request.method] : null;
        const text = request.method === 'emptyOutbox' ? (count ? 'Emptied the Outbox (' + count + ' messages)' : null) : describe && describe(params, result);
        if (text) {
            logAction(text);
        }
        send({ id: request.id, result });
    } catch (err) {
        send({ id: request.id, error: { message: err.message, code: err.code || null } });
    }
}

const input = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
input.on('line', line => {
    if (line.trim()) {
        handle(line);
    }
});

// the GUI closed the pipe: it exited or crashed, save and go
input.on('close', async () => {
    rawClient.disconnect();
    await server.stop().catch(() => false);
    saveNow();
    process.exit(0);
});

send({ event: 'ready', data: { version: VERSION, dataDir } });

// a mock server is useful right away, a failure (a port in use) is reported with the status event
if (!args['no-autostart']) {
    // starting from the first answer on, a hello before the servers listen does not see them stopped
    server.state = 'starting';
    server.start(server.config).catch(() => false);
}
