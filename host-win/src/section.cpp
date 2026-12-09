// The selected section on the right of the main window (docs/design.md): the restart bar while the settings differ
// from the running ones, the section's title, the line that says what it is for, and its content on the layer that
// lies over Mica. Settings are groups of rows on cards as Windows 11 Settings shows them (4 pixel corners, a one-pixel
// edge, rows of 48 pixels at least: the title and a gray line on the left, the control on the right); the form scrolls
// under the bar. Connections fills the section with its own view (connections.cpp)
#include "app.h"

#include <algorithm>
#include <climits>

namespace {

const wchar_t* kSectionClass = L"ImapKitDesktopSection";
// a refresh asked for while the window handled a message, done once that is over
constexpr UINT WM_SECTION_REFRESH = WM_APP + 20;
// a reply of the sidecar for this section, lParam is a Reply* that the receiver deletes
constexpr UINT WM_SECTION_REPLY = WM_APP + 21;

// sizes at 96 DPI
constexpr int kTextWidth = 720;   // the forms read best up to this wide
constexpr int kLeft = 28;         // the content from the window's left edge (8 more from the layer's)
constexpr int kRight = 36;
constexpr int kRowPadding = 16;   // the words and controls of a row from the card's edges
constexpr int kRowHeight = 52;
constexpr int kHeadingRowHeight = 36;
constexpr int kGap = 10;
constexpr int kFullMargin = 16;  // Connections, Messages and Client: their content from the layer's right and bottom
constexpr int kTitleMinimum = 120;  // a row's title keeps this much width, its labels and drop-downs give it up          // between the controls of a row
constexpr int kBarHeight = 52;

bool IsClass(HWND window, const wchar_t* name) {
    wchar_t own[32] = L"";
    GetClassNameW(window, own, static_cast<int>(std::size(own)));
    return _wcsicmp(own, name) == 0;
}

}  // namespace

void SectionView::Create(HWND parent) {
    HINSTANCE instance = GetModuleHandleW(nullptr);
    WNDCLASSW wc = {};
    if (!GetClassInfoW(instance, kSectionClass, &wc)) {
        wc.lpfnWndProc = Proc;
        wc.hInstance = instance;
        wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
        wc.lpszClassName = kSectionClass;
        RegisterClassW(&wc);
    }
    hwnd_ = CreateWindowExW(WS_EX_CONTROLPARENT, kSectionClass, L"", WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_CLIPCHILDREN | WS_VSCROLL, 0, 0, 0, 0, parent,
                            reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_SECTION)), instance, this);
    // the scroll bar as Windows 11's own apps have it, light or dark (again on a change of the look, OnLookChange)
    look::ThemeScrollHost(hwnd_);
    title_ = ui::Label(hwnd_, L"", IDC_TITLE, SS_LEFTNOWORDWRAP | SS_ENDELLIPSIS);
    subtitle_ = ui::Label(hwnd_, L"", IDC_SUBTITLE);
    SetInk(subtitle_, look::Role::GrayText);
    barText_ = ui::Label(hwnd_, gen::words::RestartBar, IDC_BAR_TEXT, SS_LEFTNOWORDWRAP | SS_ENDELLIPSIS);
    discard_ = ui::Button(hwnd_, gen::words::Discard, IDC_DISCARD);
    restart_ = ui::Button(hwnd_, gen::words::Restart, IDC_RESTART, look::ButtonKind::Accent);
    SetFonts(fonts_);
}

void SectionView::SetFonts(const Fonts& fonts) {
    fonts_ = fonts;
    heights_.clear();
    if (!hwnd_) {
        return;
    }
    // the words of every control: the title's, the lines' and the descriptions' are set below
    EnumChildWindows(
        hwnd_,
        [](HWND child, LPARAM font) {
            SendMessageW(child, WM_SETFONT, static_cast<WPARAM>(font), FALSE);
            return TRUE;
        },
        reinterpret_cast<LPARAM>(fonts_.body));
    SendMessageW(title_, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.title), FALSE);
    SendMessageW(subtitle_, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.text), FALSE);
    SendMessageW(barText_, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.text), FALSE);
    for (auto& group : groups_) {
        if (group->heading) {
            SendMessageW(group->heading, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.heading), FALSE);
        }
        if (group->description) {
            SendMessageW(group->description, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.text), FALSE);
        }
        for (Row& row : group->rows) {
            if (row.description) {
                SendMessageW(row.description, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.text), FALSE);
            }
            if (row.code) {
                SendMessageW(row.code, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.mono), FALSE);
            }
            if ((row.kind == RowKind::Heading || row.kind == RowKind::Category) && row.title) {
                SendMessageW(row.title, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.semibold), FALSE);
            }
            if (row.strong && row.title) {
                SendMessageW(row.title, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.heading), FALSE);
            }
        }
    }
    if (full_) {
        full_->SetFonts(fonts_);
    }
    LayoutChildren();
}

void SectionView::Clear() {
    full_.reset();
    for (auto& group : groups_) {
        DestroyRows(*group);
        for (HWND window : {group->heading, group->description}) {
            if (window) {
                DestroyWindow(window);
            }
        }
        for (HWND window : group->accessory) {
            DestroyWindow(window);
        }
    }
    groups_.clear();
    heights_.clear();
    handlers_.clear();
    widths_.clear();
    fields_.clear();
    for (auto it = inks_.begin(); it != inks_.end();) {
        it = IsWindow(it->first) ? std::next(it) : inks_.erase(it);
    }
    cache = json::object();
    nextId_ = IDC_FIRST_DYNAMIC;
    scroll_ = 0;
    generation_++;
}

void SectionView::DestroyRows(Group& group) {
    for (Row& row : group.rows) {
        for (HWND window : {row.title, row.description, row.code}) {
            if (window) {
                inks_.erase(window);
                DestroyWindow(window);
            }
        }
        for (HWND control : row.controls) {
            widths_.erase(control);
            inks_.erase(control);
            std::erase(fields_, control);
            DestroyWindow(control);
        }
    }
    group.rows.clear();
}

void SectionView::Show(gen::Section section) {
    // the keyboard stays in the section's window rather than going with a control that goes away
    if (IsChild(hwnd_, GetFocus())) {
        SetFocus(hwnd_);
    }
    SendMessageW(hwnd_, WM_SETREDRAW, FALSE, 0);
    Clear();
    section_ = section;
    for (const gen::SectionInfo& info : gen::kSections) {
        if (info.id == section) {
            SetWindowTextW(title_, info.title);
            // screen readers read the section's window as a group with its title
            AccessibleGroup(hwnd_, info.title);
            SetWindowTextW(subtitle_, info.subtitle);
        }
    }
    if (section == gen::Section::Connections) {
        full_ = std::make_unique<ConnectionsView>(hwnd_, fonts_);
    } else if (section == gen::Section::Client) {
        full_ = std::make_unique<ClientView>(hwnd_, fonts_);
    } else if (section == gen::Section::Messages) {
        full_ = std::make_unique<MessagesView>(hwnd_, fonts_);
    } else if (section == gen::Section::Accounts) {
        full_ = std::make_unique<AccountsView>(hwnd_, fonts_);
    } else {
        BuildSection(*this, section);
    }
    SetFonts(fonts_);
    Refresh();
    SendMessageW(hwnd_, WM_SETREDRAW, TRUE, 0);
    RedrawWindow(hwnd_, nullptr, nullptr, RDW_INVALIDATE | RDW_ERASE | RDW_ALLCHILDREN | RDW_FRAME);
}

void SectionView::Refresh() {
    if (!refreshPosted_ && hwnd_) {
        refreshPosted_ = true;
        PostMessageW(hwnd_, WM_SECTION_REFRESH, 0, 0);
    }
}

SectionView::Group& SectionView::AddGroup(const std::wstring& title, const std::wstring& description) {
    auto group = std::make_unique<Group>();
    if (!title.empty()) {
        group->heading = ui::Label(hwnd_, title, 0, SS_LEFTNOWORDWRAP | SS_ENDELLIPSIS);
    }
    if (!description.empty()) {
        group->description = ui::Label(hwnd_, description, 0);
        SetInk(group->description, look::Role::GrayText);
    }
    groups_.push_back(std::move(group));
    return *groups_.back();
}

int SectionView::Handle(std::function<void(int code)> handler) {
    int id = nextId_++;
    handlers_[id] = std::move(handler);
    return id;
}

SectionView::Row& SectionView::AddRow(Group& group, RowKind kind, const std::wstring& title, const std::wstring& description, std::vector<HWND> controls) {
    Row row;
    row.kind = kind;
    row.title = ui::Label(hwnd_, title, 0);
    SendMessageW(row.title, WM_SETFONT, reinterpret_cast<WPARAM>(kind == RowKind::Heading || kind == RowKind::Category ? fonts_.semibold : fonts_.body), FALSE);
    if (kind != RowKind::Normal && kind != RowKind::Category) {
        SetInk(row.title, look::Role::GrayText);
    }
    // the tab order follows the rows: the controls after the row's title, which screen readers read as their name
    for (HWND control : controls) {
        SetWindowPos(control, HWND_BOTTOM, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
        SendMessageW(control, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.body), FALSE);
        if (IsClass(control, L"Edit")) {
            fields_.push_back(control);
        }
    }
    if (!description.empty()) {
        row.description = ui::Label(hwnd_, description, 0);
        SendMessageW(row.description, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.text), FALSE);
        SetInk(row.description, look::Role::GrayText);
    }
    row.controls = std::move(controls);
    group.rows.push_back(std::move(row));
    return group.rows.back();
}

void SectionView::SetWidth(HWND control, int width) {
    widths_[control] = width;
}

void SectionView::SetInk(HWND label, look::Role role) {
    inks_[label] = role;
}

void SectionView::DropHeading(Group& group) {
    if (group.heading) {
        DestroyWindow(group.heading);
        group.heading = nullptr;
    }
}

void SectionView::SetCode(Row& row, const std::wstring& code) {
    row.code = ui::Label(hwnd_, code, 0, SS_LEFTNOWORDWRAP);
    SendMessageW(row.code, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.mono), FALSE);
    SetInk(row.code, look::Role::GrayText);
}

void SectionView::Ask(const std::string& method, const json& params, std::function<void(const json&)> done) {
    int generation = generation_;
    TheSidecar().Call(method, params, [this, generation, done](const json& result, const std::string& error) {
        // a reply for a section that is no longer shown is dropped
        if (generation != generation_) {
            return;
        }
        if (!error.empty()) {
            ReportError(error);
            return;
        }
        done(result);
        Refresh();
    });
}

int SectionView::WidthOf(HWND control) const {
    auto found = widths_.find(control);
    if (found != widths_.end()) {
        return Px(found->second);
    }
    if (ui::IsButton(control)) {
        return ui::ButtonWidth(control);
    }
    if (IsClass(control, L"Button")) {
        // a switch: On or Off and its track
        return Px(100);
    }
    // a label as wide as its words, at most half the form
    HDC dc = GetDC(control);
    int width = look::TextWidth(dc, reinterpret_cast<HFONT>(SendMessageW(control, WM_GETFONT, 0, 0)), GetWindowString(control)) + Px(2);
    ReleaseDC(control, dc);
    return std::min(width, Px(kTextWidth) / 2);
}

void SectionView::Layout(const RECT& area) {
    MoveWindow(hwnd_, area.left, area.top, area.right - area.left, area.bottom - area.top, TRUE);
    LayoutChildren();
}

// the moves of one layout, done together
struct SectionView::Placer {
    HDWP moves = nullptr;
    // content scrolled up under the restart bar goes out of sight (its controls would draw over the bar)
    void Place(HWND window, int x, int y, int w, int h) {
        if (window) {
            moves = DeferWindowPos(moves, window, nullptr, x, y, std::max(0, w), std::max(0, h), SWP_NOZORDER | SWP_NOACTIVATE);
        }
    }
};

int SectionView::TextHeightOf(HWND label, int width) {
    std::wstring words = GetWindowString(label);
    auto& known = heights_[{label, width}];
    if (known.second == 0 || known.first != words) {
        known = {words, look::TextHeight(label, reinterpret_cast<HFONT>(SendMessageW(label, WM_GETFONT, 0, 0)), words, width)};
    }
    return known.second;
}

// the restart bar while the settings differ from the running ones, as Windows 11's InfoBar: under the title at `top`,
// the content after it; the bottom of what it took (`top` when it does not show)
int SectionView::LayoutRestartBar(Placer& placer, int left, int width, int top) {
    bool changed = TheState().Changed();
    barShown_ = changed;
    for (HWND window : {barText_, discard_, restart_}) {
        ShowWindow(window, changed ? SW_SHOWNA : SW_HIDE);
    }
    if (!changed) {
        bar_ = {};
        return top;
    }
    // as wide as the cards (or a full view's content), on their edges
    bar_ = {left - 1, top, left + width + 1, top + Px(kBarHeight)};
    int buttonHeight = ui::ButtonHeight(fonts_.dpi);
    int middle = (bar_.top + bar_.bottom) / 2;
    int right = bar_.right - Px(10);
    int restartWidth = ui::ButtonWidth(restart_), discardWidth = ui::ButtonWidth(discard_);
    placer.Place(restart_, right - restartWidth, middle - buttonHeight / 2, restartWidth, buttonHeight);
    placer.Place(discard_, right - restartWidth - discardWidth, middle - buttonHeight / 2, discardWidth, buttonHeight);
    int textLeft = bar_.left + Px(44);
    placer.Place(barText_, textLeft, middle - Px(9), right - restartWidth - discardWidth - Px(8) - textLeft, Px(18));
    return bar_.bottom;
}

// the heading and the buttons beside it on one line, the buttons under it when the window is too narrow for both;
// then the group's description
int SectionView::LayoutGroupHeading(Placer& placer, Group& group, int left, int width, int y) {
    int buttonHeight = ui::ButtonHeight(fonts_.dpi);
    int accessoryWidth = 0, accessoryHeight = 0;
    HWND fill = nullptr;
    for (HWND control : group.accessory) {
        auto known = widths_.find(control);
        if (known != widths_.end() && known->second == kFill) {
            fill = control;
        } else {
            accessoryWidth += WidthOf(control);
        }
        accessoryWidth += Px(kGap / 2);
        accessoryHeight = std::max(accessoryHeight, IsClass(control, L"Edit") ? Px(32) : buttonHeight);
    }
    // a filling field takes what the heading and the others leave, at least 160 pixels
    int fillWidth = 0;
    if (fill) {
        int headingRoom = group.heading ? WidthOf(group.heading) + Px(16) : 0;
        fillWidth = std::max(Px(160), width - headingRoom - accessoryWidth);
        accessoryWidth += fillWidth;
    }
    int headingHeight = group.heading ? TextHeightOf(group.heading, width) : 0;
    int headingWidth = group.heading ? WidthOf(group.heading) : 0;
    bool below = accessoryWidth > 0 && headingWidth + Px(16) + accessoryWidth > width;
    int lineHeight = below ? headingHeight : std::max(headingHeight, accessoryHeight);
    if (group.heading) {
        placer.Place(group.heading, left, y + (lineHeight - headingHeight) / 2, below ? width : width - accessoryWidth, headingHeight);
    }
    if (below) {
        y += lineHeight + Px(8);
        lineHeight = accessoryHeight;
    }
    int x = left + width + ui::RingSpace(fonts_.dpi);
    for (auto it = group.accessory.rbegin(); it != group.accessory.rend(); ++it) {
        // a filling field without a heading takes the line from the cards' edge, where its frame starts
        int w = *it == fill ? (group.heading ? fillWidth : x - (left - 1)) : WidthOf(*it);
        x -= w;
        PlaceControl(placer, *it, x, y + lineHeight / 2, w);
        x -= Px(kGap / 2);
    }
    y += lineHeight + Px(4);
    if (group.description) {
        int h = TextHeightOf(group.description, width);
        placer.Place(group.description, left, y, width, h);
        y += h;
    }
    return y + Px(8);
}

// a control of a row or a heading line, at `x`, centered on `middle`, `width` wide
void SectionView::PlaceControl(Placer& placer, HWND control, int x, int middle, int width) {
    int buttonHeight = ui::ButtonHeight(fonts_.dpi);
    if (IsClass(control, L"Edit")) {
        // the field's frame lies 8 pixels around its words (ui::FieldFrame)
        placer.Place(control, x + Px(8), middle - Px(10), width - Px(16), Px(20));
    } else if (IsClass(control, L"ComboBox")) {
        // a drop-down's box is 32 pixels high like a button's face, its list drops below it (the height is the list's)
        placer.Place(control, x, middle - Px(16), width, Px(300));
    } else if (ui::IsButton(control)) {
        placer.Place(control, x, middle - buttonHeight / 2, width, buttonHeight);
    } else if (IsClass(control, L"Button")) {
        placer.Place(control, x, middle - Px(16), width, Px(32));
    } else {
        int h = TextHeightOf(control, width);
        placer.Place(control, x, middle - h / 2, width, h);
    }
}

// a row: its title (a name in monospace after it), its description, its controls at the right
int SectionView::LayoutRow(Placer& placer, Row& row, int left, int width, int y) {
    int buttonHeight = ui::ButtonHeight(fonts_.dpi);
    row.top = y;
    // the controls' widths; a title keeps at least 120 pixels, the widest label or drop-down gives them up
    std::vector<int> widths;
    int controlsWidth = 0, controlsHeight = 0;
    for (HWND control : row.controls) {
        widths.push_back(WidthOf(control));
        controlsWidth += widths.back() + Px(kGap);
    }
    int short_ = Px(kTitleMinimum) - (width - 2 * Px(kRowPadding) - controlsWidth);
    for (size_t i = 0; short_ > 0 && i < row.controls.size(); i++) {
        HWND control = row.controls[i];
        if (ui::IsButton(control) || IsClass(control, L"Button") || IsClass(control, L"Edit")) {
            continue;
        }
        int give = std::min(short_, widths[i] - Px(60));
        if (give > 0) {
            widths[i] -= give;
            controlsWidth -= give;
            short_ -= give;
        }
    }
    for (size_t i = 0; i < row.controls.size(); i++) {
        HWND control = row.controls[i];
        bool label = !ui::IsButton(control) && IsClass(control, L"Static");
        controlsHeight = std::max(controlsHeight, ui::IsButton(control) ? buttonHeight
                                                  : label               ? std::max(Px(34), TextHeightOf(control, widths[i]) + Px(8))
                                                                        : Px(34));
    }
    int textLeft = left + Px(kRowPadding);
    int textWidth = width - 2 * Px(kRowPadding) - controlsWidth;
    int titleH = TextHeightOf(row.title, textWidth);
    // the code starts the description, on its first line (as on the Mac and Linux)
    int codeH = row.code ? TextHeightOf(row.code, textWidth) : 0;
    int descriptionH = row.description ? TextHeightOf(row.description, textWidth) : 0;
    int minimum = Px(row.kind == RowKind::Heading ? kHeadingRowHeight : kRowHeight);
    int height = std::max({minimum, titleH + codeH + descriptionH + 2 * Px(11), controlsHeight + Px(12)});
    int textTop = y + (height - titleH - codeH - descriptionH) / 2;
    if (row.kind == RowKind::Heading) {
        // a heading inside a card sits low, over the rows it names
        textTop = y + height - titleH - descriptionH - Px(6);
    }
    placer.Place(row.title, textLeft, textTop, textWidth, titleH);
    placer.Place(row.code, textLeft, textTop + titleH, textWidth, codeH);
    placer.Place(row.description, textLeft, textTop + titleH + codeH, textWidth, descriptionH);
    // the controls' visible edges at one right edge: a button's face lies its focus ring's room inside its window, a
    // field's frame and a drop-down's box at its window's edge
    int ring = ui::RingSpace(fonts_.dpi);
    int edge = left + width - Px(kRowPadding);
    for (size_t index = row.controls.size(); index-- > 0;) {
        int x = edge + (ui::IsButton(row.controls[index]) ? ring : 0) - widths[index];
        PlaceControl(placer, row.controls[index], x, y + height / 2, widths[index]);
        edge = x - Px(kGap);
    }
    return y + height;
}

void SectionView::LayoutChildren() {
    if (!hwnd_) {
        return;
    }
    RECT client;
    GetClientRect(hwnd_, &client);
    int left = Px(kLeft);
    // the scroll bar's width is always kept free, so the column ends at the same place whether the section scrolls
    // or not (the client area shrinks by it while the bar is shown)
    // (Windows draws the scroll bar at the window's own DPI, also when the UI test forced another for the app)
    int scrollBar = GetSystemMetricsForDpi(SM_CXVSCROLL, GetDpiForWindow(hwnd_));
    bool barShown = (GetWindowLongPtrW(hwnd_, GWL_STYLE) & WS_VSCROLL) != 0;
    int room = client.right + (barShown ? scrollBar : 0) - scrollBar;
    int width = std::max(Px(240), std::min<int>(Px(kTextWidth), room - left - Px(kRight)));
    Placer placer = {BeginDeferWindowPos(64)};
    // the restart bar takes its own room under the title (and the line under it) and the content starts 12 pixels
    // under it; over a full view (Messages, Connections, Client, Accounts) it is as wide as the view's content
    int fullRight = client.right - Px(kFullMargin);

    if (full_) {
        // Connections, Messages and Client fill the section: the title with the view's toolbar on its row, no line
        // under it. The title and the content start where the other sections' do, so the title stays still between
        // sections (as in File Explorer and Settings); 16 pixel margins at the right and the bottom
        int y = Px(20);
        int titleHeight = TextHeightOf(title_, client.right);
        HDC dc = GetDC(title_);
        int titleWidth = look::TextWidth(dc, fonts_.title, GetWindowString(title_)) + Px(4);
        ReleaseDC(title_, dc);
        placer.Place(title_, left, y, titleWidth, titleHeight);
        int titleTop = y;
        y += titleHeight + Px(12);
        // a view that keeps the line under its title (Accounts)
        ShowWindow(subtitle_, full_->Subtitle() ? SW_SHOWNA : SW_HIDE);
        if (full_->Subtitle()) {
            int subtitleHeight = TextHeightOf(subtitle_, fullRight - left);
            placer.Place(subtitle_, left, y - Px(8), fullRight - left, subtitleHeight);
            y += subtitleHeight + Px(4);
        }
        int barBottom = LayoutRestartBar(placer, left, fullRight - left, y);
        y = barBottom > y ? barBottom + Px(12) : y;
        EndDeferWindowPos(placer.moves);
        full_->LayoutTitleRow({left + titleWidth + Px(24), titleTop, fullRight, titleTop + titleHeight});
        full_->Layout({left, y, fullRight, client.bottom - Px(kFullMargin)});
        contentHeight_ = 0;
        SetScrollRange(hwnd_, SB_VERT, 0, 0, TRUE);
        InvalidateRect(hwnd_, nullptr, FALSE);
        return;
    }
    ShowWindow(subtitle_, SW_SHOWNA);
    int y = Px(20) - scroll_;
    int titleHeight = TextHeightOf(title_, width);
    placer.Place(title_, left, y, width, titleHeight);
    y += titleHeight + Px(4);
    int subtitleHeight = TextHeightOf(subtitle_, width);
    placer.Place(subtitle_, left, y, width, subtitleHeight);
    y += subtitleHeight + Px(24);
    int barBottom = LayoutRestartBar(placer, left, width, y - Px(8));
    y = barBottom > y - Px(8) ? barBottom + Px(12) : y;

    for (auto& group : groups_) {
        y = LayoutGroupHeading(placer, *group, left, width, y);
        group->cards = {{left - Px(1), y, left + width + Px(1), y}};
        for (Row& row : group->rows) {
            if (row.kind == RowKind::Category) {
                // the card so far ends, the category's heading above the next one
                // 20 pixels above the heading: after a card, and after the group's line (8 of them are there already)
                if (group->cards.back().bottom > group->cards.back().top) {
                    y += Px(20);
                } else {
                    group->cards.pop_back();
                    y += Px(12);
                }
                // the heading, its line under it (dim) and its controls at the right (the Overview's account picker)
                int controlsWidth = 0;
                for (HWND control : row.controls) {
                    controlsWidth += WidthOf(control) + Px(kGap);
                }
                int textWidth = width - controlsWidth;
                int h = TextHeightOf(row.title, textWidth);
                int descriptionH = row.description ? TextHeightOf(row.description, textWidth) : 0;
                int lineHeight = std::max(h + descriptionH, row.controls.empty() ? 0 : Px(32));
                row.top = y;
                placer.Place(row.title, left, y + (lineHeight - h - descriptionH) / 2, textWidth, h);
                placer.Place(row.description, left, y + (lineHeight - h - descriptionH) / 2 + h, textWidth, descriptionH);
                int right = left + width + ui::RingSpace(fonts_.dpi);
                for (size_t index = row.controls.size(); index-- > 0;) {
                    int w = WidthOf(row.controls[index]);
                    right -= w;
                    PlaceControl(placer, row.controls[index], right, y + lineHeight / 2, w);
                    right -= Px(kGap);
                }
                y += lineHeight + Px(8);
                group->cards.push_back({left - Px(1), y, left + width + Px(1), y});
                continue;
            }
            y = LayoutRow(placer, row, left, width, y);
            group->cards.back().bottom = y;
        }
        if (group->cards.back().bottom <= group->cards.back().top) {
            group->cards.pop_back();
        }
        y += group->rows.empty() ? 0 : Px(28);
    }
    EndDeferWindowPos(placer.moves);

    // the scroll bar for what lies below the window
    contentHeight_ = y + scroll_ + Px(12);
    SCROLLINFO info = {sizeof(info), SIF_RANGE | SIF_PAGE | SIF_POS};
    info.nMax = contentHeight_;
    info.nPage = static_cast<UINT>(std::max(0, static_cast<int>(client.bottom)));
    info.nPos = scroll_;
    SetScrollInfo(hwnd_, SB_VERT, &info, TRUE);
    int most = std::max(0, contentHeight_ - static_cast<int>(info.nPage));
    if (scroll_ > most) {
        Scroll(most);
        return;
    }
    InvalidateRect(hwnd_, nullptr, FALSE);
}

void SectionView::Scroll(int to) {
    RECT client;
    GetClientRect(hwnd_, &client);
    int page = client.bottom;
    to = std::clamp(to, 0, std::max(0, contentHeight_ - page));
    if (to != scroll_) {
        scroll_ = to;
        LayoutChildren();
        RedrawWindow(hwnd_, nullptr, nullptr, RDW_INVALIDATE | RDW_ALLCHILDREN);
    }
}

void SectionView::EnsureVisible(HWND control) {
    RECT box, client;
    GetWindowRect(control, &box);
    MapWindowPoints(nullptr, hwnd_, reinterpret_cast<POINT*>(&box), 2);
    GetClientRect(hwnd_, &client);
    int top = Px(12);
    if (box.top < top) {
        Scroll(scroll_ - (top - box.top) - Px(12));
    } else if (box.bottom > client.bottom - Px(12)) {
        Scroll(scroll_ + (box.bottom - client.bottom) + Px(24));
    }
}

void SectionView::Paint(HDC dc, const RECT& area) {
    look::Canvas canvas(dc, area, false, look::Color(look::Role::Layer));
    int radius = Px(4);
    for (auto& group : groups_) {
        if (group->rows.empty()) {
            continue;
        }
        for (const RECT& card : group->cards) {
            canvas.Fill(card, look::Argb(255, look::Color(look::Role::Card)), radius);
            canvas.Stroke(card, look::Argb(255, look::Color(look::Role::CardStroke)), radius);
        }
        // a line between the rows of a card, in from its edges
        for (size_t i = 1; i < group->rows.size(); i++) {
            if (group->rows[i].kind == RowKind::Category || group->rows[i - 1].kind == RowKind::Category) {
                continue;
            }
            for (const RECT& card : group->cards) {
                if (group->rows[i].top > card.top && group->rows[i].top < card.bottom) {
                    RECT line = {card.left + Px(kRowPadding), group->rows[i].top, card.right - Px(kRowPadding), group->rows[i].top + 1};
                    canvas.Fill(line, look::Argb(255, look::Color(look::Role::Divider)));
                }
            }
        }
    }
    if (full_) {
        for (const RECT& card : full_->Cards()) {
            canvas.Fill(card, look::Argb(255, look::Color(look::Role::Card)), radius);
            canvas.Stroke(card, look::Argb(255, look::Color(look::Role::CardStroke)), radius);
        }
        for (HWND field : full_->Fields()) {
            ui::FieldFrame(canvas, field, hwnd_);
        }
        full_->Paint(canvas);
    }
    for (HWND field : fields_) {
        ui::FieldFrame(canvas, field, hwnd_);
    }
    for (auto& group : groups_) {
        for (HWND control : group->accessory) {
            if (IsClass(control, L"Edit")) {
                ui::FieldFrame(canvas, control, hwnd_);
            }
        }
    }
    if (bar_.bottom > bar_.top) {
        // the InfoBar: the accent's tint with an edge, the information mark, the words, Discard and Restart
        canvas.Fill(bar_, look::Argb(255, look::Color(look::Role::Note)), radius);
        canvas.Stroke(bar_, look::Argb(255, look::Color(look::Role::CardStroke)), radius);
        int size = Px(16), middle = (bar_.top + bar_.bottom) / 2;
        RECT mark = {bar_.left + Px(16), middle - size / 2, bar_.left + Px(16) + size, middle - size / 2 + size};
        canvas.Ellipse(mark, look::Argb(255, look::Color(look::Role::Accent)));
        canvas.Text(L"i", mark, look::TextOnAccent(look::Dark()), fonts_.semibold, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
    }
    // F6 brought the keyboard here: Windows 11's focus ring around the section's heading
    if (GetFocus() == hwnd_ && look::ShowsFocus(hwnd_)) {
        RECT title, subtitle, ring;
        GetWindowRect(title_, &title);
        GetWindowRect(subtitle_, &subtitle);
        UnionRect(&ring, &title, &subtitle);
        MapWindowPoints(nullptr, hwnd_, reinterpret_cast<POINT*>(&ring), 2);
        InflateRect(&ring, Px(8), Px(6));
        canvas.FocusRing(ring, Px(4));
    }
}

LRESULT SectionView::ControlColor(UINT message, HDC dc, HWND control) {
    // a field's words on the field's color; a label on the card it lies on, else on the layer or the bar
    look::Role back = look::Role::Layer;
    // (a read-only field, the BODYSTRUCTURE of Messages, shows its words on what it lies on)
    bool readOnly = (GetWindowLongPtrW(control, GWL_STYLE) & ES_READONLY) != 0;
    bool disabledField = IsClass(control, L"Edit") && !IsWindowEnabled(control);
    if ((message == WM_CTLCOLOREDIT || IsClass(control, L"Edit")) && !readOnly && !disabledField) {
        back = look::Role::Field;
    } else if (control == barText_) {
        back = look::Role::Note;
    } else {
        RECT box;
        GetWindowRect(control, &box);
        MapWindowPoints(nullptr, hwnd_, reinterpret_cast<POINT*>(&box), 2);
        POINT middle = {(box.left + box.right) / 2, (box.top + box.bottom) / 2};
        for (auto& group : groups_) {
            for (const RECT& card : group->cards) {
                if (PtInRect(&card, middle)) {
                    back = look::Role::Card;
                }
            }
        }
        if (full_) {
            for (const RECT& card : full_->Cards()) {
                if (PtInRect(&card, middle)) {
                    back = look::Role::Card;
                }
            }
            if (full_->OnNote(control)) {
                back = look::Role::Note;
            }
        }
        if (bar_.bottom > bar_.top && PtInRect(&bar_, middle)) {
            back = look::Role::Note;
        }
    }
    auto ink = inks_.find(control);
    look::Role role = ink != inks_.end()                                                                     ? ink->second
                      : (GetDlgCtrlID(control) == IDC_COUNTERS || GetDlgCtrlID(control) == IDC_CLIENT_STATE) ? look::Role::GrayText
                                                                                                             : look::Role::Text;
    if (full_ && full_->Quiet(control)) {
        role = look::Role::GrayText;
    }
    if (disabledField) {
        role = look::Role::Disabled;
    }
    SetTextColor(dc, look::Color(role));
    SetBkColor(dc, look::Color(back));
    return reinterpret_cast<LRESULT>(look::Brush(back));
}

LRESULT CALLBACK SectionView::Proc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam) {
    if (message == WM_NCCREATE) {
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(reinterpret_cast<CREATESTRUCTW*>(lParam)->lpCreateParams));
    }
    auto* view = reinterpret_cast<SectionView*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (!view) {
        return DefWindowProcW(hwnd, message, wParam, lParam);
    }
    switch (message) {
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            PAINTSTRUCT paint;
            HDC dc = BeginPaint(hwnd, &paint);
            view->Paint(dc, paint.rcPaint);
            EndPaint(hwnd, &paint);
            return 0;
        }
        case WM_SIZE:
            view->LayoutChildren();
            return 0;
        case WM_CTLCOLORSTATIC:
        case WM_CTLCOLOREDIT:
        case WM_CTLCOLORBTN:
            return view->ControlColor(message, reinterpret_cast<HDC>(wParam), reinterpret_cast<HWND>(lParam));
        case WM_CTLCOLORLISTBOX:
            SetTextColor(reinterpret_cast<HDC>(wParam), look::Color(look::Role::Text));
            SetBkColor(reinterpret_cast<HDC>(wParam), look::Color(look::Role::Card));
            return reinterpret_cast<LRESULT>(look::Brush(look::Role::Card));
        case WM_DRAWITEM:
            if (ui::DrawButton(*reinterpret_cast<DRAWITEMSTRUCT*>(lParam)) || ui::DrawChoiceItem(*reinterpret_cast<DRAWITEMSTRUCT*>(lParam))) {
                return TRUE;
            }
            if (auto* messages = dynamic_cast<MessagesView*>(view->full_.get()); messages && messages->DrawItem(*reinterpret_cast<DRAWITEMSTRUCT*>(lParam))) {
                return TRUE;
            }
            break;
        case WM_NOTIFY:
            if (view->full_) {
                LRESULT result = 0;
                if (view->full_->Notify(reinterpret_cast<NMHDR*>(lParam), result)) {
                    return result;
                }
            }
            break;
        case WM_COMMAND: {
            int id = LOWORD(wParam), code = HIWORD(wParam);
            auto control = reinterpret_cast<HWND>(lParam);
            if (code == EN_SETFOCUS || code == EN_KILLFOCUS) {
                // the field's lower edge shows where the keyboard is
                InvalidateRect(hwnd, nullptr, FALSE);
            }
            if (control && (code == EN_SETFOCUS || code == BN_SETFOCUS || code == CBN_SETFOCUS)) {
                view->EnsureVisible(control);
            }
            if (id == IDC_RESTART && code == BN_CLICKED) {
                RunCommand(gen::Command::RestartServer);
            } else if (id == IDC_DISCARD && code == BN_CLICKED) {
                DiscardChanges();
            } else if (view->full_ && view->full_->Command(id, code)) {
                return 0;
            } else if (auto found = view->handlers_.find(id); found != view->handlers_.end()) {
                // a copy: the handler may change the section, which may make its controls again
                auto handler = found->second;
                handler(code);
            }
            return 0;
        }
        case WM_SECTION_REFRESH: {
            view->refreshPosted_ = false;
            bool rebuilt = false;
            for (auto& group : view->groups_) {
                for (Row& row : group->rows) {
                    if (row.refresh) {
                        row.refresh();
                    }
                }
                if (group->build) {
                    std::string signature = group->signature ? group->signature() : std::string();
                    if (signature != group->built || group->rows.empty()) {
                        group->built = signature;
                        bool focused = false;
                        for (Row& row : group->rows) {
                            for (HWND control : row.controls) {
                                focused = focused || GetFocus() == control;
                            }
                        }
                        view->DestroyRows(*group);
                        group->build(*group);
                        rebuilt = true;
                        if (focused) {
                            SetFocus(hwnd);
                        }
                    }
                }
            }
            // a layout only when rows were made again, a group asked for one or the restart bar comes or goes
            if (rebuilt || view->relayout_ || view->barShown_ != TheState().Changed()) {
                view->relayout_ = false;
                view->LayoutChildren();
            }
            if (view->full_) {
                view->full_->Refresh();
            }
            InvalidateRect(hwnd, nullptr, FALSE);
            return 0;
        }
        case WM_VSCROLL: {
            SCROLLINFO info = {sizeof(info), SIF_ALL};
            GetScrollInfo(hwnd, SB_VERT, &info);
            int line = view->Px(40), to = view->scroll_;
            switch (LOWORD(wParam)) {
                case SB_LINEUP:
                    to -= line;
                    break;
                case SB_LINEDOWN:
                    to += line;
                    break;
                case SB_PAGEUP:
                    to -= static_cast<int>(info.nPage);
                    break;
                case SB_PAGEDOWN:
                    to += static_cast<int>(info.nPage);
                    break;
                case SB_THUMBTRACK:
                case SB_THUMBPOSITION:
                    to = info.nTrackPos;
                    break;
                case SB_TOP:
                    to = 0;
                    break;
                case SB_BOTTOM:
                    to = view->contentHeight_;
                    break;
            }
            view->Scroll(to);
            return 0;
        }
        case WM_MOUSEWHEEL:
            view->Scroll(view->scroll_ - MulDiv(GET_WHEEL_DELTA_WPARAM(wParam), view->Px(48), WHEEL_DELTA));
            return 0;
        case WM_SETFOCUS:
        case WM_KILLFOCUS:
        case WM_UPDATEUISTATE:
            InvalidateRect(hwnd, nullptr, FALSE);
            break;
        case WM_LBUTTONDOWN:
        case WM_MOUSEMOVE:
        case WM_LBUTTONUP:
        case WM_LBUTTONDBLCLK: {
            POINT at = {GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam)};
            if (view->full_ && view->full_->Mouse(message, at)) {
                return 0;
            }
            if (message == WM_LBUTTONDOWN) {
                SetFocus(hwnd);
            }
            return 0;
        }
        case WM_SETCURSOR:
            if (view->full_ && LOWORD(lParam) == HTCLIENT && reinterpret_cast<HWND>(wParam) == hwnd) {
                POINT at;
                GetCursorPos(&at);
                ScreenToClient(hwnd, &at);
                if (view->full_->Mouse(WM_SETCURSOR, at)) {
                    return TRUE;
                }
            }
            break;
        case WM_MEASUREITEM:
            if (ui::MeasureChoice(*reinterpret_cast<MEASUREITEMSTRUCT*>(lParam), hwnd)) {
                return TRUE;
            }
            if (view->full_ && view->full_->MeasureItem(*reinterpret_cast<MEASUREITEMSTRUCT*>(lParam))) {
                return TRUE;
            }
            break;
        case WM_KEYDOWN:
            if (view->full_ && view->full_->Key(static_cast<UINT>(wParam))) {
                return 0;
            }
            break;
    }
    return DefWindowProcW(hwnd, message, wParam, lParam);
}
