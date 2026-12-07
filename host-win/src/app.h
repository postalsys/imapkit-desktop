// Shared declarations of ImapKit Desktop: string helpers, the sidecar client, the state the window shows, the
// notification area icon and the parts of the main window
#pragma once

#include <windows.h>
#include <commctrl.h>
#include <windowsx.h>

#include <functional>
#include <map>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include <nlohmann/json.hpp>

#include "generated/ui.h"
#include "look.h"

using json = nlohmann::json;

// posted by the sidecar reader threads, lParam is a std::vector<std::string>* of complete lines that the receiver deletes
constexpr UINT WM_SIDECAR_LINES = WM_APP + 1;
constexpr UINT WM_SIDECAR_STDERR = WM_APP + 2;
// the sidecar process exited, wParam is the exit code
constexpr UINT WM_SIDECAR_EXIT = WM_APP + 3;
// a mouse message on the notification area icon, lParam is the mouse message
constexpr UINT WM_TRAY = WM_APP + 4;
// another start of the app asks the running one to show its window
constexpr UINT WM_SHOW_APP = WM_APP + 5;

// ---- helpers (util.cpp) ----

std::wstring Widen(const std::string& text);
std::string Narrow(const std::wstring& text);
// a json string value as wide text, empty for null or other types
std::wstring JsonText(const json& value, const char* key);
// a json string value, empty for null or other types
std::string JsonString(const json& value, const char* key);
std::wstring GetWindowString(HWND hwnd);
std::wstring ExeDirectory();

// ---- dialogs and the clipboard (dialog.cpp) ----

// the chosen file, empty when cancelled. `filter` is a GetOpenFileName filter ("Name\0*.ext\0")
std::wstring OpenFileDialog(HWND owner, const wchar_t* title, const wchar_t* filter);
// the chosen files, several can be selected
std::vector<std::wstring> OpenFilesDialog(HWND owner, const wchar_t* title, const wchar_t* filter);
// a folder chosen in the folder dialog, empty when cancelled
std::wstring FolderDialog(HWND owner, const wchar_t* title);
std::wstring SaveFileDialog(HWND owner, const wchar_t* title, const wchar_t* filter, const wchar_t* extension, const std::wstring& name);
void CopyToClipboard(HWND owner, const std::wstring& text);
// writes text as UTF-8, false on failure
bool WriteTextFile(const std::wstring& file, const std::wstring& text);

// ---- the sidecar process (sidecar.cpp) ----

class Sidecar {
public:
    using Callback = std::function<void(const json& result, const std::string& error)>;
    using EventHandler = std::function<void(const std::string& name, const json& data)>;

    // starts node with the sidecar script, its output is posted to `notify`
    bool Start(HWND notify, std::wstring& error);
    void Stop();
    // sends a request, the callback runs on the UI thread with the result or an error message
    void Call(const std::string& method, const json& params = json::object(), Callback callback = {});
    // a line of the sidecar output, called on the UI thread
    void HandleLine(const std::string& line);

    EventHandler onEvent;
    // the data directory of the sidecar instead of %APPDATA%\ImapKitDesktop (the --data-dir of the app), e.g. for
    // the UI test and screenshots with demo mailboxes
    std::wstring dataDir;
    // the test account whose mailboxes the GUI shows, every request names it (the sidecar takes the first account
    // when it is empty). Every test account has mailboxes of its own
    std::string account;

private:
    void ReadLoop(HANDLE pipe, UINT message);

    HWND notify_ = nullptr;
    HANDLE process_ = nullptr;
    HANDLE job_ = nullptr;
    HANDLE stdinWrite_ = nullptr;
    std::thread stdoutThread_;
    std::thread stderrThread_;
    std::thread waitThread_;
    int nextId_ = 0;
    std::map<int, Callback> pending_;
};

Sidecar& TheSidecar();
// a callback that shows the error of a failed request in a message box titled "<action> failed"
Sidecar::Callback ErrorReporter(HWND owner, std::wstring action);

// ---- what the window shows of the sidecar (main.cpp) ----

enum class ServerState { Starting, Running, Stopped, Failed };

struct AppState {
    ServerState server = ServerState::Starting;
    // why the server could not start, or why the sidecar ended
    std::wstring error;
    // the last status of the sidecar: running, host, the ports
    json status = json::object();
    json preferences = json::object();
    std::string version;
    // the counts after Connections (open sessions) and Messages (unread mail in the Outbox)
    int openSessions = 0;
    int outboxUnread = 0;
};

// the words of the server's state (gen::words)
const wchar_t* StateLabel(ServerState state);

// ---- the notification area icon (tray.cpp) ----

void TrayAdd(HWND hwnd, HICON icon, const std::wstring& tip);
void TrayRemove();
void TraySetTip(const std::wstring& tip);
void TrayBalloon(const std::wstring& title, const std::wstring& text);
struct TrayItem {
    int id;
    std::wstring text;
};
// shows a menu at the mouse, the chosen id or 0; an item with id 0 is a separator, the first item the default
int TrayMenu(HWND hwnd, const std::vector<TrayItem>& items);

// ---- the icons of shell/icons (icons.cpp) ----

// the coverage of icon `name` (an icon of the tables, e.g. "home") drawn at `size` pixels, empty when it has none
look::AlphaMask IconMask(const char* name, int size);

// ---- the parts of the main window ----

// the fonts of the main window at its DPI: Segoe UI 9 pt, its semibold, and the 20 pt semibold of a section's title
struct Fonts {
    HFONT text = nullptr;
    HFONT semibold = nullptr;
    HFONT title = nullptr;
    UINT dpi = 96;
};

// control ids, also used by the UI test (scripts/ui-e2e.ps1)
enum ControlId {
    IDC_SECTIONS = 301,  // the sidebar's list of sections
    IDC_STATE = 302,     // the server's state: Running, Stopped...
    IDC_DETAIL = 303,    // under it: where IMAP listens, or why the server did not start
    IDC_SERVER = 304,    // Start or Stop
    IDC_SECTION = 400,   // the section on the right
    IDC_TITLE = 401,     // its title
    IDC_SUBTITLE = 402,  // what it is for
    IDC_BODY = 403,      // its content (Phase 1: that it is being built)
};

// The sidebar (sidebar.cpp): the server's state with Start or Stop, then the sections in their groups, drawn as File
// Explorer's navigation pane over Mica. Its controls are children of the main window, which hands it their messages
class Sidebar {
public:
    void Create(HWND parent);
    // the sidebar's width at `dpi`
    static int Width(UINT dpi);
    // the height its content needs at `dpi`, the window's least height
    static int Height(UINT dpi);
    void SetFonts(const Fonts& fonts);
    void Layout(int height);
    void Update(const AppState& state);
    void Select(gen::Section section);
    gen::Section Selected() const { return selected_; }
    HWND list() const { return list_; }
    HWND button() const { return button_; }

    // the main window's messages for the sidebar's controls, true when handled
    bool DrawItem(const DRAWITEMSTRUCT& item);
    bool MeasureItem(MEASUREITEMSTRUCT& item);
    bool Command(int id, int code);

    std::function<void(gen::Section)> onSelect;
    // Start or Stop
    std::function<void()> onServer;

private:
    struct Row {
        bool header;
        // the group of a header, the index in gen::kSections of a section
        size_t index;
    };

    void DrawRow(const DRAWITEMSTRUCT& item);
    void DrawStatus(const DRAWITEMSTRUCT& item);
    void DrawButton(const DRAWITEMSTRUCT& item);
    void LayoutStatus();
    const look::AlphaMask& Icon(size_t section);
    int Px(int pixels) const { return look::Scale(pixels, fonts_.dpi); }
    static LRESULT CALLBACK ListProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR self);
    static LRESULT CALLBACK ButtonProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR self);

    HWND parent_ = nullptr;
    HWND list_ = nullptr;
    HWND state_ = nullptr;
    HWND detail_ = nullptr;
    HWND button_ = nullptr;
    Fonts fonts_;
    std::vector<Row> rows_;
    int hot_ = -1;
    bool buttonHot_ = false;
    // whether the mouse gave the list or the button the keyboard focus: no focus ring then
    bool listPointer_ = false;
    bool buttonPointer_ = false;
    int selectedRow_ = -1;
    gen::Section selected_ = gen::Section::Overview;
    ServerState server_ = ServerState::Starting;
    int counts_[2] = {};
    // the icons at the size of the current DPI, by section
    std::vector<look::AlphaMask> icons_;
    int iconSize_ = 0;
};

// The selected section (section.cpp): its title, what it is for, and its content on the layer over Mica
class SectionView {
public:
    void Create(HWND parent);
    void SetFonts(const Fonts& fonts);
    void Show(gen::Section section);
    void Layout(const RECT& area);
    HWND hwnd() const { return hwnd_; }

private:
    void LayoutChildren();
    int Px(int pixels) const { return look::Scale(pixels, fonts_.dpi); }
    static LRESULT CALLBACK Proc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam);

    HWND hwnd_ = nullptr;
    HWND title_ = nullptr;
    HWND subtitle_ = nullptr;
    HWND body_ = nullptr;
    Fonts fonts_;
};
