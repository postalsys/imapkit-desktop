// The extensions of ImapKit as the Extensions section shows them: in groups, each with the capability a client
// sees, its RFC, a line on what it does and its page on imapkit.com, which ones load others and which ones can not run
// together, and the presets. The data is the catalog of the imapkit.com playground (docs/src/components/Playground/
// catalog.ts in the imapkit repo) with COMPRESS added; test/extensions.test.js fails when ImapKit has a plugin the
// catalog does not list.

export const DOCS = 'https://imapkit.com/docs/extensions/';

export const GROUPS = [
    {
        title: 'Synchronization',
        extensions: [
            {
                name: 'IDLE',
                rfc: '2177',
                summary: 'Push notifications while the client waits',
                doc: 'synchronization#idle'
            },
            {
                name: 'ENABLE',
                rfc: '5161',
                summary: 'Turn on extensions per session',
                doc: 'synchronization#enable'
            },
            {
                name: 'CONDSTORE',
                rfc: '7162',
                summary: 'Mod-sequences for changed flags',
                doc: 'synchronization#condstore'
            },
            {
                name: 'QRESYNC',
                rfc: '7162',
                summary: 'Quick resync with VANISHED responses',
                doc: 'synchronization#qresync'
            },
            {
                name: 'OBJECTID',
                rfc: '8474',
                summary: 'Stable EMAILID, THREADID and MAILBOXID',
                doc: 'synchronization#objectid'
            },
            {
                name: 'NOTIFY',
                rfc: '5465',
                summary: 'Events from other mailboxes',
                doc: 'synchronization#notify'
            },
            {
                name: 'UIDONLY',
                rfc: '9586',
                summary: 'No message sequence numbers',
                doc: 'synchronization#uidonly'
            }
        ]
    },
    {
        title: 'Mailboxes',
        extensions: [
            {
                name: 'NAMESPACE',
                rfc: '2342',
                summary: 'Personal, other and shared namespaces',
                doc: 'mailboxes#namespace'
            },
            {
                name: 'LIST-EXTENDED',
                rfc: '5258',
                summary: 'LIST selection and return options',
                doc: 'mailboxes#list-extended'
            },
            {
                name: 'LIST-STATUS',
                rfc: '5819',
                summary: 'STATUS of every listed mailbox',
                doc: 'mailboxes#list-status'
            },
            {
                name: 'SPECIAL-USE',
                rfc: '6154',
                summary: '\\Sent, \\Trash, \\Archive and friends',
                doc: 'mailboxes#special-use'
            },
            {
                name: 'CREATE-SPECIAL-USE',
                rfc: '6154',
                summary: 'CREATE with a special-use attribute',
                doc: 'mailboxes#create-special-use'
            },
            {
                name: 'STATUS-SIZE',
                label: 'STATUS=SIZE',
                rfc: '8438',
                summary: 'Mailbox size in STATUS',
                doc: 'mailboxes#statussize'
            },
            {
                name: 'UNSELECT',
                rfc: '3691',
                summary: 'Close a mailbox without expunging',
                doc: 'mailboxes#unselect'
            }
        ]
    },
    {
        title: 'Messages',
        extensions: [
            {
                name: 'MOVE',
                rfc: '6851',
                summary: 'Move messages between mailboxes',
                doc: 'messages#move'
            },
            {
                name: 'UIDPLUS',
                rfc: '4315',
                summary: 'APPENDUID, COPYUID and UID EXPUNGE',
                doc: 'messages#uidplus'
            },
            {
                name: 'MULTIAPPEND',
                rfc: '3502',
                summary: 'Several messages in one APPEND',
                doc: 'messages#multiappend'
            },
            {
                name: 'CATENATE',
                rfc: '4469',
                summary: 'Build a message from parts of others',
                doc: 'messages#catenate'
            },
            {
                name: 'REPLACE',
                rfc: '8508',
                summary: 'Replace a message in one step',
                doc: 'messages#replace'
            },
            {
                name: 'APPENDLIMIT',
                rfc: '7889',
                summary: 'Largest message APPEND takes',
                doc: 'messages#appendlimit'
            },
            {
                name: 'BINARY',
                rfc: '3516',
                summary: 'Decoded body parts',
                doc: 'messages#binary'
            },
            {
                name: 'PREVIEW',
                rfc: '8970',
                summary: 'Short text previews of messages',
                doc: 'messages#preview'
            },
            {
                name: 'SAVEDATE',
                rfc: '8514',
                summary: 'When a message was saved',
                doc: 'messages#savedate'
            },
            {
                name: 'MESSAGELIMIT',
                rfc: '9738',
                summary: 'Cap messages per command',
                doc: 'messages#messagelimit-and-savelimit'
            },
            {
                name: 'SAVELIMIT',
                rfc: '9738',
                summary: 'Cap saved search results',
                doc: 'messages#messagelimit-and-savelimit'
            },
            {
                name: 'UTF8-ACCEPT',
                label: 'UTF8=ACCEPT',
                rfc: '9755',
                summary: 'UTF-8 in headers and names',
                doc: 'messages#utf8accept'
            },
            {
                name: 'LITERALPLUS',
                label: 'LITERAL+',
                rfc: '7888',
                summary: 'Literals without waiting for +',
                doc: 'messages#literal-and-literal-'
            },
            {
                name: 'LITERALMINUS',
                label: 'LITERAL-',
                rfc: '7888',
                summary: 'Small non-synchronizing literals',
                doc: 'messages#literal-and-literal-'
            }
        ]
    },
    {
        title: 'Search and sort',
        extensions: [
            {
                name: 'ESEARCH',
                rfc: '4731',
                summary: 'MIN, MAX, COUNT and ALL results',
                doc: 'search-and-sort#esearch'
            },
            {
                name: 'SEARCHRES',
                rfc: '5182',
                summary: 'Reuse a result as $',
                doc: 'search-and-sort#searchres'
            },
            {
                name: 'SORT',
                rfc: '5256',
                summary: 'Server side sorting',
                doc: 'search-and-sort#sort'
            },
            {
                name: 'SORT-DISPLAY',
                label: 'SORT=DISPLAY',
                rfc: '5957',
                summary: 'Sort by display names',
                doc: 'search-and-sort#sortdisplay'
            },
            {
                name: 'ESORT',
                rfc: '5267',
                summary: 'ESEARCH style SORT results',
                doc: 'search-and-sort#esort'
            },
            {
                name: 'THREAD-REFERENCES',
                label: 'THREAD=REFERENCES',
                rfc: '5256',
                summary: 'Threads from References headers',
                doc: 'search-and-sort#thread'
            },
            {
                name: 'THREAD-ORDEREDSUBJECT',
                label: 'THREAD=ORDEREDSUBJECT',
                rfc: '5256',
                summary: 'Threads by subject',
                doc: 'search-and-sort#thread'
            },
            {
                name: 'CONTEXT-SEARCH',
                label: 'CONTEXT=SEARCH',
                rfc: '5267',
                summary: 'Live updating search results',
                doc: 'search-and-sort#contextsearch-and-contextsort'
            },
            {
                name: 'CONTEXT-SORT',
                label: 'CONTEXT=SORT',
                rfc: '5267',
                summary: 'Live updating sort results',
                doc: 'search-and-sort#contextsearch-and-contextsort'
            },
            {
                name: 'PARTIAL',
                rfc: '9394',
                summary: 'Paged search results',
                doc: 'search-and-sort#partial'
            },
            {
                name: 'MULTISEARCH',
                rfc: '7377',
                summary: 'Search several mailboxes',
                doc: 'search-and-sort#multisearch'
            }
        ]
    },
    {
        title: 'Authentication and session',
        extensions: [
            {
                name: 'AUTH-PLAIN',
                label: 'AUTH=PLAIN',
                rfc: '4616',
                summary: 'SASL PLAIN login',
                doc: 'authentication-and-transport#authplain'
            },
            {
                name: 'SASL-IR',
                rfc: '4959',
                summary: 'Initial response in AUTHENTICATE',
                doc: 'authentication-and-transport#sasl-ir'
            },
            {
                name: 'XOAUTH2',
                label: 'AUTH=XOAUTH2',
                summary: 'Google style OAuth 2.0 login',
                doc: 'authentication-and-transport#xoauth2'
            },
            {
                name: 'OAUTHBEARER',
                label: 'AUTH=OAUTHBEARER',
                rfc: '7628',
                summary: 'OAuth 2.0 bearer login',
                doc: 'authentication-and-transport#oauthbearer'
            },
            {
                name: 'LOGINDISABLED',
                rfc: '3501',
                summary: 'No LOGIN on plaintext connections',
                doc: 'authentication-and-transport#logindisabled'
            },
            {
                name: 'STARTTLS',
                rfc: '3501',
                summary: 'Upgrade a plaintext connection',
                doc: 'authentication-and-transport#starttls'
            },
            {
                name: 'UNAUTHENTICATE',
                rfc: '8437',
                summary: 'Log out without disconnecting',
                doc: 'authentication-and-transport#unauthenticate'
            },
            {
                name: 'ID',
                rfc: '2971',
                summary: 'Client and server identification',
                doc: 'authentication-and-transport#id'
            },
            {
                name: 'COMPRESS',
                label: 'COMPRESS=DEFLATE',
                rfc: '4978',
                summary: 'Compressed sessions with DEFLATE',
                doc: 'authentication-and-transport#compressdeflate'
            }
        ]
    },
    {
        title: 'Metadata, quota and access',
        extensions: [
            {
                name: 'METADATA',
                rfc: '5464',
                summary: 'Annotations on mailboxes',
                doc: 'metadata-and-quota#metadata'
            },
            {
                name: 'METADATA-SERVER',
                rfc: '5464',
                summary: 'Server annotations only',
                doc: 'metadata-and-quota#metadata-server'
            },
            {
                name: 'QUOTA',
                rfc: '9208',
                summary: 'Storage and message quotas',
                doc: 'metadata-and-quota#quota'
            },
            {
                name: 'ACL',
                rfc: '4314',
                summary: 'Access rights per mailbox',
                doc: 'access-control'
            }
        ]
    },
    {
        title: 'Protocol versions and vendors',
        extensions: [
            {
                name: 'IMAP4REV2',
                label: 'IMAP4rev2',
                rfc: '9051',
                summary: 'The current IMAP version, via ENABLE',
                doc: 'imap4rev2'
            },
            {
                name: 'X-GM-EXT-1',
                summary: 'Gmail labels, message and thread IDs',
                doc: 'gmail'
            }
        ]
    }
];

// plugins that load other plugins
export const IMPLIES = {
    IMAP4REV2: [
        'ENABLE',
        'NAMESPACE',
        'UNSELECT',
        'UIDPLUS',
        'ESEARCH',
        'SEARCHRES',
        'IDLE',
        'SASL-IR',
        'LIST-EXTENDED',
        'LIST-STATUS',
        'MOVE',
        'BINARY',
        'SPECIAL-USE',
        'STATUS-SIZE',
        'AUTH-PLAIN',
        'LITERALMINUS'
    ],
    QRESYNC: ['ENABLE', 'CONDSTORE'],
    UIDONLY: ['ENABLE'],
    'UTF8-ACCEPT': ['ENABLE'],
    METADATA: ['ENABLE'],
    'METADATA-SERVER': ['ENABLE'],
    SEARCHRES: ['ESEARCH'],
    PARTIAL: ['ESEARCH'],
    MULTISEARCH: ['ESEARCH'],
    'CONTEXT-SEARCH': ['ESEARCH'],
    ESORT: ['SORT', 'ESEARCH'],
    'CONTEXT-SORT': ['ESORT', 'SORT', 'ESEARCH', 'CONTEXT-SEARCH'],
    'SORT-DISPLAY': ['SORT'],
    'LIST-STATUS': ['LIST-EXTENDED']
};

// extensions that can not be loaded together
export const CONFLICTS = {
    LITERALPLUS: 'LITERALMINUS',
    LITERALMINUS: 'LITERALPLUS',
    MESSAGELIMIT: 'SAVELIMIT',
    SAVELIMIT: 'MESSAGELIMIT'
};

export const PRESETS = [
    {
        id: 'recommended',
        label: 'Modern server',
        description: 'What most IMAP servers offer today',
        extensions: [
            'IDLE',
            'ENABLE',
            'CONDSTORE',
            'NAMESPACE',
            'LIST-EXTENDED',
            'LIST-STATUS',
            'SPECIAL-USE',
            'UNSELECT',
            'MOVE',
            'UIDPLUS',
            'LITERALPLUS',
            'ESEARCH',
            'SORT',
            'THREAD-REFERENCES',
            'ID'
        ]
    },
    {
        id: 'imap4rev2',
        label: 'IMAP4rev2',
        description: 'RFC 9051 and everything it folds in',
        extensions: ['IMAP4REV2']
    },
    {
        id: 'gmail',
        label: 'Gmail-like',
        description: 'Close to what imap.gmail.com advertises',
        extensions: [
            'IDLE',
            'ENABLE',
            'CONDSTORE',
            'NAMESPACE',
            'LIST-EXTENDED',
            'LIST-STATUS',
            'SPECIAL-USE',
            'UNSELECT',
            'MOVE',
            'UIDPLUS',
            'LITERALPLUS',
            'ESEARCH',
            'SORT',
            'THREAD-REFERENCES',
            'ID',
            'X-GM-EXT-1',
            'XOAUTH2',
            'AUTH-PLAIN'
        ]
    },
    {
        id: 'minimal',
        label: 'Bare IMAP4rev1',
        description: 'RFC 3501 only, no extensions',
        extensions: []
    },
    {
        id: 'everything',
        label: 'Everything',
        description: 'Every extension that can run together',
        extensions: [
            'IDLE',
            'ENABLE',
            'CONDSTORE',
            'QRESYNC',
            'OBJECTID',
            'NOTIFY',
            'UIDONLY',
            'NAMESPACE',
            'LIST-EXTENDED',
            'LIST-STATUS',
            'SPECIAL-USE',
            'CREATE-SPECIAL-USE',
            'STATUS-SIZE',
            'UNSELECT',
            'MOVE',
            'UIDPLUS',
            'MULTIAPPEND',
            'CATENATE',
            'REPLACE',
            'APPENDLIMIT',
            'BINARY',
            'PREVIEW',
            'SAVEDATE',
            'MESSAGELIMIT',
            'UTF8-ACCEPT',
            'LITERALPLUS',
            'ESEARCH',
            'SEARCHRES',
            'SORT',
            'SORT-DISPLAY',
            'ESORT',
            'THREAD-REFERENCES',
            'THREAD-ORDEREDSUBJECT',
            'CONTEXT-SEARCH',
            'CONTEXT-SORT',
            'PARTIAL',
            'MULTISEARCH',
            'AUTH-PLAIN',
            'SASL-IR',
            'XOAUTH2',
            'OAUTHBEARER',
            'STARTTLS',
            'UNAUTHENTICATE',
            'ID',
            'METADATA',
            'METADATA-SERVER',
            'QUOTA',
            'ACL',
            'IMAP4REV2',
            'X-GM-EXT-1',
            'COMPRESS'
        ]
    }
];

/**
 * The extensions a selection loads besides itself, as `{ name: the selected extension that loads it }`
 *
 * @param {String[]} selected Plugin names
 * @return {Object}
 */
export function impliedBy(selected) {
    const chosen = new Set(selected);
    const implied = {};
    for (const name of selected) {
        for (const other of IMPLIES[name] || []) {
            // IMAP4rev2 loads LITERAL- only without LITERAL+
            if (other === 'LITERALMINUS' && chosen.has('LITERALPLUS')) {
                continue;
            }
            if (!chosen.has(other) && !(other in implied)) {
                implied[other] = name;
            }
        }
    }
    return implied;
}

/**
 * The Extensions section's data: the groups with the help of each plugin, the presets, and for the selection given
 * what it loads besides and which of its extensions conflict
 *
 * @param {String[]} selected Plugin names
 * @param {Object} help The help lines of the plugins, by name
 * @return {Object} `{ groups: [{ title, extensions: [{ name, label, rfc, summary, url, help, selected, loadedBy, conflictsWith }] }], presets }`
 */
export function extensionsView(selected, help = {}) {
    const chosen = new Set(selected);
    const implied = impliedBy(selected);
    return {
        groups: GROUPS.map(group => ({
            title: group.title,
            extensions: group.extensions.map(extension => ({
                name: extension.name,
                label: extension.label || extension.name,
                rfc: extension.rfc || null,
                summary: extension.summary,
                url: DOCS + extension.doc,
                help: (help[extension.name] || []).join(' '),
                selected: chosen.has(extension.name),
                loadedBy: implied[extension.name] || null,
                conflictsWith:
                    CONFLICTS[extension.name] && chosen.has(CONFLICTS[extension.name]) && chosen.has(extension.name) ? CONFLICTS[extension.name] : null
            }))
        })),
        presets: PRESETS.map(preset => ({ ...preset }))
    };
}
