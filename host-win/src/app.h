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
// the value at a dotted path of the settings (`limits.appendLimit`), nullptr when it is missing or null
const json* JsonAt(const json& root, const std::string& path);
// sets the value at a dotted path, making the levels on the way
void JsonSet(json& root, const std::string& path, const json& value);
// a JSON value as words: a string as it is, anything else as JSON
std::wstring JsonWords(const json& value);
void CopyToClipboard(HWND owner, const std::wstring& text);

// ---- screen readers (util.cpp): what UI Automation and MSAA read of a control, through Dynamic Annotation ----

// the annotation service of the UI thread: made after COM starts, let go before it stops (wWinMain)
void StartAnnotations();
void StopAnnotations();

// a control's name, for one without a label before it (a field with only a placeholder, a list, a drop-down)
void AccessibleName(HWND control, const std::wstring& name);
// a list box row's name (its count after its words)
void AccessibleRowName(HWND list, int row, const std::wstring& name);
// an item of a segmented control: a page tab (once, when it is made), and whether it is the selected one (when that
// changes)
void AccessibleTab(HWND control);
void AccessibleSelected(HWND control, bool selected);
// a region with a name (a pane of its own a user tabs to), read as a group
void AccessibleGroup(HWND control, const std::wstring& name);
// "1 session", "2 sessions"
std::wstring Plural(long long count, const wchar_t* word);
// a rich edit draws points and twips at its window's own DPI: a font size (half points) and pixels of the app's DPI
// (look::WindowDpi, which the UI test may force) in its units
int RichHalfPoints(HWND edit, int halfPoints);
int RichTwips(HWND edit, int pixels);
// `text` with each {name} of `values` filled in
std::wstring Words(std::wstring text, std::initializer_list<std::pair<const wchar_t*, std::wstring>> values);
// text in an RTF document, and a color of its color table
std::string Rtf(const std::wstring& text);
std::string RtfColor(COLORREF color);
// "2026-12-07T11:05:00.123Z" in local time, false when it is not such a date
bool IsoToLocal(const std::string& iso, SYSTEMTIME& local);
// a size as Explorer writes it (StrFormatByteSizeW): 298 bytes, 1.95 KB
std::wstring SizeText(long long bytes);
// a rich edit's words replaced with an RTF document: it follows its newest line while the reader is at the end, else
// it keeps the reader's place
void ShowRtf(HWND edit, const std::string& rtf);
// RTF added at the end, the same way
void AppendRtf(HWND edit, const std::string& rtf);
// writes text as UTF-8, false on failure
bool WriteTextFile(const std::wstring& file, const std::wstring& text);

// one request at a time: asked again while one is out, it runs once more after the answer, with the latest request
class SingleFlight {
public:
    // `request` starts the work and calls the function it is given once the answer came
    void Run(std::function<void(std::function<void()> done)> request) {
        if (busy_) {
            next_ = std::move(request);
            return;
        }
        busy_ = true;
        request([this] {
            busy_ = false;
            if (next_) {
                auto again = std::move(next_);
                next_ = nullptr;
                Run(std::move(again));
            }
        });
    }

private:
    bool busy_ = false;
    std::function<void(std::function<void()>)> next_;
};

// ---- file dialogs (dialog.cpp) ----

// the chosen file, empty when cancelled. `filter` is a GetOpenFileName filter ("Name\0*.ext\0")
std::wstring OpenFileDialog(HWND owner, const wchar_t* title, const wchar_t* filter);
std::wstring SaveFileDialog(HWND owner, const wchar_t* title, const wchar_t* filter, const wchar_t* extension, const std::wstring& name);
// the chosen files, several can be selected
std::vector<std::wstring> OpenFilesDialog(HWND owner, const wchar_t* title, const wchar_t* filter);
// a folder chosen in the folder dialog, empty when cancelled
std::wstring FolderDialog(HWND owner, const wchar_t* title);

// a field of EditDialog: its label, the key of its value, and the choices of a drop-down (value, words) instead of a
// text field
struct EditorField {
    std::wstring label;
    std::string key;
    std::vector<std::pair<std::string, std::wstring>> choices;
    // a text of several lines (the text of a new message)
    bool multiline = false;
    // a check box with the label as its words (its value true or false), and a field of digits only
    bool toggle = false;
    bool number = false;
    // a quiet line under the control that says what it does
    std::wstring note;
    // whether the control can be used with the other values (null: always)
    std::function<bool(const json&)> enabled;
    // what screen readers call a control without a label (else its label)
    std::wstring accessibleName;
};
// what a form shows under its fields for its values, asked as they change (Add several's first and last name): `show`
// takes the words and what is wrong (which keeps OK off), empty when all is well
using EditorPreview = std::function<void(const json& values, std::function<void(const std::wstring& text, const std::wstring& problem)> show)>;
// a modal form over `owner` with a field each: OK checks the values with `check`, which answers what is wrong (the
// form stays open and says it) or nothing; true and the values when they were accepted (editor.cpp)
bool EditDialog(HWND owner, const std::wstring& title, const std::vector<EditorField>& fields, json& values,
                const std::function<std::wstring(const json&)>& check, const wchar_t* accept = L"OK", int width = 420, const std::wstring& note = L"",
                const EditorPreview& preview = {});
// a question in the app's own dialog (as EditDialog's, following the look), for an action that is for good: the title
// in its caption, the words, the action and Cancel, which is the default for Enter and Esc; true for the action
bool ConfirmDialog(HWND owner, const std::wstring& title, const std::wstring& text, const wchar_t* action);
// a question with the button of its action and Cancel, true for the action (main.cpp)
bool Confirm(const std::wstring& title, const std::wstring& text, const wchar_t* action);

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

using look::ServerState;

struct AppState {
    ServerState server = ServerState::Starting;
    // the line under the state: where IMAP listens, why the server could not start (or the sidecar ended), or that
    // nothing listens (the sidecar's status.detail)
    std::wstring detail;
    json preferences = json::object();
    std::string version;
    // the saved settings, the ones the user has changed (applied with Restart, the restart bar), the defaults (Restore
    // defaults) and ImapKit's quirk presets
    json config = json::object();
    json draft = json::object();
    json defaults = json::object();
    json quirks = json::array();
    // where the server listens and what to enter in an email client (the overview method)
    json overview;
    // counts the overviews that came, so a view can tell a new one without comparing it
    unsigned overviewVersion = 0;
    // where the REST API listens (status.restUrl), empty while it does not
    std::wstring restUrl;
    bool Changed() const { return draft != config; }
    // the counts after Connections (open sessions) and Messages (unread mail in the Outbox)
    int openSessions = 0;
    int outboxUnread = 0;
};

// the words of the server's state (gen::words)
const wchar_t* StateLabel(ServerState state);
// the count a sidebar row shows after its title, by the name of its badge (gen::SectionInfo::badge), 0 for none
int BadgeCount(const AppState& state, const char* badge);

// what the sections ask of the app (main.cpp)
const AppState& TheState();
// a setting changed in a form: the draft keeps it until Restart
void EditSetting(const std::string& key, const json& value);
void DiscardChanges();
// a command of the tables (gen::kCommands)
const gen::CommandInfo& CommandInfoOf(gen::Command command);
// a menu item's words with an access key: `key` when a word starts with it, else the first free letter of a word, else
// any free one; `used` gathers the letters the menu took
std::wstring MenuItemWords(const std::wstring& label, std::wstring& used, const char* key = nullptr);
// shows a section (the Overview's Show accounts link)
void OpenSection(gen::Section section);
void RunCommand(gen::Command command);
// a failed request in a message box
void ReportError(const std::string& error);
HWND MainWindow();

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
// the same, made once for each name and size
const look::AlphaMask& CachedIcon(const std::string& name, int size);

// ---- the parts of the main window ----

// the fonts of the main window at its DPI: Segoe UI 9 pt, its semibold, and the 20 pt semibold of a section's title
struct Fonts {
    HFONT text = nullptr;
    HFONT semibold = nullptr;
    HFONT title = nullptr;
    // the sections' forms: rows' titles and controls (Segoe UI 10.5 pt), the groups' headings, the protocol log
    HFONT body = nullptr;
    HFONT heading = nullptr;
    HFONT mono = nullptr;
    UINT dpi = 96;
};

// ---- the controls of the sections (controls.cpp) ----

namespace ui {
// WinUI's button, owner-drawn: standard or accent
HWND Button(HWND parent, const std::wstring& text, int id, look::ButtonKind kind = look::ButtonKind::Standard);
// WinUI's toggle switch: a check box the app paints; `name` is what screen readers read
HWND Switch(HWND parent, const std::wstring& name, int id);
// WinUI's check box with its words after it, and the width it needs
HWND CheckBox(HWND parent, const std::wstring& text, int id);
// a control's tooltip
void Tip(HWND control, const std::wstring& text);
// a drop-down's WM_MEASUREITEM and WM_DRAWITEM (its list's rows), for the window it lies in; true when handled
bool MeasureChoice(MEASUREITEMSTRUCT& item, HWND parent);
bool DrawChoiceItem(const DRAWITEMSTRUCT& item);
int CheckBoxWidth(HWND box);
// a text field without a frame, its window draws the frame around it (FieldFrame)
HWND Field(HWND parent, int id, DWORD style = 0);
// a field's placeholder and its name for screen readers together: the placeholder's words, or `name` when the field
// has a name of its own (its row's title)
void Placeholder(HWND field, const std::wstring& text, const std::wstring& name = L"");
HWND Label(HWND parent, const std::wstring& text, int id, DWORD style = SS_LEFT);
HWND Choice(HWND parent, int id);
bool IsButton(HWND control);
// a toolbar's button: its icon (of shell/icons) only, `name` is its tooltip and what screen readers read
HWND IconButton(HWND parent, const char* icon, const std::wstring& name, int id);
// a search field (made by Field): its placeholder, the search glyph at its right and a clear button while it has
// words, as WinUI's AutoSuggestBox
void SearchField(HWND field, const std::wstring& placeholder, const std::wstring& name = L"");
// a 12 pixel glyph of shell/icons (or the app's) before a button's words
void SetLeadingIcon(HWND button, const char* icon);
// changes the icon and the name of an icon button (a toggle that says what a click does)
void SetIcon(HWND button, const char* icon, const std::wstring& name);
// the button becomes the primary action (accent) or a standard one
void SetButtonKind(HWND button, look::ButtonKind kind);
// a button's width for its words, and the height of every button, with the room of the focus ring
int ButtonWidth(HWND button);
// the width of a button (not an icon button) with `text` in `font` at `dpi`, with a leading glyph or without
int ButtonWidthFor(const std::wstring& text, HFONT font, UINT dpi, bool lead = false);
int ButtonHeight(UINT dpi);
int RingSpace(UINT dpi);
// WM_DRAWITEM of a button made by Button, false for other controls
bool DrawButton(const DRAWITEMSTRUCT& item);
// the frame of a text field, a few pixels around it, painted by the window it lies on
void FieldFrame(look::Canvas& canvas, HWND field, HWND parent);
}  // namespace ui

// control ids, also used by the UI test (scripts/ui-e2e.ps1)
enum ControlId {
    IDC_SECTIONS = 301,  // the sidebar's list of sections
    IDC_STATE = 302,     // the server's state: Running, Stopped...
    IDC_DETAIL = 303,    // under it: where IMAP listens, or why the server did not start
    IDC_SERVER = 304,    // Start or Stop
    IDC_RAIL_MENU = 305,  // in a narrow window: opens the pane, and folds it into the rail again
    IDC_SECTION = 400,   // the section on the right
    IDC_TITLE = 401,     // its title
    IDC_SUBTITLE = 402,  // what it is for
    IDC_RESTART = 410,   // the restart bar's Restart
    IDC_DISCARD = 411,   // and Discard
    IDC_BAR_TEXT = 412,  // its words
    IDC_SESSIONS = 420,  // Connections: the sessions
    IDC_LOG = 421,       // the protocol log
    IDC_COUNTERS = 422,  // the IMAP counters
    IDC_CLIENT_PRESET = 440,   // Client: the server to connect to
    IDC_CLIENT_COMMAND = 441,  // the command line
    IDC_CLIENT_SESSION = 442,  // the session
    IDC_CLIENT_STATE = 443,    // Connected to ... or Not connected
    IDC_CLIENT_CONNECT = 444,  // Connect or Disconnect
    IDC_CLIENT_SEND = 445,     // Send
    IDC_CLIENT_HOST = 446,
    IDC_CLIENT_PORT = 447,
    IDC_CLIENT_TLS = 448,
    IDC_MSG_HEADERS = 455,   // Messages, Structure: the header fields
    IDC_MSG_VIEW = 457,      // the reading pane's switcher: Message, Structure, Source (457 to 459)
    IDC_MSG_ACCOUNT = 460,   // Messages: the account
    IDC_MSG_FOLDERS = 461,   // its folders and the Outbox
    IDC_MSG_LIST = 462,      // the messages of the folder
    IDC_MSG_SEARCH = 463,    // the search over them
    IDC_MSG_SORT = 464,      // the order of the list
    IDC_MSG_TITLE = 465,     // the folder's name and its counts
    IDC_MSG_COMPOSE = 470,   // the toolbar: New message
    IDC_MSG_IMPORT = 471,    // Import .eml files
    IDC_MSG_DELETE = 472,    // Delete
    IDC_MSG_READ = 473,      // Mark as read or unread
    IDC_MSG_FLAG = 474,      // Flag or unflag
    IDC_MSG_MOVE = 475,      // Move to
    IDC_MSG_SAVE = 476,      // Save as .eml
    IDC_MSG_PICKER = 466,    // the folders folded: "testuser · Inbox" over the list
    IDC_MSG_BACK = 467,      // the reading pane's bar: back to the list (one pane, focus mode)
    IDC_MSG_PREV = 468,      // focus mode: the message before, and after
    IDC_MSG_NEXT = 469,
    IDC_MSG_FOCUS = 479,     // focus on the message, or back from it
    IDC_MSG_POSITION = 487,  // focus mode: "3 of 12"
    IDC_MSG_WRAP = 488,      // Source: Wrap lines
    IDC_MSG_FROM = 480,      // the reading pane: the sender
    IDC_MSG_SUBJECT = 481,   // the subject
    IDC_MSG_DETAILS = 482,   // To, Cc, Date and the SMTP envelope
    IDC_MSG_EMPTY = 483,     // No message selected
    IDC_MSG_REMOTE = 484,    // Pictures from the internet are blocked.
    IDC_MSG_PICTURES = 485,  // Show pictures
    IDC_MSG_SAVE_ALL = 486,  // Save all attachments
    IDC_MSG_ATTACHMENT = 490,  // the first attachment's button, the others after it
    // Messages, Structure: the editor (structure_editor.cpp)
    IDC_STRUCT_OUTLINE_TAB = 900,  // the modes: Outline, Wire, and the Headers tab
    IDC_STRUCT_WIRE_TAB = 901,
    IDC_STRUCT_HEADERS_TAB = 902,
    IDC_STRUCT_HINTS = 903,     // Wire: the hints on or off
    IDC_STRUCT_EXPAND = 904,    // Expand all
    IDC_STRUCT_COLLAPSE = 905,  // Collapse all
    IDC_STRUCT_COPY = 906,      // Copy BODYSTRUCTURE
    IDC_STRUCT_FILTER = 907,    // the filter by type, file name or Content-ID
    IDC_STRUCT_PROBLEMS = 908,  // "2 warnings, 1 info": opens the Problems list
    IDC_STRUCT_OUTLINE = 909,   // Outline: a row per part (its words what screen readers read)
    IDC_STRUCT_WIRE = 910,      // Wire: a row per laid out line, its words without the hints
    IDC_STRUCT_INSPECTOR_TITLE = 911,  // the inspector: the part
    IDC_STRUCT_INSPECTOR_CLOSE = 912,
    IDC_STRUCT_FETCH = 913,       // its FETCH names (913 to 916)
    IDC_STRUCT_FETCH_COPY = 917,  // and their Copy (917 to 920)
    IDC_STRUCT_COMMAND = 921,     // the ready command
    IDC_STRUCT_COMMAND_COPY = 922,
    IDC_STRUCT_RAW = 923,      // Raw or Decoded
    IDC_STRUCT_DECODED = 924,
    IDC_STRUCT_PART_INFO = 925,  // what was read: BINARY[1.2], its size, its charset or the picture's size
    IDC_STRUCT_CONTENT = 926,    // the content as text or hex rows
    IDC_STRUCT_IMAGE = 927,      // the content as a picture, its words "Picture, 1 x 1 px"
    IDC_STRUCT_PROBLEM_LIST = 928,  // the part's problems
    IDC_STRUCT_NO_MATCH = 929,      // No parts match the filter.
    IDC_STRUCT_PROBLEM_ROWS = 930,  // the Problems list: a row per problem, a click selects its part
    IDC_ACC_LIST = 600,     // Accounts: the table
    IDC_ACC_SEARCH = 601,   // the search by user name
    IDC_ACC_COUNT = 602,    // "1,000 accounts", "12 of 1,000 accounts"
    IDC_ACC_ADD = 603,      // Add...
    IDC_ACC_REMOVE = 604,   // Remove
    IDC_ACC_MORE = 605,     // More: the menu of Add several, Import, Export, Copy credentials, Make default
    IDC_ACC_PICKER_SEARCH = 610,  // Messages' account picker: its search
    IDC_ACC_PICKER_LIST = 611,    // and the accounts
    IDC_FIRST_DYNAMIC = 1000,  // the controls of the forms, numbered as they are made
};

// The sidebar (sidebar.cpp): the server's state with Start or Stop, then the sections in their groups, drawn as File
// Explorer's navigation pane over Mica. Its controls are children of the main window, which hands it their messages
class Sidebar {
public:
    void Create(HWND parent);
    // the sidebar's width at `dpi`, the compact one's in a narrow window
    static int Width(UINT dpi);
    // compact, as NavigationView below 1000 pixels: the icons of the sections, the state's dot, Start or Stop as an
    // icon; true when it changed
    bool SetCompact(bool compact);
    static bool Compact();
    // the window is narrow: the menu button shows, which opens the pane or folds it into the rail
    void SetNarrow(bool narrow);
    std::function<void()> onMenu;
    // the height its content needs at `dpi`, the window's least height
    static int Height(UINT dpi);
    void SetFonts(const Fonts& fonts);
    void Layout(int height);
    void Update(const AppState& state);
    void Select(gen::Section section);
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
    // a row's height: an item or a group's title, the rail's tighter
    int RowHeight(size_t row) const;
    void DrawRowWords(look::Canvas& canvas, const Row& row, const RECT& pill, int iconLeft);
    void DrawStatus(const DRAWITEMSTRUCT& item);
    void DrawButton(const DRAWITEMSTRUCT& item);
    void LayoutStatus();
    const look::AlphaMask& Icon(size_t section);
    // the row of a section
    int RowOf(gen::Section section) const;
    void InvalidateRow(int row);
    int Px(int pixels) const { return look::Scale(pixels, fonts_.dpi); }
    static LRESULT CALLBACK ListProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR self);
    static LRESULT CALLBACK ButtonProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR self);

    HWND parent_ = nullptr;
    HWND list_ = nullptr;
    HWND state_ = nullptr;
    HWND detail_ = nullptr;
    HWND button_ = nullptr;
    HWND menu_ = nullptr;
    bool narrow_ = false;
    Fonts fonts_;
    std::vector<Row> rows_;
    int hot_ = -1;
    bool buttonHot_ = false;
    // whether the mouse gave the list or the button the keyboard focus: no focus ring then
    bool listPointer_ = false;
    bool buttonPointer_ = false;
    int selectedRow_ = -1;
    // what the sidebar shows of the state, drawn again only when it changes
    AppState shown_;
    // the icons at the size of the current DPI, by section
    std::vector<look::AlphaMask> icons_;
    int iconSize_ = 0;
};

class FullView;

// The selected section (section.cpp): the restart bar while the settings changed, its title, what it is for, and its
// content on the layer: the settings forms (sections.cpp builds them into it), Connections, or that it is being built.
// The forms are groups of rows on cards, as Windows 11 Settings shows settings
class SectionView {
public:
    // a row of a card: its title, a line under it, its controls on the right; a heading inside the card, or a note
    // Category: a heading above a card of its own, the rows after it lie on that card
    enum class RowKind { Normal, Heading, Note, Category };
    struct Row {
        RowKind kind = RowKind::Normal;
        HWND title = nullptr;
        HWND description = nullptr;
        // a name in monospace that starts the description (a quirk's), dim
        HWND code = nullptr;
        std::vector<HWND> controls;
        // shows the draft's values again (the rows of the settings table)
        std::function<void()> refresh;
        // the title in the headings' font (the server's state)
        bool strong = false;
        int top = 0;
    };
    // a group: its heading with buttons beside it, a line under it, and its rows on a card. A group with `build` makes
    // its rows again whenever `signature` gives something else
    struct Group {
        HWND heading = nullptr;
        HWND description = nullptr;
        std::vector<HWND> accessory;
        std::vector<Row> rows;
        std::function<std::string()> signature;
        std::function<void(Group&)> build;
        std::string built;
        // its cards: one, or one a category
        std::vector<RECT> cards;
    };

    void Create(HWND parent);
    void SetFonts(const Fonts& fonts);
    void Show(gen::Section section);
    gen::Section Shown() const { return section_; }
    void Layout(const RECT& area);
    // the state changed: the rows show it, the groups whose data changed are made again (once the messages before it
    // are done, so no control goes away while it is handling a click)
    void Refresh();
    HWND hwnd() const { return hwnd_; }
    const Fonts& fonts() const { return fonts_; }

    // for the builders (sections.cpp)
    Group& AddGroup(const std::wstring& title, const std::wstring& description);
    // a control id whose notifications go to `handler` with their code
    int Handle(std::function<void(int code)> handler);
    // a row of `group` with its title, its line and its controls (made with this window as their parent)
    Row& AddRow(Group& group, RowKind kind, const std::wstring& title, const std::wstring& description, std::vector<HWND> controls);
    // the width a control takes in a row, at 96 DPI; buttons and labels measure themselves
    void SetWidth(HWND control, int width);
    // a width for a heading line's field: the width the other controls leave
    static constexpr int kFill = -1;
    // the color a label's words are drawn in
    void SetInk(HWND label, look::Role role);
    // a name in monospace that starts the row's description, dim (a quirk's preset name)
    void SetCode(Row& row, const std::wstring& code);
    // the rows' words changed in place: laid out again with the next refresh
    void RequestLayout() { relayout_ = true; }
    // a group without the words of its heading (its controls stay on the heading's line)
    void DropHeading(Group& group);
    // asks the sidecar, the reply goes to `done` while the section shows; then the section is refreshed
    void Ask(const std::string& method, const json& params, std::function<void(const json&)> done);
    // data the custom groups asked the sidecar for (accounts, extensions, oauthView), kept while the section shows
    json cache = json::object();

private:
    void Clear();
    void DestroyRows(Group& group);
    void LayoutChildren();
    // the parts of LayoutChildren: the restart bar, a group's heading line, a row; the bottom of what they placed
    struct Placer;
    int LayoutRestartBar(Placer& placer, int left, int width, int top);
    int LayoutGroupHeading(Placer& placer, Group& group, int left, int width, int y);
    int LayoutRow(Placer& placer, Row& row, int left, int width, int y);
    void PlaceControl(Placer& placer, HWND control, int x, int middle, int width);
    // a label's height for its words at a width, measured once (scrolling moves the controls without measuring)
    int TextHeightOf(HWND label, int width);
    void Paint(HDC dc, const RECT& area);
    void Scroll(int to);
    void EnsureVisible(HWND control);
    LRESULT ControlColor(UINT message, HDC dc, HWND control);
    int Px(int pixels) const { return look::Scale(pixels, fonts_.dpi); }
    int WidthOf(HWND control) const;
    static LRESULT CALLBACK Proc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam);

    HWND hwnd_ = nullptr;
    HWND title_ = nullptr;
    HWND subtitle_ = nullptr;
    HWND barText_ = nullptr;
    HWND restart_ = nullptr;
    HWND discard_ = nullptr;
    RECT bar_ = {};
    Fonts fonts_;
    gen::Section section_ = gen::Section::Overview;
    std::vector<std::unique_ptr<Group>> groups_;
    std::map<int, std::function<void(int)>> handlers_;
    std::map<HWND, int> widths_;
    std::map<HWND, look::Role> inks_;
    std::vector<HWND> fields_;
    // Connections and Client fill the section instead of a form
    std::unique_ptr<FullView> full_;
    int nextId_ = IDC_FIRST_DYNAMIC;
    int scroll_ = 0;
    int contentHeight_ = 0;
    bool refreshPosted_ = false;
    // the restart bar as the last layout showed it
    bool barShown_ = false;
    // a group changed its rows' words in place: the next refresh lays the section out again
    bool relayout_ = false;
    // the measured heights of labels: (label, width) to (words, height)
    std::map<std::pair<HWND, int>, std::pair<std::wstring, int>> heights_;
    // which Show the replies of Ask belong to
    int generation_ = 0;
};

// builds the content of a section into the view: its forms from gen::kPages, the custom groups (sections.cpp); false
// for a section without forms
bool BuildSection(SectionView& view, gen::Section section);

// ---- Connections (connections.cpp) ----

// the sessions and the protocol log, fed by the sidecar's session and trace events, kept while other sections show
void ConnectionsSession(const json& data);
void ConnectionsTrace(const json& data);

// A section that fills the content area under its title instead of a form: its controls lie on the section's window,
// which hands it their messages and paints the cards and fields it names
class FullView {
public:
    virtual ~FullView() = default;
    virtual void Layout(const RECT& area) = 0;
    virtual void SetFonts(const Fonts& fonts) = 0;
    // the store or the look changed
    virtual void Refresh() = 0;
    virtual bool Command(int id, int code) = 0;
    virtual bool Notify(NMHDR* /*header*/, LRESULT& /*result*/) { return false; }
    virtual std::vector<RECT> Cards() const = 0;
    virtual std::vector<HWND> Fields() const = 0;
    // what it draws itself over the cards (lines between panes, an InfoBar), and where its labels lie on an InfoBar
    virtual void Paint(look::Canvas& /*canvas*/) {}
    virtual bool OnNote(HWND /*label*/) const { return false; }
    // its labels in the quiet color
    virtual bool Quiet(HWND /*label*/) const { return false; }
    // its toolbar on the section's title row, right of the title (`row`); the width it needs
    virtual void LayoutTitleRow(const RECT& /*row*/) {}
    // the mouse over the section window outside its controls (dividers to drag): true when handled
    virtual bool Mouse(UINT /*message*/, POINT /*at*/) { return false; }
    // WM_MEASUREITEM of its owner-drawn controls
    virtual bool MeasureItem(MEASUREITEMSTRUCT& /*item*/) { return false; }
    // a key the section window gets (Esc, the arrows in focus mode): true when handled
    virtual bool Key(UINT /*key*/) { return false; }
    // the section's line under its title shows (Accounts), else the view starts under the title
    virtual bool Subtitle() const { return false; }
};

class ConnectionsView : public FullView {
public:
    ConnectionsView(HWND parent, const Fonts& fonts);
    ~ConnectionsView() override;
    void Layout(const RECT& area) override;
    void SetFonts(const Fonts& fonts) override;
    // the store or the look changed: the list and the log again
    void Refresh() override;
    bool Command(int id, int code) override;
    bool Notify(NMHDR* header, LRESULT& result) override;
    // the cards the list and the log lie on, and the fields
    // the IMAP counters asked for again (a session opened or closed)
    void RefreshCounters();
    std::vector<RECT> Cards() const override;
    std::vector<HWND> Fields() const override;

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

// ---- Messages (messages.cpp) ----

// a store event of the sidecar: the open Messages section refreshes what changed
void MessagesStoreEvent(const json& data);
// the preference that shows messages as sent changed, or the layout's (readingPane, showFolders)
void MessagesLookChanged();
// View > Focus on message: the selected message in focus mode
void MessagesFocus();
// whether the folders' flyout shows: the main window's frame stays active while it has the keyboard
bool MessagesFlyoutShown();
// View > Show structure, Show source: the reading pane switched to them
void MessagesShow(bool source);

class MessagesView : public FullView {
public:
    MessagesView(HWND parent, const Fonts& fonts);
    ~MessagesView() override;
    void Layout(const RECT& area) override;
    void SetFonts(const Fonts& fonts) override;
    void Refresh() override;
    bool Command(int id, int code) override;
    bool Notify(NMHDR* header, LRESULT& result) override;
    std::vector<RECT> Cards() const override;
    std::vector<HWND> Fields() const override;
    void Paint(look::Canvas& canvas) override;
    bool OnNote(HWND label) const override;
    bool Quiet(HWND label) const override;
    // New message and Import on the title row
    void LayoutTitleRow(const RECT& row) override;
    // the dividers between the panes, dragged
    bool Mouse(UINT message, POINT at) override;
    // Esc, the arrows of focus mode, Ctrl+[
    bool Key(UINT key) override;
    bool MeasureItem(MEASUREITEMSTRUCT& item) override;
    // WM_DRAWITEM and WM_MEASUREITEM of its lists, true when handled
    bool DrawItem(const DRAWITEMSTRUCT& item);

    struct Impl;

private:
    friend void MessagesStoreEvent(const json& data);
    friend void MessagesLookChanged();
    friend void MessagesFocus();
    friend void MessagesShow(bool source);
    friend bool MessagesTakeKey(const MSG& msg);
    std::unique_ptr<Impl> impl_;
};

// ---- Structure of a message (structure_editor.cpp) ----

// a key for the Structure editor that the main window's shortcuts would take (Ctrl+1, Ctrl+2); true when it took it
bool MessagesTakeKey(const MSG& msg);

// ---- Accounts (accounts.cpp) ----

// an account of the sidecar's accountList: `messages` is -1 for one whose mailboxes are not opened yet
struct AccountRow {
    std::string user;
    // the user name as words, and in lower case for the search
    std::wstring name, lower, password;
    long long messages = -1;
    long long sessions = 0;
    // its place in the natural order of the names (user2 before user10)
    int rank = 0;
};
// the accounts whose user name holds `text` (case ignored), all of them for none: indexes into AccountList()
std::vector<size_t> MatchingAccounts(const std::wstring& text);
// the test accounts in the order of the settings, as the sidecar listed them last, and the default one; asked once
// something wants them (LoadAccountList) and again when the sidecar says the list changed
const std::vector<AccountRow>& AccountList();
const std::string& DefaultAccount();
// whether the list holds the account `user`
bool HasAccount(const std::string& user);
bool AccountListLoaded();
void LoadAccountList();
// `changed` runs after the list (true) or only counters (false) changed, until the returned number is given to
// StopListening
int ListenToAccounts(std::function<void(bool list)> changed);
void StopListening(int id);
// the sidecar's accounts and accountCounters events
void AccountsEvent(const std::string& name, const json& data);
// the commands of the Accounts table (Add several, Import, Export, Copy credentials, Make default, Remove)
void AccountsCommand(gen::Command command);
// the Default tag after the default account's name (the table, the picker): its width, and drawn from `left`,
// centered on `middle`
int DefaultTagWidth(HDC dc, HFONT font, UINT dpi);
void DrawDefaultTag(look::Canvas& canvas, int left, int middle, HFONT font, UINT dpi);
// text in lower case, for searches that ignore case
std::wstring LowerCase(std::wstring text);
// 1,000 as the user's settings group digits
std::wstring CountText(long long count);

// the Accounts section: the table of the accounts with its search and toolbar
class AccountsView : public FullView {
public:
    AccountsView(HWND parent, const Fonts& fonts);
    ~AccountsView() override;
    void Layout(const RECT& area) override;
    void SetFonts(const Fonts& fonts) override;
    void Refresh() override;
    bool Command(int id, int code) override;
    bool Notify(NMHDR* header, LRESULT& result) override;
    std::vector<RECT> Cards() const override;
    std::vector<HWND> Fields() const override;
    bool Quiet(HWND label) const override;
    bool Subtitle() const override { return true; }

    struct Impl;
    Impl& impl() { return *impl_; }

private:
    std::unique_ptr<Impl> impl_;
};

// the account picker of Messages (account_picker.cpp): a flyout under `anchor` with a search field over the accounts;
// `chosen` gets the user name picked. Searchable, as there may be thousands
// `typed`: the first letters of the search, typed on the account box
void OpenAccountPicker(HWND anchor, const std::string& current, std::function<void(const std::string&)> chosen, const std::wstring& typed = L"");
bool AccountPickerShown();

// ---- Client (client.cpp) ----

// the plaintext client's events (connecting, data, notes), kept while other sections show
void ClientEvent(const json& data);

class ClientView : public FullView {
public:
    ClientView(HWND parent, const Fonts& fonts);
    ~ClientView() override;
    void Layout(const RECT& area) override;
    void SetFonts(const Fonts& fonts) override;
    void Refresh() override;
    bool Command(int id, int code) override;
    std::vector<RECT> Cards() const override;
    std::vector<HWND> Fields() const override;

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};
