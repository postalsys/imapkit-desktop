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
    // what the shells call it, "IMAP 3" (the sidecar's title)
    std::wstring title;
    std::wstring kind = L"imap";
    long long number = 0;
    std::wstring user;
    std::wstring state;
    std::wstring mailbox;
    bool secure = false;
    std::wstring address;
    std::string started;
    bool closed = false;
};

// a line of the protocol log
struct Line {
    std::string session;
    // the session's name, "IMAP 3"
    std::wstring title;
    // in (from the client), out (from the server) or ui (a change made in the app)
    std::string direction;
    std::wstring text;
    // the text in lower case for the filter, and the local time, made once when the line comes
    std::wstring lower;
    std::wstring clock;
    // the line's number since the app started: the log appends the lines after the last one it shows
    long long seq = 0;
};

// past this many lines the oldest go, in a batch down to the second number
constexpr size_t kMaxLines = 20000;
constexpr size_t kKeptLines = 18000;
// the log shows the last this many of the lines it would show
constexpr size_t kShownLines = 5000;

struct Store {
    std::vector<Session> sessions;
    std::deque<Line> lines;
    // the number of the next line
    long long nextSeq = 0;
    // changes when lines went away (trimmed, cleared): a view then shows the log anew
    int dropped = 0;
    // changes when the sessions changed, for the list
    int sessionsGeneration = 0;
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
    SYSTEMTIME local;
    if (!IsoToLocal(iso, local)) {
        return L"";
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
        text += dataOnly ? line->text : line->clock + L" " + Who(*line) + L" " + line->text;
        text += L"\r\n";
    }
    return text;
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
    text("title", session.title);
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
    g_store.sessionsGeneration++;
    // a session opened or closed: the counters at once, not with the next tick
    std::string type = JsonString(data, "type");
    if (g_store.view && (type == "open" || type == "close" || type == "login")) {
        g_store.view->RefreshCounters();
    }
    Changed();
}

void ConnectionsTrace(const json& data) {
    std::string id = JsonString(data, "id");
    std::wstring text = JsonText(data, "text");
    if (id.empty() || text.empty()) {
        return;
    }
    std::string direction = JsonString(data, "direction");
    std::wstring clock = ClockTime(JsonString(data, "time"), true);
    std::wstring title = JsonText(data, "title");
    // a chunk may hold several lines, CRLF or a bare LF or CR between them
    size_t start = 0;
    while (start < text.size()) {
        size_t end = text.find_first_of(L"\r\n", start);
        if (end == std::wstring::npos) {
            end = text.size();
        }
        if (end > start) {
            std::wstring part = text.substr(start, end - start), lower = part;
            std::transform(lower.begin(), lower.end(), lower.begin(), towlower);
            g_store.lines.push_back({id, title.empty() ? Widen(id) : title, direction.empty() ? "out" : direction, part, lower, clock, g_store.nextSeq++});
        }
        start = end + 1;
    }
    if (g_store.lines.size() > kMaxLines) {
        g_store.lines.erase(g_store.lines.begin(), g_store.lines.begin() + static_cast<std::ptrdiff_t>(g_store.lines.size() - kKeptLines));
        g_store.dropped++;
    }
    Changed();
}

struct ConnectionsView::Impl {
    HWND parent = nullptr;
    Fonts fonts;
    HWND counters = nullptr, heading = nullptr, list = nullptr, log = nullptr, scope = nullptr, filter = nullptr;
    std::vector<HWND> sessionButtons, logButtons;
    RECT listCard = {}, logCard = {};
    std::vector<std::string> rows;
    // what the log shows: the number of the last line, how many, for which filter, scope and drop of lines
    long long shownSeq = -1;
    size_t shownCount = 0;
    int shownDropped = -1;
    int listedGeneration = -1;
    std::wstring shownFilter;
    std::string shownScope;
    UINT_PTR filterTimer = 0;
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
    // (after the line numbered `after`)
    std::vector<const Line*> Shown(long long after = -1) const {
        bool all = AllSessions();
        std::string session = all ? std::string() : Selected();
        std::wstring needle = GetWindowString(filter);
        std::transform(needle.begin(), needle.end(), needle.begin(), towlower);
        std::vector<const Line*> shown;
        for (const Line& line : g_store.lines) {
            if (line.seq <= after || (!all && line.session != session) || (!needle.empty() && line.lower.find(needle) == std::wstring::npos)) {
                continue;
            }
            shown.push_back(&line);
        }
        return shown;
    }

    // the RTF of lines: the prefix (time, session, C: or S:) dim, wrapped lines indented to where the text starts
    std::string LogRtf(const std::vector<const Line*>& lines, bool whole) const {
        COLORREF quiet = look::Color(look::Role::GrayText), client = look::Color(look::Role::Accent), server = look::Color(look::Role::Text);
        bool all = AllSessions();
        // the prefix has the same width on every line: the clock, the session's name in 8, C: or S:
        std::wstring sample = L"00:00:00.000 " + std::wstring(all ? 9 : 0, L' ') + L"C: ";
        HDC dc = GetDC(log);
        int indent = RichTwips(log, look::TextWidth(dc, fonts.mono, sample));
        ReleaseDC(log, dc);
        std::string size = std::to_string(RichHalfPoints(log, 18));
        std::string rtf = "{\\rtf1\\ansi\\deff0{\\fonttbl{\\f0\\fmodern Cascadia Mono;}}{\\colortbl;" + RtfColor(quiet) + RtfColor(client) + RtfColor(server) +
                          "}\\f0\\fs" + size + "\\li" + std::to_string(indent) + "\\fi-" + std::to_string(indent) + " ";
        // the lines with a paragraph mark between them: the document's own last mark ends the last one, and lines added
        // at the end start with a mark of their own
        bool first = whole;
        for (const Line* line : lines) {
            rtf += first ? "" : "\\par\n";
            first = false;
            std::wstring prefix = line->clock;
            if (all) {
                std::wstring session = line->title;
                session.resize(std::max<size_t>(session.size(), 8), L' ');
                prefix += L" " + session;
            }
            prefix += L" " + Who(*line) + L" ";
            int color = line->direction == "in" ? 2 : line->direction == "out" ? 3 : 1;
            rtf += "\\cf1 " + Rtf(prefix) + "\\cf" + std::to_string(color) + " " + Rtf(line->text);
        }
        if (whole && lines.empty()) {
            rtf += "\\cf1 " + Rtf(L"No traffic yet.");
        }
        return rtf + "}";
    }

    // the log anew: after a change of the filter, the scope or the look, or when lines went away
    void ShowLog() {
        std::vector<const Line*> lines = Shown();
        if (lines.size() > kShownLines) {
            lines.erase(lines.begin(), lines.end() - kShownLines);
        }
        ShowRtf(log, LogRtf(lines, true));
        shownSeq = g_store.nextSeq - 1;
        shownCount = lines.size();
        shownDropped = g_store.dropped;
        shownFilter = GetWindowString(filter);
        shownScope = AllSessions() ? "" : Selected();
    }

    // only the lines that came since the last ones shown, at the end
    void AppendLog() {
        std::vector<const Line*> lines = Shown(shownSeq);
        shownSeq = g_store.nextSeq - 1;
        if (lines.empty()) {
            return;
        }
        if (shownCount == 0 || shownCount + lines.size() > kShownLines + 1000) {
            // the placeholder goes, or the log keeps its last lines: shown anew
            ShowLog();
            return;
        }
        shownCount += lines.size();
        AppendRtf(log, LogRtf(lines, false));
    }

    void UpdateButtons() {
        const Session* session = SelectedSession();
        bool open = session && !session->closed;
        EnableWindow(GetDlgItem(parent, kDisconnect), open);
        EnableWindow(GetDlgItem(parent, kClearClosed),
                     std::any_of(g_store.sessions.begin(), g_store.sessions.end(), [](const Session& s) { return s.closed; }));
        EnableWindow(GetDlgItem(parent, kInject), open && session->kind == L"imap");
    }

    // a row drawn as the message list's: the card, a tint under the mouse, the selection a subtle fill with 4 pixel
    // corners and an accent pill at its left, the cells' words (closed sessions grayed); the list draws nothing of it
    void DrawRow(NMLVCUSTOMDRAW* draw, bool closed) {
        int index = static_cast<int>(draw->nmcd.dwItemSpec);
        RECT box;
        if (!ListView_GetItemRect(list, index, &box, LVIR_BOUNDS)) {
            return;
        }
        RECT client;
        GetClientRect(list, &client);
        box.left = client.left;
        box.right = client.right;
        bool selected = ListView_GetItemState(list, index, LVIS_SELECTED) != 0;
        bool hot = (draw->nmcd.uItemState & CDIS_HOT) != 0;
        bool dark = look::Dark();
        look::Canvas canvas(draw->nmcd.hdc, box, false, look::Color(look::Role::Card));
        RECT pill = {box.left + Px(4), box.top + Px(1), box.right - Px(4), box.bottom - Px(1)};
        if (selected) {
            canvas.Fill(pill, look::fill::Selected(dark), Px(4));
            RECT mark = {pill.left, pill.top + Px(5), pill.left + Px(3), pill.bottom - Px(5)};
            canvas.Fill(mark, look::Argb(255, look::Color(look::Role::Accent)), Px(2));
        } else if (hot) {
            canvas.Fill(pill, look::fill::Hot(dark), Px(4));
        }
        COLORREF ink = look::Color(closed ? look::Role::GrayText : look::Role::Text);
        int columns = Header_GetItemCount(ListView_GetHeader(list));
        for (int column = 0; column < columns; column++) {
            if (ListView_GetColumnWidth(list, column) <= 0) {
                continue;
            }
            RECT cell;
            if (!ListView_GetSubItemRect(list, index, column, LVIR_LABEL, &cell)) {
                continue;
            }
            wchar_t words[256] = L"";
            ListView_GetItemText(list, index, column, words, static_cast<int>(std::size(words)));
            RECT text = {cell.left + Px(6), box.top, cell.right - Px(4), box.bottom};
            canvas.Text(words, text, ink, fonts.text, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
        }
    }

    // the columns at their widths; under 640 pixels Mailbox, TLS and Address go, so the list never scrolls sideways;
    // Started takes the width the others leave (the list's client area, without the scroll bar when it shows), so no
    // empty header lies after it
    void SizeColumns() {
        RECT client;
        GetClientRect(list, &client);
        bool narrow = client.right < Px(640);
        const int widths[] = {80, 140, 100, 110, 44, 120};
        int used = 0;
        for (int i = 0; i < 6; i++) {
            bool hidden = narrow && (i == 3 || i == 4 || i == 5);
            int w = hidden ? 0 : Px(widths[i]);
            ListView_SetColumnWidth(list, i, w);
            used += w;
        }
        ListView_SetColumnWidth(list, 6, std::max(Px(80), static_cast<int>(client.right) - used));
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
            std::wstring cells[] = {session->title,
                                    session->user,
                                    session->closed ? L"Closed" : session->state,
                                    session->mailbox,
                                    session->secure ? L"TLS" : L"",
                                    session->address,
                                    ClockTime(session->started, false)};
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
        // the rows may have brought or taken the scroll bar
        SizeColumns();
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
        look::ThemeList(list);
        COLORREF back = look::Color(look::Role::Card);
        SendMessageW(log, EM_SETBKGNDCOLOR, 0, back);
        SetWindowTheme(log, dark ? L"DarkMode_Explorer" : nullptr, nullptr);
        // the log's colors are in its words: shown anew
        shownDropped = -1;
    }

    void RefreshStats() {
        TheSidecar().Call("stats", json::object(), [](const json& result, const std::string& error) {
            if (g_store.view && error.empty()) {
                g_store.view->impl_->SetCounters(result.is_object() ? JsonText(result, "line") : std::wstring(L"IMAP: not running"));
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
    AccessibleName(v.list, L"Sessions");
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
    AccessibleName(v.scope, L"Sessions to show in the log");
    v.filter = ui::Field(parent, kFilter);
    ui::Placeholder(v.filter, L"Filter the log");
    v.logButtons = {ui::Button(parent, gen::words::Copy, kCopy), ui::Button(parent, L"Copy data only", kCopyData), ui::Button(parent, L"Save\u2026", kSave),
                    ui::Button(parent, L"Clear", kClear)};
    v.log = CreateWindowExW(0, MSFTEDIT_CLASS, L"", WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | ES_MULTILINE | ES_READONLY | ES_NOHIDESEL, 0, 0, 0, 0,
                            parent, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_LOG)), instance, nullptr);
    SendMessageW(v.log, EM_SETTEXTMODE, TM_RICHTEXT, 0);
    // past the default 32K characters a rich edit cuts what it is given
    SendMessageW(v.log, EM_EXLIMITTEXT, 0, 0x7FFFFFFE);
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
    if (v.filterTimer) {
        KillTimer(nullptr, v.filterTimer);
    }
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
    v.shownDropped = -1;
}

std::vector<RECT> ConnectionsView::Cards() const {
    return {impl_->listCard, impl_->logCard};
}

std::vector<HWND> ConnectionsView::Fields() const {
    return {impl_->filter};
}

void ConnectionsView::RefreshCounters() {
    impl_->RefreshStats();
}

void ConnectionsView::Layout(const RECT& area) {
    Impl& v = *impl_;
    int buttonHeight = ui::ButtonHeight(v.fonts.dpi), ring = ui::RingSpace(v.fonts.dpi);
    int width = area.right - area.left;
    HDWP moves = BeginDeferWindowPos(16);
    auto place = [&](HWND window, int x, int y, int w, int h) {
        moves = DeferWindowPos(moves, window, nullptr, x, y, std::max(0, w), std::max(0, h), SWP_NOZORDER | SWP_NOACTIVATE);
    };
    // the counters on a line of their own under the title, then the heading of the sessions with their buttons
    int y = area.top - v.Px(6);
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
    v.SizeColumns();
}

void ConnectionsView::Refresh() {
    Impl& v = *impl_;
    v.Theme();
    // the list only when the sessions changed; the counters come with the timer
    if (v.listedGeneration != g_store.sessionsGeneration) {
        v.listedGeneration = g_store.sessionsGeneration;
        v.FillList();
    }
    if (v.shownDropped != g_store.dropped || v.shownFilter != GetWindowString(v.filter) || v.shownScope != (v.AllSessions() ? "" : v.Selected())) {
        v.ShowLog();
    } else {
        v.AppendLog();
    }
}

bool ConnectionsView::Command(int id, int code) {
    Impl& v = *impl_;
    if (id == kFilter && code == EN_CHANGE) {
        // the log follows the typing once it pauses
        if (v.filterTimer) {
            KillTimer(nullptr, v.filterTimer);
        }
        v.filterTimer = SetTimer(nullptr, 0, 150, [](HWND, UINT, UINT_PTR timer, DWORD) {
            KillTimer(nullptr, timer);
            if (g_store.view) {
                g_store.view->impl_->filterTimer = 0;
                g_store.view->impl_->ShowLog();
            }
        });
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
            g_store.sessionsGeneration++;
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
            if (EditDialog(MainWindow(), L"Send raw data to " + session->title, {{L"The line goes to the client as it is, the server adds CRLF.", "data", {}}},
                           values,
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
            std::wstring file = SaveFileDialog(MainWindow(), L"Save the protocol log", L"Text files (*.txt)\0*.txt\0All files (*.*)\0*.*\0", L"txt",
                                               L"protocol-log");
            if (!file.empty() && !WriteTextFile(file, LogText(v.Shown(), false))) {
                ReportError("Could not write " + Narrow(file));
            }
            return true;
        }
        case kClear: {
            std::string only = v.AllSessions() ? std::string() : v.Selected();
            std::erase_if(g_store.lines, [&](const Line& line) { return only.empty() || line.session == only; });
            g_store.dropped++;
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
        // the rows drawn here (DrawRow)
        auto* draw = reinterpret_cast<NMLVCUSTOMDRAW*>(header);
        if (look::ListCustomDraw(v.list, draw, result)) {
            return true;
        }
        if (draw->nmcd.dwDrawStage == CDDS_ITEMPREPAINT) {
            size_t row = draw->nmcd.dwItemSpec;
            bool closed = false;
            for (const Session& session : g_store.sessions) {
                closed = closed || (row < v.rows.size() && session.id == v.rows[row] && session.closed);
            }
            v.DrawRow(draw, closed);
            result = CDRF_SKIPDEFAULT;
            return true;
        }
    }
    return false;
}
