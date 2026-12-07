// The tables of the three shells (shell/*.toml, scripts/gen-shells.mjs): the generated files match them, and tables
// that would give a shell a broken form or menu are refused
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { load, validate, generateCpp, generateJson, generateRust, generateSwift, OUTPUTS } from '../../scripts/gen-shells.mjs';

const root = join(dirname(fileURLToPath(import.meta.url)), '..', '..');

test('the generated files of the shells match shell/*.toml', () => {
    const tables = load();
    for (const [file, generate] of OUTPUTS) {
        assert.equal(readFileSync(join(root, file), 'utf8'), generate(tables), `${file} is stale, run node scripts/gen-shells.mjs`);
    }
});

test('every generated file is ASCII', () => {
    for (const [file] of OUTPUTS) {
        assert.doesNotMatch(readFileSync(join(root, file), 'utf8'), /[^\x00-\x7f]/, file);
    }
});

test('every section has a settings page or is one of the full views', () => {
    const { ui, settings } = load();
    const pages = new Set(settings.pages.map(page => page.section));
    const full = ui.sections.filter(section => !pages.has(section.id)).map(section => section.id);
    assert.deepEqual(full, ['connections', 'messages', 'client']);
});

test('every setting key exists in the default settings of the sidecar', async () => {
    const { DEFAULT_CONFIG } = await import('../src/defaults.js');
    const { settings } = load();
    for (const page of settings.pages) {
        for (const group of page.groups) {
            for (const row of group.rows || []) {
                const parts = row.key.split('.');
                // the ID values are free fields, their parent exists
                const path = parts[0] === 'id' && parts[1] === 'values' ? parts.slice(0, 2) : parts;
                let value = DEFAULT_CONFIG;
                for (const part of path) {
                    assert.ok(value && Object.hasOwn(value, part), `${row.key} is not a setting`);
                    value = value[part];
                }
            }
        }
    }
});

test('the appearance commands offer every appearance the sidecar accepts', async () => {
    const { APPEARANCES } = await import('../src/defaults.js');
    const { ui } = load();
    const offered = ui.commands.filter(command => command.check?.preference === 'appearance').map(command => command.check.value);
    assert.deepEqual(offered, APPEARANCES);
});

// a minimal valid pair of tables, changed by each case below
function tables() {
    return {
        ui: {
            groups: { server: 'Server' },
            sections: [{ id: 'overview', group: 'server', title: 'Overview', subtitle: 'What it is.', icon: 'home', key: 'mod+1' }],
            commands: [
                { id: 'start_server', label: 'Start server', menu: 'file', key: 'mod+R', needs: 'stopped' },
                { id: 'restart_server', label: 'Restart server', menu: 'file', key: 'mod+R', needs: 'running' },
                { id: 'dark', label: 'Dark', menu: 'view', check: { preference: 'appearance', value: 'dark' }, mac: { menu: 'app' } }
            ],
            sort_keys: ['date', 'sender', 'subject', 'size', 'flagged', 'unread'].map(id => ({ id, label: id[0].toUpperCase() + id.slice(1) })),
            messages_layout: {
                wide_from: 1000,
                middle_from: 700,
                hysteresis: 16,
                folders: { width: 200, min: 160, max: 280 },
                list: { width: 320, min: 260, max: 480 },
                middle_list_width: 300,
                reader_min: 420,
                picker_max_height: 520,
                bottom: { list_percent: 50, reader_min: 240 }
            },
            words: { start: 'Start' }
        },
        settings: {
            pages: [
                {
                    section: 'overview',
                    groups: [
                        {
                            id: 'g',
                            title: 'Group',
                            rows: [
                                { key: 'rest.enabled', kind: 'toggle', title: 'A' },
                                { key: 'rest.port', kind: 'port', title: 'B', enabled_by: 'rest.enabled' }
                            ]
                        }
                    ]
                }
            ]
        }
    };
}

test('valid tables pass, the same key twice is fine for opposite states', () => {
    const { ui, settings } = tables();
    validate(ui, settings);
});

test('Enter is a key', () => {
    const t = tables();
    t.ui.commands[2].key = 'mod+shift+Enter';
    validate(t.ui, t.settings);
    assert.match(generateRust(t), /key: Some\(Key \{ primary: true, shift: true, name: "Enter" \}\)/);
});

test('the Messages layout and the sort keys reach every language', () => {
    const t = tables();
    assert.match(generateRust(t), /pub const FOLDERS_MIN: i32 = 160;/);
    assert.match(generateSwift(t), /public static let bottomListPercent: CGFloat = 50/);
    assert.match(generateCpp(t), /inline constexpr int kMiddleListWidth = 300;/);
    assert.match(generateCpp(t), /\{SortKey::Sender, "sender", L"Sender", nullptr, false\}/);
    assert.deepEqual(JSON.parse(generateJson(t)).messagesLayout.bottom_reader_min, 240);
});

const refused = [
    ['an em dash in the words', t => (t.ui.words.start = 'Start \u2014 now'), /dashes/],
    ['an en dash in a row', t => (t.settings.pages[0].groups[0].rows[0].title = '1\u20132'), /dashes/],
    ['an unknown row kind', t => (t.settings.pages[0].groups[0].rows[0].kind = 'slider'), /unknown kind/],
    ['enabled by a row that is no toggle', t => (t.settings.pages[0].groups[0].rows[1].enabled_by = 'rest.port'), /no toggle/],
    ['a port without a default in the sidecar', t => (t.settings.pages[0].groups[0].rows[1].key = 'rest.nowhere'), /no default/],
    ['a page of an unknown section', t => (t.settings.pages[0].section = 'nowhere'), /unknown section/],
    ['two sections with one id', t => t.ui.sections.push({ ...t.ui.sections[0] }), /two sections/],
    ['no sections', t => (t.ui.sections = []), /no sections/],
    ['a shared key without opposite states', t => delete t.ui.commands[1].needs, /share mod\+R/],
    ['a section key a command has', t => (t.ui.sections[0].key = 'mod+R'), /share mod\+R/],
    ['a key that is no key', t => (t.ui.commands[0].key = 'mod+Escape'), /has the key/],
    ['a check of an unknown preference', t => (t.ui.commands[2].check = { preference: 'theme', value: 'dark' }), /no preference value/],
    ['a check of a value the preference does not take', t => (t.ui.commands[2].check.value = 'sepia'), /no preference value/],
    ['an unknown menu on one platform', t => (t.ui.commands[2].mac.menu = 'window'), /unknown menu window/],
    ['a number without bounds', t => t.settings.pages[0].groups[0].rows.push({ key: 'n', kind: 'number', title: 'N' }), /min and max/],
    ['a count that the sidecar does not send', t => (t.ui.sections[0].badge = 'unread'), /unknown count/],
    ['an access key that is no letter', t => (t.ui.commands[0].access_key = 'Ctrl'), /access key/],
    ['a submenu that [submenus] does not list', t => (t.ui.commands[2].submenu = 'Theme'), /does not list/],
    ['a custom group with rows', t => (t.settings.pages[0].groups[0].custom = 'list'), /custom and has rows/],
    ['an unknown custom group', t => t.settings.pages[0].groups.push({ id: 'x', title: 'X', custom: 'charts' }), /unknown custom group charts/],
    ['a layout width under its minimum', t => (t.ui.messages_layout.folders.width = 150), /folders\.width is 150, outside 160 to 280/],
    ['a layout minimum over its maximum', t => (t.ui.messages_layout.list.min = 500), /list\.width is 320, outside 500 to 480/],
    ['a middle tier list outside the list bounds', t => (t.ui.messages_layout.middle_list_width = 600), /middle_list_width is 600/],
    ['tiers the wrong way round', t => (t.ui.messages_layout.middle_from = 1200), /middle_from is 1200/],
    ['a layout number that is no whole number', t => (t.ui.messages_layout.reader_min = 420.5), /reader_min is 420\.5/],
    ['a layout number missing', t => delete t.ui.messages_layout.bottom.reader_min, /has no bottom\.reader_min/],
    ['an unknown layout number', t => (t.ui.messages_layout.sidebar = 240), /unknown number sidebar/],
    ['sort keys the sidecar does not sort by', t => (t.ui.sort_keys[0].id = 'arrival'), /the sidecar sorts by/],
    ['a sort key access key not in its label', t => (t.ui.sort_keys[0].access_key = 'X'), /access key X/],
    ['a placeholder on a row that is never empty', t => (t.settings.pages[0].groups[0].rows[0].empty = '10'), /only a nullable number/]
];

for (const [name, change, message] of refused) {
    test(`refused: ${name}`, () => {
        const t = tables();
        change(t);
        assert.throws(() => validate(t.ui, t.settings), message);
    });
}

test('a platform table replaces the fields of a command on that platform only', () => {
    const t = tables();
    const swift = generateSwift(t);
    assert.match(swift, /id: \.dark, name: "dark", label: "Dark", accessKey: nil, submenuAccessKey: nil, menu: \.app/);
    assert.match(generateRust(t), /id: Command::Dark, name: "dark", label: "Dark", access_key: None, submenu_access_key: None, menu: Menu::View/);
});

test('port defaults come from the sidecar', () => {
    assert.match(generateRust(tables()), /key: "rest\.port", kind: RowKind::Port, [^}]*default_value: 8143/);
});
