// The sidebar of the main window (docs/design.md): the server's state at the top (a colored dot, Running or Stopped,
// where IMAP listens, and Start or Stop), then the sections in their groups, drawn as Windows 11 draws a navigation
// pane over Mica: a rounded tint under the mouse and on the selected row, the accent's short bar beside it, the icon
// in the text's ink. The rows are an owner-drawn list box, so the keyboard, the focus and the names screen readers
// read come with it
#include "app.h"

#include <algorithm>

namespace {

// sizes at 96 DPI
constexpr int kWidth = 240;
constexpr int kStatusHeight = 64;
constexpr int kHeaderHeight = 32;
constexpr int kRowHeight = 34;
constexpr int kIconSize = 16;
constexpr int kButtonHeight = 32;
// the button's window is this much larger on every side than the button, for the focus ring around it
constexpr int kRingSpace = 3;

bool Keyboard(HWND window) {
    return !(SendMessageW(window, WM_QUERYUISTATE, 0, 0) & UISF_HIDEFOCUS);
}

// Windows 11's focus ring: two pixels in the text's color along the inside of `rect`
void FocusRing(look::Canvas& canvas, RECT rect, int radius) {
    uint32_t ink = look::Argb(255, look::Color(look::Role::Text));
    canvas.Stroke(rect, ink, radius);
    InflateRect(&rect, -1, -1);
    canvas.Stroke(rect, ink, std::max(0, radius - 1));
}

look::Status DotStatus(ServerState state) {
    switch (state) {
        case ServerState::Running:
            return look::Status::Running;
        case ServerState::Starting:
            return look::Status::Starting;
        case ServerState::Failed:
            return look::Status::Failed;
        case ServerState::Stopped:
            break;
    }
    return look::Status::Stopped;
}

}  // namespace

int Sidebar::Width(UINT dpi) {
    return look::Scale(kWidth, dpi);
}

int Sidebar::Height(UINT dpi) {
    int rows = kStatusHeight + static_cast<int>(std::size(gen::kGroupTitles)) * kHeaderHeight + static_cast<int>(std::size(gen::kSections)) * kRowHeight;
    return look::Scale(rows + 12, dpi);
}

void Sidebar::Create(HWND parent) {
    parent_ = parent;
    HINSTANCE instance = GetModuleHandleW(nullptr);
    auto child = [&](const wchar_t* className, const wchar_t* text, DWORD style, int id) {
        HWND control = CreateWindowExW(0, className, text, WS_CHILD | WS_VISIBLE | style, 0, 0, 0, 0, parent,
                                       reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), instance, nullptr);
        SendMessageW(control, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.text), FALSE);
        return control;
    };
    state_ = child(L"STATIC", StateLabel(server_), SS_OWNERDRAW | SS_NOPREFIX, IDC_STATE);
    detail_ = child(L"STATIC", L"", SS_OWNERDRAW | SS_NOPREFIX, IDC_DETAIL);
    button_ = child(L"BUTTON", gen::words::Start, WS_TABSTOP | BS_OWNERDRAW, IDC_SERVER);
    list_ = child(L"LISTBOX", L"Sections", WS_TABSTOP | LBS_OWNERDRAWVARIABLE | LBS_HASSTRINGS | LBS_NOTIFY | LBS_NOINTEGRALHEIGHT, IDC_SECTIONS);
    SetWindowSubclass(list_, ListProc, 0, reinterpret_cast<DWORD_PTR>(this));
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
    Select(selected_);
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
        SendMessageW(list_, LB_SETITEMHEIGHT, i, Px(rows_[i].header ? kHeaderHeight : kRowHeight));
    }
}

void Sidebar::Layout(int height) {
    LayoutStatus();
    int top = Px(kStatusHeight);
    MoveWindow(list_, 0, top, Width(fonts_.dpi), std::max(0, height - top), TRUE);
}

void Sidebar::LayoutStatus() {
    int width = Width(fonts_.dpi);
    // the button as wide as its longer word needs, so it keeps its size when it changes
    HDC dc = GetDC(button_);
    int words = std::max(look::TextWidth(dc, fonts_.text, gen::words::Start), look::TextWidth(dc, fonts_.text, gen::words::Stop));
    ReleaseDC(button_, dc);
    int buttonWidth = std::max(Px(64), words + Px(28));
    int buttonHeight = Px(kButtonHeight);
    // its right edge where the selection of the rows under it ends
    int buttonLeft = width - Px(4) - buttonWidth;
    int band = Px(kStatusHeight);
    int ring = Px(kRingSpace);
    MoveWindow(button_, buttonLeft - ring, (band - buttonHeight) / 2 - ring, buttonWidth + 2 * ring, buttonHeight + 2 * ring, TRUE);

    // the dot and the state on one line, where IMAP listens (or that nothing does) under it, in every state the same
    int lineHeight = Px(20);
    int left = Px(16);
    int stateTop = (band - lineHeight - Px(18)) / 2;
    MoveWindow(state_, left, stateTop, buttonLeft - Px(8) - left, lineHeight, TRUE);
    int textLeft = left + Px(18);
    MoveWindow(detail_, textLeft, stateTop + lineHeight, buttonLeft - Px(8) - textLeft, Px(18), TRUE);
}

void Sidebar::Update(const AppState& state) {
    bool changed = state.server != server_;
    server_ = state.server;
    SetWindowTextW(state_, StateLabel(state.server));
    std::wstring detail = gen::words::StateNotListening;
    if (state.server == ServerState::Failed) {
        detail = state.error;
    } else if (state.server == ServerState::Running) {
        std::string host = JsonString(state.status, "host");
        detail = L"IMAP " + Widen(host.empty() ? "127.0.0.1" : host) + L":" + std::to_wstring(state.status.value("imapPort", 0));
    }
    if (detail != GetWindowString(detail_)) {
        SetWindowTextW(detail_, detail.c_str());
        changed = true;
    }
    SetWindowTextW(button_, state.server == ServerState::Running ? gen::words::Stop : gen::words::Start);
    EnableWindow(button_, state.server != ServerState::Starting);
    if (changed) {
        LayoutStatus();
    }
    InvalidateRect(state_, nullptr, FALSE);
    InvalidateRect(detail_, nullptr, FALSE);
    InvalidateRect(button_, nullptr, FALSE);

    int counts[2] = {state.openSessions, state.outboxUnread};
    for (int i = 0; i < 2; i++) {
        if (counts[i] == counts_[i]) {
            continue;
        }
        counts_[i] = counts[i];
        gen::Section section = i == 0 ? gen::Section::Connections : gen::Section::Messages;
        for (size_t row = 0; row < rows_.size(); row++) {
            if (!rows_[row].header && gen::kSections[rows_[row].index].id == section) {
                RECT rect;
                SendMessageW(list_, LB_GETITEMRECT, row, reinterpret_cast<LPARAM>(&rect));
                InvalidateRect(list_, &rect, FALSE);
            }
        }
    }
}

void Sidebar::Select(gen::Section section) {
    selected_ = section;
    for (size_t row = 0; row < rows_.size(); row++) {
        if (!rows_[row].header && gen::kSections[rows_[row].index].id == section) {
            selectedRow_ = static_cast<int>(row);
            SendMessageW(list_, LB_SETCURSEL, row, 0);
        }
    }
}

bool Sidebar::MeasureItem(MEASUREITEMSTRUCT& item) {
    if (item.CtlID != IDC_SECTIONS) {
        return false;
    }
    // the rows are added in the order of rows_, each measured as it is added
    size_t row = item.itemID < rows_.size() ? item.itemID : rows_.size() - 1;
    item.itemHeight = static_cast<UINT>(Px(rows_[row].header ? kHeaderHeight : kRowHeight));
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
            DrawButton(item);
            return true;
    }
    return false;
}

bool Sidebar::Command(int id, int code) {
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
        selected_ = gen::kSections[rows_[row].index].id;
        if (onSelect) {
            onSelect(selected_);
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
    int iconLeft = pill.left + Px(12);
    canvas.Mask(icon, iconLeft, middle - icon.size / 2, ink);

    gen::Section section = gen::kSections[row.index].id;
    int count = section == gen::Section::Connections ? counts_[0] : section == gen::Section::Messages ? counts_[1] : 0;
    RECT words = {iconLeft + Px(kIconSize) + Px(12), pill.top, pill.right - Px(12), pill.bottom};
    if (count > 0) {
        std::wstring number = std::to_wstring(count);
        canvas.Text(number, words, look::Color(look::Role::GrayText), fonts_.text, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
        words.right -= look::TextWidth(canvas.dc(), fonts_.text, number) + Px(8);
    }
    canvas.Text(gen::kSections[row.index].title, words, ink, fonts_.text, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
    if ((item.itemState & ODS_FOCUS) && !(item.itemState & ODS_NOFOCUSRECT) && !listPointer_) {
        // around the row, so its tint and the accent's bar stay as they are
        RECT ring = pill;
        InflateRect(&ring, Px(2), Px(2));
        FocusRing(canvas, ring, radius + Px(2));
    }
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
    RECT dot = {rect.left + Px(1), middle - size / 2, rect.left + Px(1) + size, middle - size / 2 + size};
    canvas.Ellipse(dot, look::Argb(255, look::StatusColor(DotStatus(server_), look::Dark())));
    RECT words = {rect.left + Px(18), rect.top, rect.right, rect.bottom};
    canvas.Text(text, words, look::Color(look::Role::Text), fonts_.semibold, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
}

void Sidebar::DrawButton(const DRAWITEMSTRUCT& item) {
    bool dark = look::Dark();
    look::Canvas canvas(item.hDC, item.rcItem, look::Glass(), look::Color(look::Role::Mica));
    RECT rect = item.rcItem;
    InflateRect(&rect, -Px(kRingSpace), -Px(kRingSpace));
    bool disabled = (item.itemState & ODS_DISABLED) != 0;
    bool pressed = (item.itemState & ODS_SELECTED) != 0;
    bool hot = buttonHot_ && !disabled;
    int radius = Px(4);
    COLORREF ink;
    if (server_ != ServerState::Running) {
        // Start is what to do while the server does not listen: WinUI's accent button
        COLORREF accent = disabled ? look::Color(look::Role::GrayText) : look::Color(look::Role::Accent);
        canvas.Fill(rect, look::Argb(pressed ? 0xD9 : hot ? 0xE6 : 0xFF, accent), radius);
        canvas.Stroke(rect, dark ? look::Argb(0x14, RGB(0, 0, 0)) : look::Argb(0x14, RGB(0xFF, 0xFF, 0xFF)), radius);
        if (!pressed) {
            canvas.BottomEdge(rect, look::Argb(0x66, RGB(0, 0, 0)), radius);
        }
        ink = look::TextOnAccent(dark);
    } else {
        uint32_t face = pressed ? look::fill::ButtonPressed(dark) : hot ? look::fill::ButtonHot(dark) : look::fill::Button(dark);
        canvas.Fill(rect, face, radius);
        // WinUI's control edge: a faint line around, a stronger one at the bottom in light
        canvas.Stroke(rect, dark ? look::Argb(0x12, RGB(0xFF, 0xFF, 0xFF)) : look::Argb(0x0F, RGB(0, 0, 0)), radius);
        if (!dark && !pressed) {
            canvas.BottomEdge(rect, look::fill::ButtonEdge(dark), radius);
        }
        ink = look::Color(disabled || pressed ? look::Role::GrayText : look::Role::Text);
    }
    canvas.Text(GetWindowString(item.hwndItem), rect, ink, fonts_.text, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
    if ((item.itemState & ODS_FOCUS) && !(item.itemState & ODS_NOFOCUSRECT) && Keyboard(item.hwndItem) && !buttonPointer_) {
        FocusRing(canvas, item.rcItem, radius + Px(kRingSpace));
    }
}

LRESULT CALLBACK Sidebar::ListProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR self) {
    auto* sidebar = reinterpret_cast<Sidebar*>(self);
    auto invalidate = [hwnd](int row) {
        RECT rect;
        if (row >= 0 && SendMessageW(hwnd, LB_GETITEMRECT, row, reinterpret_cast<LPARAM>(&rect)) != LB_ERR) {
            InvalidateRect(hwnd, &rect, FALSE);
        }
    };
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
            if (bool pointer = message == WM_LBUTTONDOWN || (message == WM_SETFOCUS && GetKeyState(VK_LBUTTON) < 0);
                pointer != sidebar->listPointer_) {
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
