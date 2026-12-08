// The helpers of the Accounts section (src/accounts.js): user name and password checks, the default account, the names
// of Add several, ImapKit's users file and the order of the table
import { describe, it, before, after } from 'node:test';
import { storageSummary } from '../src/mail-server.js';
import { defaultStorage } from '../src/defaults.js';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
    checkUserName,
    checkPassword,
    defaultAccountOf,
    nextDefault,
    generatePassword,
    bulkNames,
    readUsersFile,
    formatUsersFile,
    credentialsText,
    sortAccountRows,
    removeQuestion,
    changeSummary,
    MAX_BULK
} from '../src/accounts.js';

const users = names => names.map(username => ({ username, password: username + '-pass' }));

describe('account checks', () => {
    it('refuses empty user names, spaces, control characters and very long names', () => {
        assert.equal(checkUserName('alice@example.com'), 'alice@example.com');
        assert.throws(() => checkUserName(''), /Enter a user name/);
        assert.throws(() => checkUserName(42), /Enter a user name/);
        assert.throws(() => checkUserName('a b'), /no spaces/);
        assert.throws(() => checkUserName('a\tb'), /no spaces/);
        assert.throws(() => checkUserName('a\u0000b'), /no spaces/);
        assert.throws(() => checkUserName('a'.repeat(257)), /at most 256/);
    });

    it('refuses empty passwords and line breaks, takes spaces', () => {
        assert.equal(checkPassword('se cret'), 'se cret');
        assert.throws(() => checkPassword(''), /needs a password/);
        assert.throws(() => checkPassword(undefined), /needs a password/);
        assert.throws(() => checkPassword('a\nb'), /line breaks/);
        assert.throws(() => checkPassword('x'.repeat(257)), /at most 256/);
    });
});

describe('the default account', () => {
    it('is the setting when it names an account, else the first account', () => {
        assert.equal(defaultAccountOf({ users: users(['a', 'b']), defaultAccount: 'b' }), 'b');
        // the settings of 1.0.1 and older have no defaultAccount, the first account was the default
        assert.equal(defaultAccountOf({ users: users(['a', 'b']) }), 'a');
        assert.equal(defaultAccountOf({ users: users(['a', 'b']), defaultAccount: 'gone' }), 'a');
        assert.equal(defaultAccountOf({ users: [] }), null);
    });

    it('moves to the next account that stays when it is removed, else the one before', () => {
        const list = users(['a', 'b', 'c', 'd']);
        assert.equal(nextDefault(list, 'b', new Set(['c'])), 'b');
        assert.equal(nextDefault(list, 'b', new Set(['b'])), 'c');
        assert.equal(nextDefault(list, 'b', new Set(['b', 'c'])), 'd');
        assert.equal(nextDefault(list, 'd', new Set(['d'])), 'c');
        assert.equal(nextDefault(list, 'c', new Set(['c', 'd'])), 'b');
    });
});

describe('Add several', () => {
    it('fills in the number from the first number on, padded to the width of the last one', () => {
        assert.deepEqual(bulkNames({ pattern: 'user{n}@example.com', count: 3 }), ['user1@example.com', 'user2@example.com', 'user3@example.com']);
        const padded = bulkNames({ pattern: 'u{n}', count: 12, start: 0, pad: true });
        assert.deepEqual([padded[0], padded[11]], ['u00', 'u11']);
        assert.deepEqual(bulkNames({ pattern: 'u{n}', count: 2, start: 99, pad: true }), ['u099', 'u100']);
        assert.deepEqual(bulkNames({ pattern: '{n}-{n}', count: 1, start: 7 }), ['7-7']);
        assert.equal(bulkNames({ pattern: 'u{n}', count: MAX_BULK }).length, 10000);
    });

    it('refuses a pattern without {n}, a count out of range and names with spaces', () => {
        assert.throws(() => bulkNames({ pattern: 'user', count: 2 }), /needs \{n\}/);
        assert.throws(() => bulkNames({ pattern: 'u{n}', count: 0 }), /from 1 to 10,000/);
        assert.throws(() => bulkNames({ pattern: 'u{n}', count: MAX_BULK + 1 }), /from 1 to 10,000/);
        assert.throws(() => bulkNames({ pattern: 'u{n}', count: 1.5 }), /from 1 to 10,000/);
        assert.throws(() => bulkNames({ pattern: 'u{n}', count: 1, start: -1 }), /first number/);
        assert.throws(() => bulkNames({ pattern: 'u {n}', count: 1 }), /no spaces/);
    });

    it('generates different passwords of letters and digits', () => {
        const passwords = new Set(Array.from({ length: 200 }, generatePassword));
        assert.equal(passwords.size, 200);
        for (const password of passwords) assert.match(password, /^[A-Za-z0-9]{12}$/);
    });
});

describe('users files', () => {
    let dir;
    before(() => {
        dir = fs.mkdtempSync(path.join(os.tmpdir(), 'imapkit-desktop-users-'));
    });
    after(() => fs.rmSync(dir, { recursive: true, force: true }));

    const write = (name, text) => {
        const file = path.join(dir, name);
        fs.writeFileSync(file, text);
        return file;
    };

    it('reads CSV like imapkit --users-file: a header, comments, quotes, a token column', () => {
        const file = write('users.csv', 'user,password\n# test accounts\n\nalice,secret\n"b,ob","pa""ss",token1\r\n');
        assert.deepEqual(readUsersFile(file), [
            { username: 'alice', password: 'secret' },
            { username: 'b,ob', password: 'pa"ss' }
        ]);
    });

    it('reads JSON objects and lists', () => {
        const object = write('object.json', JSON.stringify({ alice: { password: 'a1', quota: 5 }, bob: { password: 'b2' } }));
        assert.deepEqual(readUsersFile(object), [
            { username: 'alice', password: 'a1' },
            { username: 'bob', password: 'b2' }
        ]);
        const list = write('list.json', JSON.stringify([{ user: 'carol', password: 'c3', accessToken: 't' }]));
        assert.deepEqual(readUsersFile(list), [{ username: 'carol', password: 'c3' }]);
    });

    it('names the line of a broken CSV line, and the user without a password', () => {
        assert.throws(() => readUsersFile(write('fields.csv', 'alice,a1\nbob,b2,t,extra\n')), /Line 2: expected user,password/);
        assert.throws(() => readUsersFile(write('quote.csv', 'alice,a1\n\n"bob,b2\n')), /Line 3: Unterminated quote/);
        assert.throws(() => readUsersFile(write('twice.csv', 'alice,a1\nalice,a2\n')), /Line 2: user "alice" is listed twice/);
        assert.throws(() => readUsersFile(write('nopass.csv', 'alice,a1\nbob\n')), /user "bob": The account needs a password/);
        assert.throws(() => readUsersFile(write('space.csv', 'al ice,a1\n')), /user "al ice": A user name has no spaces/);
        assert.throws(() => readUsersFile(write('broken.json', '{"alice":')), /broken\.json/);
        assert.throws(() => readUsersFile(write('empty.csv', 'user,password\n')), /lists no accounts/);
    });

    it('takes absolute paths of files only', () => {
        assert.throws(() => readUsersFile('users.csv'), /absolute path/);
        assert.throws(() => readUsersFile(dir), /is not a file/);
        assert.throws(() => readUsersFile(path.join(dir, 'missing.csv')), /ENOENT/);
    });

    it('writes what it reads back, CSV and JSON', () => {
        const list = [
            { username: 'alice', password: 'a,1' },
            { username: '#hash', password: 'q"uote' },
            { username: 'user', password: 'plain' }
        ];
        for (const name of ['round.csv', 'round.json']) {
            const file = path.join(dir, name);
            fs.writeFileSync(file, formatUsersFile(list, file));
            assert.deepEqual(readUsersFile(file), list, name);
        }
        assert.equal(formatUsersFile(list.slice(0, 1), 'x.csv'), 'user,password\nalice,"a,1"\n');
    });

    it('gives credentials as user:password lines', () => {
        assert.equal(credentialsText(users(['a', 'b'])), 'a:a-pass\nb:b-pass');
    });
});

describe('the table', () => {
    const rows = () => [
        { user: 'user10', password: 'x', messages: null, sessions: 0 },
        { user: 'user2', password: 'y', messages: 3, sessions: 2 },
        { user: 'User1', password: 'z', messages: 0, sessions: 2 }
    ];

    it('sorts names in natural order and numbers as numbers, ties by user name', () => {
        assert.deepEqual(
            sortAccountRows(rows(), 'user', true).map(row => row.user),
            ['User1', 'user2', 'user10']
        );
        assert.deepEqual(
            sortAccountRows(rows(), 'user', false).map(row => row.user),
            ['user10', 'user2', 'User1']
        );
        assert.deepEqual(
            sortAccountRows(rows(), 'sessions', false).map(row => row.user),
            ['User1', 'user2', 'user10']
        );
        // not opened yet comes before an empty account
        assert.deepEqual(
            sortAccountRows(rows(), 'messages', true).map(row => row.user),
            ['user10', 'User1', 'user2']
        );
        assert.throws(() => sortAccountRows(rows(), 'size', true), /sort is one of user, password, messages, sessions/);
    });

    it('asks before removing accounts with sessions, and says what a change did', () => {
        assert.deepEqual(removeQuestion(3, 2), { title: 'Remove 3 accounts?', text: '2 connected sessions are disconnected.' });
        assert.deepEqual(removeQuestion(1, 1, 'alice'), { title: 'Remove alice?', text: '1 connected session is disconnected.' });
        assert.equal(changeSummary({ created: 1200, skipped: 2 }), 'Added 1,200 accounts, skipped 2 that already exist.');
        assert.equal(changeSummary({ skipped: 1 }), 'Skipped 1 that already exists.');
        assert.equal(changeSummary({ created: 0 }), 'Added 0 accounts.');
        assert.equal(
            changeSummary({ created: 1, updated: 2, removed: 1, disconnected: 3 }),
            'Added 1 account, changed the password of 2 accounts, removed 1 account, disconnected 3 sessions.'
        );
    });
});

describe('the mailboxes of an account not opened yet', () => {
    it('are read from its storage the way ImapKit indexes them', () => {
        assert.deepEqual(storageSummary(defaultStorage()), { messages: 1, draftsPath: 'Drafts', trashPath: 'Trash' });
        const storage = {
            INBOX: { messages: [{ raw: 'a' }, { raw: 'b' }] },
            'INBOX.': {
                folders: {
                    Work: { messages: [{ raw: 'c' }], folders: { Bin: { 'special-use': ['\\Trash'] } } },
                    Concepts: { 'special-use': '\\Drafts' }
                }
            }
        };
        assert.deepEqual(storageSummary(storage), { messages: 3, draftsPath: 'INBOX.Concepts', trashPath: 'INBOX.Work.Bin' });
        assert.deepEqual(storageSummary({}), { messages: 0, draftsPath: null, trashPath: null });
    });
});
