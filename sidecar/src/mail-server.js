// The mail servers the GUI controls: ImapKit for IMAP (plaintext with STARTTLS, and implicit TLS) and an SMTP server
// that delivers into the same storage. Everything the GUI shows comes from the events of this class.

import { EventEmitter } from 'node:events';
import imapkit from 'imapkit';
import { SMTPServer } from 'smtp-server';
import { serverId, limitOptions, recipientRules, oauthOptions, pluginList, oauthLogText } from './options.js';
import { defaultStorage } from './defaults.js';
import { withDefaultAccount, nextDefault } from './accounts.js';

/**
 * Turns the saved mailboxes into `{ accounts: { user: storage } }`. Before ImapKit 6 every test account shared one
 * mailbox tree, saved as a plain storage object: it becomes the mailboxes of the first account
 *
 * @param {Object} storage Saved mailboxes
 * @param {Array} users The test accounts of the settings
 * @return {Object} `{ accounts }`
 */
export function accountStorage(storage, users) {
    if (storage && storage.accounts && typeof storage.accounts === 'object' && !Array.isArray(storage.accounts)) {
        return { accounts: Object.assign({}, storage.accounts) };
    }
    return { accounts: storage ? { [firstAccount(users)]: storage } : {} };
}

/**
 * The address a test account writes from: its user name when that is an address, else the name at imapkit.local,
 * the domain of the welcome message
 *
 * @param {String} user User name
 * @return {String} address
 */
export function accountAddress(user) {
    return user.includes('@') ? user : user + '@imapkit.local';
}

/**
 * What the shells call a session: "IMAP 3" for imap-3. The app's and the OAuth provider's own lines keep their names
 *
 * @param {String} id Session id
 * @return {String}
 */
export function sessionTitle(id) {
    const match = /^([a-z]+)-(\d+)$/.exec(id);
    return match ? match[1].toUpperCase() + ' ' + Number(match[2]) : id;
}

/**
 * The path of the mailbox with a special use, deleted messages go to the Trash first like in Outlook Express
 *
 * @param {Array} mailboxes Mailboxes of control.listMailboxes()
 * @param {String} use The special use, like `\\Trash`
 * @return {String|null} path
 */
export function specialPath(mailboxes, use) {
    const found = mailboxes.find(mailbox => (mailbox.specialUse || []).includes(use));
    return found ? found.path : null;
}

/**
 * The first test account of the settings, the one that the plain storage of ImapKit Desktop 0.4 becomes
 *
 * @param {Array} users The test accounts of the settings
 * @return {String} user name
 */
export function firstAccount(users) {
    return users && users[0] ? users[0].username : 'testuser';
}

/**
 * The messages and the Drafts and Trash paths of mailboxes in the shape of the imapkit storage option, as ImapKit
 * will index them (the paths the way IMAPServer#indexFolders() builds them), without building a store
 *
 * @param {Object} storage Storage of an account
 * @return {Object} `{ messages, draftsPath, trashPath }`
 */
export function storageSummary(storage) {
    const summary = { messages: 0, draftsPath: null, trashPath: null };
    const visit = (path, mailbox) => {
        summary.messages += Array.isArray(mailbox.messages) ? mailbox.messages.length : 0;
        const uses = [].concat(mailbox['special-use'] || []);
        if (uses.includes('\\Drafts') && !summary.draftsPath) {
            summary.draftsPath = path;
        }
        if (uses.includes('\\Trash') && !summary.trashPath) {
            summary.trashPath = path;
        }
    };
    const walk = (path, separator, folders) => {
        for (const [name, mailbox] of Object.entries(folders || {})) {
            const current = (path ? path + (path.slice(-1) !== separator ? separator : '') : '') + name;
            visit(current, mailbox);
            walk(current, separator, mailbox.folders);
        }
    };
    for (const [key, namespace] of Object.entries(storage || {})) {
        if (key === 'INBOX') {
            visit('INBOX', namespace || {});
        } else if (namespace) {
            // "INBOX." uses "." as the separator, an empty prefix "/"
            walk(key, namespace.separator || (/[^a-z0-9]$/i.test(key) ? key.slice(-1) : '/'), namespace.folders);
        }
    }
    return summary;
}

// the counters of an account whose mailboxes were not opened
const NOT_BUILT = Object.freeze({ messages: null, sessions: 0 });

// the counters of one account, NOT_BUILT when its mailboxes were not opened
const countsOf = (counts, name) => counts.get(name) || NOT_BUILT;

// longer chunks of protocol traffic are cut in the log, a FETCH of a large message would flood it
const TRACE_LIMIT = 8 * 1024;

/**
 * Turns protocol traffic into log text, cut at TRACE_LIMIT octets
 *
 * @param {Buffer|String} data Octets, or text from the SMTP log
 * @return {String} text
 */
function traceText(data) {
    if (typeof data === 'string') {
        return data.length <= TRACE_LIMIT ? data : data.slice(0, TRACE_LIMIT) + '\r\n[... ' + (data.length - TRACE_LIMIT) + ' more characters]\r\n';
    }
    if (data.length <= TRACE_LIMIT) {
        return data.toString('utf8');
    }
    return data.subarray(0, TRACE_LIMIT).toString('utf8') + '\r\n[... ' + (data.length - TRACE_LIMIT) + ' more bytes]\r\n';
}

/**
 * Waits until a net.Server listens, or fails to
 *
 * @param {net.Server} server Server
 * @param {Number} port Port
 * @param {String} host Address
 * @return {Promise<Number>} the port
 */
function listen(server, port, host) {
    return new Promise((resolve, reject) => {
        const onError = err => reject(err);
        server.once('error', onError);
        server.listen(port, host, () => {
            server.removeListener('error', onError);
            resolve(server.address().port);
        });
    });
}

export class MailServer extends EventEmitter {
    /**
     * @param {Object} config Settings, see DEFAULT_CONFIG
     * @param {Object} storage The mailboxes to start with, `{ accounts: { user: storage } }` (or the plain storage of
     *   ImapKit Desktop before 0.5, which becomes the mailboxes of the first account)
     * @param {Outbox} outbox Keeps the mail that clients send after logging in
     */
    constructor(config, storage, outbox) {
        super();
        this.config = withDefaultAccount(config);
        this.storage = accountStorage(storage, config.users);
        // the account that the mailbox methods work on, set for every request, see index.js
        this.account = null;
        // where authenticated SMTP mail goes, see outbox.js
        this.outbox = outbox;
        this.imap = null;
        this.smtp = null;
        this.running = false;
        this.ports = {};
        // session id to what the GUI knows about it, the close event of imapkit has no remote address any more
        this.sessionInfo = new Map();
        // smtp-server connection id to session id, the SMTP log names connections by theirs
        this.smtpSessions = new Map();
        this.smtpCounter = 0;
        // starting, running, stopped or failed, with the error of a failed start
        this.state = 'stopped';
        this.error = null;
    }

    /**
     * Builds the ImapKit server for the configuration, from the current mailboxes
     */
    build() {
        const config = this.config;
        // every test account has mailboxes of its own: the saved ones, or a copy of the default mailboxes
        const users = Object.create(null);
        for (const user of config.users) {
            const saved = this.storage.accounts[user.username];
            users[user.username] = saved ? { password: user.password, storage: saved } : { password: user.password };
        }
        const rest = config.rest || {};
        const server = imapkit({
            storage: defaultStorage(),
            users,
            // the OAuth provider brings the extensions that take its tokens
            plugins: pluginList(config),
            quirks: config.quirks || [],
            script: config.script || [],
            id: serverId(config),
            ...limitOptions(config),
            tls: config.imapsPort ? { port: config.imapsPort, host: config.host } : undefined,
            // the REST API controls everything, imapkit refuses a non-loopback address without a token
            rest: rest.enabled ? { port: rest.port, host: rest.host || '127.0.0.1', token: rest.token || undefined } : undefined,
            oauth: oauthOptions(config)
        });

        server.on('session', event => this.onImapSession(event));
        server.on('trace', ({ session, direction, data }) => this.emitTrace('imap-' + session, direction, data));
        server.on('oauth', event => {
            const text = oauthLogText(event);
            if (text) {
                this.emitTrace('oauth', 'out', text + '\r\n');
            }
            this.emit('oauth', event);
        });
        // every change names its account, the GUI shows the mailboxes of one account at a time
        server.on('mailbox', event => this.emit('store', { type: 'mailbox', account: event.account, path: event.path, oldPath: event.oldPath || null }));
        server.on('append', mailbox => this.emit('store', { type: 'append', account: mailbox.store.user, path: mailbox.path }));
        server.on('expunge', mailbox => this.emit('store', { type: 'expunge', account: mailbox.store.user, path: mailbox.path }));
        // flag changes of the control API come with the messages, the GUI updates its rows without a reload
        server.on('flags', (mailbox, messages) =>
            this.emit('store', {
                type: 'flags',
                account: mailbox.store.user,
                path: mailbox.path,
                messages: messages.map(message => ({ uid: message.uid, flags: message.flags.slice() }))
            })
        );
        // STORE of a session has no flags event, the command event tells that flags may have changed
        server.on('command', event => {
            if (/STORE$/.test(event.command) && event.status === 'OK') {
                const info = this.sessionInfo.get('imap-' + event.session);
                this.emit('store', { type: 'flags', account: info ? info.store : null, path: info ? info.mailbox : null });
            }
        });

        this.imap = server;
    }

    /**
     * Starts listening with a configuration. Changing plugins or users needs a new ImapKit server, the mailboxes are
     * carried over
     *
     * @param {Object} config Settings
     * @return {Promise<Object>} status
     */
    async start(config) {
        if (!config.users || !config.users.length) {
            throw new Error('At least one test account is needed');
        }
        await this.stop();
        // the new server starts from the mailboxes as they are now, not as they were loaded
        if (this.imap) {
            this.storage = this.snapshot();
        }
        this.config = withDefaultAccount(config);
        this.build();
        this.state = 'starting';
        this.error = null;
        this.emitStatus();
        try {
            const imapPort = await this.imap.start(config.imapPort, config.host);
            this.ports = {
                imapPort,
                imapsPort: this.imap.tlsServer ? this.imap.tlsServer.address().port : 0,
                restPort: this.imap.restServer ? this.imap.restServer.address().port : 0,
                oauthPort: this.imap.oauthServer ? this.imap.oauthServer.address().port : 0,
                smtpPort: 0
            };
            if (config.smtpPort) {
                this.smtp = this.createSmtpServer();
                this.ports.smtpPort = await listen(this.smtp.server, config.smtpPort, config.host);
            }
        } catch (err) {
            await this.stop();
            this.state = 'failed';
            this.error = err.message;
            this.emitStatus(err.message);
            throw err;
        }
        this.running = true;
        this.state = 'running';
        this.emitStatus();
        return this.status();
    }

    /**
     * Stops listening and closes every session. The mailboxes stay, so they can still be browsed
     *
     * @return {Promise<Object>} status
     */
    async stop() {
        if (this.smtp) {
            const smtp = this.smtp;
            this.smtp = null;
            await new Promise(resolve => smtp.close(resolve));
        }
        if (this.imap && (this.imap.server.listening || this.imap.tlsServer)) {
            await this.imap.stop();
        }
        const wasRunning = this.running;
        this.running = false;
        this.ports = {};
        this.state = 'stopped';
        if (wasRunning) {
            this.emitStatus();
        }
        return this.status();
    }

    /**
     * @return {Object} `{ state, detail, running, host, imapPort, imapsPort, smtpPort, restPort, restUrl, oauthPort,
     *   oauthIssuer }`: `state` is starting, running, stopped or failed, `detail` the line the shells show under it
     */
    status() {
        const status = Object.assign({ state: this.state, detail: this.detail(), running: this.running, host: this.config.host }, this.ports);
        if (this.ports.restPort) {
            status.restUrl = 'http://' + ((this.config.rest && this.config.rest.host) || '127.0.0.1') + ':' + this.ports.restPort + '/v1/';
        }
        if (this.ports.oauthPort) {
            status.oauthIssuer = this.imap.oauth.issuer;
        }
        return status;
    }

    /**
     * The line under the server's state: where IMAP listens, why the start failed, or that it does not listen
     *
     * @return {String}
     */
    detail() {
        if (this.state === 'running') {
            const host = this.config.host || '127.0.0.1';
            return 'IMAP ' + (host.includes(':') ? `[${host}]` : host) + ':' + this.ports.imapPort;
        }
        return this.state === 'failed' ? this.error : 'Not listening';
    }

    /**
     * The OAuth provider while it runs: issuer, clients, queued decisions and the issued tokens
     *
     * @return {Object} `{ running, issuer, discovery, consent, clients, decisions, tokens }`
     */
    oauthState() {
        if (!this.running || !this.ports.oauthPort) {
            return { running: false, clients: [], decisions: [], tokens: [] };
        }
        const info = this.imap.control.getOAuthInfo();
        return Object.assign({ running: true, tokens: this.imap.control.listOAuthTokens() }, info);
    }

    /**
     * The control API of the running OAuth provider
     *
     * @return {Object} control API
     */
    get oauthControl() {
        if (!this.running || !this.ports.oauthPort) {
            throw new Error('The OAuth provider is not running, turn it on and start the server');
        }
        return this.imap.control;
    }

    emitStatus(error) {
        this.emit('status', Object.assign(this.status(), error ? { error } : {}));
    }

    /**
     * The control API of the current ImapKit server, a stopped server can still be browsed
     *
     * @return {Object} control API
     */
    get control() {
        if (!this.imap) {
            this.build();
        }
        return this.imap.control.account(this.currentAccount());
    }

    /**
     * The account the mailbox methods work on: the one of the request, or the default account
     *
     * @return {String} user name
     */
    currentAccount() {
        const users = this.config.users || [];
        return users.some(user => user.username === this.account) ? this.account : this.config.defaultAccount;
    }

    /**
     * The test accounts with their sessions and counters, kept for compatibility (the shells use accountRows()). It
     * opens no mailboxes: an account not opened yet is described from the mailboxes it will start with
     *
     * @return {Array} `[{ user, address, sessions, messages, draftsPath, trashPath }]` in the order of the settings
     */
    accounts() {
        const counts = this.accountCounts();
        let defaults = null;
        return (this.config.users || []).map(({ username }) => {
            const { messages, sessions } = countsOf(counts, username);
            const summary = { user: username, address: accountAddress(username), sessions };
            if (messages !== null) {
                // an opened account: its mailboxes as they are now, listing them opens nothing
                const mailboxes = this.imap.control.account(username).listMailboxes();
                // the folders New Message and Delete use, so the shells do not look for them
                return Object.assign(summary, { messages, draftsPath: specialPath(mailboxes, '\\Drafts'), trashPath: specialPath(mailboxes, '\\Trash') });
            }
            // not opened yet: the mailboxes it will start with, read from the saved or the default storage
            return Object.assign(summary, storageSummary(this.storage.accounts[username] || (defaults = defaults || defaultStorage())));
        });
    }

    /**
     * The rows of the Accounts table, without building a store: `messages` is null for an account whose mailboxes
     * were not opened yet
     *
     * @return {Array} `[{ user, password, messages, sessions, default }]` in the order of the settings
     */
    accountRows() {
        const defaultAccount = this.config.defaultAccount;
        const counts = this.accountCounts();
        return (this.config.users || []).map(user => {
            const { messages, sessions } = countsOf(counts, user.username);
            return { user: user.username, password: user.password, messages, sessions, default: user.username === defaultAccount };
        });
    }

    /**
     * The counters of accounts that change while the server runs, from ImapKit's listAccounts(), which builds no store
     *
     * @return {Map} user name to `{ messages, sessions }`, `messages` null when the store is not built; accounts of a
     *   server not built yet are not in it
     */
    accountCounts() {
        const counts = new Map();
        for (const account of this.imap ? this.imap.control.listAccounts() : []) {
            const value = { messages: account.messages, sessions: account.sessions };
            for (const name of [account.user, ...account.members]) {
                counts.set(name, value);
            }
        }
        return counts;
    }

    /**
     * The counters of some accounts
     *
     * @param {Iterable} names User names
     * @return {Array} `[{ user, messages, sessions }]`
     */
    accountCounters(names) {
        const counts = this.accountCounts();
        return [...names].map(user => Object.assign({ user }, countsOf(counts, user)));
    }

    /**
     * Adds accounts, to the running server too
     *
     * @param {Array} users `[{ username, password }]`, checked, none of them an account already
     */
    addAccounts(users) {
        if (this.imap) {
            for (const user of users) {
                this.imap.control.addUser(user.username, { password: user.password });
            }
        }
        this.setUsers(this.config.users.concat(users));
    }

    /**
     * Changes the passwords of accounts, the running server takes them for the next login
     *
     * @param {Map} passwords User name to checked password
     */
    setPasswords(passwords) {
        if (!passwords.size) {
            return;
        }
        if (this.imap) {
            for (const [name, password] of passwords) {
                this.imap.control.updateUser(name, { password });
            }
        }
        this.setUsers(
            this.config.users.map(user => (passwords.has(user.username) ? Object.assign({}, user, { password: passwords.get(user.username) }) : user))
        );
    }

    /**
     * Renames an account with its mailboxes, its sessions get BYE (they logged in with the old name)
     *
     * @param {String} name User name
     * @param {String} newName Checked new user name, no account yet
     * @return {Number} the sessions disconnected
     */
    renameAccount(name, newName) {
        const disconnected = this.imap ? this.imap.control.renameUser(name, newName).sessions : 0;
        // the saved mailboxes of an account that was not opened go with it
        this.storage.accounts = Object.assign({}, this.storage.accounts);
        if (Object.hasOwn(this.storage.accounts, name)) {
            this.storage.accounts[newName] = this.storage.accounts[name];
            delete this.storage.accounts[name];
        }
        const defaultAccount = this.config.defaultAccount === name ? newName : this.config.defaultAccount;
        this.setUsers(
            this.config.users.map(user => (user.username === name ? Object.assign({}, user, { username: newName }) : user)),
            defaultAccount
        );
        return disconnected;
    }

    /**
     * Removes accounts with their mailboxes, their IMAP sessions get BYE. The default account moves to the next one
     * that stays
     *
     * @param {Array} names User names of accounts, at least one account stays
     * @return {Number} the sessions disconnected
     */
    removeAccounts(names) {
        const removed = new Set(names);
        const disconnected = this.imap ? this.imap.control.deleteUsers([...removed]).sessions : 0;
        this.storage.accounts = Object.assign({}, this.storage.accounts);
        for (const name of removed) {
            delete this.storage.accounts[name];
        }
        const defaultAccount = nextDefault(this.config.users, this.config.defaultAccount, removed);
        this.setUsers(
            this.config.users.filter(user => !removed.has(user.username)),
            defaultAccount
        );
        return disconnected;
    }

    /**
     * The IMAP sessions logged in to some accounts
     *
     * @param {Array} names User names
     * @return {Number}
     */
    sessionsOf(names) {
        return this.accountCounters(new Set(names)).reduce((sum, account) => sum + account.sessions, 0);
    }

    /**
     * Sets the accounts of the settings, and the default account
     *
     * @param {Array} users `[{ username, password }]`
     * @param {String} [defaultAccount] The default account, the current one when not given
     */
    setUsers(users, defaultAccount = this.config.defaultAccount) {
        this.config = withDefaultAccount(Object.assign({}, this.config, { users, defaultAccount }));
    }

    /**
     * @return {Object} the mailboxes of every account, `{ accounts: { user: storage } }`
     */
    snapshot() {
        if (!this.imap) {
            return this.storage;
        }
        // a store that was never used still has the saved mailboxes (or none, the defaults), so saving builds no store
        const counts = this.accountCounts();
        const accounts = {};
        for (const { username } of this.config.users || []) {
            const built = countsOf(counts, username).messages !== null;
            const storage = built ? this.imap.control.account(username).snapshot() : this.storage.accounts[username];
            if (storage) {
                accounts[username] = storage;
            }
        }
        return { accounts };
    }

    /**
     * Replaces the mailboxes. The next start, or browsing, builds a server from them
     *
     * @param {Object} storage `{ accounts }`, or the storage of one account when `account` is given
     * @param {String} [account] Replaces only the mailboxes of this account
     */
    setStorage(storage, account) {
        const next = account ? { accounts: Object.assign({}, this.snapshot().accounts, { [account]: storage }) } : accountStorage(storage, this.config.users);
        this.imap = null;
        this.storage = next;
    }

    /**
     * The test account incoming mail goes to: the first one a recipient names, by its user name or the part of the
     * address before @, else the default account
     *
     * @param {Array} recipients Recipient addresses
     * @return {String} user name
     */
    recipientAccount(recipients) {
        const users = (this.config.users || []).map(user => user.username);
        for (const address of recipients) {
            const lower = String(address).toLowerCase();
            const found = users.find(user => user.toLowerCase() === lower || user.toLowerCase() === lower.split('@')[0]);
            if (found) {
                return found;
            }
        }
        return this.config.defaultAccount;
    }

    /**
     * Connected IMAP and SMTP sessions
     *
     * @return {Array} sessions
     */
    sessions() {
        return [...this.sessionInfo.values()];
    }

    /**
     * @param {String} id Session id
     * @return {Object} what is known about the session
     */
    session(id) {
        const info = this.sessionInfo.get(id);
        if (!info) {
            throw new Error('No session ' + id);
        }
        return info;
    }

    /**
     * Closes a session, IMAP with BYE and SMTP with 421
     *
     * @param {String} id Session id
     */
    disconnect(id) {
        const info = this.session(id);
        if (info.kind === 'imap' && this.imap) {
            this.imap.control.disconnect(info.number, { text: 'Disconnected by the administrator' });
        } else if (info.kind === 'smtp' && this.smtp) {
            for (const connection of this.smtp.connections) {
                if (connection.id === info.cid) {
                    connection.send(421, 'Disconnected by the administrator');
                    connection.close();
                }
            }
        }
    }

    /**
     * Writes data to an IMAP session as it is, like an unsolicited response
     *
     * @param {String} id Session id
     * @param {String} data Output, CRLF is added when missing
     */
    inject(id, data) {
        const info = this.session(id);
        if (info.kind !== 'imap' || !this.imap) {
            throw new Error('Only IMAP sessions take injected data');
        }
        this.imap.control.inject(info.number, /\r\n$/.test(data) ? data : data + '\r\n');
    }

    onImapSession(event) {
        const number = event.session.session;
        const id = 'imap-' + number;
        const known = this.sessionInfo.get(id);
        const info = {
            id,
            title: sessionTitle(id),
            number,
            kind: 'imap',
            user: event.session.user,
            // the test account whose mailboxes the session works on
            store: event.session.store || null,
            state: event.session.state,
            mailbox: event.session.mailbox,
            secure: event.session.secure,
            remoteAddress: event.session.remoteAddress || (known ? known.remoteAddress : null),
            started: known ? known.started : new Date().toISOString()
        };
        if (event.type === 'close') {
            this.sessionInfo.delete(id);
        } else {
            this.sessionInfo.set(id, info);
        }
        this.emit('session', Object.assign({ type: event.type }, info));
    }

    emitTrace(id, direction, data) {
        this.emit('trace', { id, title: sessionTitle(id), direction, text: traceText(data), time: new Date().toISOString() });
    }

    /**
     * Updates an SMTP session and tells the GUI
     *
     * @param {String} cid smtp-server connection id
     * @param {String} type Event type
     * @param {Object} [changes] Fields that changed
     */
    updateSmtpSession(cid, type, changes) {
        const info = this.sessionInfo.get(this.smtpSessions.get(cid));
        if (info) {
            Object.assign(info, changes);
            this.emit('session', Object.assign({ type }, info));
        }
    }

    /**
     * An SMTP server that accepts any sender, recipient and login. Mail of a session that logged in goes to the Outbox,
     * other mail is delivered to INBOX. Its protocol log comes from the logger of smtp-server, which redacts AUTH
     * credentials
     *
     * @return {SMTPServer} server
     */
    createSmtpServer() {
        const credentials = this.imap.getCredentials();
        const noop = () => false;
        const logger = {
            // smtp-server logs every command as (meta, 'C:', line) and every response as (meta, 'S:', line)
            debug: (meta, ...args) => {
                const id = meta && this.smtpSessions.get(meta.cid);
                if (id && (meta.tnx === 'command' || meta.tnx === 'send')) {
                    this.emitTrace(id, meta.tnx === 'send' ? 'out' : 'in', args.slice(1).join(' ') + '\r\n');
                }
            },
            info: noop,
            warn: noop,
            error: noop,
            trace: noop,
            fatal: noop
        };

        const settings = this.config.smtp || {};
        // a mistake in the rules fails the start, before the server listens
        const rejected = recipientRules(settings.rejectRecipients);
        const smtp = new SMTPServer({
            banner: 'ImapKit Desktop',
            key: credentials.key,
            cert: credentials.cert,
            // without a required login, mail without one is incoming mail for INBOX
            authOptional: !settings.requireAuth,
            // with the OAuth provider a client can log in with its access tokens
            authMethods: this.imap.oauth ? ['PLAIN', 'LOGIN', 'XOAUTH2'] : ['PLAIN', 'LOGIN'],
            // advertised with SIZE, smtp-server refuses a larger MAIL FROM SIZE= and flags a larger message
            size: settings.maxSize > 0 ? settings.maxSize : 0,
            logger,
            onConnect: (session, done) => {
                const number = ++this.smtpCounter;
                const info = {
                    id: 'smtp-' + number,
                    title: 'SMTP ' + number,
                    number,
                    kind: 'smtp',
                    cid: session.id,
                    user: null,
                    state: 'Connected',
                    mailbox: null,
                    secure: !!session.secure,
                    remoteAddress: session.remoteAddress,
                    started: new Date().toISOString()
                };
                this.sessionInfo.set(info.id, info);
                this.smtpSessions.set(session.id, info.id);
                this.emit('session', Object.assign({ type: 'open' }, info));
                done();
            },
            onAuth: (auth, session, done) => {
                if (auth.method === 'XOAUTH2') {
                    // the token must be one the OAuth provider issued to this user, with its mail scope
                    const result = this.imap.checkAccessToken(auth.accessToken || '', auth.username, 'smtp');
                    if (result.error) {
                        return done(null, { data: { status: '401', schemes: 'bearer', scope: this.imap.oauth.mailScope } });
                    }
                }
                this.updateSmtpSession(session.id, 'login', { user: auth.username });
                done(null, { user: auth.username });
            },
            onMailFrom: (address, session, done) => {
                // STARTTLS has upgraded the session by now, if the client used it
                this.updateSmtpSession(session.id, 'update', { secure: !!session.secure });
                done();
            },
            onRcptTo: (address, session, done) => {
                const rule = rejected.find(entry => entry.pattern.test(address.address));
                done(rule ? Object.assign(new Error(rule.message), { responseCode: rule.code }) : null);
            },
            onData: (stream, session, done) => {
                const chunks = [];
                stream.on('data', chunk => chunks.push(chunk));
                stream.on('error', done);
                stream.on('end', () => {
                    if (stream.sizeExceeded) {
                        return done(Object.assign(new Error('Message exceeds the maximum size of ' + settings.maxSize + ' bytes'), { responseCode: 552 }));
                    }
                    const raw = Buffer.concat(chunks);
                    const id = this.smtpSessions.get(session.id);
                    if (id) {
                        this.emitTrace(id, 'in', '[message of ' + raw.length + ' bytes]\r\n');
                    }
                    try {
                        if (session.user) {
                            // a client that logged in submits mail it sends, like to the submission server of a provider
                            const envelope = {
                                from: session.envelope.mailFrom ? session.envelope.mailFrom.address : '',
                                to: session.envelope.rcptTo.map(recipient => recipient.address)
                            };
                            const { uid } = this.outbox.add(raw, envelope, (typeof session.user === 'string' ? session.user : session.user.user) || null);
                            done(null, 'Message kept in the Outbox as message ' + uid + ', not delivered');
                        } else {
                            // without a login it is incoming mail from another server, for the test account a recipient
                            // names (the user name, or the part before @), else the first account
                            const account = this.recipientAccount(session.envelope.rcptTo.map(recipient => recipient.address));
                            const { uid } = this.imap.control.account(account).addMessage('INBOX', { raw });
                            done(null, 'Message delivered to INBOX of ' + account + ' as UID ' + uid);
                        }
                    } catch (err) {
                        done(err);
                    }
                });
            },
            onClose: session => {
                const id = this.smtpSessions.get(session.id);
                const info = id && this.sessionInfo.get(id);
                this.smtpSessions.delete(session.id);
                if (info) {
                    this.sessionInfo.delete(id);
                    this.emit('session', Object.assign({ type: 'close' }, info));
                }
            }
        });
        smtp.on('error', err => this.emit('log', { level: 'error', message: 'SMTP: ' + err.message }));
        return smtp;
    }
}
