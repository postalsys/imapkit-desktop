// ImapKit Desktop: the main window, a sidebar of sections over Mica and the selected section on the right
// (docs/design.md). It starts the sidecar, builds the menus and the keys from the command table (generated/ui.h) and
// handles every command in one exhaustive switch. Closing the window while the server listens keeps the app in the
// notification area
#include "app.h"

#include <objbase.h>
#include <shellapi.h>

#include <algorithm>
#include <optional>

// GDI+ uses min and max, which NOMINMAX keeps out of the Windows headers
namespace Gdiplus {
using std::max;
using std::min;
}  // namespace Gdiplus
#include <gdiplus.h>

#define WIDEN2(text) L##text
#define WIDEN(text) WIDEN2(text)
#define APP_VERSION_W WIDEN(APP_VERSION)

namespace {

// menu and key ids: a command of the table, a section, and the app's own
constexpr int kCommandBase = 1000;
constexpr int kSectionBase = 2000;
constexpr int IDM_NEXT_PANE = 2100;
constexpr int IDM_TRAY_OPEN = 2101;

// the window is shown once the sidecar said hello (its appearance known), or after this long without
constexpr UINT_PTR kShowTimer = 1;
constexpr UINT kShowDelay = 3000;

const wchar_t* kJsonFilter = L"JSON files (*.json)\0*.json\0All files (*.*)\0*.*\0";
const wchar_t* kMainClass = L"ImapKitDesktopMain";

HWND g_main = nullptr;
UINT g_dpi = 96;
Fonts g_fonts;
Sidebar g_sidebar;
SectionView g_section;
AppState g_state;
// the menus of the menu bar, in order, and their popups
constexpr struct {
    const wchar_t* title;
    gen::Menu menu;
} kMenus[] = {{L"&File", gen::Menu::File}, {L"&View", gen::Menu::View}, {L"&Help", gen::Menu::Help}};
HMENU g_menus[std::size(kMenus)] = {};
int g_showCommand = SW_SHOWDEFAULT;
bool g_shown = false;
bool g_closing = false;
bool g_trayNoticeShown = false;
// the control that had the keyboard when the window was left, it gets it back
HWND g_lastFocus = nullptr;
// Explorer sends this after a restart, the notification area icon has to be added again
UINT g_taskbarCreated = 0;

int Px(int pixels) {
    return look::Scale(pixels, g_dpi);
}

HICON SmallIcon() {
    return static_cast<HICON>(LoadImageW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(101), IMAGE_ICON, GetSystemMetrics(SM_CXSMICON),
                                         GetSystemMetrics(SM_CYSMICON), LR_DEFAULTCOLOR));
}

// ---- fonts and layout ----

void MakeFonts() {
    Fonts old = g_fonts;
    g_fonts.dpi = g_dpi;
    g_fonts.text = look::MakeFont(9, FW_NORMAL, g_dpi);
    g_fonts.semibold = look::MakeFont(9, FW_SEMIBOLD, g_dpi);
    g_fonts.title = look::MakeFont(20, FW_SEMIBOLD, g_dpi);
    g_fonts.body = look::MakeFont(10.5, FW_NORMAL, g_dpi);
    g_fonts.heading = look::MakeFont(10.5, FW_SEMIBOLD, g_dpi);
    g_fonts.mono = look::MakeFont(9, FW_NORMAL, g_dpi, L"Cascadia Mono");
    g_sidebar.SetFonts(g_fonts);
    g_section.SetFonts(g_fonts);
    for (HFONT font : {old.text, old.semibold, old.title, old.body, old.heading, old.mono}) {
        if (font) {
            DeleteObject(font);
        }
    }
}

// the layer the section lies on has rounded corners of this radius; Mica reaches this far into the client area
int LayerRadius() {
    return Px(8);
}

// the pane opened by hand from the rail of a narrow window
bool g_paneOpened = false;

void Decorate() {
    look::DecorateWindow(g_main, Sidebar::Width(g_dpi) + LayerRadius(), LayerRadius());
}

void Layout() {
    RECT client;
    GetClientRect(g_main, &client);
    // the 48 pixel rail below a window of 1008 pixels, as NavigationView's Auto mode
    RECT window;
    GetWindowRect(g_main, &window);
    bool narrow = window.right - window.left < Px(1008);
    if (!narrow) {
        // a wide window shows the pane anyway: the next narrow one starts as the rail again
        g_paneOpened = false;
    }
    g_sidebar.SetNarrow(narrow);
    if (g_sidebar.SetCompact(narrow && !g_paneOpened)) {
        g_sidebar.SetNarrow(narrow);
        Decorate();
    }
    int sidebar = Sidebar::Width(g_dpi), radius = LayerRadius();
    g_sidebar.Layout(client.bottom);
    g_section.Layout({sidebar + radius, radius, std::max<LONG>(sidebar + radius, client.right), std::max<LONG>(radius, client.bottom)});
    InvalidateRect(g_main, nullptr, FALSE);
}

// Mica under the sidebar, the layer of the section with its rounded corner and its edge
void Paint(HWND hwnd) {
    PAINTSTRUCT paint;
    HDC dc = BeginPaint(hwnd, &paint);
    RECT client;
    GetClientRect(hwnd, &client);
    {
        // only what needs painting goes through the buffer, the shapes are cut to it
        look::Canvas canvas(dc, paint.rcPaint, look::Glass(), look::Color(look::Role::Mica));
        int radius = LayerRadius();
        // past the right and bottom edges, so only the top left corner is rounded
        RECT layer = {Sidebar::Width(g_dpi), 0, client.right + radius, client.bottom + radius};
        canvas.Fill(layer, look::Argb(255, look::Color(look::Role::Layer)), radius);
        canvas.Stroke(layer, look::Argb(255, look::Color(look::Role::LayerStroke)), radius);
    }
    EndPaint(hwnd, &paint);
}

void ShowSection(gen::Section section) {
    g_sidebar.Select(section);
    g_section.Show(section);
}

// the section shown, as it is: not made again when it already shows (a Messages command keeps the open message)
void ShowSectionOnce(gen::Section section) {
    if (g_section.Shown() != section) {
        ShowSection(section);
    }
}

void ShowMainWindow() {
    if (!g_shown) {
        g_shown = true;
        KillTimer(g_main, kShowTimer);
        ShowWindow(g_main, g_showCommand);
        SetFocus(g_sidebar.list());
        return;
    }
    ShowWindow(g_main, IsIconic(g_main) ? SW_RESTORE : SW_SHOW);
    SetForegroundWindow(g_main);
}

// ---- the state ----

const gen::CommandInfo& Info(gen::Command command) {
    for (const gen::CommandInfo& info : gen::kCommands) {
        if (info.id == command) {
            return info;
        }
    }
    return gen::kCommands[0];
}

std::string PreferenceText(const json& value) {
    if (value.is_boolean()) {
        return value.get<bool>() ? "true" : "false";
    }
    return value.is_string() ? value.get<std::string>() : std::string();
}

std::wstring TrayTip() {
    return std::wstring(gen::words::AppName) + L"\n" + StateLabel(g_state.server) + L": " + g_state.detail;
}

SingleFlight g_overviewRequests;
// what the last overview was asked for: the draft, the saved settings and the server's state
std::string g_overviewFor;

// the overview of the draft (or of the running server), one request at a time, asked only when what it depends on
// changed (not for counts or preferences)
void RefreshOverview() {
    if (g_state.version.empty()) {
        return;
    }
    std::string fingerprint = g_state.draft.dump() + g_state.config.dump() + std::to_string(static_cast<int>(g_state.server)) + Narrow(g_state.detail) +
                              Narrow(g_state.restUrl);
    if (fingerprint == g_overviewFor) {
        return;
    }
    g_overviewFor = fingerprint;
    g_overviewRequests.Run([](std::function<void()> done) {
        json params = g_state.Changed() ? json{{"config", g_state.draft}} : json::object();
        TheSidecar().Call("overview", params, [done](const json& result, const std::string& error) {
            if (error.empty() && result != g_state.overview) {
                g_state.overview = result;
                g_state.overviewVersion++;
                g_section.Refresh();
            }
            done();
        });
    });
}

// the sidebar, the section and the notification area icon after the state changed, each only when what it shows did
void StateChanged() {
    g_sidebar.Update(g_state);
    g_section.Refresh();
    RefreshOverview();
    static std::wstring tip;
    if (std::wstring now = TrayTip(); now != tip) {
        tip = now;
        TraySetTip(tip);
    }
}

// the server's state and its line, as the sidecar names them (docs/protocol.md, status)
void ApplyStatus(const json& status) {
    std::string state = JsonString(status, "state");
    g_state.server = state == "running"    ? ServerState::Running
                     : state == "starting" ? ServerState::Starting
                     : state == "failed"   ? ServerState::Failed
                                           : ServerState::Stopped;
    g_state.detail = JsonText(status, "detail");
    g_state.restUrl = JsonText(status, "restUrl");
    StateChanged();
}

void ApplyCounts(const json& counts) {
    if (counts.is_object()) {
        g_state.openSessions = counts.value("openSessions", 0);
        g_state.outboxUnread = counts.value("outboxUnread", 0);
        StateChanged();
    }
}

void ApplyPreferences(const json& preferences) {
    if (!preferences.is_object()) {
        return;
    }
    g_state.preferences = preferences;
    MessagesLookChanged();
    std::string appearance = JsonString(preferences, "appearance");
    look::SetAppearance(appearance == "light" ? look::Appearance::Light : appearance == "dark" ? look::Appearance::Dark : look::Appearance::System);
}

void SetPreferences(const json& changes) {
    TheSidecar().Call("setPreferences", changes, [](const json& result, const std::string& error) {
        if (error.empty()) {
            ApplyPreferences(result);
        } else {
            MessageBoxW(g_main, Widen(error).c_str(), gen::words::AppName, MB_ICONERROR);
        }
    });
}

void OnSidecarEvent(const std::string& name, const json& data) {
    if (name == "status") {
        ApplyStatus(data);
    } else if (name == "counts") {
        ApplyCounts(data);
    } else if (name == "session") {
        ConnectionsSession(data);
    } else if (name == "trace") {
        ConnectionsTrace(data);
    } else if (name == "client") {
        ClientEvent(data);
    } else if (name == "store") {
        MessagesStoreEvent(data);
    } else if (name == "accounts" || name == "accountCounters") {
        AccountsEvent(name, data);
    } else if (name == "log" && JsonString(data, "level") == "error") {
        OutputDebugStringW((L"sidecar: " + JsonText(data, "message") + L"\n").c_str());
    }
}

void Hello() {
    TheSidecar().Call("hello", json::object(), [](const json& result, const std::string& error) {
        if (error.empty() && result.is_object()) {
            g_state.version = JsonString(result, "version");
            // the accounts are no setting of the restart: they change at once (the Accounts section), so they stay out of
            // what the restart bar compares and what Start sends (the sidecar keeps them)
            g_state.config = result.value("config", json::object());
            if (g_state.config.is_object()) {
                g_state.config.erase("users");
                g_state.config.erase("defaultAccount");
            }
            g_state.draft = g_state.config;
            g_state.defaults = result.value("defaults", json::object());
            g_state.quirks = result.value("quirks", json::array());
            ApplyPreferences(result.value("preferences", json::object()));
            ApplyStatus(result.value("status", json::object()));
            ApplyCounts(result.value("counts", json::object()));
        }
        ShowMainWindow();
    });
}

// a start that the sidecar refused, or a sidecar that ended: the state says it could not start, its line why
void Failed(const std::wstring& why) {
    g_state.server = ServerState::Failed;
    g_state.detail = why;
    StateChanged();
}

// starts (or restarts) the server with the draft, which becomes the saved settings
void StartServer() {
    g_state.server = ServerState::Starting;
    StateChanged();
    json config = g_state.draft;
    TheSidecar().Call("start", {{"config", config}}, [config](const json& result, const std::string& error) {
        if (error.empty()) {
            g_state.config = config;
            ApplyStatus(result);
        } else {
            Failed(Widen(error));
        }
    });
}

void StopServer() {
    TheSidecar().Call("stop", json::object(), [](const json& result, const std::string& error) {
        if (error.empty()) {
            ApplyStatus(result);
        } else {
            MessageBoxW(g_main, Widen(error).c_str(), gen::words::AppName, MB_ICONERROR);
        }
    });
}

// ---- the commands ----

// whether the server's state lets a command show (Start, Restart and Stop each show for the state they need), and
// whether it can run now
bool Shown(const gen::CommandInfo& info, bool& enabled) {
    enabled = true;
    std::string needs = info.needs ? info.needs : "";
    if (needs == "stopped") {
        enabled = g_state.server != ServerState::Starting;
        return g_state.server != ServerState::Running;
    }
    if (needs == "running") {
        return g_state.server == ServerState::Running;
    }
    return true;
}

bool SameKey(const gen::Key& a, const gen::Key& b) {
    return a.name && b.name && a.primary == b.primary && a.shift == b.shift && strcmp(a.name, b.name) == 0;
}

// the command a menu item or key means now: Ctrl+R starts a stopped server and restarts a running one, as the table
// gives both the same key
std::optional<gen::Command> Resolve(gen::Command command) {
    const gen::CommandInfo& info = Info(command);
    bool enabled = false;
    if (Shown(info, enabled)) {
        return enabled ? std::optional(command) : std::nullopt;
    }
    for (const gen::CommandInfo& other : gen::kCommands) {
        if (other.id != command && SameKey(other.key, info.key) && Shown(other, enabled) && enabled) {
            return other.id;
        }
    }
    return std::nullopt;
}

// a question with the button of its action and the one that declines it (Cancel, Later), true for the action
bool Ask(HWND owner, const wchar_t* title, const std::wstring& text, const wchar_t* action, const wchar_t* decline, PCWSTR icon) {
    TASKDIALOG_BUTTON buttons[] = {{IDOK, action}, {IDCANCEL, decline}};
    TASKDIALOGCONFIG dialog = {sizeof(dialog)};
    dialog.hwndParent = owner;
    dialog.dwFlags = TDF_POSITION_RELATIVE_TO_WINDOW | TDF_ALLOW_DIALOG_CANCELLATION;
    dialog.pszWindowTitle = gen::words::AppName;
    dialog.pszMainIcon = icon;
    dialog.pszMainInstruction = title;
    dialog.pszContent = text.c_str();
    dialog.cButtons = static_cast<UINT>(std::size(buttons));
    dialog.pButtons = buttons;
    dialog.nDefaultButton = IDOK;
    int pressed = 0;
    return SUCCEEDED(TaskDialogIndirect(&dialog, &pressed, nullptr, nullptr)) && pressed == IDOK;
}

void CheckForUpdates(HWND hwnd) {
    TheSidecar().Call("checkUpdate", json::object(), [hwnd](const json& result, const std::string& error) {
        if (!error.empty()) {
            MessageBoxW(hwnd, Words(gen::words::UpdateFailed, {{L"{error}", Widen(error)}}).c_str(), gen::words::AppName, MB_ICONWARNING);
            return;
        }
        std::wstring current = JsonText(result, "current");
        if (!result.value("newer", false)) {
            MessageBoxW(hwnd, Words(gen::words::UpdateLatest, {{L"{current}", current}}).c_str(), gen::words::AppName, MB_ICONINFORMATION);
            return;
        }
        // the sidecar names the installer of this platform, which updates the app in place
        std::wstring text = Words(gen::words::UpdateAvailable, {{L"{latest}", JsonText(result, "latest")}, {L"{current}", current}});
        if (Ask(hwnd, text.c_str(), L"", gen::words::Download, gen::words::Later, TD_INFORMATION_ICON)) {
            ShellExecuteW(nullptr, L"open", JsonText(result, "download").c_str(), nullptr, nullptr, SW_SHOWNORMAL);
        }
    });
}

void ImportMailboxes(HWND hwnd) {
    std::wstring file = OpenFileDialog(hwnd, Info(gen::Command::ImportMailboxes).label, kJsonFilter);
    // Phase 1 has no account picker: the sidecar imports into the first test account
    if (!file.empty() && Ask(hwnd, gen::words::ImportTitle, Words(gen::words::ImportText, {{L"{account}", L"the first test account"}}),
                             gen::words::ImportAction, gen::words::Cancel, TD_WARNING_ICON)) {
        TheSidecar().Call("importStorage", {{"file", Narrow(file)}}, ErrorReporter(hwnd, gen::words::ImportAction));
    }
}

void ExportMailboxes(HWND hwnd) {
    std::wstring file = SaveFileDialog(hwnd, Info(gen::Command::ExportMailboxes).label, kJsonFilter, L"json", L"mailboxes");
    if (!file.empty()) {
        TheSidecar().Call("exportStorage", {{"file", Narrow(file)}}, ErrorReporter(hwnd, L"Export"));
    }
}

void ResetMailboxes(HWND hwnd) {
    if (Ask(hwnd, gen::words::ResetTitle, gen::words::ResetText, gen::words::ResetAction, gen::words::Cancel, TD_WARNING_ICON)) {
        TheSidecar().Call("reset", json::object(), ErrorReporter(hwnd, gen::words::ResetAction));
    }
}

void ThirdPartyNotices(HWND hwnd) {
    // written next to the exe by the packaging (scripts/notices.mjs), a development build has none
    std::wstring file = ExeDirectory() + L"\\THIRD-PARTY-NOTICES.txt";
    if (GetFileAttributesW(file.c_str()) == INVALID_FILE_ATTRIBUTES) {
        MessageBoxW(hwnd, L"THIRD-PARTY-NOTICES.txt is part of the installed app, this copy has none.", gen::words::AppName, MB_ICONINFORMATION);
    } else {
        ShellExecuteW(nullptr, L"open", file.c_str(), nullptr, nullptr, SW_SHOWNORMAL);
    }
}

void About(HWND hwnd) {
    std::wstring text = std::wstring(gen::words::AppName) + L" " APP_VERSION_W L"\n\n" + gen::words::About;
    MessageBoxW(hwnd, text.c_str(), gen::words::AppName, MB_ICONINFORMATION);
}

// Every command of Windows, in one switch without a default: a command added to the table fails the build (C4062 is
// an error, CMakeLists.txt) until it is handled here
void Run(gen::Command command) {
    switch (command) {
        case gen::Command::StartServer:
        case gen::Command::RestartServer:
            StartServer();
            break;
        case gen::Command::StopServer:
            StopServer();
            break;
        case gen::Command::ImportMailboxes:
            ImportMailboxes(g_main);
            break;
        case gen::Command::ExportMailboxes:
            ExportMailboxes(g_main);
            break;
        case gen::Command::ResetMailboxes:
            ResetMailboxes(g_main);
            break;
        case gen::Command::Quit:
            SendMessageW(g_main, WM_CLOSE, 0, 0);
            break;
        case gen::Command::AppearanceSystem:
        case gen::Command::AppearanceLight:
        case gen::Command::AppearanceDark:
            SetPreferences({{"appearance", Info(command).checkValue}});
            break;
        case gen::Command::MessagesAsSent:
            SetPreferences({{"messagesAsSent", !g_state.preferences.value("messagesAsSent", false)}});
            break;
        case gen::Command::ReadingPaneRight:
        case gen::Command::ReadingPaneBottom:
        case gen::Command::ReadingPaneOff:
            SetPreferences({{"readingPane", Info(command).checkValue}});
            break;
        case gen::Command::ShowFolders:
            SetPreferences({{"showFolders", !g_state.preferences.value("showFolders", true)}});
            break;
        case gen::Command::FocusMessage:
            // Messages opens the selected message in focus mode
            ShowSectionOnce(gen::Section::Messages);
            MessagesFocus();
            break;
        case gen::Command::ShowStructure:
        case gen::Command::ShowSource:
            ShowSectionOnce(gen::Section::Messages);
            MessagesShow(command == gen::Command::ShowSource);
            break;
        case gen::Command::AddAccounts:
        case gen::Command::ImportUsers:
        case gen::Command::ExportUsers:
        case gen::Command::CopyCredentials:
        case gen::Command::MakeDefault:
        case gen::Command::RemoveAccounts:
            // the Accounts table's commands act on its selection
            ShowSectionOnce(gen::Section::Accounts);
            AccountsCommand(command);
            break;
        case gen::Command::CheckUpdates:
            CheckForUpdates(g_main);
            break;
        case gen::Command::ThirdPartyNotices:
            ThirdPartyNotices(g_main);
            break;
        case gen::Command::About:
            About(g_main);
            break;
    }
}

// ---- the menus and keys ----

int CommandId(gen::Command command) {
    return kCommandBase + static_cast<int>(command);
}

UINT VirtualKey(const gen::Key& key) {
    std::string name = key.name;
    if (name == "period") {
        return VK_OEM_PERIOD;
    }
    if (name == "comma") {
        return VK_OEM_COMMA;
    }
    if (name == "Enter") {
        return VK_RETURN;
    }
    if (name.size() > 1 && name[0] == 'F') {
        return VK_F1 + static_cast<UINT>(std::stoi(name.substr(1))) - 1;
    }
    return static_cast<UINT>(toupper(static_cast<unsigned char>(name[0])));
}

// "Ctrl+R", as the menus show a key
std::wstring KeyText(const gen::Key& key) {
    std::string name = key.name;
    std::wstring text = key.primary ? L"Ctrl+" : L"";
    text += key.shift ? L"Shift+" : L"";
    return text + (name == "period" ? L"." : name == "comma" ? L"," : Widen(name));
}

// the label with an access key: the table's (`key`, a letter that begins a word of it) when it has one, else the first
// letter of a word that no other item of the menu has nor keeps for itself (`reserved`), else any free letter
std::wstring AccessKey(const std::wstring& label, std::wstring& used, const std::wstring& reserved, const char* key = nullptr) {
    auto take = [&](size_t at) {
        used += static_cast<wchar_t>(towlower(label[at]));
        return label.substr(0, at) + L"&" + label.substr(at);
    };
    auto taken = [&](size_t at) { return used.find(static_cast<wchar_t>(towlower(label[at]))) != std::wstring::npos; };
    auto wordStart = [&](size_t at) { return at == 0 || label[at - 1] == L' '; };
    for (size_t at = 0; key && at < label.size(); at++) {
        if (towlower(label[at]) == towlower(static_cast<wchar_t>(key[0])) && wordStart(at) && !taken(at)) {
            return take(at);
        }
    }
    auto free = [&](size_t at) { return iswalpha(label[at]) && !taken(at) && reserved.find(static_cast<wchar_t>(towlower(label[at]))) == std::wstring::npos; };
    for (size_t at = 0; at < label.size(); at++) {
        if (wordStart(at) && free(at)) {
            return take(at);
        }
    }
    for (size_t at = 0; at < label.size(); at++) {
        if (free(at)) {
            return take(at);
        }
    }
    return label;
}

// a menu of the menu bar filled with its commands of the table, as the state is now: Start or Restart and Stop, the
// preferences checked. Done each time it opens
void FillMenu(HMENU popup, gen::Menu which) {
    while (GetMenuItemCount(popup) > 0) {
        DeleteMenu(popup, 0, MF_BYPOSITION);
    }
    std::map<HMENU, std::wstring> used;
    // the access keys the table gives the commands of this menu, which no other item takes
    std::wstring reserved;
    for (const gen::CommandInfo& info : gen::kCommands) {
        for (const char* key : {info.accessKey, info.submenuAccessKey}) {
            if (info.menu == which && key) {
                reserved += static_cast<wchar_t>(towlower(static_cast<wchar_t>(key[0])));
            }
        }
    }
    if (which == gen::Menu::View) {
        // the sections that have a key, so the keys can be found: Overview Ctrl+1 to Client Ctrl+4
        for (size_t i = 0; i < std::size(gen::kSections); i++) {
            const gen::SectionInfo& section = gen::kSections[i];
            if (section.key.name) {
                std::wstring text = AccessKey(section.title, used[popup], reserved) + L"\t" + KeyText(section.key);
                AppendMenuW(popup, MF_STRING, static_cast<UINT_PTR>(kSectionBase + static_cast<int>(i)), text.c_str());
            }
        }
        if (GetMenuItemCount(popup) > 0) {
            AppendMenuW(popup, MF_SEPARATOR, 0, nullptr);
        }
    }
    HMENU submenu = nullptr;
    const wchar_t* submenuTitle = nullptr;
    for (const gen::CommandInfo& info : gen::kCommands) {
        bool enabled = false;
        if (info.menu != which || !Shown(info, enabled)) {
            continue;
        }
        HMENU target = popup;
        if (info.submenu) {
            if (!submenu || wcscmp(submenuTitle, info.submenu) != 0) {
                submenu = CreatePopupMenu();
                submenuTitle = info.submenu;
                AppendMenuW(popup, MF_POPUP, reinterpret_cast<UINT_PTR>(submenu),
                            AccessKey(info.submenu, used[popup], reserved, info.submenuAccessKey).c_str());
            }
            target = submenu;
        }
        // the first command after the sections has their separator already
        bool afterSeparator = GetMenuItemCount(target) > 0 &&
                              (GetMenuState(target, static_cast<UINT>(GetMenuItemCount(target) - 1), MF_BYPOSITION) & MF_SEPARATOR);
        if (info.separatorBefore && GetMenuItemCount(target) > 0 && !afterSeparator) {
            AppendMenuW(target, MF_SEPARATOR, 0, nullptr);
        }
        std::wstring text = AccessKey(info.label, used[target], reserved, info.accessKey);
        if (info.key.name) {
            text += L"\t" + KeyText(info.key);
        }
        bool checked = info.checkPreference && PreferenceText(g_state.preferences.value(info.checkPreference, json())) == info.checkValue;
        MENUITEMINFOW item = {sizeof(item)};
        item.fMask = MIIM_ID | MIIM_STRING | MIIM_STATE | MIIM_FTYPE;
        // the choices of one preference are radio items, a preference of its own a check mark
        item.fType = MFT_STRING | (info.submenu && info.checkPreference ? MFT_RADIOCHECK : 0);
        item.fState = (checked ? MFS_CHECKED : 0) | (enabled ? 0 : MFS_DISABLED);
        item.wID = static_cast<UINT>(CommandId(info.id));
        item.dwTypeData = text.data();
        InsertMenuItemW(target, static_cast<UINT>(GetMenuItemCount(target)), TRUE, &item);
    }
}

HMENU BuildMenu() {
    HMENU bar = CreateMenu();
    for (size_t i = 0; i < std::size(kMenus); i++) {
        g_menus[i] = CreatePopupMenu();
        FillMenu(g_menus[i], kMenus[i].menu);
        AppendMenuW(bar, MF_POPUP, reinterpret_cast<UINT_PTR>(g_menus[i]), kMenus[i].title);
    }
    return bar;
}

HACCEL BuildKeys() {
    std::vector<ACCEL> keys;
    auto add = [&](const gen::Key& key, int id) {
        if (!key.name) {
            return;
        }
        // two commands with one key (Start and Restart) are one entry, Resolve picks the one that applies
        for (const ACCEL& known : keys) {
            if (known.key == VirtualKey(key) && (known.fVirt & FCONTROL) == (key.primary ? FCONTROL : 0) &&
                (known.fVirt & FSHIFT) == (key.shift ? FSHIFT : 0)) {
                return;
            }
        }
        BYTE flags = static_cast<BYTE>(FVIRTKEY | (key.primary ? FCONTROL : 0) | (key.shift ? FSHIFT : 0));
        keys.push_back({flags, static_cast<WORD>(VirtualKey(key)), static_cast<WORD>(id)});
    };
    for (size_t i = 0; i < std::size(gen::kSections); i++) {
        add(gen::kSections[i].key, kSectionBase + static_cast<int>(i));
    }
    for (const gen::CommandInfo& info : gen::kCommands) {
        // a command without a menu has its key in its view (Delete in the Accounts table), so text fields keep it
        if (info.menu != gen::Menu::None) {
            add(info.key, CommandId(info.id));
        }
    }
    keys.push_back({FVIRTKEY, VK_F6, IDM_NEXT_PANE});
    keys.push_back({FVIRTKEY | FSHIFT, VK_F6, IDM_NEXT_PANE});
    return CreateAcceleratorTableW(keys.data(), static_cast<int>(keys.size()));
}

// F6: the keyboard from the sidebar to the section and back, with the focus shown
void NextPane() {
    HWND focus = GetFocus();
    bool inSection = focus == g_section.hwnd() || IsChild(g_section.hwnd(), focus);
    // into the section: its first control, not its window (the title)
    HWND first = inSection ? nullptr : GetNextDlgTabItem(g_section.hwnd(), nullptr, FALSE);
    SetFocus(inSection ? g_sidebar.list() : first && IsChild(g_section.hwnd(), first) ? first : g_section.hwnd());
    SendMessageW(g_main, WM_CHANGEUISTATE, MAKEWPARAM(UIS_CLEAR, UISF_HIDEFOCUS), 0);
}

// ---- the notification area ----

// the close button while the server listens: the window goes, the server stays, like a service
void HideToTray() {
    ShowWindow(g_main, SW_HIDE);
    if (!g_trayNoticeShown) {
        g_trayNoticeShown = true;
        TrayBalloon(L"ImapKit Desktop is still running",
                    L"The server keeps listening. Click this icon to open the window, right-click it to stop the server or exit.");
    }
}

void ShowTrayMenu() {
    bool running = g_state.server == ServerState::Running;
    gen::Command toggle = running ? gen::Command::StopServer : gen::Command::StartServer;
    // the letters of Open and Exit taken
    std::wstring used = L"ox";
    int id = TrayMenu(g_main, {{IDM_TRAY_OPEN, L"&Open ImapKit Desktop"},
                               {CommandId(toggle), AccessKey(Info(toggle).label, used, L"")},
                               {0, L""},
                               {CommandId(gen::Command::Quit), L"E&xit"}});
    if (id) {
        SendMessageW(g_main, WM_COMMAND, id, 0);
    }
}

// ---- the window ----

void OnLookChange() {
    if (g_main) {
        look::ThemeScrollHost(g_section.hwnd());
        Decorate();
        RedrawWindow(g_main, nullptr, nullptr, RDW_INVALIDATE | RDW_ERASE | RDW_ALLCHILDREN | RDW_FRAME);
    }
}

void OnCreate(HWND hwnd) {
    g_main = hwnd;
    g_dpi = look::WindowDpi(hwnd);
    // a DPI the test forced, for the test to check
    if (look::ForcedDpi()) {
        SetPropW(hwnd, L"ImapKitDesktopDpi", reinterpret_cast<HANDLE>(static_cast<INT_PTR>(g_dpi)));
    }
    MakeFonts();
    g_sidebar.onSelect = [](gen::Section section) { g_section.Show(section); };
    // the rail's menu button: the pane opens over the narrow window's content width, and folds again
    g_sidebar.onMenu = [] {
        g_paneOpened = !g_paneOpened;
        Layout();
    };
    g_sidebar.onServer = [] { Run(g_state.server == ServerState::Running ? gen::Command::StopServer : gen::Command::StartServer); };
    g_sidebar.Create(hwnd);
    g_section.Create(hwnd);
    ShowSection(gen::Section::Overview);
    look::OnChange(OnLookChange);
    Decorate();
    StateChanged();

    TheSidecar().onEvent = OnSidecarEvent;
    std::wstring error;
    if (!TheSidecar().Start(hwnd, error)) {
        Failed(error);
        ShowMainWindow();
        MessageBoxW(hwnd, error.c_str(), gen::words::AppName, MB_ICONERROR);
    } else {
        Hello();
        SetTimer(hwnd, kShowTimer, kShowDelay, nullptr);
    }

    g_taskbarCreated = RegisterWindowMessageW(L"TaskbarCreated");
    TrayAdd(hwnd, SmallIcon(), TrayTip());
    Layout();
    // no focus ring until the keyboard is used, as Windows 11's own windows
    SendMessageW(hwnd, WM_CHANGEUISTATE, MAKEWPARAM(UIS_SET, UISF_HIDEFOCUS | UISF_HIDEACCEL), 0);
}

void OnDpiChanged(HWND hwnd, UINT dpi, const RECT& suggested) {
    g_dpi = dpi;
    MakeFonts();
    Decorate();
    SetWindowPos(hwnd, nullptr, suggested.left, suggested.top, suggested.right - suggested.left, suggested.bottom - suggested.top,
                 SWP_NOZORDER | SWP_NOACTIVATE);
    Layout();
}

LRESULT CALLBACK MainProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam) {
    // the folders' flyout has the keyboard: the window it belongs to still looks active
    if (message == WM_NCACTIVATE && !wParam && (MessagesFlyoutShown() || AccountPickerShown())) {
        return DefWindowProcW(hwnd, message, TRUE, lParam);
    }
    if (message == g_taskbarCreated && g_taskbarCreated) {
        TrayAdd(hwnd, SmallIcon(), TrayTip());
        return 0;
    }
    switch (message) {
        case WM_CREATE:
            OnCreate(hwnd);
            return 0;
        case WM_SIZE:
            Layout();
            return 0;
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT:
            Paint(hwnd);
            return 0;
        case WM_DPICHANGED:
            // a DPI the test forced stays, whatever screen the window is on
            if (!look::ForcedDpi()) {
                OnDpiChanged(hwnd, HIWORD(wParam), *reinterpret_cast<RECT*>(lParam));
            }
            return 0;
        case WM_GETMINMAXINFO: {
            // 720 by 500 at the least (the sidebar's rows scroll in a lower window)
            RECT least = look::FrameRect(hwnd, 720, 500, 0);
            auto* info = reinterpret_cast<MINMAXINFO*>(lParam);
            info->ptMinTrackSize = {least.right - least.left, least.bottom - least.top};
            return 0;
        }
        case WM_SETTINGCHANGE:
        case WM_SYSCOLORCHANGE:
        case WM_THEMECHANGED:
            // the app mode, the accent, high contrast
            look::Refresh();
            break;
        case WM_ACTIVATE:
            if (LOWORD(wParam) == WA_INACTIVE) {
                HWND focus = GetFocus();
                g_lastFocus = focus && IsChild(hwnd, focus) ? focus : g_lastFocus;
            }
            break;
        case WM_SETFOCUS:
            SetFocus(g_lastFocus && IsWindow(g_lastFocus) ? g_lastFocus : g_sidebar.list());
            return 0;
        case WM_DRAWITEM:
            if (g_sidebar.DrawItem(*reinterpret_cast<DRAWITEMSTRUCT*>(lParam))) {
                return TRUE;
            }
            break;
        case WM_MEASUREITEM:
            if (g_sidebar.MeasureItem(*reinterpret_cast<MEASUREITEMSTRUCT*>(lParam))) {
                return TRUE;
            }
            break;
        case WM_CTLCOLORLISTBOX:
            // nothing at all over Mica, so it shows
            return reinterpret_cast<LRESULT>(look::Glass() ? GetStockObject(BLACK_BRUSH) : look::Brush(look::Role::Mica));
        case WM_INITMENUPOPUP: {
            for (size_t i = 0; i < std::size(kMenus); i++) {
                if (reinterpret_cast<HMENU>(wParam) == g_menus[i]) {
                    FillMenu(g_menus[i], kMenus[i].menu);
                }
            }
            return 0;
        }
        case WM_TIMER:
            KillTimer(hwnd, wParam);
            if (wParam == kShowTimer) {
                ShowMainWindow();
            }
            return 0;
        case WM_SYSCOMMAND:
            // the close button, Alt+F4 and Close window on the taskbar; File > Exit, the tray menu and the installer
            // (taskkill) send WM_CLOSE and quit
            if ((wParam & 0xFFF0) == SC_CLOSE && g_state.server == ServerState::Running) {
                HideToTray();
                return 0;
            }
            break;
        case WM_TRAY:
            if (LOWORD(lParam) == WM_LBUTTONUP) {
                ShowMainWindow();
            } else if (LOWORD(lParam) == WM_RBUTTONUP) {
                ShowTrayMenu();
            }
            return 0;
        case WM_SHOW_APP:
            ShowMainWindow();
            return 0;
        case WM_COMMAND: {
            int id = LOWORD(wParam);
            if (lParam && g_sidebar.Command(id, HIWORD(wParam))) {
                return 0;
            }
            if (id >= kCommandBase && id < kCommandBase + static_cast<int>(std::size(gen::kCommands))) {
                if (auto command = Resolve(static_cast<gen::Command>(id - kCommandBase))) {
                    Run(*command);
                }
            } else if (id >= kSectionBase && id < kSectionBase + static_cast<int>(std::size(gen::kSections))) {
                ShowSection(gen::kSections[id - kSectionBase].id);
                SendMessageW(hwnd, WM_CHANGEUISTATE, MAKEWPARAM(UIS_CLEAR, UISF_HIDEFOCUS), 0);
            } else if (id == IDM_NEXT_PANE) {
                NextPane();
            } else if (id == IDM_TRAY_OPEN) {
                ShowMainWindow();
            }
            return 0;
        }
        case WM_SIDECAR_LINES:
        case WM_SIDECAR_STDERR: {
            std::unique_ptr<std::vector<std::string>> lines(reinterpret_cast<std::vector<std::string>*>(lParam));
            for (const std::string& line : *lines) {
                if (message == WM_SIDECAR_LINES) {
                    TheSidecar().HandleLine(line);
                } else {
                    OutputDebugStringW((L"sidecar: " + Widen(line) + L"\n").c_str());
                }
            }
            return 0;
        }
        case WM_SIDECAR_EXIT:
            if (!g_closing) {
                Failed(L"The sidecar ended with code " + std::to_wstring(wParam) + L".");
            }
            return 0;
        case WM_ENDSESSION:
            // Windows signs out or shuts down: save like on exit, the process ends after this
            if (wParam) {
                g_closing = true;
                TrayRemove();
                TheSidecar().Stop();
            }
            return 0;
        case WM_CLOSE:
            g_closing = true;
            TrayRemove();
            TheSidecar().Stop();
            DestroyWindow(hwnd);
            return 0;
        case WM_DESTROY:
            RemovePropW(hwnd, L"ImapKitDesktopDpi");
            PostQuitMessage(0);
            return 0;
    }
    return DefWindowProcW(hwnd, message, wParam, lParam);
}

}  // namespace

const wchar_t* StateLabel(ServerState state) {
    switch (state) {
        case ServerState::Starting:
            return gen::words::StateStarting;
        case ServerState::Running:
            return gen::words::StateRunning;
        case ServerState::Failed:
            return gen::words::StateFailed;
        case ServerState::Stopped:
            break;
    }
    return gen::words::StateStopped;
}

int BadgeCount(const AppState& state, const char* badge) {
    std::string name = badge ? badge : "";
    return name == "openSessions" ? state.openSessions : name == "outboxUnread" ? state.outboxUnread : 0;
}

const AppState& TheState() {
    return g_state;
}

void EditSetting(const std::string& key, const json& value) {
    const json* now = JsonAt(g_state.draft, key);
    if (now ? *now == value : value.is_null()) {
        return;
    }
    JsonSet(g_state.draft, key, value);
    StateChanged();
}

void DiscardChanges() {
    g_state.draft = g_state.config;
    StateChanged();
}

const gen::CommandInfo& CommandInfoOf(gen::Command command) {
    return Info(command);
}

std::wstring MenuItemWords(const std::wstring& label, std::wstring& used, const char* key) {
    return AccessKey(label, used, L"", key);
}

void OpenSection(gen::Section section) {
    ShowSectionOnce(section);
}

void RunCommand(gen::Command command) {
    Run(command);
}

void ReportError(const std::string& error) {
    MessageBoxW(g_main, Widen(error).c_str(), gen::words::AppName, MB_ICONERROR);
}

HWND MainWindow() {
    return g_main;
}

bool Confirm(const std::wstring& title, const std::wstring& text, const wchar_t* action) {
    return Ask(g_main, title.c_str(), text, action, gen::words::Cancel, TD_WARNING_ICON);
}

// --version: the version on standard output and nothing else, the release boot-tests every package with it. A
// GUI program has no console: its output goes to a redirected stdout (a pipe, ssh), else to the console of the
// command prompt that started it
static int PrintVersion() {
    const std::string text = "ImapKit Desktop " APP_VERSION "\n";
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    if ((out == nullptr || out == INVALID_HANDLE_VALUE) && AttachConsole(ATTACH_PARENT_PROCESS)) {
        out = CreateFileW(L"CONOUT$", GENERIC_WRITE, FILE_SHARE_WRITE, nullptr, OPEN_EXISTING, 0, nullptr);
    }
    if (out == nullptr || out == INVALID_HANDLE_VALUE) {
        return 1;
    }
    DWORD written = 0;
    return WriteFile(out, text.data(), static_cast<DWORD>(text.size()), &written, nullptr) ? 0 : 1;
}

int WINAPI wWinMain(HINSTANCE instance, HINSTANCE, PWSTR, int show) {
    // --data-dir <folder> keeps the settings and mailboxes there instead of %APPDATA%\ImapKitDesktop
    int argc = 0;
    bool version = false;
    if (LPWSTR* argv = CommandLineToArgvW(GetCommandLineW(), &argc)) {
        for (int i = 1; i < argc; i++) {
            if (wcscmp(argv[i], L"--version") == 0) {
                version = true;
            } else if (wcscmp(argv[i], L"--test-dpi") == 0 && i + 1 < argc) {
                // the UI test only: lay out and draw at this DPI (144 is 150 percent) on any desktop
                int forced = _wtoi(argv[i + 1]);
                if (forced >= 96 && forced <= 384) {
                    look::ForceDpi(static_cast<UINT>(forced));
                }
            } else if (wcscmp(argv[i], L"--data-dir") == 0 && i + 1 < argc) {
                TheSidecar().dataDir = argv[i + 1];
            }
        }
        LocalFree(argv);
    }
    if (version) {
        return PrintVersion();
    }
    // one copy per user: a second start shows the running one, which may be in the notification area
    if (HWND running = FindWindowW(kMainClass, nullptr)) {
        DWORD process = 0;
        GetWindowThreadProcessId(running, &process);
        AllowSetForegroundWindow(process);
        PostMessageW(running, WM_SHOW_APP, 0, 0);
        return 0;
    }
    g_showCommand = show;
    // COM for the icons' imaging (WIC), single threaded as WebView2 (the previews of Phase 2) needs it
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    StartAnnotations();
    // GDI+ draws the shapes over Mica (look::Canvas)
    ULONG_PTR gdiplus = 0;
    Gdiplus::GdiplusStartupInput gdiplusInput;
    Gdiplus::GdiplusStartup(&gdiplus, &gdiplusInput, nullptr);
    INITCOMMONCONTROLSEX controls = {sizeof(controls), ICC_STANDARD_CLASSES};
    InitCommonControlsEx(&controls);
    look::Start();

    WNDCLASSEXW wc = {sizeof(wc)};
    wc.lpfnWndProc = MainProc;
    wc.hInstance = instance;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    // 101 is the icon of app.rc
    wc.hIcon = static_cast<HICON>(
        LoadImageW(instance, MAKEINTRESOURCEW(101), IMAGE_ICON, GetSystemMetrics(SM_CXICON), GetSystemMetrics(SM_CYICON), LR_DEFAULTCOLOR));
    wc.hIconSm = SmallIcon();
    wc.lpszClassName = kMainClass;
    RegisterClassExW(&wc);

    // made hidden at the system's place, sized for the DPI of its screen, shown once the sidecar said hello
    HWND hwnd = CreateWindowExW(WS_EX_CONTROLPARENT, kMainClass, gen::words::AppName, WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN, CW_USEDEFAULT, CW_USEDEFAULT,
                                CW_USEDEFAULT, CW_USEDEFAULT, nullptr, BuildMenu(), instance, nullptr);
    UINT dpi = look::WindowDpi(hwnd);
    // 1280 by 800 where that is at most 85 percent of the screen's work area, else 1040 by 700
    MONITORINFO screen = {sizeof(screen)};
    GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTOPRIMARY), &screen);
    int roomWidth = (screen.rcWork.right - screen.rcWork.left) * 85 / 100, roomHeight = (screen.rcWork.bottom - screen.rcWork.top) * 85 / 100;
    bool large = look::Scale(1280, dpi) <= roomWidth && look::Scale(800, dpi) <= roomHeight;
    RECT frame = look::FrameRect(hwnd, large ? 1280 : 1040, large ? 800 : 700, WS_EX_CONTROLPARENT);
    SetWindowPos(hwnd, nullptr, 0, 0, frame.right - frame.left, frame.bottom - frame.top, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);

    HACCEL keys = BuildKeys();
    MSG msg;
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        // Ctrl+1 and Ctrl+2 switch the Structure editor's modes while it has the keyboard, not the sections
        if (MessagesTakeKey(msg)) {
            continue;
        }
        if (TranslateAcceleratorW(hwnd, keys, &msg)) {
            continue;
        }
        if (IsDialogMessageW(hwnd, &msg)) {
            continue;
        }
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }
    Gdiplus::GdiplusShutdown(gdiplus);
    StopAnnotations();
    CoUninitialize();
    return 0;
}
