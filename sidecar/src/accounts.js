// The test accounts of the Accounts section (docs/protocol.md, Accounts): the checks of user names and passwords, the
// default account, the names of Add several, the users file of ImapKit (`imapkit --users-file`) and the table rows.
// The changes themselves apply to the running server through ImapKit's control API, see MailServer.

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { loadUsersFile } from 'imapkit/lib/users-file';

// the most accounts one Add several call makes
export const MAX_BULK = 10000;
// the most accounts a users file may list, and its largest size
const MAX_IMPORT = 100000;
const MAX_USERS_FILE = 16 * 1024 * 1024;
// the longest user name and password
const MAX_LENGTH = 256;

// an error with the code the shells get
export const failure = (message, code) => Object.assign(new Error(message), { code });
const invalid = message => failure(message, 'INVALID');

/**
 * Checks a user name: not empty, no spaces or control characters, at most MAX_LENGTH characters
 *
 * @param {*} name User name
 * @return {String} the name
 * @throws {Error} INVALID, in the words of the shells (shell/ui.toml)
 */
export function checkUserName(name) {
    if (typeof name !== 'string' || !name) {
        throw invalid('Enter a user name, like alice@example.com.');
    }
    if (/[\s\p{Cc}]/u.test(name)) {
        throw invalid('A user name has no spaces, like alice@example.com.');
    }
    if (name.length > MAX_LENGTH) {
        throw invalid('A user name has at most ' + MAX_LENGTH + ' characters.');
    }
    return name;
}

/**
 * Checks a password: not empty, no control characters (a line break would break the users file), at most MAX_LENGTH
 *
 * @param {*} password Password
 * @return {String} the password
 */
export function checkPassword(password) {
    if (typeof password !== 'string' || !password) {
        throw invalid('The account needs a password.');
    }
    if (/\p{Cc}/u.test(password)) {
        throw invalid('A password has no line breaks or control characters.');
    }
    if (password.length > MAX_LENGTH) {
        throw invalid('A password has at most ' + MAX_LENGTH + ' characters.');
    }
    return password;
}

/**
 * The default account, the one that receives incoming mail naming no account: `defaultAccount` of the settings when
 * it is one of the accounts, else the first one (the settings of ImapKit Desktop 1.0.1 and older had no field, the
 * first account was the default)
 *
 * @param {Object} config Settings
 * @return {String|null} user name, null without accounts
 */
export function defaultAccountOf(config) {
    const users = config.users || [];
    if (users.some(user => user.username === config.defaultAccount)) {
        return config.defaultAccount;
    }
    return users[0] ? users[0].username : null;
}

/**
 * The settings with `defaultAccount` filled in
 *
 * @param {Object} config Settings
 * @return {Object} settings
 */
export function withDefaultAccount(config) {
    return Object.assign({}, config, { defaultAccount: defaultAccountOf(config) });
}

/**
 * The default account after some accounts are removed: the same one when it stays, else the next one after it in the
 * list that stays, else the last one that stays
 *
 * @param {Array} users The accounts before
 * @param {String} current The default account before
 * @param {Set} removed The user names removed
 * @return {String|null} user name
 */
export function nextDefault(users, current, removed) {
    if (!removed.has(current)) {
        return current;
    }
    const index = users.findIndex(user => user.username === current);
    const after = users.slice(index + 1).find(user => !removed.has(user.username));
    const before = users
        .slice(0, index)
        .reverse()
        .find(user => !removed.has(user.username));
    return (after || before || { username: null }).username;
}

/**
 * A password for a generated account: 12 letters and digits
 *
 * @return {String}
 */
export function generatePassword() {
    const alphabet = 'abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789';
    // 256 is not a multiple of the alphabet's length, bytes past the last multiple are drawn again
    const limit = 256 - (256 % alphabet.length);
    let password = '';
    while (password.length < 12) {
        for (const byte of crypto.randomBytes(16)) {
            if (byte < limit && password.length < 12) {
                password += alphabet[byte % alphabet.length];
            }
        }
    }
    return password;
}

/**
 * The user names of Add several: `{n}` in the pattern is the number, from `start` on, zero padded to the width of the
 * last number with `pad`
 *
 * @param {Object} params `{ pattern, count, start, pad }`
 * @return {Array} user names
 * @throws {Error} INVALID for a pattern without {n}, a count out of 1 to MAX_BULK, a name that is no valid user name
 */
export function bulkNames(params) {
    const { pattern, count, start = 1, pad = false } = params || {};
    if (typeof pattern !== 'string' || !pattern.includes('{n}')) {
        throw invalid('The user name pattern needs {n}, the number of the account, like user{n}@example.com.');
    }
    if (!Number.isInteger(count) || count < 1 || count > MAX_BULK) {
        throw invalid('Add from 1 to ' + MAX_BULK.toLocaleString('en-US') + ' accounts at a time.');
    }
    if (!Number.isInteger(start) || start < 0 || start > 1e9) {
        throw invalid('The first number is a whole number from 0 to 1,000,000,000.');
    }
    const width = pad ? String(start + count - 1).length : 0;
    const parts = pattern.split('{n}');
    const names = [];
    for (let n = start; n < start + count; n++) {
        names.push(checkUserName(parts.join(String(n).padStart(width, '0'))));
    }
    return names;
}

/**
 * Reads the accounts of a users file in ImapKit's format (`imapkit --users-file`): `.json` is an object of users by
 * name (`{ "alice": { "password": "..." } }`) or a list of `{ user, password }`, anything else is CSV with one
 * `user,password` per line (an optional header line, # comments). Only the user name and the password are kept,
 * every account needs a password
 *
 * @param {String} file Absolute path
 * @return {Array} `[{ username, password }]` in the order of the file
 * @throws {Error} for a file that can not be read, is too large or broken (the message names the line), or lists an
 *   account without a valid password
 */
export function readUsersFile(file) {
    checkFilePath(file);
    const stat = fs.statSync(file);
    if (!stat.isFile()) {
        throw invalid(file + ' is not a file');
    }
    if (stat.size > MAX_USERS_FILE) {
        throw invalid('Users file ' + file + ' is larger than ' + MAX_USERS_FILE / 1024 / 1024 + ' MB');
    }
    const users = Object.entries(loadUsersFile(file));
    if (!users.length) {
        throw invalid('Users file ' + file + ' lists no accounts');
    }
    if (users.length > MAX_IMPORT) {
        throw invalid('Users file ' + file + ' lists more than ' + MAX_IMPORT.toLocaleString('en-US') + ' accounts');
    }
    return users.map(([username, data]) => {
        try {
            const password = data && typeof data === 'object' ? data.password : undefined;
            return { username: checkUserName(username), password: checkPassword(password) };
        } catch (err) {
            throw invalid('Users file ' + file + ': user ' + JSON.stringify(username) + ': ' + err.message);
        }
    });
}

// a CSV field as ImapKit's parser reads it back: quoted when it holds a comma or a quote, or starts with # or a quote
const csvField = value => (/[",]|^#/.test(value) ? '"' + value.replace(/"/g, '""') + '"' : value);

/**
 * The accounts as a users file: JSON (an object of users by name) for a `.json` file, else CSV with a header line
 *
 * @param {Array} users `[{ username, password }]`
 * @param {String} file The name of the file, its extension chooses the format
 * @return {String} the file's text
 */
export function formatUsersFile(users, file) {
    if (path.extname(file).toLowerCase() === '.json') {
        const object = {};
        for (const user of users) {
            object[user.username] = { password: user.password };
        }
        return JSON.stringify(object, null, 2) + '\n';
    }
    return ['user,password'].concat(users.map(user => csvField(user.username) + ',' + csvField(user.password))).join('\n') + '\n';
}

/**
 * Refuses a path that is no absolute path of a file name, the shells pass what their file dialogs give
 *
 * @param {*} file Path
 */
export function checkFilePath(file) {
    if (typeof file !== 'string' || !file || !path.isAbsolute(file) || file.includes('\0')) {
        throw invalid('file is the absolute path of a file');
    }
}

/**
 * The credentials of accounts for the clipboard: `user:password`, one account a line
 *
 * @param {Array} users `[{ username, password }]`
 * @return {String}
 */
export function credentialsText(users) {
    return users.map(user => user.username + ':' + user.password).join('\n');
}

const collator = new Intl.Collator('en', { numeric: true, sensitivity: 'base' });

// the columns of the table, by which accountList sorts; null (not opened) comes before 0
const SORT_VALUES = {
    user: row => row.user,
    password: row => row.password,
    messages: row => (row.messages === null ? -1 : row.messages),
    sessions: row => row.sessions
};
const ACCOUNT_SORT_KEYS = Object.keys(SORT_VALUES);

/**
 * Sorts the rows of the table by a column: names in natural order (user2 before user10), numbers as numbers, ties by
 * the user name
 *
 * @param {Array} rows Rows of accountList
 * @param {String} sort A key of ACCOUNT_SORT_KEYS
 * @param {Boolean} ascending Direction
 * @return {Array} the rows, sorted in place
 */
export function sortAccountRows(rows, sort, ascending) {
    if (!Object.hasOwn(SORT_VALUES, sort)) {
        throw invalid('sort is one of ' + ACCOUNT_SORT_KEYS.join(', '));
    }
    const value = SORT_VALUES[sort];
    const compare = (a, b) => (typeof a === 'string' ? collator.compare(a, b) : a - b);
    const direction = ascending ? 1 : -1;
    return rows.sort((a, b) => direction * compare(value(a), value(b)) || collator.compare(a.user, b.user));
}

// `one` for 1, else the number with thousands separators before `many`: "1 session is", "1,200 sessions are"
export const countOf = (n, one, many) => (n === 1 ? one : n.toLocaleString('en-US') + ' ' + many);

// "1 account" or "1,200 accounts"
export const count = (n, word) => countOf(n, '1 ' + word, word + 's');

/**
 * The question before removing accounts with connected sessions
 *
 * @param {Number} accounts How many accounts are removed
 * @param {Number} sessions How many of their sessions are connected
 * @param {String} [name] The user name when one account is removed
 * @return {Object} `{ title, text }`
 */
export function removeQuestion(accounts, sessions, name) {
    return {
        title: accounts === 1 && name ? 'Remove ' + name + '?' : 'Remove ' + count(accounts, 'account') + '?',
        text: countOf(sessions, '1 connected session is', 'connected sessions are') + ' disconnected.'
    };
}

/**
 * What a change of accounts did, for the shells to show
 *
 * @param {Object} counts `{ created, updated, skipped, removed, disconnected }`, missing ones are 0
 * @return {String} like "Added 98 accounts, skipped 2 that already exist."
 */
export function changeSummary(counts) {
    const parts = [];
    const { created = 0, updated = 0, skipped = 0, removed = 0, disconnected = 0 } = counts;
    if (created || !(updated || skipped || removed)) {
        parts.push('added ' + count(created, 'account'));
    }
    if (updated) {
        parts.push('changed the password of ' + count(updated, 'account'));
    }
    if (skipped) {
        parts.push('skipped ' + countOf(skipped, '1 that already exists', 'that already exist'));
    }
    if (removed) {
        parts.push('removed ' + count(removed, 'account'));
    }
    if (disconnected) {
        parts.push('disconnected ' + count(disconnected, 'session'));
    }
    const text = parts.join(', ');
    return text.charAt(0).toUpperCase() + text.slice(1) + '.';
}
