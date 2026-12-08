// The sidebar of the main window (docs/design.md): the server's state at the top (a colored dot, Running or Stopped,
// where IMAP listens, and Start or Stop), then the sections in their groups, drawn as Windows 11 draws a navigation
// pane over Mica: a rounded tint under the mouse and on the selected row, the accent's short bar beside it, the icon
// in the text's ink. The rows are an owner-drawn list box, so the keyboard, the focus and the names screen readers
// read come with it
#include "app.h"

#include <algorithm>
#include <cstring>

// a section's row as screen readers read it: its title, and its count when it has one ("Connections, 2 open sessions")
static std::wstring RowName(const gen::SectionInfo& info, int count) {
    if (count <= 0) {
        return info.title;
    }
    bool sessions = info.badge && strcmp(info.badge, "openSessions") == 0;
    return std::wstring(info.title) + L", " + (sessions ? Plural(count, L"open session") : std::to_wstring(count) + L" unread");
}

namespace {

// sizes at 96 DPI
constexpr int kWidth = 240;
constexpr int kCompactWidth = 48;
constexpr int kStatusHeight = 64;
// the rail's status band: the menu button over the server's
constexpr int kRailStatusHeight = 76;
constexpr int kHeaderHeight = 32;
constexpr int kRowHeight = 34;
// the rail: 40 pixels an item, a tight line between the groups, so eleven items fit a window 600 pixels high
constexpr int kRailRowHeight = 40;
constexpr int kRailHeaderHeight = 9;
constexpr int kIconSize = 16;
constexpr int kButtonHeight = 32;
// the button's window is this much larger on every side than the button, for the focus ring around it
constexpr int kRingSpace = 3;

bool g_compact = false;

}  // namespace

int Sidebar::Width(UINT dpi) {
    return look::Scale(g_compact ? kCompactWidth : kWidth, dpi);
}

bool Sidebar::Compact() {
    return g_compact;
}

bool Sidebar::SetCompact(bool compact) {
    if (compact == g_compact) {
        return false;
    }
    g_compact = compact;
    ShowWindow(detail_, compact ? SW_HIDE : SW_SHOWNA);
    for (size_t i = 0; i < rows_.size(); i++) {
        SendMessageW(list_, LB_SETITEMHEIGHT, i, RowHeight(i));
    }
    InvalidateRect(list_, nullptr, FALSE);
    InvalidateRect(state_, nullptr, FALSE);
    InvalidateRect(button_, nullptr, FALSE);
    return true;
}

int Sidebar::RowHeight(size_t row) const {
    bool header = row < rows_.size() && rows_[row].header;
    if (g_compact) {
        // the first group needs no line over it
        return Px(header ? (row == 0 ? 2 : kRailHeaderHeight) : kRailRowHeight);
    }
    return Px(header ? kHeaderHeight : kRowHeight);
}

int Sidebar::Height(UINT dpi) {
    int rows = kStatusHeight + static_cast<int>(std::size(gen::kGroupTitles)) * kHeaderHeight + static_cast<int>(std::size(gen::kSections)) * kRowHeight;
    return look::Scale(rows + 12, dpi);
}

void Sidebar::Create(HWND parent) {
    parent_ = parent;
    HINSTANCE instance = GetModuleHandleW(nullptr);
    auto child = [&](const wchar_t* className, const wchar_t* text, DWORD style, int id) {
        HWND control = CreateWindowExW(0, className, text, WS_CHILD | WS_VISIBLE | style, 0, 0, 0, 0, parent, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)),
                                       instance, nullptr);
        SendMessageW(control, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.text), FALSE);
        return control;
    };
    state_ = child(L"STATIC", StateLabel(shown_.server), SS_OWNERDRAW | SS_NOPREFIX, IDC_STATE);
    detail_ = child(L"STATIC", L"", SS_OWNERDRAW | SS_NOPREFIX, IDC_DETAIL);
    button_ = child(L"BUTTON", gen::words::Start, WS_TABSTOP | BS_OWNERDRAW, IDC_SERVER);
    menu_ = child(L"BUTTON", L"Open navigation", WS_TABSTOP | BS_OWNERDRAW, IDC_RAIL_MENU);
    ShowWindow(menu_, SW_HIDE);
    ui::Tip(menu_, L"Open navigation");
    ui::Tip(button_, L"Start the server");
    list_ = child(L"LISTBOX", L"Sections", WS_TABSTOP | LBS_OWNERDRAWVARIABLE | LBS_HASSTRINGS | LBS_NOTIFY | LBS_NOINTEGRALHEIGHT, IDC_SECTIONS);
    SetWindowSubclass(list_, ListProc, 0, reinterpret_cast<DWORD_PTR>(this));
    AccessibleName(list_, L"Sections");
    SetWindowSubclass(button_, ButtonProc, 0, reinterpret_cast<DWORD_PTR>(this));

    // each group's title, then its sections; the table lists the sections group by group
    for (size_t i = 0; i < std::size(gen::kSections); i++) {
        auto group = static_cast<size_t>(gen::kSections[i].group);
        if (i == 0 || gen::kSections[i - 1].group != gen::kSections[i].group) {
            rows_.push_back({true, group});
            SendMessageW(list_, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(gen::kGroupTitles[group]));
        }
        rows_.push_back({false, i});
        SendMessageW(list_, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(gen::kSections[i].title));
    }
    Select(gen::Section::Overview);
}

void Sidebar::SetFonts(const Fonts& fonts) {
    fonts_ = fonts;
    if (!list_) {
        return;
    }
    for (HWND control : {state_, detail_, button_, list_}) {
        SendMessageW(control, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.text), FALSE);
    }
    for (size_t i = 0; i < rows_.size(); i++) {
        SendMessageW(list_, LB_SETITEMHEIGHT, i, RowHeight(i));
    }
}

void Sidebar::SetNarrow(bool narrow) {
    narrow_ = narrow;
    ShowWindow(menu_, narrow ? SW_SHOWNA : SW_HIDE);
    std::wstring tip = g_compact ? L"Open navigation" : L"Close navigation";
    if (GetWindowString(menu_) != tip) {
        SetWindowTextW(menu_, tip.c_str());
        ui::Tip(menu_, tip);
    }
}

void Sidebar::Layout(int height) {
    LayoutStatus();
    int top = Px(g_compact ? kRailStatusHeight : kStatusHeight);
    MoveWindow(list_, 0, top, Width(fonts_.dpi), std::max(0, height - top), TRUE);
}

void Sidebar::LayoutStatus() {
    int width = Width(fonts_.dpi);
    int ring = Px(kRingSpace);
    int buttonSize = Px(36);
    if (g_compact) {
        // the menu button, then the server's state as a dot over its button, an icon
        // the menu button, then the server's button with the state's dot as a badge on its corner (DrawButton)
        MoveWindow(menu_, (width - buttonSize) / 2 - ring, Px(2) - ring, buttonSize + 2 * ring, Px(kButtonHeight) + 2 * ring, TRUE);
        MoveWindow(state_, 0, 0, 0, 0, TRUE);
        MoveWindow(button_, (width - buttonSize) / 2 - ring, Px(40) - ring, buttonSize + 2 * ring, Px(kButtonHeight) + 2 * ring, TRUE);
        return;
    }
    // the pane opened from the rail: the menu button before the state
    int menuWidth = narrow_ ? buttonSize + Px(8) : 0;
    MoveWindow(menu_, Px(6) - ring, (Px(kStatusHeight) - Px(kButtonHeight)) / 2 - ring, buttonSize + 2 * ring, Px(kButtonHeight) + 2 * ring, TRUE);
    // the button as wide as its longer word needs, so it keeps its size when it changes
    HDC dc = GetDC(button_);
    int words = std::max(look::TextWidth(dc, fonts_.text, gen::words::Start), look::TextWidth(dc, fonts_.text, gen::words::Stop));
    ReleaseDC(button_, dc);
    int buttonWidth = std::max(Px(64), words + Px(28));
    int buttonHeight = Px(kButtonHeight);
    // its right edge where the selection of the rows under it ends
    int buttonLeft = width - Px(4) - buttonWidth;
    int band = Px(kStatusHeight);
    MoveWindow(button_, buttonLeft - ring, (band - buttonHeight) / 2 - ring, buttonWidth + 2 * ring, buttonHeight + 2 * ring, TRUE);

    // the dot and the state on one line, where IMAP listens (or that nothing does) under it, in every state the same
    int lineHeight = Px(20);
    int left = Px(16) + menuWidth;
    int stateTop = (band - lineHeight - Px(18)) / 2;
    MoveWindow(state_, left, stateTop, buttonLeft - Px(8) - left, lineHeight, TRUE);
    int textLeft = left + Px(18);
    MoveWindow(detail_, textLeft, stateTop + lineHeight, buttonLeft - Px(8) - textLeft, Px(18), TRUE);
}

void Sidebar::Update(const AppState& state) {
    if (state.server != shown_.server || state.detail != shown_.detail) {
        bool running = state.server == ServerState::Running;
        // Start turns into Stop: the button's look changes with its words
        bool button = running != (shown_.server == ServerState::Running) || (state.server == ServerState::Starting) != (shown_.server == ServerState::Starting);
        shown_.server = state.server;
        shown_.detail = state.detail;
        SetWindowTextW(state_, StateLabel(state.server));
        SetWindowTextW(detail_, state.detail.c_str());
        InvalidateRect(state_, nullptr, FALSE);
        InvalidateRect(detail_, nullptr, FALSE);
        if (button) {
            SetWindowTextW(button_, running ? gen::words::Stop : gen::words::Start);
            ui::Tip(button_, running ? L"Stop the server" : L"Start the server");
            EnableWindow(button_, state.server != ServerState::Starting);
            InvalidateRect(button_, nullptr, FALSE);
        }
    }
    // a count drawn again only in its row, and in its name for screen readers ("Connections, 2 open sessions")
    for (const gen::SectionInfo& info : gen::kSections) {
        if (info.badge && BadgeCount(state, info.badge) != BadgeCount(shown_, info.badge)) {
            InvalidateRow(RowOf(info.id));
            AccessibleRowName(list_, RowOf(info.id), RowName(info, BadgeCount(state, info.badge)));
        }
    }
    shown_.openSessions = state.openSessions;
    shown_.outboxUnread = state.outboxUnread;
}

int Sidebar::RowOf(gen::Section section) const {
    for (size_t row = 0; row < rows_.size(); row++) {
        if (!rows_[row].header && gen::kSections[rows_[row].index].id == section) {
            return static_cast<int>(row);
        }
    }
    return -1;
}

void Sidebar::InvalidateRow(int row) {
    RECT rect;
    if (row >= 0 && SendMessageW(list_, LB_GETITEMRECT, row, reinterpret_cast<LPARAM>(&rect)) != LB_ERR) {
        InvalidateRect(list_, &rect, FALSE);
    }
}

void Sidebar::Select(gen::Section section) {
    selectedRow_ = RowOf(section);
    SendMessageW(list_, LB_SETCURSEL, selectedRow_, 0);
}

bool Sidebar::MeasureItem(MEASUREITEMSTRUCT& item) {
    if (item.CtlID != IDC_SECTIONS) {
        return false;
    }
    // the rows are added in the order of rows_, each measured as it is added
    size_t row = item.itemID < rows_.size() ? item.itemID : rows_.size() - 1;
    item.itemHeight = static_cast<UINT>(RowHeight(row));
    return true;
}

bool Sidebar::DrawItem(const DRAWITEMSTRUCT& item) {
    switch (item.CtlID) {
        case IDC_SECTIONS:
            DrawRow(item);
            return true;
        case IDC_STATE:
        case IDC_DETAIL:
            DrawStatus(item);
            return true;
        case IDC_SERVER:
        case IDC_RAIL_MENU:
            DrawButton(item);
            return true;
    }
    return false;
}

bool Sidebar::Command(int id, int code) {
    if (id == IDC_RAIL_MENU && code == BN_CLICKED) {
        if (onMenu) {
            onMenu();
        }
        return true;
    }
    if (id == IDC_SERVER && code == BN_CLICKED) {
        if (onServer) {
            onServer();
        }
        return true;
    }
    if (id != IDC_SECTIONS || code != LBN_SELCHANGE) {
        return false;
    }
    int row = static_cast<int>(SendMessageW(list_, LB_GETCURSEL, 0, 0));
    auto valid = [&](int index) { return index >= 0 && index < static_cast<int>(rows_.size()) && !rows_[index].header; };
    if (row >= 0 && !valid(row)) {
        // a group's title is not a section: a click on it keeps the selection, the arrow keys go on past it (or back,
        // at the top)
        int target = selectedRow_;
        if (GetKeyState(VK_LBUTTON) >= 0) {
            int step = row > selectedRow_ ? 1 : -1;
            target = valid(row + step) ? row + step : valid(row - step) ? row - step : selectedRow_;
        }
        SendMessageW(list_, LB_SETCURSEL, target, 0);
        row = target;
    }
    if (valid(row) && row != selectedRow_) {
        selectedRow_ = row;
        if (onSelect) {
            onSelect(gen::kSections[rows_[row].index].id);
        }
    }
    return true;
}

const look::AlphaMask& Sidebar::Icon(size_t section) {
    int size = Px(kIconSize);
    if (iconSize_ != size) {
        icons_.clear();
        for (const gen::SectionInfo& info : gen::kSections) {
            icons_.push_back(IconMask(info.icon, size));
        }
        iconSize_ = size;
    }
    return icons_[section];
}

void Sidebar::DrawRow(const DRAWITEMSTRUCT& item) {
    if (item.itemID >= rows_.size()) {
        return;
    }
    const Row& row = rows_[item.itemID];
    bool dark = look::Dark();
    RECT rect = item.rcItem;
    look::Canvas canvas(item.hDC, rect, look::Glass(), look::Color(look::Role::Mica));
    if (row.header && g_compact) {
        // a line between the groups instead of their titles
        if (item.itemID > 0) {
            int middle = (rect.top + rect.bottom) / 2;
            canvas.Fill({rect.left + Px(10), middle, rect.right - Px(10), middle + Px(1)}, look::Argb(255, look::Color(look::Role::Divider)));
        }
        return;
    }
    if (row.header) {
        RECT words = {rect.left + Px(16), rect.top, rect.right - Px(16), rect.bottom - Px(7)};
        canvas.Text(gen::kGroupTitles[row.index], words, look::Color(look::Role::GrayText), fonts_.semibold,
                    DT_LEFT | DT_BOTTOM | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
        return;
    }
    RECT pill = {rect.left + Px(4), rect.top + Px(2), rect.right - Px(4), rect.bottom - Px(2)};
    int radius = Px(4);
    bool selected = (item.itemState & ODS_SELECTED) != 0;
    if (selected) {
        canvas.Fill(pill, look::fill::Selected(dark), radius);
    } else if (hot_ == static_cast<int>(item.itemID)) {
        canvas.Fill(pill, look::fill::Hot(dark), radius);
    }
    int middle = (pill.top + pill.bottom) / 2;
    if (selected) {
        // the accent's short bar at the row's left, as Windows 11's navigation panes mark the selection
        int barWidth = std::max(2, Px(3));
        RECT bar = {pill.left, middle - Px(8), pill.left + barWidth, middle + Px(8)};
        canvas.Fill(bar, look::Argb(255, look::Color(look::Role::Accent)), barWidth / 2);
    }
    COLORREF ink = look::Color(look::Role::Text);
    const look::AlphaMask& icon = Icon(row.index);
    int iconLeft = g_compact ? (pill.left + pill.right - icon.size) / 2 : pill.left + Px(12);
    canvas.Mask(icon, iconLeft, middle - icon.size / 2, ink);
    if (g_compact) {
        // a count as a dot on the icon, the number is in the row's name for screen readers
        if (BadgeCount(shown_, gen::kSections[row.index].badge) > 0) {
            int size = Px(6);
            canvas.Ellipse(
                {iconLeft + icon.size - size / 2, middle - icon.size / 2 - size / 2, iconLeft + icon.size + size / 2, middle - icon.size / 2 + size / 2},
                look::Argb(255, look::Color(look::Role::Accent)));
        }
    } else {
        DrawRowWords(canvas, row, pill, iconLeft);
    }
    if ((item.itemState & ODS_FOCUS) && !(item.itemState & ODS_NOFOCUSRECT) && !listPointer_) {
        // around the row, so its tint and the accent's bar stay as they are
        RECT ring = pill;
        InflateRect(&ring, Px(2), Px(2));
        canvas.FocusRing(ring, radius + Px(2));
    }
}

void Sidebar::DrawRowWords(look::Canvas& canvas, const Row& row, const RECT& pill, int iconLeft) {
    COLORREF ink = look::Color(look::Role::Text);
    int count = BadgeCount(shown_, gen::kSections[row.index].badge);
    RECT words = {iconLeft + Px(kIconSize) + Px(12), pill.top, pill.right - Px(12), pill.bottom};
    if (count > 0) {
        std::wstring number = std::to_wstring(count);
        canvas.Text(number, words, look::Color(look::Role::GrayText), fonts_.text, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
        words.right -= look::TextWidth(canvas.dc(), fonts_.text, number) + Px(8);
    }
    canvas.Text(gen::kSections[row.index].title, words, ink, fonts_.text, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
}

void Sidebar::DrawStatus(const DRAWITEMSTRUCT& item) {
    RECT rect = item.rcItem;
    look::Canvas canvas(item.hDC, rect, look::Glass(), look::Color(look::Role::Mica));
    std::wstring text = GetWindowString(item.hwndItem);
    if (item.CtlID == IDC_DETAIL) {
        canvas.Text(text, rect, look::Color(look::Role::GrayText), fonts_.text, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
        return;
    }
    int size = Px(8);
    int middle = (rect.top + rect.bottom) / 2;
    int dotLeft = g_compact ? (rect.left + rect.right - size) / 2 : rect.left + Px(1);
    RECT dot = {dotLeft, middle - size / 2, dotLeft + size, middle - size / 2 + size};
    canvas.Ellipse(dot, look::Argb(255, look::StatusColor(shown_.server, look::Dark())));
    if (g_compact) {
        return;
    }
    RECT words = {rect.left + Px(18), rect.top, rect.right, rect.bottom};
    canvas.Text(text, words, look::Color(look::Role::Text), fonts_.semibold, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
}

void Sidebar::DrawButton(const DRAWITEMSTRUCT& item) {
    look::Canvas canvas(item.hDC, item.rcItem, look::Glass(), look::Color(look::Role::Mica));
    RECT face = item.rcItem;
    InflateRect(&face, -Px(kRingSpace), -Px(kRingSpace));
    look::ControlState state;
    state.disabled = (item.itemState & ODS_DISABLED) != 0;
    state.pressed = (item.itemState & ODS_SELECTED) != 0;
    state.hot = buttonHot_ && !state.disabled && item.CtlID == IDC_SERVER;
    state.focus = (item.itemState & ODS_FOCUS) && !(item.itemState & ODS_NOFOCUSRECT) && look::ShowsFocus(item.hwndItem) && !buttonPointer_;
    // Start is what to do while the server does not listen: the accent button
    auto kind = shown_.server != ServerState::Running ? look::ButtonKind::Accent : look::ButtonKind::Standard;
    if (item.CtlID == IDC_RAIL_MENU) {
        look::DrawButton(canvas, face, look::ButtonKind::Subtle, state, L"", fonts_.text, fonts_.dpi, Px(kRingSpace));
        look::AlphaMask icon = IconMask("navigation", Px(16));
        canvas.Mask(icon, (face.left + face.right - icon.size) / 2, (face.top + face.bottom - icon.size) / 2, look::Color(look::Role::Text));
        return;
    }
    if (g_compact) {
        // the filled glyph of what a click does; the words stay the button's name
        look::DrawButton(canvas, face, kind, state, L"", fonts_.text, fonts_.dpi, Px(kRingSpace));
        look::AlphaMask icon = IconMask(shown_.server == ServerState::Running ? "stop_filled" : "play_filled", Px(16));
        COLORREF ink = kind == look::ButtonKind::Accent && !state.disabled ? RGB(255, 255, 255)
                                                                           : look::Color(state.disabled ? look::Role::GrayText : look::Role::Text);
        if (kind == look::ButtonKind::Accent && !state.disabled && look::Dark()) {
            ink = RGB(0, 0, 0);
        }
        canvas.Mask(icon, (face.left + face.right - icon.size) / 2, (face.top + face.bottom - icon.size) / 2, ink);
        // the server's state: a full 8 pixel dot on the button's top right corner, with a ring of the rail's color
        int size = Px(8), ring = Px(2);
        RECT dot = {face.right - size + Px(2), face.top - Px(2), face.right + Px(2), face.top - Px(2) + size};
        RECT edge = dot;
        InflateRect(&edge, ring, ring);
        canvas.Ellipse(edge, look::Argb(255, look::Color(look::Role::Mica)));
        canvas.Ellipse(dot, look::Argb(255, look::StatusColor(shown_.server, look::Dark())));
        return;
    }
    look::DrawButton(canvas, face, kind, state, GetWindowString(item.hwndItem), fonts_.text, fonts_.dpi, Px(kRingSpace));
}

LRESULT CALLBACK Sidebar::ListProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR self) {
    auto* sidebar = reinterpret_cast<Sidebar*>(self);
    auto invalidate = [sidebar](int row) { sidebar->InvalidateRow(row); };
    switch (message) {
        case WM_MOUSEMOVE: {
            // the row under the mouse, none over a group's title or below the rows
            LRESULT hit = SendMessageW(hwnd, LB_ITEMFROMPOINT, 0, lParam);
            int row = HIWORD(hit) ? -1 : static_cast<int>(LOWORD(hit));
            if (row >= static_cast<int>(sidebar->rows_.size()) || (row >= 0 && sidebar->rows_[row].header)) {
                row = -1;
            }
            if (row != sidebar->hot_) {
                invalidate(sidebar->hot_);
                sidebar->hot_ = row;
                invalidate(row);
                TRACKMOUSEEVENT track = {sizeof(track), TME_LEAVE, hwnd, 0};
                TrackMouseEvent(&track);
            }
            break;
        }
        case WM_MOUSELEAVE:
            invalidate(sidebar->hot_);
            sidebar->hot_ = -1;
            break;
        case WM_LBUTTONDOWN:
        case WM_KEYDOWN:
        case WM_SETFOCUS:
            // the focus ring only while the keyboard moved the focus, as Fluent's focus visuals
            if (bool pointer = message == WM_LBUTTONDOWN || (message == WM_SETFOCUS && GetKeyState(VK_LBUTTON) < 0); pointer != sidebar->listPointer_) {
                sidebar->listPointer_ = pointer;
                invalidate(static_cast<int>(SendMessageW(hwnd, LB_GETCURSEL, 0, 0)));
            }
            break;
        case WM_NCDESTROY:
            RemoveWindowSubclass(hwnd, ListProc, 0);
            break;
    }
    return DefSubclassProc(hwnd, message, wParam, lParam);
}

LRESULT CALLBACK Sidebar::ButtonProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR self) {
    auto* sidebar = reinterpret_cast<Sidebar*>(self);
    switch (message) {
        case WM_LBUTTONDBLCLK:
            // a quick second click is a click (Stop, then Start), as push buttons take it
            return DefSubclassProc(hwnd, WM_LBUTTONDOWN, wParam, lParam);
        case WM_MOUSEMOVE:
            if (!sidebar->buttonHot_) {
                sidebar->buttonHot_ = true;
                TRACKMOUSEEVENT track = {sizeof(track), TME_LEAVE, hwnd, 0};
                TrackMouseEvent(&track);
                InvalidateRect(hwnd, nullptr, FALSE);
            }
            break;
        case WM_MOUSELEAVE:
            sidebar->buttonHot_ = false;
            InvalidateRect(hwnd, nullptr, FALSE);
            break;
        case WM_LBUTTONDOWN:
        case WM_KEYDOWN:
        case WM_SETFOCUS:
            sidebar->buttonPointer_ = message == WM_LBUTTONDOWN || (message == WM_SETFOCUS && GetKeyState(VK_LBUTTON) < 0);
            InvalidateRect(hwnd, nullptr, FALSE);
            break;
        case WM_NCDESTROY:
            RemoveWindowSubclass(hwnd, ButtonProc, 0);
            break;
    }
    return DefSubclassProc(hwnd, message, wParam, lParam);
}
