// Connections (docs/design.md): the IMAP counters, the sessions (open ones first, closed ones grayed) and the protocol
// log of the selected session or of all of them, with the client's lines and the server's in two colors. The sessions
// and the log are kept here while other sections show, so nothing is lost
#include "app.h"

#include <richedit.h>

#include <algorithm>
#include <deque>

namespace {

// a session as the sidecar describes it (the session event)
struct Session {
    std::string id;
    std::wstring kind = L"imap";
    long long number = 0;
    std::wstring user;
    std::wstring state;
    std::wstring mailbox;
    bool secure = false;
    std::wstring address;
    std::string started;
    bool closed = false;

    std::wstring Title() const {
        std::wstring upper = kind;
        std::transform(upper.begin(), upper.end(), upper.begin(), towupper);
        return upper + L" " + std::to_wstring(number);
    }
};

// a session's name from its id: "imap-3" is "IMAP 3", like Session::Title()
std::wstring SessionTitle(const std::string& id) {
    size_t dash = id.rfind('-');
    if (dash == std::string::npos) {
        return Widen(id);
    }
    std::wstring kind = Widen(id.substr(0, dash));
    std::transform(kind.begin(), kind.end(), kind.begin(), towupper);
    return kind + L" " + Widen(id.substr(dash + 1));
}

// a line of the protocol log
struct Line {
    std::string session;
    // in (from the client), out (from the server) or ui (a change made in the app)
    std::string direction;
    std::wstring text;
    std::string time;
};

// at most this many lines, the oldest go first
constexpr size_t kMaxLines = 20000;
// the log shows the last this many of the lines it would show
constexpr size_t kShownLines = 5000;

struct Store {
    std::vector<Session> sessions;
    std::deque<Line> lines;
    // changes once the lines changed, for a view that shows them
    int generation = 0;
    // the view to tell, at most ten times a second: a busy client sends thousands of lines
    ConnectionsView* view = nullptr;
    UINT_PTR timer = 0;
};

Store g_store;

void CALLBACK Tell(HWND, UINT, UINT_PTR, DWORD) {
    KillTimer(nullptr, g_store.timer);
    g_store.timer = 0;
    if (g_store.view) {
        g_store.view->Refresh();
    }
}

void Changed() {
    if (!g_store.timer) {
        g_store.timer = SetTimer(nullptr, 0, 100, Tell);
    }
}

// the sessions as the list shows them: open ones first, then the closed ones, newest first in each
std::vector<const Session*> Ordered() {
    std::vector<const Session*> ordered;
    for (bool closed : {false, true}) {
        for (auto it = g_store.sessions.rbegin(); it != g_store.sessions.rend(); ++it) {
            if (it->closed == closed) {
                ordered.push_back(&*it);
            }
        }
    }
    return ordered;
}

// "2026-12-07T11:05:00.123Z" in local time: 13:05:00.123, or 13:05:00 without the milliseconds
std::wstring ClockTime(const std::string& iso, bool milliseconds) {
    int year, month, day, hour, minute, second, millis = 0;
    if (sscanf_s(iso.c_str(), "%d-%d-%dT%d:%d:%d.%d", &year, &month, &day, &hour, &minute, &second, &millis) < 6) {
        return L"";
    }
    SYSTEMTIME utc = {static_cast<WORD>(year), static_cast<WORD>(month), 0, static_cast<WORD>(day), static_cast<WORD>(hour), static_cast<WORD>(minute),
                      static_cast<WORD>(second), static_cast<WORD>(millis)};
    SYSTEMTIME local;
    if (!SystemTimeToTzSpecificLocalTime(nullptr, &utc, &local)) {
        local = utc;
    }
    wchar_t buffer[32];
    if (milliseconds) {
        swprintf_s(buffer, L"%02d:%02d:%02d.%03d", local.wHour, local.wMinute, local.wSecond, local.wMilliseconds);
    } else {
        swprintf_s(buffer, L"%02d:%02d:%02d", local.wHour, local.wMinute, local.wSecond);
    }
    return buffer;
}

std::wstring Who(const Line& line) {
    return line.direction == "in" ? L"C:" : line.direction == "out" ? L"S:" : L"  ";
}

// lines as text: with the time and C: or S: before each, or the protocol data only
std::wstring LogText(const std::vector<const Line*>& lines, bool dataOnly) {
    std::wstring text;
    for (const Line* line : lines) {
        text += dataOnly ? line->text : ClockTime(line->time, true) + L" " + Who(*line) + L" " + line->text;
        text += L"\r\n";
    }
    return text;
}

// a part of an RTF document: its words with the characters RTF gives a meaning escaped
std::string Rtf(const std::wstring& text) {
    std::string out;
    for (wchar_t c : text) {
        if (c == L'\\' || c == L'{' || c == L'}') {
            out += '\\';
            out += static_cast<char>(c);
        } else if (c < 0x80 && c >= 0x20) {
            out += static_cast<char>(c);
        } else if (c == L'\t') {
            out += "\\tab ";
        } else if (c >= 0x80) {
            out += "\\u" + std::to_string(static_cast<short>(c)) + "?";
        }
    }
    return out;
}

std::string RtfColor(COLORREF color) {
    return "\\red" + std::to_string(GetRValue(color)) + "\\green" + std::to_string(GetGValue(color)) + "\\blue" + std::to_string(GetBValue(color)) + ";";
}

DWORD CALLBACK StreamIn(DWORD_PTR cookie, LPBYTE buffer, LONG size, LONG* read) {
    auto* source = reinterpret_cast<std::pair<const std::string*, size_t>*>(cookie);
    size_t left = source->first->size() - source->second;
    *read = static_cast<LONG>(std::min<size_t>(left, static_cast<size_t>(size)));
    memcpy(buffer, source->first->data() + source->second, static_cast<size_t>(*read));
    source->second += static_cast<size_t>(*read);
    return 0;
}

// the IMAP counters as one line: sessions, logins, commands with NO and BAD, the latency, the traffic
std::wstring StatsLine(const json& stats) {
    if (!stats.is_object()) {
        return L"";
    }
    const json commands = stats.value("commands", json::object());
    const json bytes = stats.value("bytes", json::object());
    const json latency = stats.value("latency", json::object());
    auto size = [](const json& value) {
        double count = value.is_number() ? value.get<double>() : 0;
        wchar_t buffer[32];
        if (count < 1024) {
            swprintf_s(buffer, L"%.0f bytes", count);
        } else if (count < 1024 * 1024) {
            swprintf_s(buffer, L"%.1f KB", count / 1024);
        } else {
            swprintf_s(buffer, L"%.1f MB", count / 1024 / 1024);
        }
        return std::wstring(buffer);
    };
    const wchar_t* dot = L"  \u00B7  ";
    std::wstring line = Plural(stats.value("sessions", 0LL), L"session") + dot + Plural(stats.value("logins", 0LL), L"login") + dot +
                        Plural(commands.value("total", 0LL), L"command") + L" (" + std::to_wstring(commands.value("NO", 0LL)) + L" NO, " +
                        std::to_wstring(commands.value("BAD", 0LL)) + L" BAD)";
    if (latency.contains("p95") && latency["p95"].is_number()) {
        wchar_t buffer[32];
        swprintf_s(buffer, L"p95 %.2f ms", latency["p95"].get<double>());
        line += dot + std::wstring(buffer);
    }
    return line + dot + L"in " + size(bytes.value("in", json(0))) + L", out " + size(bytes.value("out", json(0)));
}

// sizes at 96 DPI
constexpr int kStatsEvery = 2000;

// the list's header draws its words in the text's color: its dark theme draws them black
LRESULT CALLBACK ListProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR) {
    if (message == WM_NOTIFY) {
        auto* draw = reinterpret_cast<NMCUSTOMDRAW*>(lParam);
        if (draw->hdr.hwndFrom == ListView_GetHeader(hwnd) && draw->hdr.code == NM_CUSTOMDRAW) {
            if (draw->dwDrawStage == CDDS_PREPAINT) {
                return CDRF_NOTIFYITEMDRAW;
            }
            if (draw->dwDrawStage == CDDS_ITEMPREPAINT) {
                SetTextColor(draw->hdc, look::Color(look::Role::Text));
                return CDRF_DODEFAULT;
            }
        }
    } else if (message == WM_NCDESTROY) {
        RemoveWindowSubclass(hwnd, ListProc, 0);
    }
    return DefSubclassProc(hwnd, message, wParam, lParam);
}
enum { kClearClosed = 430, kInject, kDisconnect, kScope, kFilter, kCopy, kCopyData, kSave, kClear };

}  // namespace

void ConnectionsSession(const json& data) {
    std::string id = JsonString(data, "id");
    if (id.empty()) {
        return;
    }
    auto found = std::find_if(g_store.sessions.begin(), g_store.sessions.end(), [&](const Session& s) { return s.id == id; });
    if (found == g_store.sessions.end()) {
        g_store.sessions.push_back({});
        found = g_store.sessions.end() - 1;
        found->id = id;
    }
    Session& session = *found;
    auto text = [&](const char* key, std::wstring& target) {
        if (data.contains(key) && data[key].is_string()) {
            target = JsonText(data, key);
        }
    };
    text("kind", session.kind);
    text("user", session.user);
    text("state", session.state);
    session.mailbox = JsonText(data, "mailbox");
    text("remoteAddress", session.address);
    if (data.contains("number") && data["number"].is_number()) {
        session.number = data["number"].get<long long>();
    }
    if (data.contains("secure") && data["secure"].is_boolean()) {
        session.secure = data["secure"].get<bool>();
    }
    if (data.contains("started") && data["started"].is_string()) {
        session.started = data["started"].get<std::string>();
    }
    session.closed = JsonString(data, "type") == "close";
    Changed();
}

void ConnectionsTrace(const json& data) {
    std::string id = JsonString(data, "id");
    std::wstring text = JsonText(data, "text");
    if (id.empty() || text.empty()) {
        return;
    }
    std::string direction = JsonString(data, "direction");
    std::string time = JsonString(data, "time");
    // a chunk may hold several lines, CRLF or a bare LF or CR between them
    size_t start = 0;
    while (start < text.size()) {
        size_t end = text.find_first_of(L"\r\n", start);
        if (end == std::wstring::npos) {
            end = text.size();
        }
        if (end > start) {
            g_store.lines.push_back({id, direction.empty() ? "out" : direction, text.substr(start, end - start), time});
        }
        start = end + 1;
    }
    while (g_store.lines.size() > kMaxLines) {
        g_store.lines.pop_front();
    }
    g_store.generation++;
    Changed();
}

struct ConnectionsView::Impl {
    HWND parent = nullptr;
    Fonts fonts;
    HWND counters = nullptr, heading = nullptr, list = nullptr, log = nullptr, scope = nullptr, filter = nullptr;
    std::vector<HWND> sessionButtons, logButtons;
    RECT listCard = {}, logCard = {};
    std::vector<std::string> rows;
    int shownGeneration = -1;
    std::wstring shownFilter;
    std::string shownScope;
    bool filling = false;
    UINT_PTR statsTimer = 0;

    int Px(int pixels) const { return look::Scale(pixels, fonts.dpi); }

    std::string Selected() const {
        int index = ListView_GetNextItem(list, -1, LVNI_SELECTED);
        return index >= 0 && static_cast<size_t>(index) < rows.size() ? rows[static_cast<size_t>(index)] : std::string();
    }

    const Session* SelectedSession() const {
        std::string id = Selected();
        for (const Session& session : g_store.sessions) {
            if (session.id == id) {
                return &session;
            }
        }
        return nullptr;
    }

    bool AllSessions() const { return SendMessageW(scope, CB_GETCURSEL, 0, 0) != 0; }

    // the lines the log shows: of the selected session or all, matching the filter
    std::vector<const Line*> Shown() const {
        std::string session = AllSessions() ? std::string() : Selected();
        std::wstring needle = GetWindowString(filter);
        std::transform(needle.begin(), needle.end(), needle.begin(), towlower);
        std::vector<const Line*> shown;
        for (const Line& line : g_store.lines) {
            if (!AllSessions() && line.session != session) {
                continue;
            }
            if (!needle.empty()) {
                std::wstring lower = line.text;
                std::transform(lower.begin(), lower.end(), lower.begin(), towlower);
                if (lower.find(needle) == std::wstring::npos) {
                    continue;
                }
            }
            shown.push_back(&line);
        }
        return shown;
    }

    void ShowLog() {
        shownGeneration = g_store.generation;
        std::vector<const Line*> lines = Shown();
        if (lines.size() > kShownLines) {
            lines.erase(lines.begin(), lines.end() - kShownLines);
        }
        COLORREF quiet = look::Color(look::Role::GrayText), client = look::Color(look::Role::Accent), server = look::Color(look::Role::Text);
        std::string rtf = "{\\rtf1\\ansi\\deff0{\\fonttbl{\\f0\\fmodern Cascadia Mono;}{\\f1\\fmodern Consolas;}}{\\colortbl;" + RtfColor(quiet) + RtfColor(client) +
                          RtfColor(server) + "}\\f0\\fs18 ";
        bool all = AllSessions();
        for (const Line* line : lines) {
            std::wstring prefix = ClockTime(line->time, true);
            if (all) {
                // the session's name as the list says it: "IMAP 3" for imap-3
                std::wstring session = SessionTitle(line->session);
                session.resize(std::max<size_t>(session.size(), 8), L' ');
                prefix += L" " + session;
            }
            prefix += L" " + Who(*line) + L" ";
            int color = line->direction == "in" ? 2 : line->direction == "out" ? 3 : 1;
            rtf += "\\cf1 " + Rtf(prefix) + "\\cf" + std::to_string(color) + " " + Rtf(line->text) + "\\par\n";
        }
        if (lines.empty()) {
            rtf += "\\cf1 " + Rtf(L"No traffic yet.") + "\\par\n";
        }
        rtf += "}";
        // at the end before: kept at the end, the newest lines in view
        SCROLLINFO info = {sizeof(info), SIF_ALL};
        bool atEnd = !GetScrollInfo(log, SB_VERT, &info) || info.nPos + static_cast<int>(info.nPage) >= info.nMax - Px(20);
        SendMessageW(log, WM_SETREDRAW, FALSE, 0);
        std::pair<const std::string*, size_t> source = {&rtf, 0};
        EDITSTREAM stream = {reinterpret_cast<DWORD_PTR>(&source), 0, StreamIn};
        SendMessageW(log, EM_STREAMIN, SF_RTF, reinterpret_cast<LPARAM>(&stream));
        if (atEnd) {
            SendMessageW(log, WM_VSCROLL, SB_BOTTOM, 0);
        }
        SendMessageW(log, WM_SETREDRAW, TRUE, 0);
        InvalidateRect(log, nullptr, TRUE);
        shownFilter = GetWindowString(filter);
        shownScope = AllSessions() ? "" : Selected();
    }

    void UpdateButtons() {
        const Session* session = SelectedSession();
        bool open = session && !session->closed;
        EnableWindow(GetDlgItem(parent, kDisconnect), open);
        EnableWindow(GetDlgItem(parent, kInject), open && session->kind == L"imap");
    }

    void FillList() {
        filling = true;
        std::string selected = Selected();
        std::vector<const Session*> ordered = Ordered();
        SendMessageW(list, WM_SETREDRAW, FALSE, 0);
        ListView_DeleteAllItems(list);
        rows.clear();
        int index = 0;
        for (const Session* session : ordered) {
            std::wstring cells[] = {session->Title(), session->user, session->closed ? L"Closed" : session->state, session->mailbox, session->secure ? L"TLS" : L"",
                                    session->address, ClockTime(session->started, false)};
            LVITEMW item = {LVIF_TEXT};
            item.iItem = index;
            item.pszText = cells[0].data();
            ListView_InsertItem(list, &item);
            for (int column = 1; column < static_cast<int>(std::size(cells)); column++) {
                ListView_SetItemText(list, index, column, cells[column].data());
            }
            if (session->id == selected) {
                ListView_SetItemState(list, index, LVIS_SELECTED | LVIS_FOCUSED, LVIS_SELECTED | LVIS_FOCUSED);
            }
            rows.push_back(session->id);
            index++;
        }
        SendMessageW(list, WM_SETREDRAW, TRUE, 0);
        InvalidateRect(list, nullptr, TRUE);
        filling = false;
        UpdateButtons();
    }

    // the colors the list and the log were given last, so they are given again only when the look changed
    COLORREF themedCard = CLR_INVALID;

    void Theme() {
        bool dark = look::Dark();
        if (themedCard == look::Color(look::Role::Card)) {
            return;
        }
        themedCard = look::Color(look::Role::Card);
        SetWindowTheme(list, dark ? L"DarkMode_ItemsView" : L"Explorer", nullptr);
        if (HWND header = ListView_GetHeader(list)) {
            SetWindowTheme(header, dark ? L"DarkMode_ItemsView" : nullptr, nullptr);
        }
        COLORREF back = look::Color(look::Role::Card);
        ListView_SetBkColor(list, back);
        ListView_SetTextBkColor(list, back);
        ListView_SetTextColor(list, look::Color(look::Role::Text));
        SendMessageW(log, EM_SETBKGNDCOLOR, 0, back);
        SetWindowTheme(log, dark ? L"DarkMode_Explorer" : nullptr, nullptr);
        shownGeneration = -1;
    }

    void RefreshStats() {
        TheSidecar().Call("stats", json::object(), [](const json& result, const std::string& error) {
            if (g_store.view && error.empty()) {
                g_store.view->impl_->SetCounters(L"IMAP: " + (result.is_object() ? StatsLine(result) : std::wstring(L"not running")));
            }
        });
    }

    void SetCounters(const std::wstring& text) {
        if (GetWindowString(counters) != text) {
            SetWindowTextW(counters, text.c_str());
        }
    }

    static void CALLBACK StatsTick(HWND, UINT, UINT_PTR, DWORD) {
        if (g_store.view) {
            g_store.view->impl_->RefreshStats();
        }
    }
};

ConnectionsView::ConnectionsView(HWND parent, const Fonts& fonts) : impl_(std::make_unique<Impl>()) {
    static HMODULE richEdit = LoadLibraryExW(L"Msftedit.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    (void)richEdit;
    Impl& v = *impl_;
    v.parent = parent;
    v.fonts = fonts;
    HINSTANCE instance = GetModuleHandleW(nullptr);
    v.counters = ui::Label(parent, L"", IDC_COUNTERS, SS_LEFTNOWORDWRAP | SS_ENDELLIPSIS);
    v.heading = ui::Label(parent, L"Sessions", 0, SS_LEFTNOWORDWRAP);
    v.sessionButtons = {ui::Button(parent, L"Clear closed", kClearClosed), ui::Button(parent, L"Send raw data\u2026", kInject),
                        ui::Button(parent, L"Disconnect", kDisconnect)};
    v.list = CreateWindowExW(0, WC_LISTVIEWW, L"Sessions", WS_CHILD | WS_VISIBLE | WS_TABSTOP | LVS_REPORT | LVS_SINGLESEL | LVS_SHOWSELALWAYS, 0, 0, 0, 0,
                             parent, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_SESSIONS)), instance, nullptr);
    ListView_SetExtendedListViewStyle(v.list, LVS_EX_FULLROWSELECT | LVS_EX_DOUBLEBUFFER);
    SetWindowSubclass(v.list, ListProc, 0, 0);
    struct {
        const wchar_t* title;
        int width;
    } columns[] = {{L"Session", 80}, {L"User", 140}, {L"State", 100}, {L"Mailbox", 110}, {L"TLS", 44}, {L"Address", 120}, {L"Started", 80}};
    for (int i = 0; i < static_cast<int>(std::size(columns)); i++) {
        LVCOLUMNW column = {LVCF_TEXT | LVCF_WIDTH};
        column.pszText = const_cast<wchar_t*>(columns[i].title);
        column.cx = v.Px(columns[i].width);
        ListView_InsertColumn(v.list, i, &column);
    }
    v.scope = ui::Choice(parent, kScope);
    SendMessageW(v.scope, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"Selected session"));
    SendMessageW(v.scope, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"All sessions"));
    SendMessageW(v.scope, CB_SETCURSEL, 1, 0);
    v.filter = ui::Field(parent, kFilter);
    SendMessageW(v.filter, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(L"Filter"));
    v.logButtons = {ui::Button(parent, gen::words::Copy, kCopy), ui::Button(parent, L"Copy data only", kCopyData), ui::Button(parent, L"Save\u2026", kSave),
                    ui::Button(parent, L"Clear", kClear)};
    v.log = CreateWindowExW(0, MSFTEDIT_CLASS, L"", WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | ES_MULTILINE | ES_READONLY | ES_NOHIDESEL, 0, 0, 0, 0,
                            parent, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_LOG)), instance, nullptr);
    SendMessageW(v.log, EM_SETTEXTMODE, TM_RICHTEXT, 0);
    // a few pixels between the words and the card's edge
    SendMessageW(v.log, EM_SETMARGINS, EC_LEFTMARGIN | EC_RIGHTMARGIN, MAKELPARAM(v.Px(8), v.Px(8)));
    SetFonts(fonts);
    v.Theme();
    g_store.view = this;
    v.FillList();
    v.ShowLog();
    v.RefreshStats();
    v.statsTimer = SetTimer(nullptr, 0, kStatsEvery, Impl::StatsTick);
}

ConnectionsView::~ConnectionsView() {
    Impl& v = *impl_;
    if (g_store.view == this) {
        g_store.view = nullptr;
    }
    KillTimer(nullptr, v.statsTimer);
    for (HWND window : {v.counters, v.heading, v.list, v.log, v.scope, v.filter}) {
        DestroyWindow(window);
    }
    for (HWND window : v.sessionButtons) {
        DestroyWindow(window);
    }
    for (HWND window : v.logButtons) {
        DestroyWindow(window);
    }
}

void ConnectionsView::SetFonts(const Fonts& fonts) {
    Impl& v = *impl_;
    v.fonts = fonts;
    for (HWND window : {v.counters, v.list, v.scope, v.filter}) {
        SendMessageW(window, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.text), FALSE);
    }
    SendMessageW(v.heading, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.heading), FALSE);
    for (HWND window : v.sessionButtons) {
        SendMessageW(window, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.text), FALSE);
    }
    for (HWND window : v.logButtons) {
        SendMessageW(window, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.text), FALSE);
    }
    v.shownGeneration = -1;
}

std::vector<RECT> ConnectionsView::Cards() const {
    return {impl_->listCard, impl_->logCard};
}

std::vector<HWND> ConnectionsView::Fields() const {
    return {impl_->filter};
}

void ConnectionsView::Layout(const RECT& area) {
    Impl& v = *impl_;
    int buttonHeight = ui::ButtonHeight(v.fonts.dpi), ring = ui::RingSpace(v.fonts.dpi);
    int width = area.right - area.left;
    HDWP moves = BeginDeferWindowPos(16);
    auto place = [&](HWND window, int x, int y, int w, int h) { moves = DeferWindowPos(moves, window, nullptr, x, y, std::max(0, w), std::max(0, h), SWP_NOZORDER | SWP_NOACTIVATE); };
    // the counters, then the heading of the sessions with their buttons
    int y = area.top - v.Px(12);
    place(v.counters, area.left, y, width, v.Px(18));
    y += v.Px(26);
    int right = area.right + ring;
    for (auto it = v.sessionButtons.rbegin(); it != v.sessionButtons.rend(); ++it) {
        int w = ui::ButtonWidth(*it);
        right -= w;
        place(*it, right, y, w, buttonHeight);
        right -= v.Px(4);
    }
    place(v.heading, area.left, y + (buttonHeight - v.Px(20)) / 2, right - area.left - v.Px(8), v.Px(20));
    y += buttonHeight + v.Px(6);
    // the sessions take a third of the height, the log the rest
    int rest = area.bottom - y;
    int listHeight = std::clamp(rest * 3 / 10, v.Px(120), std::max(v.Px(120), rest - v.Px(220)));
    v.listCard = {area.left, y, area.right, y + listHeight};
    place(v.list, area.left + 1, y + v.Px(4), width - 2, listHeight - v.Px(8));
    y += listHeight + v.Px(12);
    // the log's scope, its filter and its buttons on one line; the buttons on a line of their own when it is too narrow
    int buttonsWidth = 0;
    for (HWND button : v.logButtons) {
        buttonsWidth += ui::ButtonWidth(button) + v.Px(4);
    }
    int toolsWidth = v.Px(170) + v.Px(18) + v.Px(160) + v.Px(16);
    bool twoLines = toolsWidth + buttonsWidth > width + ring;
    place(v.scope, area.left, y + (buttonHeight - v.Px(30)) / 2, v.Px(170), v.Px(200));
    place(v.filter, area.left + v.Px(170) + v.Px(18), y + (buttonHeight - v.Px(20)) / 2, std::min(v.Px(160), width - v.Px(170) - v.Px(26)), v.Px(20));
    if (twoLines) {
        y += buttonHeight + v.Px(4);
    }
    right = area.right + ring;
    for (auto it = v.logButtons.rbegin(); it != v.logButtons.rend(); ++it) {
        int w = ui::ButtonWidth(*it);
        right -= w;
        place(*it, right, y, w, buttonHeight);
        right -= v.Px(4);
    }
    y += buttonHeight + v.Px(6);
    v.logCard = {area.left, y, area.right, area.bottom};
    place(v.log, area.left + v.Px(4), y + v.Px(6), width - v.Px(8), area.bottom - y - v.Px(12));
    EndDeferWindowPos(moves);
    // the last column takes the width the others leave
    RECT client;
    GetClientRect(v.list, &client);
    int used = 0;
    for (int i = 0; i < 6; i++) {
        used += ListView_GetColumnWidth(v.list, i);
    }
    ListView_SetColumnWidth(v.list, 6, std::max(v.Px(80), static_cast<int>(client.right) - used));
}

void ConnectionsView::Refresh() {
    Impl& v = *impl_;
    v.Theme();
    v.FillList();
    if (v.shownGeneration != g_store.generation) {
        // the counters follow the traffic
        v.RefreshStats();
    }
    if (v.shownGeneration != g_store.generation || v.shownFilter != GetWindowString(v.filter) || v.shownScope != (v.AllSessions() ? "" : v.Selected())) {
        v.ShowLog();
    }
}

bool ConnectionsView::Command(int id, int code) {
    Impl& v = *impl_;
    if (id == kFilter && code == EN_CHANGE) {
        v.ShowLog();
        return true;
    }
    if (id == kScope && code == CBN_SELCHANGE) {
        v.ShowLog();
        return true;
    }
    if (code != BN_CLICKED) {
        return id >= kClearClosed && id <= kClear;
    }
    const Session* session = v.SelectedSession();
    switch (id) {
        case kClearClosed:
            std::erase_if(g_store.sessions, [](const Session& s) { return s.closed; });
            Changed();
            return true;
        case kDisconnect:
            if (session && !session->closed) {
                TheSidecar().Call("disconnect", {{"id", session->id}}, [](const json&, const std::string& error) {
                    if (!error.empty()) {
                        ReportError(error);
                    }
                });
            }
            return true;
        case kInject: {
            if (!session || session->closed) {
                return true;
            }
            json values = {{"data", "* OK [ALERT] Server maintenance in 5 minutes"}};
            std::string sessionId = session->id;
            if (EditDialog(MainWindow(), L"Send raw data to " + session->Title(), {{L"The line goes to the client as it is, the server adds CRLF.", "data", {}}}, values,
                           [](const json& value) { return JsonText(value, "data").empty() ? std::wstring(L"Enter the line to send.") : std::wstring(); })) {
                TheSidecar().Call("inject", {{"id", sessionId}, {"data", values.value("data", "")}}, [](const json&, const std::string& error) {
                    if (!error.empty()) {
                        ReportError(error);
                    }
                });
            }
            return true;
        }
        case kCopy:
        case kCopyData:
            CopyToClipboard(MainWindow(), LogText(v.Shown(), id == kCopyData));
            return true;
        case kSave: {
            std::wstring file = SaveFileDialog(MainWindow(), L"Save the protocol log", L"Text files (*.txt)\0*.txt\0All files (*.*)\0*.*\0", L"txt", L"protocol-log");
            if (!file.empty() && !WriteTextFile(file, LogText(v.Shown(), false))) {
                ReportError("Could not write " + Narrow(file));
            }
            return true;
        }
        case kClear: {
            std::string only = v.AllSessions() ? std::string() : v.Selected();
            std::erase_if(g_store.lines, [&](const Line& line) { return only.empty() || line.session == only; });
            g_store.generation++;
            Changed();
            return true;
        }
    }
    return false;
}

bool ConnectionsView::Notify(NMHDR* header, LRESULT& result) {
    Impl& v = *impl_;
    if (header->hwndFrom == v.list && header->code == LVN_ITEMCHANGED && !v.filling) {
        auto* change = reinterpret_cast<NMLISTVIEW*>(header);
        if ((change->uChanged & LVIF_STATE) && ((change->uNewState ^ change->uOldState) & LVIS_SELECTED)) {
            v.UpdateButtons();
            if (!v.AllSessions()) {
                v.ShowLog();
            }
        }
        return true;
    }
    if (header->hwndFrom == v.list && header->code == NM_CUSTOMDRAW) {
        // closed sessions grayed
        auto* draw = reinterpret_cast<NMLVCUSTOMDRAW*>(header);
        if (draw->nmcd.dwDrawStage == CDDS_PREPAINT) {
            // the themes draw a line down between the columns: painted over under the header before the rows, as File
            // Explorer's lists have none
            {
                RECT area = draw->nmcd.rc, bar;
                GetWindowRect(ListView_GetHeader(v.list), &bar);
                MapWindowPoints(nullptr, v.list, reinterpret_cast<POINT*>(&bar), 2);
                area.top = std::max(area.top, bar.bottom);
                FillRect(draw->nmcd.hdc, &area, look::Brush(look::Role::Card));
            }
            result = CDRF_NOTIFYITEMDRAW | CDRF_NOTIFYPOSTPAINT;
            return true;
        }
        if (draw->nmcd.dwDrawStage == CDDS_POSTPAINT) {
            // the light theme draws its column lines on down the empty part too: painted over under the last row
            RECT area = draw->nmcd.rc, last;
            int count = ListView_GetItemCount(v.list);
            if (count > 0 && ListView_GetItemRect(v.list, count - 1, &last, LVIR_BOUNDS)) {
                area.top = std::max(area.top, last.bottom);
            } else {
                RECT bar;
                GetWindowRect(ListView_GetHeader(v.list), &bar);
                MapWindowPoints(nullptr, v.list, reinterpret_cast<POINT*>(&bar), 2);
                area.top = std::max(area.top, bar.bottom);
            }
            FillRect(draw->nmcd.hdc, &area, look::Brush(look::Role::Card));
            result = CDRF_DODEFAULT;
            return true;
        }
        if (draw->nmcd.dwDrawStage == CDDS_ITEMPREPAINT) {
            size_t row = draw->nmcd.dwItemSpec;
            bool closed = false;
            for (const Session& session : g_store.sessions) {
                closed = closed || (row < v.rows.size() && session.id == v.rows[row] && session.closed);
            }
            draw->clrText = look::Color(closed ? look::Role::GrayText : look::Role::Text);
            result = CDRF_DODEFAULT;
            return true;
        }
    }
    return false;
}
