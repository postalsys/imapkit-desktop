// The content of the sections (docs/design.md, Rows and The sections): the settings forms of the table (gen::kPages),
// each row bound to its setting in the draft and built in one exhaustive switch over its kind, and the groups a
// section draws itself (custom in shell/settings.toml): the status, the email client settings, the extensions, the
// accounts, the faults, the rejected recipients, the OAuth provider and the REST API's address
#include "app.h"

#include <shellapi.h>

#include <algorithm>
#include <ctime>
#include <memory>

namespace {

using RowKind = SectionView::RowKind;
using Group = SectionView::Group;

const wchar_t* const kDot = L"  ·  ";

// "2026-12-07T11:05:00.000Z" in the user's own way of writing a date and a time
std::wstring LocalTime(const std::string& iso) {
    int year, month, day, hour, minute, second;
    if (sscanf_s(iso.c_str(), "%d-%d-%dT%d:%d:%d", &year, &month, &day, &hour, &minute, &second) != 6) {
        return Widen(iso);
    }
    SYSTEMTIME utc = {static_cast<WORD>(year), static_cast<WORD>(month), 0, static_cast<WORD>(day), static_cast<WORD>(hour), static_cast<WORD>(minute),
                      static_cast<WORD>(second), 0};
    SYSTEMTIME local;
    if (!SystemTimeToTzSpecificLocalTime(nullptr, &utc, &local)) {
        local = utc;
    }
    wchar_t date[64] = L"", time[64] = L"";
    GetDateFormatEx(LOCALE_NAME_USER_DEFAULT, DATE_SHORTDATE, &local, nullptr, date, 64, nullptr);
    GetTimeFormatEx(LOCALE_NAME_USER_DEFAULT, TIME_NOSECONDS, &local, nullptr, time, 64);
    return std::wstring(date) + L" " + time;
}

void Open(const wchar_t* url) {
    ShellExecuteW(nullptr, L"open", url, nullptr, nullptr, SW_SHOWNORMAL);
}

// A section being built: the helpers of its groups
class Builder {
public:
    Builder(SectionView& view) : view_(view) {}

    HWND Button(const std::wstring& text, std::function<void()> handler, look::ButtonKind kind = look::ButtonKind::Standard) {
        int id = view_.Handle([handler](int code) {
            if (code == BN_CLICKED) {
                handler();
            }
        });
        return ui::Button(view_.hwnd(), text, id, kind);
    }

    // a value shown on the right of a row, its words selectable by screen readers
    HWND Value(const std::wstring& text) { return ui::Label(view_.hwnd(), text, 0, SS_RIGHT | SS_ENDELLIPSIS); }

    // the draft's list at a key
    json Items(const std::string& key) const {
        const json* items = JsonAt(TheState().draft, key);
        return items && items->is_array() ? *items : json::array();
    }

    // a row of a list: its title, its line and its buttons
    void Item(Group& group, const std::wstring& title, const std::wstring& detail, std::vector<HWND> buttons) {
        view_.AddRow(group, RowKind::Normal, title, detail, std::move(buttons));
    }

    void Note(Group& group, const std::wstring& words) { view_.AddRow(group, RowKind::Note, words, L"", {}); }

    // a group whose rows are made again from `rows` whenever `signature` changes; `empty` says what the list is for
    void List(Group& group, std::function<std::string()> signature, const std::wstring& empty, std::function<void(Group&)> rows) {
        group.signature = std::move(signature);
        group.build = [this, empty, rows](Group& g) {
            rows(g);
            if (g.rows.empty() && !empty.empty()) {
                Note(g, empty);
            }
        };
    }

    SectionView& view_;
};

// ---- the rows of the settings table ----

// a row bound to its setting in the draft: it shows the draft's value and writes changes back
struct SettingRow {
    const gen::Row* row;
    HWND field = nullptr;
    HWND toggle = nullptr;
    HWND choice = nullptr;
    // the unit after a number (or the empty column where it would be)
    HWND unit = nullptr;
    // the port an optional port goes back to when switched on again
    long long lastPort = 0;
    // the row sets its controls itself: their notifications are not changes of the user
    bool updating = false;
};

// a whole number from min to max, false for anything else
bool ParseNumber(const std::wstring& text, long long min, long long max, long long& value) {
    std::wstring trimmed = text;
    trimmed.erase(0, trimmed.find_first_not_of(L' '));
    trimmed.erase(trimmed.find_last_not_of(L' ') + 1);
    if (trimmed.empty() || trimmed.find_first_not_of(L"0123456789") != std::wstring::npos || trimmed.size() > 12) {
        return false;
    }
    value = std::stoll(trimmed);
    return value >= min && value <= max;
}

void SetText(HWND field, const std::wstring& text) {
    if (GetFocus() != field && GetWindowString(field) != text) {
        SetWindowTextW(field, text.c_str());
    }
}

// a number field's width, and the column after it: its unit, an optional port's switch, or nothing, so the fields of
// a card line up
constexpr int kNumberWidth = 140;
constexpr int kUnitWidth = 100;

void AddSettingRow(SectionView& view, Group& group, const gen::Row& row) {
    auto setting = std::make_shared<SettingRow>();
    setting->row = &row;
    setting->lastPort = row.defaultValue;
    HWND window = view.hwnd();
    std::wstring title = row.title;
    auto handler = [setting](std::function<void()> change) {
        return [setting, change](int code) {
            if (!setting->updating && (code == BN_CLICKED || code == EN_CHANGE || code == CBN_SELCHANGE)) {
                change();
            }
        };
    };
    std::string key = row.key;
    auto fieldText = [setting] { return GetWindowString(setting->field); };
    std::vector<HWND> controls;
    // the control of each kind in one switch, so a new kind fails the build until it is drawn
    switch (row.kind) {
        case gen::RowKind::Toggle:
            setting->toggle = ui::Switch(window, title, view.Handle(handler([setting, key] {
                                                                         EditSetting(key, SendMessageW(setting->toggle, BM_GETCHECK, 0, 0) == BST_CHECKED);
                                                                     })));
            controls = {setting->toggle};
            break;
        case gen::RowKind::Port:
            setting->field = ui::Field(window, view.Handle(handler([setting, key, fieldText] {
                                           long long port;
                                           if (ParseNumber(fieldText(), 1, 65535, port)) {
                                               EditSetting(key, port);
                                           }
                                       })),
                                       ES_RIGHT | ES_NUMBER);
            view.SetWidth(setting->field, kNumberWidth);
            setting->unit = ui::Label(window, L"", 0, SS_LEFTNOWORDWRAP);
            view.SetWidth(setting->unit, kUnitWidth);
            controls = {setting->field, setting->unit};
            break;
        case gen::RowKind::OptionalPort:
            setting->field = ui::Field(window, view.Handle(handler([setting, key, fieldText] {
                                           long long port;
                                           if (ParseNumber(fieldText(), 1, 65535, port)) {
                                               EditSetting(key, port);
                                           }
                                       })),
                                       ES_RIGHT | ES_NUMBER);
            setting->toggle = ui::Switch(window, title, view.Handle(handler([setting, key] {
                                                                         bool on = SendMessageW(setting->toggle, BM_GETCHECK, 0, 0) == BST_CHECKED;
                                                                         EditSetting(key, on ? setting->lastPort : 0);
                                                                     })));
            view.SetWidth(setting->field, kNumberWidth);
            view.SetWidth(setting->toggle, kUnitWidth);
            controls = {setting->field, setting->toggle};
            break;
        case gen::RowKind::Number: {
            setting->field = ui::Field(window, view.Handle(handler([setting, key, fieldText] {
                                           const gen::Row& r = *setting->row;
                                           std::wstring text = fieldText();
                                           long long value;
                                           if (text.find_first_not_of(L' ') == std::wstring::npos && r.nullable) {
                                               EditSetting(key, nullptr);
                                           } else if (ParseNumber(text, r.min, r.max, value)) {
                                               EditSetting(key, value);
                                           }
                                       })),
                                       ES_RIGHT);
            if (row.nullable) {
                // the default the server uses when it is empty, else No limit
                SendMessageW(setting->field, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(row.empty ? row.empty : gen::words::NoLimit));
            }
            view.SetWidth(setting->field, kNumberWidth);
            setting->unit = ui::Label(window, row.unit ? row.unit : L"", 0, SS_LEFTNOWORDWRAP);
            view.SetInk(setting->unit, look::Role::GrayText);
            view.SetWidth(setting->unit, kUnitWidth);
            controls = {setting->field, setting->unit};
            break;
        }
        case gen::RowKind::Text:
            setting->field = ui::Field(window, view.Handle(handler([setting, key, fieldText] { EditSetting(key, Narrow(fieldText())); })),
                                       row.secret ? ES_PASSWORD : 0);
            view.SetWidth(setting->field, 240);
            controls = {setting->field};
            break;
        case gen::RowKind::Choice:
            setting->choice = ui::Choice(window, view.Handle(handler([setting, key] {
                                             auto index = SendMessageW(setting->choice, CB_GETCURSEL, 0, 0);
                                             if (index >= 0 && static_cast<size_t>(index) < setting->row->choicesCount) {
                                                 EditSetting(key, setting->row->choices[index].value);
                                             }
                                         })));
            for (size_t i = 0; i < row.choicesCount; i++) {
                SendMessageW(setting->choice, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(row.choices[i].label));
            }
            SendMessageW(setting->choice, WM_SETTEXT, 0, reinterpret_cast<LPARAM>(title.c_str()));
            view.SetWidth(setting->choice, 260);
            controls = {setting->choice};
            break;
    }
    SectionView::Row& added = view.AddRow(group, RowKind::Normal, title, row.description ? row.description : L"", controls);
    HWND titleLabel = added.title, descriptionLabel = added.description;
    SectionView* host = &view;
    added.refresh = [setting, titleLabel, descriptionLabel, host] {
        const gen::Row& r = *setting->row;
        const json& draft = TheState().draft;
        const json* value = JsonAt(draft, r.key);
        const json* enabler = r.enabledBy ? JsonAt(draft, r.enabledBy) : nullptr;
        bool enabled = !r.enabledBy || (enabler && enabler->is_boolean() && enabler->get<bool>());
        setting->updating = true;
        switch (r.kind) {
            case gen::RowKind::Toggle:
                SendMessageW(setting->toggle, BM_SETCHECK, value && value->is_boolean() && value->get<bool>() ? BST_CHECKED : BST_UNCHECKED, 0);
                break;
            case gen::RowKind::Port:
            case gen::RowKind::Number:
                SetText(setting->field, value && value->is_number() ? std::to_wstring(value->get<long long>()) : L"");
                break;
            case gen::RowKind::OptionalPort: {
                long long port = value && value->is_number() ? value->get<long long>() : 0;
                if (port > 0) {
                    setting->lastPort = port;
                }
                SendMessageW(setting->toggle, BM_SETCHECK, port > 0 ? BST_CHECKED : BST_UNCHECKED, 0);
                SetText(setting->field, std::to_wstring(port > 0 ? port : setting->lastPort));
                break;
            }
            case gen::RowKind::Text:
                SetText(setting->field, value && value->is_string() ? Widen(value->get<std::string>()) : L"");
                break;
            case gen::RowKind::Choice: {
                int index = 0;
                for (size_t i = 0; i < r.choicesCount; i++) {
                    if (value && value->is_string() && value->get<std::string>() == r.choices[i].value) {
                        index = static_cast<int>(i);
                    }
                }
                SendMessageW(setting->choice, CB_SETCURSEL, index, 0);
                break;
            }
        }
        for (HWND control : {setting->toggle, setting->choice}) {
            if (control) {
                EnableWindow(control, enabled);
            }
        }
        if (setting->field) {
            bool on = r.kind != gen::RowKind::OptionalPort || SendMessageW(setting->toggle, BM_GETCHECK, 0, 0) == BST_CHECKED;
            EnableWindow(setting->field, enabled && on);
        }
        host->SetInk(titleLabel, enabled ? look::Role::Text : look::Role::Disabled);
        InvalidateRect(titleLabel, nullptr, FALSE);
        // a row that is off: all its words in the disabled color
        for (HWND quiet : {descriptionLabel, setting->unit}) {
            if (quiet) {
                host->SetInk(quiet, enabled ? look::Role::GrayText : look::Role::Disabled);
                InvalidateRect(quiet, nullptr, FALSE);
            }
        }
        setting->updating = false;
    };
}

// ---- the custom groups ----

class Sections : public Builder {
public:
    using Builder::Builder;

    void Build(const std::string& custom, Group& group) {
        if (custom == "client_settings") {
            ClientSettings(group);
        } else if (custom == "extensions") {
            Extensions(group);
        } else if (custom == "accounts") {
            Accounts(group);
        } else if (custom == "quirks") {
            Quirks(group);
        } else if (custom == "script") {
            Script(group);
        } else if (custom == "rejected_recipients") {
            Rejected(group);
        } else if (custom == "oauth_queue") {
            OAuthQueue(group);
        } else if (custom == "oauth_clients") {
            OAuthClients(group);
        } else if (custom == "oauth_tokens") {
            OAuthTokens(group);
        } else if (custom == "rest_address") {
            RestAddress(group);
        } else if (custom == "rest_reference") {
            RestReference(group);
        } else {
            Note(group, gen::words::ComingSoon);
        }
    }

private:
    // ---- Overview ----

    // what to enter in an email client, a row a value with its own Copy
    void ClientSettings(Group& group) {
        group.accessory.push_back(Button(gen::words::CopyAll, [] {
            const json& overview = TheState().overview;
            if (overview.is_object()) {
                CopyToClipboard(MainWindow(), JsonText(overview, "text"));
            }
        }));
        group.signature = [] {
            const json& overview = TheState().overview;
            return overview.is_object() ? overview.value("clientSettings", json()).dump() : std::string();
        };
        group.build = [this](Group& g) {
            const json& overview = TheState().overview;
            const json settings = overview.is_object() ? overview.value("clientSettings", json::array()) : json::array();
            for (const json& part : settings) {
                // a group that only comes with the restart says so, dimmed
                bool comes = part.value("pending", json(false)) == json(true);
                view_.AddRow(g, RowKind::Heading, JsonText(part, "title"), comes ? gen::words::AfterRestartGroup : L"", {});
                for (const json& row : part.value("rows", json::array())) {
                    std::wstring value = JsonText(row, "value");
                    HWND text = Value(value);
                    view_.SetWidth(text, 280);
                    HWND copy = Button(gen::words::Copy, [value] { CopyToClipboard(MainWindow(), value); });
                    // what the server listens on now; the value after the restart as a dim second line
                    std::wstring after;
                    if (row.contains("pending") && !row["pending"].is_null()) {
                        after = gen::words::AfterRestart;
                        after.replace(after.find(L"{value}"), 7, JsonWords(row["pending"]));
                    }
                    Item(g, JsonText(row, "label"), after, {text, copy});
                    if (comes) {
                        view_.SetInk(g.rows.back().title, look::Role::GrayText);
                        view_.SetInk(text, look::Role::GrayText);
                    }
                }
            }
        };
    }

    // ---- Extensions ----

    std::wstring filter_;

    json Plugins() const { return Items("plugins"); }

    void Extensions(Group& group) {
        HWND search = ui::Field(view_.hwnd(), view_.Handle([this](int code) {
            if (code == EN_CHANGE) {
                filter_ = GetWindowString(searchField_);
                std::transform(filter_.begin(), filter_.end(), filter_.begin(), towlower);
                view_.Refresh();
            }
        }));
        searchField_ = search;
        SendMessageW(search, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(gen::words::Search));
        view_.SetWidth(search, 200);
        group.accessory.push_back(search);
        // Presets: a drop-down whose choice sets the extensions, then shows its placeholder again
        presets_ = ui::Choice(view_.hwnd(), view_.Handle([this](int code) {
            if (code == CBN_SELCHANGE) {
                ChoosePreset();
            }
        }));
        SendMessageW(presets_, CB_SETCUEBANNER, 0, reinterpret_cast<LPARAM>(L"Presets"));
        SetWindowTextW(presets_, L"Presets");
        view_.SetWidth(presets_, 180);
        // its box as high as the buttons beside it
        SendMessageW(presets_, CB_SETITEMHEIGHT, static_cast<WPARAM>(-1), look::Scale(26, GetDpiForWindow(view_.hwnd())));
        group.accessory.push_back(presets_);
        group.accessory.push_back(Button(gen::words::RestoreDefaults, [] { EditSetting("plugins", TheState().defaults.value("plugins", json::array())); }));
        group.signature = [this] {
            json plugins = Plugins();
            if (view_.cache.value("extensionsFor", json()) != plugins) {
                view_.cache["extensionsFor"] = plugins;
                view_.Ask("extensions", {{"plugins", plugins}}, [this](const json& result) { view_.cache["extensions"] = result; });
            }
            return view_.cache.value("extensions", json()).dump() + Narrow(filter_);
        };
        group.build = [this](Group& g) {
            const json data = view_.cache.value("extensions", json());
            if (!data.is_object()) {
                return;
            }
            if (SendMessageW(presets_, CB_GETCOUNT, 0, 0) == 0) {
                for (const json& preset : data.value("presets", json::array())) {
                    SendMessageW(presets_, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(JsonText(preset, "label").c_str()));
                }
            }
            for (const json& part : data.value("groups", json::array())) {
                std::vector<json> shown;
                for (const json& info : part.value("extensions", json::array())) {
                    std::wstring words;
                    for (const char* key : {"label", "name", "summary", "help"}) {
                        words += JsonText(info, key) + L"\n";
                    }
                    std::transform(words.begin(), words.end(), words.begin(), towlower);
                    if (filter_.empty() || words.find(filter_) != std::wstring::npos) {
                        shown.push_back(info);
                    }
                }
                if (shown.empty()) {
                    continue;
                }
                // each category on a card of its own under its heading
                view_.AddRow(g, RowKind::Category, JsonText(part, "title"), L"", {});
                for (const json& info : shown) {
                    ExtensionRow(g, info);
                }
            }
            if (g.rows.empty()) {
                Note(g, L"No extension matches “" + filter_ + L"”.");
            }
        };
    }

    void ExtensionRow(Group& group, const json& info) {
        std::string name = JsonString(info, "name");
        std::wstring label = JsonText(info, "label");
        if (label.empty()) {
            label = Widen(name);
        }
        std::wstring lines = JsonText(info, "summary");
        std::wstring loadedBy = JsonText(info, "loadedBy"), conflicts = JsonText(info, "conflictsWith");
        if (!loadedBy.empty()) {
            // what loads it, on a line of its own under what it does (the same words as on the Mac and Linux)
            lines += L"\r\nLoaded by " + loadedBy + L".";
        }
        if (!conflicts.empty()) {
            lines += L" Can not run together with " + conflicts + L", the server refuses to start.";
        }
        HWND toggle = ui::Switch(view_.hwnd(), label, view_.Handle([this, name](int code) {
            if (code != BN_CLICKED) {
                return;
            }
            json names = json::array();
            bool had = false;
            for (const json& plugin : Plugins()) {
                if (plugin == name) {
                    had = true;
                } else {
                    names.push_back(plugin);
                }
            }
            if (!had) {
                names.push_back(name);
            }
            EditSetting("plugins", names);
        }));
        // an extension another one loads is on while that one is
        SendMessageW(toggle, BM_SETCHECK, info.value("selected", false) || !loadedBy.empty() ? BST_CHECKED : BST_UNCHECKED, 0);
        EnableWindow(toggle, loadedBy.empty());
        // (i): the extension's help as the tip, a click opens its documentation
        std::wstring help = JsonText(info, "help"), url = JsonText(info, "url");
        int helpId = view_.Handle([url](int code) {
            if (code == BN_CLICKED && !url.empty()) {
                Open(url.c_str());
            }
        });
        HWND about = ui::IconButton(view_.hwnd(), "info", help.empty() ? L"About " + label : help, helpId);
        std::wstring rfc = JsonText(info, "rfc");
        SectionView::Row& row = view_.AddRow(group, RowKind::Normal, rfc.empty() ? label : label + kDot + L"RFC " + rfc, lines, {about, toggle});
        if (!conflicts.empty() && row.description) {
            view_.SetInk(row.description, look::Role::ErrorText);
        }
    }

    void ChoosePreset() {
        const json data = view_.cache.value("extensions", json());
        const json presets = data.is_object() ? data.value("presets", json::array()) : json::array();
        auto chosen = SendMessageW(presets_, CB_GETCURSEL, 0, 0);
        SendMessageW(presets_, CB_SETCURSEL, static_cast<WPARAM>(-1), 0);
        if (chosen >= 0 && static_cast<size_t>(chosen) < presets.size()) {
            EditSetting("plugins", presets[static_cast<size_t>(chosen)].value("extensions", json::array()));
        }
    }

    HWND presets_ = nullptr;
    HWND searchField_ = nullptr;

    // ---- Accounts ----

    void Accounts(Group& group) {
        group.accessory.push_back(Button(gen::words::Add, [this] { EditAccount(-1); }));
        view_.Ask("accounts", json::object(), [this](const json& result) { view_.cache["accounts"] = result; });
        List(
            group, [this] { return Items("users").dump() + view_.cache.value("accounts", json()).dump(); },
            L"No test accounts. Add one, clients need it to log in.",
            [this](Group& g) {
                json users = Items("users");
                const json counts = view_.cache.value("accounts", json::array());
                for (size_t i = 0; i < users.size(); i++) {
                    std::wstring name = JsonText(users[i], "username");
                    std::wstring detail = L"Password " + JsonText(users[i], "password");
                    for (const json& account : counts) {
                        if (JsonText(account, "user") == name) {
                            detail += kDot + Plural(account.value("messages", 0LL), L"message") + kDot + Plural(account.value("sessions", 0LL), L"session");
                        }
                    }
                    int index = static_cast<int>(i);
                    HWND edit = Button(gen::words::Edit, [this, index] { EditAccount(index); });
                    HWND remove = Button(gen::words::Remove, [this, index] { RemoveItem("users", index); });
                    EnableWindow(remove, users.size() > 1);
                    if (i == 0) {
                        detail += kDot + std::wstring(gen::words::DefaultAccount);
                    }
                    Item(g, name, detail, {edit, remove});
                }
            });
    }

    void RemoveItem(const std::string& key, int index) {
        json items = Items(key);
        if (index >= 0 && static_cast<size_t>(index) < items.size()) {
            items.erase(items.begin() + index);
            EditSetting(key, items);
        }
    }

    void EditAccount(int index) {
        json users = Items("users");
        json values = index >= 0 ? users[static_cast<size_t>(index)] : json::object();
        bool ok = EditDialog(MainWindow(), index < 0 ? L"Add test account" : L"Edit test account", {{L"User name", "username", {}}, {L"Password", "password", {}}},
                             values, [users, index](const json& v) -> std::wstring {
                                 std::wstring name = JsonText(v, "username");
                                 if (name.empty() || name.find_first_of(L" \t") != std::wstring::npos) {
                                     return L"A user name has no spaces, like alice@example.com.";
                                 }
                                 for (size_t i = 0; i < users.size(); i++) {
                                     if (static_cast<int>(i) != index && JsonText(users[i], "username") == name) {
                                         std::wstring words = gen::words::AccountExists;
                                         words.replace(words.find(L"{name}"), 6, name);
                                         return words;
                                     }
                                 }
                                 if (JsonText(v, "password").empty()) {
                                     return L"The account needs a password.";
                                 }
                                 return L"";
                             },
                             // the primary button says what it does: Add a new account, OK for changes
                             index < 0 ? L"Add" : L"OK");
        if (!ok) {
            return;
        }
        json user = {{"username", values.value("username", "")}, {"password", values.value("password", "")}};
        if (index >= 0) {
            users[static_cast<size_t>(index)] = user;
        } else {
            users.push_back(user);
        }
        EditSetting("users", users);
    }

    // ---- Faults ----

    void Quirks(Group& group) {
        List(
            group, [this] { return Items("quirks").dump(); }, L"ImapKit has no quirk presets.",
            [this](Group& g) {
                json selected = Items("quirks");
                for (const json& quirk : TheState().quirks) {
                    std::string name = JsonString(quirk, "name");
                    HWND toggle = ui::Switch(view_.hwnd(), Widen(name), view_.Handle([this, name](int code) {
                        if (code != BN_CLICKED) {
                            return;
                        }
                        json names = json::array();
                        bool had = false;
                        for (const json& item : Items("quirks")) {
                            if (item == name) {
                                had = true;
                            } else {
                                names.push_back(item);
                            }
                        }
                        if (!had) {
                            names.push_back(name);
                        }
                        EditSetting("quirks", names);
                    }));
                    bool on = std::find(selected.begin(), selected.end(), json(name)) != selected.end();
                    SendMessageW(toggle, BM_SETCHECK, on ? BST_CHECKED : BST_UNCHECKED, 0);
                    // the title for people, the preset's name in monospace after it
                    std::wstring title = JsonText(quirk, "title");
                    SectionView::Row& row = view_.AddRow(g, RowKind::Normal, title.empty() ? Widen(name) : title, JsonText(quirk, "description"), {toggle});
                    if (!title.empty()) {
                        view_.SetCode(row, Widen(name));
                    }
                }
            });
    }

    void Script(Group& group) {
        group.accessory.push_back(Button(gen::words::RuleReference, [] { Open(gen::words::RuleReferenceUrl); }));
        HWND clear = Button(L"Clear", [] { EditSetting("script", json::array()); });
        group.accessory.push_back(clear);
        group.accessory.push_back(Button(L"Load…", [this] { LoadScript(); }));
        List(
            group, [this] { return Items("script").dump(); },
            gen::words::ScriptEmpty,
            [this, clear](Group& g) {
                json rules = Items("script");
                // nothing to clear without rules
                EnableWindow(clear, !rules.empty());
                for (size_t i = 0; i < rules.size(); i++) {
                    const json& rule = rules[i];
                    std::wstring on = rule.contains("on") ? JsonWords(rule["on"]) : L"command";
                    std::wstring match = rule.contains("match") ? JsonWords(rule["match"]) : L"everything";
                    std::wstring effects;
                    for (auto it = rule.begin(); it != rule.end(); ++it) {
                        if (it.key() != "on" && it.key() != "match") {
                            effects += (effects.empty() ? L"" : L", ") + Widen(it.key()) + L" " + JsonWords(it.value());
                        }
                    }
                    int index = static_cast<int>(i);
                    Item(g, L"On " + on + L" matching " + match, effects, {Button(gen::words::Remove, [this, index] { RemoveItem("script", index); })});
                }
            });
    }

    void LoadScript() {
        std::wstring file = OpenFileDialog(MainWindow(), L"Load script rules", L"JSON files (*.json)\0*.json\0All files (*.*)\0*.*\0");
        if (!file.empty()) {
            view_.Ask("readScript", {{"file", Narrow(file)}}, [](const json& rules) { EditSetting("script", rules.is_array() ? rules : json::array({rules})); });
        }
    }

    // ---- SMTP ----

    void Rejected(Group& group) {
        group.accessory.push_back(Button(gen::words::Add, [this] { EditRejected(-1); }));
        List(
            group, [this] { return Items("smtp.rejectRecipients").dump(); }, L"No rejected recipients, every address is accepted. Add one to refuse it.",
            [this](Group& g) {
                json rows = Items("smtp.rejectRecipients");
                for (size_t i = 0; i < rows.size(); i++) {
                    int index = static_cast<int>(i);
                    std::wstring code = rows[i].contains("code") && !rows[i]["code"].is_null() ? JsonWords(rows[i]["code"]) : L"550";
                    Item(g, JsonText(rows[i], "address"), code + L" " + JsonText(rows[i], "message"),
                         {Button(gen::words::Edit, [this, index] { EditRejected(index); }),
                          Button(gen::words::Remove, [this, index] { RemoveItem("smtp.rejectRecipients", index); })});
                }
            });
    }

    void EditRejected(int index) {
        json rows = Items("smtp.rejectRecipients");
        json values = index >= 0 ? rows[static_cast<size_t>(index)] : json{{"code", "550"}, {"message", "No such user"}};
        values["code"] = values.contains("code") && !values["code"].is_null() ? Narrow(JsonWords(values["code"])) : "550";
        bool ok = EditDialog(MainWindow(), index < 0 ? L"Reject a recipient" : L"Edit rejected recipient",
                             {{L"Address", "address", {}}, {L"Reply code", "code", {}}, {L"Reply text", "message", {}}}, values,
                             [](const json& v) -> std::wstring {
                                 if (JsonText(v, "address").empty()) {
                                     return L"Enter an address, * matches anything.";
                                 }
                                 long long code;
                                 if (!ParseNumber(JsonText(v, "code"), 400, 599, code)) {
                                     return L"The reply code is a 4xx or 5xx code.";
                                 }
                                 return L"";
                             });
        if (!ok) {
            return;
        }
        long long code = 550;
        ParseNumber(JsonText(values, "code"), 400, 599, code);
        json row = {{"address", values.value("address", "")}, {"code", code}, {"message", values.value("message", "")}};
        if (index >= 0) {
            rows[static_cast<size_t>(index)] = row;
        } else {
            rows.push_back(row);
        }
        EditSetting("smtp.rejectRecipients", rows);
    }

    // ---- OAuth ----

    json OAuth() const { return view_.cache.value("oauth", json::object()); }

    void ReloadOAuth() {
        view_.Ask("oauthView", json::object(), [this](const json& result) { view_.cache["oauth"] = result; });
    }

    void OAuthCall(const std::string& method, const json& params) {
        view_.Ask(method, params, [this](const json&) { ReloadOAuth(); });
    }

    void OAuthQueue(Group& group) {
        ReloadOAuth();
        group.signature = [this] {
            const json oauth = OAuth();
            return oauth.value("running", json()).dump() + oauth.value("queued", json()).dump() + oauth.value("outcomes", json()).dump();
        };
        group.build = [this](Group& g) {
            const json oauth = OAuth();
            bool running = oauth.value("running", false);
            const json outcomes = oauth.value("outcomes", json::array());
            HWND choice = ui::Choice(view_.hwnd(), 0);
            for (const json& outcome : outcomes) {
                SendMessageW(choice, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(JsonText(outcome, "label").c_str()));
            }
            SendMessageW(choice, CB_SETCURSEL, 0, 0);
            view_.SetWidth(choice, 300);
            HWND queue = Button(L"Queue", [this, choice, outcomes] {
                auto index = SendMessageW(choice, CB_GETCURSEL, 0, 0);
                if (index >= 0 && static_cast<size_t>(index) < outcomes.size()) {
                    OAuthCall("oauthQueue", {{"decision", outcomes[static_cast<size_t>(index)].value("value", "deny")}});
                }
            });
            EnableWindow(choice, running);
            EnableWindow(queue, running);
            SectionView::Row& row = view_.AddRow(g, RowKind::Normal, L"Outcome", L"", {choice, queue});
            if (!running) {
                // the title as dim as its controls
                view_.SetInk(row.title, look::Role::Disabled);
                Note(g, gen::words::OauthQueueOff);
                return;
            }
            const json queued = oauth.value("queued", json::array());
            if (queued.empty()) {
                Note(g, L"Nothing queued, sign-ins go as set above.");
            }
            for (size_t i = 0; i < queued.size(); i++) {
                std::vector<HWND> buttons;
                if (i == 0) {
                    buttons.push_back(Button(L"Clear", [this] { OAuthCall("oauthClearQueue", json::object()); }));
                }
                Item(g, std::to_wstring(i + 1) + L". " + JsonWords(queued[i]), L"", buttons);
            }
        };
    }

    void OAuthClients(Group& group) {
        group.accessory.push_back(Button(gen::words::Add, [this] { EditClient(-1); }));
        List(
            group, [this] { return Items("oauth.clients").dump() + OAuth().value("consents", json()).dump(); }, L"No clients.",
            [this](Group& g) {
                json clients = Items("oauth.clients");
                const json consents = OAuth().value("consents", json::array());
                for (size_t i = 0; i < clients.size(); i++) {
                    const json& client = clients[i];
                    std::string consent = client.value("consent", "default");
                    std::wstring label = Widen(consent);
                    for (const json& known : consents) {
                        if (JsonString(known, "value") == consent) {
                            label = JsonText(known, "label");
                        }
                    }
                    std::wstring detail = JsonText(client, "name");
                    detail += (detail.empty() ? L"" : kDot) + std::wstring(L"Sign-in: ") + label;
                    std::wstring uris = JsonText(client, "redirectUris");
                    if (!uris.empty()) {
                        detail += kDot + std::wstring(L"Redirects ") + uris;
                    }
                    int index = static_cast<int>(i);
                    Item(g, JsonText(client, "id"), detail,
                         {Button(gen::words::Edit, [this, index] { EditClient(index); }), Button(gen::words::Remove, [this, index] { RemoveItem("oauth.clients", index); })});
                }
            });
    }

    void EditClient(int index) {
        json clients = Items("oauth.clients");
        std::vector<std::pair<std::string, std::wstring>> consents;
        for (const json& consent : OAuth().value("consents", json::array())) {
            consents.push_back({JsonString(consent, "value"), JsonText(consent, "label")});
        }
        json values = index >= 0 ? clients[static_cast<size_t>(index)] : json{{"consent", "default"}};
        bool ok = EditDialog(MainWindow(), index < 0 ? L"Add client" : L"Edit client",
                             {{L"Client ID", "id", {}}, {L"Name", "name", {}}, {L"Redirect URIs", "redirectUris", {}}, {L"Sign-in", "consent", consents}}, values,
                             [clients, index](const json& v) -> std::wstring {
                                 std::wstring id = JsonText(v, "id");
                                 if (id.empty()) {
                                     return L"Enter the client ID of your app.";
                                 }
                                 for (size_t i = 0; i < clients.size(); i++) {
                                     if (static_cast<int>(i) != index && JsonText(clients[i], "id") == id) {
                                         return L"There is already a client " + id + L".";
                                     }
                                 }
                                 return L"";
                             });
        if (!ok) {
            return;
        }
        json client = {{"id", values.value("id", "")}, {"name", values.value("name", "")}, {"redirectUris", values.value("redirectUris", "")},
                       {"consent", values.value("consent", "default")}};
        if (index >= 0) {
            clients[static_cast<size_t>(index)] = client;
        } else {
            clients.push_back(client);
        }
        EditSetting("oauth.clients", clients);
    }

    void OAuthTokens(Group& group) {
        group.accessory.push_back(Button(L"Expire access tokens", [this] { OAuthCall("oauthExpire", json::object()); }));
        group.accessory.push_back(Button(L"Revoke all", [this] { OAuthCall("oauthRevoke", json::object()); }));
        List(
            group, [this] { return OAuth().value("tokens", json()).dump(); }, L"No tokens yet. They show up here when a client signs in.",
            [this](Group& g) {
                for (const json& token : OAuth().value("tokens", json::array())) {
                    std::string state = token.value("state", "valid");
                    std::wstring detail = JsonText(token, "detail");
                    if (state == "valid" && token.contains("expiresAt") && token["expiresAt"].is_string()) {
                        detail += L", valid until " + LocalTime(token["expiresAt"].get<std::string>());
                    } else if (state != "valid") {
                        detail += L", " + Widen(state);
                    }
                    std::string id = JsonString(token, "token");
                    HWND revoke = Button(L"Revoke", [this, id] { OAuthCall("oauthRevoke", {{"token", id}}); });
                    EnableWindow(revoke, state != "revoked");
                    Item(g, JsonText(token, "title"), detail, {revoke});
                }
            });
    }

    // ---- REST API ----

    void RestAddress(Group& group) {
        List(
            group,
            [] {
                const json& overview = TheState().overview;
                return overview.is_object() ? overview.value("services", json()).dump() : std::string();
            },
            L"Enable the REST API and restart the server to get its address.",
            [this](Group& g) {
                const json& overview = TheState().overview;
                for (const json& service : overview.is_object() ? overview.value("services", json::array()) : json::array()) {
                    if (JsonString(service, "id") != "rest") {
                        continue;
                    }
                    std::wstring address = JsonText(service, "address");
                    Item(g, address, L"Requests from other computers need the token.", {Button(gen::words::Copy, [address] { CopyToClipboard(MainWindow(), address); })});
                }
            });
    }

    // the address of the REST API while it listens, else empty
    static std::wstring RestListening() {
        const json& overview = TheState().overview;
        if (TheState().server != ServerState::Running || !overview.is_object()) {
            return L"";
        }
        for (const json& service : overview.value("services", json::array())) {
            if (JsonString(service, "id") == "rest") {
                return JsonText(service, "address");
            }
        }
        return L"";
    }

    // the documentation of the endpoints, and the OpenAPI document the server itself serves
    void RestReference(Group& group) {
        group.signature = [] { return Narrow(RestListening()); };
        group.build = [this](Group& g) {
            std::wstring address = RestListening();
            if (!address.empty() && address.rfind(L"http", 0) != 0) {
                address = L"http://" + address;
            }
            std::wstring document = address.empty() ? L"" : address + L"/v1/openapi.json";
            Item(g, gen::words::ApiReference, gen::words::ApiReferenceUrl, {Button(L"Open", [] { Open(gen::words::ApiReferenceUrl); })});
            HWND open = Button(L"Open", [document] { Open(document.c_str()); });
            EnableWindow(open, !document.empty());
            Item(g, gen::words::OpenapiDocument, document.empty() ? gen::words::OpenapiOff : document, {open});
        };
    }
};

}  // namespace

bool BuildSection(SectionView& view, gen::Section section) {
    const gen::Page* page = nullptr;
    for (const gen::Page& candidate : gen::kPages) {
        if (candidate.section == section) {
            page = &candidate;
        }
    }
    if (!page) {
        return false;
    }
    // the builder lives as long as the section's handlers that use it
    auto sections = std::make_shared<Sections>(view);
    for (size_t i = 0; i < page->groupsCount; i++) {
        const gen::RowGroup& rowGroup = page->groups[i];
        Group& group = view.AddGroup(rowGroup.title ? rowGroup.title : L"", rowGroup.description ? rowGroup.description : L"");
        if (rowGroup.custom) {
            sections->Build(rowGroup.custom, group);
            // keeps the builder: the groups' functions point into it
            group.signature = [sections, signature = group.signature] { return signature ? signature() : std::string(); };
        } else {
            for (size_t r = 0; r < rowGroup.rowsCount; r++) {
                AddSettingRow(view, group, rowGroup.rows[r]);
            }
        }
    }
    return true;
}
