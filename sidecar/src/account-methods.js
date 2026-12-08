// The methods of the Accounts section (docs/protocol.md, Accounts). Every change applies to the running server at once
// through ImapKit's control API (MailServer), is saved to the settings and never waits for a restart. The shells learn
// about changes from two events: `accounts` with a new version when the list changed (they ask accountList again),
// and `accountCounters` with the message and session counts of the accounts whose counts changed, at most every
// 250 ms, so the table never reloads on a stats tick.

import fs from 'node:fs';
import {
    checkUserName,
    checkPassword,
    bulkNames,
    generatePassword,
    readUsersFile,
    formatUsersFile,
    checkFilePath,
    credentialsText,
    sortAccountRows,
    removeQuestion,
    changeSummary,
    failure,
    plural
} from './accounts.js';

// the counters of changed accounts are sent at most this often
const COUNTERS_INTERVAL = 250;

/**
 * The Accounts section of a mail server
 *
 * @param {MailServer} server Mail server
 * @param {Object} options `{ saveConfig, saveStorage, send }`: saves the settings, saves the mailboxes, sends a message to
 *   the shell
 * @return {Object} `{ methods, changed }`: the protocol methods, and changed() for a change made elsewhere (new
 *   mailboxes, a restart)
 */
export function accountsSection(server, { saveConfig, saveStorage, send }) {
    let version = 1;
    // the accounts whose counters may have changed, and the counters last sent
    const dirty = new Set();
    const sent = new Map();
    let timer = null;

    const userNames = () => new Set(server.config.users.map(user => user.username));
    // a new user name: no account has it yet
    const unused = name => {
        if (userNames().has(name)) {
            throw failure('An account named ' + name + ' already exists.', 'ALREADYEXISTS');
        }
        return name;
    };

    // the list changed: the counters start over, the shells ask for the list again
    const changed = () => {
        version++;
        dirty.clear();
        sent.clear();
        send({ event: 'accounts', data: { version } });
    };

    // the settings changed with the list; renamed and removed accounts change the mailboxes too
    const saved = (mailboxes = false) => {
        saveConfig();
        if (mailboxes) {
            saveStorage();
        }
        changed();
    };

    const flushCounters = () => {
        timer = null;
        const accounts = [];
        const known = userNames();
        for (const name of dirty) {
            if (!known.has(name)) {
                continue;
            }
            const counters = server.accountCounters(name);
            const last = sent.get(name);
            if (!last || last.messages !== counters.messages || last.sessions !== counters.sessions) {
                sent.set(name, counters);
                accounts.push(counters);
            }
        }
        dirty.clear();
        if (accounts.length) {
            send({ event: 'accountCounters', data: { version, accounts } });
        }
    };
    const touch = name => {
        if (!name) {
            return;
        }
        dirty.add(name);
        if (!timer) {
            timer = setTimeout(flushCounters, COUNTERS_INTERVAL);
            timer.unref();
        }
    };

    // a login or logout changes the sessions of an account, a delivery its messages (and may build its store)
    server.on('session', event => event.kind === 'imap' && touch(event.store || event.user));
    server.on('store', event => touch(event.account));
    // a start builds a new server, a stop closes every session
    server.on('status', status => (status.state === 'running' || status.state === 'stopped') && changed());

    // the names of a request, each an account
    const existing = users => {
        if (!Array.isArray(users) || !users.length || users.some(name => typeof name !== 'string')) {
            throw failure('users is a list of user names', 'INVALID');
        }
        const known = userNames();
        const missing = users.find(name => !known.has(name));
        if (missing !== undefined) {
            throw failure('There is no account ' + missing, 'NONEXISTENT');
        }
        return [...new Set(users)];
    };
    // the accounts of a request, or all of them without one
    const chosen = users => {
        if (users === undefined || users === null || (Array.isArray(users) && !users.length)) {
            return server.config.users;
        }
        const names = new Set(existing(users));
        return server.config.users.filter(user => names.has(user.username));
    };
    const remove = names => {
        if (names.length >= server.config.users.length) {
            throw failure('At least one account is required.', 'CANNOT');
        }
        return server.removeAccounts(names);
    };

    const methods = {
        // the table: every account, or the ones whose user name holds `filter` (case insensitive), sorted on request
        accountList: (params = {}) => {
            const filter = typeof params.filter === 'string' ? params.filter.toLowerCase() : '';
            let rows = server.accountRows();
            const total = rows.length;
            if (filter) {
                rows = rows.filter(row => row.user.toLowerCase().includes(filter));
            }
            if (params.sort !== undefined || params.ascending !== undefined) {
                sortAccountRows(rows, params.sort || 'user', params.ascending !== false);
            }
            return { version, total, defaultAccount: server.config.defaultAccount, accounts: rows };
        },

        // how many sessions the removal of some accounts disconnects, with the question to ask when there are some
        accountSessions: params => {
            const names = existing(params.users);
            const sessions = server.sessionsOf(names);
            return Object.assign({ accounts: names.length, sessions }, removeQuestion(names.length, sessions, names[0]));
        },

        addAccount: params => {
            const username = checkUserName(params.username);
            const password = checkPassword(params.password);
            unused(username);
            server.addAccounts([{ username, password }]);
            saved();
            return { user: username, version };
        },

        // a new password, a new user name (the account keeps its mailboxes, its sessions are disconnected) or both
        updateAccount: params => {
            const name = existing([params.user])[0];
            let disconnected = 0;
            let user = name;
            if (params.password !== undefined) {
                checkPassword(params.password);
            }
            if (params.username !== undefined && params.username !== name) {
                user = unused(checkUserName(params.username));
                disconnected = server.renameAccount(name, user);
            }
            if (params.password !== undefined) {
                server.setPasswords(new Map([[user, params.password]]));
            }
            saved(user !== name);
            return { user, disconnected, version };
        },

        removeAccounts: params => {
            const names = existing(params.users);
            const disconnected = remove(names);
            saved(true);
            return {
                removed: names.length,
                disconnected,
                defaultAccount: server.config.defaultAccount,
                text: changeSummary({ removed: names.length, disconnected }),
                version
            };
        },

        setDefaultAccount: params => {
            const name = existing([params.user])[0];
            server.setUsers(server.config.users, name);
            saved();
            return { defaultAccount: name, version };
        },

        // what Add several makes: the first and last user names and how many of them exist (and are skipped)
        previewAccounts: params => {
            const names = bulkNames(params);
            const known = userNames();
            const existingCount = names.filter(name => known.has(name)).length;
            return {
                first: names[0],
                last: names[names.length - 1],
                count: names.length,
                existing: existingCount,
                text: existingCount ? existingQuestion(existingCount, names.length) : ''
            };
        },

        // Add several: `{ pattern, count, start, pad, password }`, the same password for all, or a generated one for
        // each without `password`. User names that exist are skipped
        addAccounts: params => {
            const names = bulkNames(params);
            const password = params.password === undefined || params.password === null ? null : checkPassword(params.password);
            const known = userNames();
            const users = names.filter(name => !known.has(name)).map(username => ({ username, password: password ?? generatePassword() }));
            const skipped = names.length - users.length;
            if (users.length) {
                server.addAccounts(users);
                saved();
            }
            return { created: users.length, skipped, text: changeSummary({ created: users.length, skipped }), version };
        },

        // a users file in ImapKit's format: `mode` add (new accounts are added, the ones that exist get the
        // password of the file) or replace (the accounts become the ones of the file)
        importUsers: params => {
            if (params.mode !== 'add' && params.mode !== 'replace') {
                throw failure('mode is add or replace', 'INVALID');
            }
            const users = readUsersFile(params.file);
            const current = new Map(server.config.users.map(user => [user.username, user.password]));
            const added = users.filter(user => !current.has(user.username));
            const changedPasswords = users.filter(user => current.has(user.username) && current.get(user.username) !== user.password);
            server.addAccounts(added);
            server.setPasswords(new Map(changedPasswords.map(user => [user.username, user.password])));
            let removed = [];
            let disconnected = 0;
            if (params.mode === 'replace') {
                const listed = new Set(users.map(user => user.username));
                removed = [...current.keys()].filter(name => !listed.has(name));
                if (removed.length) {
                    disconnected = remove(removed);
                }
                // in the order of the file
                const byName = new Map(server.config.users.map(user => [user.username, user]));
                server.setUsers(users.map(user => byName.get(user.username)));
            }
            saved(removed.length > 0);
            const counts = { created: added.length, updated: changedPasswords.length, removed: removed.length, disconnected };
            return Object.assign(counts, { text: changeSummary(counts), version });
        },

        // writes accounts (all of them without `users`) as a users file: JSON for a .json file, else CSV
        exportUsers: params => {
            checkFilePath(params.file);
            const users = chosen(params.users);
            fs.writeFileSync(params.file, formatUsersFile(users, params.file));
            return { exported: users.length };
        },

        // `user:password` lines of accounts (all of them without `users`), for the clipboard
        accountCredentials: params => ({ text: credentialsText(chosen((params || {}).users)) })
    };

    return { methods, changed };
}

// the line of the Add several dialog about the user names that exist
const existingQuestion = (existing, count) =>
    existing === count
        ? (count === 1 ? 'The account already exists' : 'All of them already exist') + ', nothing is added.'
        : existing.toLocaleString('en-US') + ' of them already ' + (existing === 1 ? 'exists and is' : 'exist and are') + ' skipped.';

const many = (n, word) => plural(n, '1 ' + word, word + 's');

// the protocol log lines of the account changes (index.js ACTIONS), never with a password
export const ACCOUNT_ACTIONS = {
    addAccount: params => 'Added the account ' + params.username,
    updateAccount: (params, result) => {
        if (result.user !== params.user) {
            return 'Renamed the account ' + params.user + ' to ' + result.user;
        }
        return params.password === undefined ? null : 'Changed the password of ' + params.user;
    },
    removeAccounts: (params, result) => 'Removed ' + (result.removed === 1 ? 'the account ' + params.users[0] : many(result.removed, 'account')),
    setDefaultAccount: params => 'Made ' + params.user + ' the default account',
    addAccounts: (params, result) => (result.created ? 'Added ' + many(result.created, 'account') : null),
    importUsers: (params, result) => 'Imported a users file (' + result.text.replace(/\.$/, '').toLowerCase() + ')',
    exportUsers: (params, result) => 'Exported ' + many(result.exported, 'account') + ' to a users file'
};
