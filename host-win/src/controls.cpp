// The controls of the sections, drawn as WinUI draws them: buttons (standard and accent), toggle switches, text fields
// whose frame the form draws, labels and drop-downs. The buttons are owner-drawn, the switches are check boxes the
// app paints, so screen readers and the keyboard take them as Windows' own
#include "app.h"

#include <algorithm>

namespace {

// the button's window is this much larger on every side than its face, for the focus ring around it
constexpr int kRingSpace = 3;
const wchar_t* const kKind = L"ImapKitDesktopKind";
const wchar_t* const kHot = L"ImapKitDesktopHot";
// the mouse gave the control the focus: no focus ring then, as Fluent's focus visuals
const wchar_t* const kPointer = L"ImapKitDesktopPointer";
// the icon of an icon button: the address of its name, which lives as long as the program (a literal)
const wchar_t* const kIcon = L"ImapKitDesktopIcon";
// a 12 pixel glyph before a button's words (Messages' back: ChevronLeft)
const wchar_t* const kLead = L"ImapKitDesktopLead";

// a field's placeholder, drawn by the field in the quiet text color (Windows' own cue is too faint in dark)
struct Cue {
    std::wstring text;
    // a search field (ui::SearchField): its clear button, its glyph drawn at the right
    HWND clear = nullptr;
};

constexpr int kClearId = 1;

look::ControlState StateOf(HWND control, bool pressed, bool focused);

// a search field's clear button as WinUI's: a small x in the quiet color, a tint under the mouse
void DrawClear(const DRAWITEMSTRUCT& item) {
    UINT dpi = look::WindowDpi(item.hwndItem);
    look::Canvas canvas(item.hDC, item.rcItem, false, look::Color(look::Role::Field));
    look::ControlState state = StateOf(item.hwndItem, (item.itemState & ODS_SELECTED) != 0, false);
    if (state.hot || state.pressed) {
        canvas.Fill(item.rcItem, state.pressed ? look::fill::Selected(look::Dark()) : look::fill::Hot(look::Dark()), look::Scale(4, dpi));
    }
    const look::AlphaMask& mark = CachedIcon("dismiss", look::Scale(14, dpi));
    canvas.Mask(mark, (item.rcItem.left + item.rcItem.right - mark.size) / 2, (item.rcItem.top + item.rcItem.bottom - mark.size) / 2,
                look::Color(look::Role::GrayText));
}
// the room at a search field's right: the clear button (20) and the glyph (14) with their gaps
constexpr int kSearchRoom = 42;

// a search field's room for its clear button and glyph, the clear button there while it has words
void PlaceSearchParts(HWND field, const Cue& cue) {
    UINT dpi = look::WindowDpi(field);
    SendMessageW(field, EM_SETMARGINS, EC_RIGHTMARGIN, MAKELPARAM(0, look::Scale(kSearchRoom, dpi)));
    RECT client;
    GetClientRect(field, &client);
    int size = look::Scale(20, dpi);
    MoveWindow(cue.clear, client.right - look::Scale(18, dpi) - size, (client.bottom - size) / 2, size, size, TRUE);
    ShowWindow(cue.clear, GetWindowTextLengthW(field) > 0 ? SW_SHOWNA : SW_HIDE);
}

LRESULT CALLBACK FieldProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR data) {
    auto* cue = reinterpret_cast<Cue*>(data);
    switch (message) {
        case EM_SETCUEBANNER:
            cue->text = lParam ? reinterpret_cast<const wchar_t*>(lParam) : L"";
            InvalidateRect(hwnd, nullptr, TRUE);
            return TRUE;
        case EM_GETCUEBANNER:
            if (lParam && wParam) {
                wcsncpy_s(reinterpret_cast<wchar_t*>(wParam), static_cast<size_t>(lParam), cue->text.c_str(), _TRUNCATE);
            }
            return TRUE;
        case WM_PAINT: {
            LRESULT result = DefSubclassProc(hwnd, message, wParam, lParam);
            if (cue->clear) {
                // the search glyph at the right, in the quiet color
                UINT dpi = look::WindowDpi(hwnd);
                RECT client;
                GetClientRect(hwnd, &client);
                const look::AlphaMask& glyph = CachedIcon("search", look::Scale(16, dpi));
                RECT spot = {client.right - glyph.size, (client.bottom - glyph.size) / 2, client.right, (client.bottom - glyph.size) / 2 + glyph.size};
                HDC dc = GetDC(hwnd);
                {
                    look::Canvas canvas(dc, spot, false, look::Color(IsWindowEnabled(hwnd) ? look::Role::Field : look::Role::Layer));
                    canvas.Mask(glyph, spot.left, spot.top, look::Color(look::Role::GrayText));
                }
                ReleaseDC(hwnd, dc);
            }
            if (!cue->text.empty() && GetWindowTextLengthW(hwnd) == 0) {
                HDC dc = GetDC(hwnd);
                RECT box;
                SendMessageW(hwnd, EM_GETRECT, 0, reinterpret_cast<LPARAM>(&box));
                HGDIOBJ old = SelectObject(dc, reinterpret_cast<HFONT>(SendMessageW(hwnd, WM_GETFONT, 0, 0)));
                SetBkMode(dc, TRANSPARENT);
                SetTextColor(dc, look::Color(look::Role::GrayText));
                UINT align = (GetWindowLongPtrW(hwnd, GWL_STYLE) & ES_RIGHT) ? DT_RIGHT : DT_LEFT;
                DrawTextW(dc, cue->text.c_str(), -1, &box, align | DT_TOP | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
                SelectObject(dc, old);
                ReleaseDC(hwnd, dc);
            }
            return result;
        }
        case WM_SETFOCUS:
        case WM_KILLFOCUS:
            InvalidateRect(hwnd, nullptr, TRUE);
            break;
        // a search field: its clear button's place and drawing, and what it does
        case WM_SIZE:
        case WM_SETFONT:
            if (cue->clear) {
                LRESULT result = DefSubclassProc(hwnd, message, wParam, lParam);
                PlaceSearchParts(hwnd, *cue);
                return result;
            }
            break;
        case WM_SETTEXT:
        case WM_CHAR:
        case WM_KEYDOWN:
        case WM_PASTE:
        case WM_CUT:
        case WM_CLEAR:
        case WM_UNDO:
        case EM_REPLACESEL:
            if (cue->clear) {
                LRESULT result = DefSubclassProc(hwnd, message, wParam, lParam);
                ShowWindow(cue->clear, GetWindowTextLengthW(hwnd) > 0 ? SW_SHOWNA : SW_HIDE);
                return result;
            }
            break;
        case WM_DRAWITEM:
            if (cue->clear && reinterpret_cast<DRAWITEMSTRUCT*>(lParam)->hwndItem == cue->clear) {
                DrawClear(*reinterpret_cast<DRAWITEMSTRUCT*>(lParam));
                return TRUE;
            }
            break;
        case WM_CTLCOLORSTATIC:
        case WM_CTLCOLORBTN:
            if (cue->clear && reinterpret_cast<HWND>(lParam) == cue->clear) {
                SetBkColor(reinterpret_cast<HDC>(wParam), look::Color(look::Role::Field));
                return reinterpret_cast<LRESULT>(look::Brush(look::Role::Field));
            }
            break;
        case WM_COMMAND:
            if (cue->clear && LOWORD(wParam) == kClearId && HIWORD(wParam) == BN_CLICKED) {
                // the words go (the field tells its window, as for typing) and the keyboard stays in the field
                SetWindowTextW(hwnd, L"");
                SetFocus(hwnd);
                return 0;
            }
            break;
        case WM_NCDESTROY:
            RemoveWindowSubclass(hwnd, FieldProc, 0);
            delete cue;
            break;
    }
    return DefSubclassProc(hwnd, message, wParam, lParam);
}

// the tooltip of a window's icon buttons, one for each window
HWND TooltipOf(HWND parent) {
    static std::map<HWND, HWND> tips;
    HWND& tip = tips[parent];
    if (!tip || !IsWindow(tip)) {
        tip = CreateWindowExW(WS_EX_TOPMOST, TOOLTIPS_CLASSW, nullptr, WS_POPUP | TTS_NOPREFIX | TTS_ALWAYSTIP, CW_USEDEFAULT, CW_USEDEFAULT, CW_USEDEFAULT,
                              CW_USEDEFAULT, parent, nullptr, GetModuleHandleW(nullptr), nullptr);
    }
    return tip;
}

void SetTip(HWND button, const std::wstring& text) {
    HWND tip = TooltipOf(GetParent(button));
    TTTOOLINFOW info = {sizeof(info)};
    info.uFlags = TTF_IDISHWND | TTF_SUBCLASS;
    info.hwnd = GetParent(button);
    info.uId = reinterpret_cast<UINT_PTR>(button);
    // TTM_GETTOOLINFOW copies the tool's present words into lpszText: a buffer of its own, never the new words' string
    // (a longer old tip would run past it)
    wchar_t present[1024] = L"";
    info.lpszText = present;
    if (!SendMessageW(tip, TTM_GETTOOLINFOW, 0, reinterpret_cast<LPARAM>(&info))) {
        info.lpszText = const_cast<wchar_t*>(text.c_str());
        SendMessageW(tip, TTM_ADDTOOLW, 0, reinterpret_cast<LPARAM>(&info));
    } else {
        info.lpszText = const_cast<wchar_t*>(text.c_str());
        SendMessageW(tip, TTM_UPDATETIPTEXTW, 0, reinterpret_cast<LPARAM>(&info));
    }
}

int Px(HWND window, int pixels) {
    return look::Scale(pixels, look::WindowDpi(window));
}

HFONT FontOf(HWND window) {
    return reinterpret_cast<HFONT>(SendMessageW(window, WM_GETFONT, 0, 0));
}

// the hover and the pointer of a control, drawn again as they change
LRESULT CALLBACK TrackProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR) {
    switch (message) {
        case WM_LBUTTONDBLCLK:
            // an owner-drawn button tells a quick second click as a double click: a click, as push buttons take it
            if (ui::IsButton(hwnd)) {
                return DefSubclassProc(hwnd, WM_LBUTTONDOWN, wParam, lParam);
            }
            break;
        case WM_MOUSEMOVE:
            if (!GetPropW(hwnd, kHot)) {
                SetPropW(hwnd, kHot, reinterpret_cast<HANDLE>(1));
                TRACKMOUSEEVENT track = {sizeof(track), TME_LEAVE, hwnd, 0};
                TrackMouseEvent(&track);
                InvalidateRect(hwnd, nullptr, FALSE);
            }
            break;
        case WM_MOUSELEAVE:
            RemovePropW(hwnd, kHot);
            InvalidateRect(hwnd, nullptr, FALSE);
            break;
        case WM_LBUTTONDOWN:
        case WM_KEYDOWN:
        case WM_SETFOCUS: {
            bool pointer = message == WM_LBUTTONDOWN || (message == WM_SETFOCUS && GetKeyState(VK_LBUTTON) < 0);
            SetPropW(hwnd, kPointer, reinterpret_cast<HANDLE>(static_cast<INT_PTR>(pointer)));
            InvalidateRect(hwnd, nullptr, FALSE);
            break;
        }
        case WM_KILLFOCUS:
        case WM_ENABLE:
        case BM_SETCHECK:
        case BM_SETSTATE:
        case WM_SETTEXT:
        case WM_UPDATEUISTATE:
            InvalidateRect(hwnd, nullptr, FALSE);
            break;
        case WM_NCDESTROY:
            RemovePropW(hwnd, kHot);
            RemovePropW(hwnd, kPointer);
            RemovePropW(hwnd, kKind);
            RemovePropW(hwnd, kIcon);
            RemovePropW(hwnd, kLead);
            RemoveWindowSubclass(hwnd, TrackProc, 0);
            break;
    }
    return DefSubclassProc(hwnd, message, wParam, lParam);
}

look::ControlState StateOf(HWND control, bool pressed, bool focused) {
    look::ControlState state;
    state.disabled = !IsWindowEnabled(control);
    state.hot = GetPropW(control, kHot) && !state.disabled;
    state.pressed = pressed;
    state.focus = focused && look::ShowsFocus(control) && !GetPropW(control, kPointer);
    return state;
}

// what a control lies on, as its window paints it: the color of the brush of WM_CTLCOLORSTATIC
COLORREF BackgroundOf(HWND control, HDC dc) {
    auto brush = reinterpret_cast<HBRUSH>(SendMessageW(GetParent(control), WM_CTLCOLORSTATIC, reinterpret_cast<WPARAM>(dc), reinterpret_cast<LPARAM>(control)));
    LOGBRUSH info = {};
    if (brush && GetObjectW(brush, sizeof(info), &info)) {
        return info.lbColor;
    }
    return look::Color(look::Role::Layer);
}

// a check box painted as WinUI's: a 20 pixel box with 4 pixel corners, the accent with a check mark when checked,
// its words after it
LRESULT CALLBACK CheckProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR) {
    switch (message) {
        case WM_PAINT: {
            PAINTSTRUCT paint;
            HDC dc = BeginPaint(hwnd, &paint);
            RECT client;
            GetClientRect(hwnd, &client);
            {
                look::Canvas canvas(dc, client, false, BackgroundOf(hwnd, dc));
                UINT dpi = look::WindowDpi(hwnd);
                bool on = SendMessageW(hwnd, BM_GETCHECK, 0, 0) == BST_CHECKED;
                bool pressed = (SendMessageW(hwnd, BM_GETSTATE, 0, 0) & BST_PUSHED) != 0;
                look::ControlState state = StateOf(hwnd, pressed, GetFocus() == hwnd);
                bool dark = look::Dark();
                int size = look::Scale(20, dpi), middle = (client.top + client.bottom) / 2;
                RECT box = {client.left + look::Scale(1, dpi), middle - size / 2, client.left + look::Scale(1, dpi) + size, middle - size / 2 + size};
                int radius = look::Scale(4, dpi);
                if (on) {
                    COLORREF fill = state.disabled ? look::Color(look::Role::Disabled) : look::Color(look::Role::Accent);
                    canvas.Fill(box, look::Argb(state.hot && !state.disabled ? look::fill::kAccentHot : look::fill::kAccentRest, fill), radius);
                    const look::AlphaMask& mark = CachedIcon("checkmark", look::Scale(16, dpi));
                    canvas.Mask(mark, box.left + (size - mark.size) / 2, box.top + (size - mark.size) / 2, dark ? RGB(0, 0, 0) : RGB(255, 255, 255));
                } else {
                    canvas.Fill(box, state.hot && !state.disabled ? look::fill::ButtonHot(dark) : look::Argb(0, 0), radius);
                    canvas.Stroke(box, look::Argb(255, look::Color(state.disabled ? look::Role::Disabled : look::Role::GrayText)), radius);
                }
                RECT words = {box.right + look::Scale(8, dpi), client.top, client.right, client.bottom};
                canvas.Text(GetWindowString(hwnd), words, look::Color(state.disabled ? look::Role::Disabled : look::Role::Text), FontOf(hwnd),
                            DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
                if (state.focus) {
                    RECT around = box;
                    InflateRect(&around, look::Scale(3, dpi), look::Scale(3, dpi));
                    canvas.FocusRing(around, radius + look::Scale(3, dpi));
                }
            }
            EndPaint(hwnd, &paint);
            return 0;
        }
        case WM_ERASEBKGND:
            return 1;
        case WM_NCDESTROY:
            RemoveWindowSubclass(hwnd, CheckProc, 0);
            break;
    }
    LRESULT result = DefSubclassProc(hwnd, message, wParam, lParam);
    if (message == BM_SETCHECK || message == BM_SETSTATE || message == WM_LBUTTONUP || message == WM_ENABLE || message == WM_SETFOCUS ||
        message == WM_KILLFOCUS || message == WM_KEYUP) {
        InvalidateRect(hwnd, nullptr, FALSE);
    }
    return result;
}

// a drop-down painted as WinUI's ComboBox: the text box's fill, stroke and lower edge, 4 pixel corners, the chosen
// words (or the placeholder) and a chevron; the list it drops is Windows' own
LRESULT CALLBACK ChoiceProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR) {
    switch (message) {
        case WM_PAINT: {
            PAINTSTRUCT paint;
            HDC dc = BeginPaint(hwnd, &paint);
            RECT client;
            GetClientRect(hwnd, &client);
            {
                look::Canvas canvas(dc, client, false, BackgroundOf(hwnd, dc));
                UINT dpi = look::WindowDpi(hwnd);
                bool dropped = SendMessageW(hwnd, CB_GETDROPPEDSTATE, 0, 0) != 0;
                look::ControlState state = StateOf(hwnd, dropped, GetFocus() == hwnd);
                bool dark = look::Dark();
                int radius = look::Scale(4, dpi);
                // the face fills the box, 32 pixels like a button's face and a field's frame (the edge is drawn inside it)
                RECT face = client;
                // WinUI's disabled control: no fill of its own, a faint edge, the disabled words
                if (!state.disabled) {
                    canvas.Fill(face, look::Argb(255, look::Color(look::Role::Field)), radius);
                    if (state.hot) {
                        canvas.Fill(face, look::fill::ButtonHot(dark), radius);
                    }
                }
                canvas.Stroke(face, look::Argb(255, look::Color(state.disabled ? look::Role::CardStroke : look::Role::FieldStroke)), radius);
                if (!state.disabled) {
                    RECT bottom = {face.left + radius / 2, face.bottom - look::Scale(1, dpi), face.right - radius / 2, face.bottom};
                    canvas.Fill(bottom, look::Argb(255, look::Color(look::Role::FieldEdge)));
                }
                // the chosen item's words, else the window's text (the placeholder, like Presets)
                std::wstring words;
                auto index = SendMessageW(hwnd, CB_GETCURSEL, 0, 0);
                bool placeholder = index < 0;
                if (!placeholder) {
                    auto length = SendMessageW(hwnd, CB_GETLBTEXTLEN, index, 0);
                    if (length > 0) {
                        words.resize(static_cast<size_t>(length) + 1);
                        SendMessageW(hwnd, CB_GETLBTEXT, index, reinterpret_cast<LPARAM>(words.data()));
                        words.resize(static_cast<size_t>(length));
                    }
                } else {
                    wchar_t cue[128] = L"";
                    SendMessageW(hwnd, CB_GETCUEBANNER, reinterpret_cast<WPARAM>(cue), static_cast<LPARAM>(std::size(cue)));
                    words = cue[0] ? cue : GetWindowString(hwnd);
                }
                int chevron = look::Scale(12, dpi);
                RECT text = {face.left + look::Scale(11, dpi), face.top, face.right - chevron - look::Scale(20, dpi), face.bottom};
                look::Role ink = state.disabled ? look::Role::Disabled : placeholder ? look::Role::GrayText : look::Role::Text;
                canvas.Text(words, text, look::Color(ink), FontOf(hwnd), DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
                const look::AlphaMask& mark = CachedIcon("chevron_down", chevron);
                canvas.Mask(mark, face.right - look::Scale(12, dpi) - mark.size, (face.top + face.bottom - mark.size) / 2,
                            look::Color(state.disabled ? look::Role::Disabled : look::Role::Text));
                if (state.focus) {
                    RECT around = client;
                    canvas.FocusRing(around, radius + look::Scale(1, dpi));
                }
            }
            EndPaint(hwnd, &paint);
            return 0;
        }
        case WM_ERASEBKGND:
            return 1;
        case WM_NCDESTROY:
            RemoveWindowSubclass(hwnd, ChoiceProc, 0);
            break;
    }
    LRESULT result = DefSubclassProc(hwnd, message, wParam, lParam);
    if (message == CB_SETCURSEL || message == WM_ENABLE || message == WM_SETFOCUS || message == WM_KILLFOCUS || message == WM_SETTEXT) {
        InvalidateRect(hwnd, nullptr, FALSE);
    }
    return result;
}

// a switch: a check box painted as WinUI's toggle switch
LRESULT CALLBACK SwitchProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR) {
    switch (message) {
        case WM_PAINT: {
            PAINTSTRUCT paint;
            HDC dc = BeginPaint(hwnd, &paint);
            RECT client;
            GetClientRect(hwnd, &client);
            {
                look::Canvas canvas(dc, client, false, BackgroundOf(hwnd, dc));
                bool on = SendMessageW(hwnd, BM_GETCHECK, 0, 0) == BST_CHECKED;
                bool pressed = (SendMessageW(hwnd, BM_GETSTATE, 0, 0) & BST_PUSHED) != 0;
                look::DrawSwitch(canvas, client, on, StateOf(hwnd, pressed, GetFocus() == hwnd), FontOf(hwnd), look::WindowDpi(hwnd));
            }
            EndPaint(hwnd, &paint);
            return 0;
        }
        case WM_ERASEBKGND:
            return 1;
        case WM_NCDESTROY:
            RemoveWindowSubclass(hwnd, SwitchProc, 0);
            break;
    }
    // the button draws its new state at once, its own way: drawn again over it
    LRESULT result = DefSubclassProc(hwnd, message, wParam, lParam);
    if (message == BM_SETCHECK || message == BM_SETSTATE || message == WM_LBUTTONUP || message == WM_ENABLE || message == WM_SETFOCUS ||
        message == WM_KILLFOCUS || message == WM_KEYUP) {
        InvalidateRect(hwnd, nullptr, FALSE);
    }
    return result;
}

HWND Make(HWND parent, const wchar_t* className, const std::wstring& text, DWORD style, int id, DWORD exStyle = 0) {
    return CreateWindowExW(exStyle, className, text.c_str(), WS_CHILD | WS_VISIBLE | style, 0, 0, 0, 0, parent,
                           reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
}

}  // namespace

namespace ui {

HWND Button(HWND parent, const std::wstring& text, int id, look::ButtonKind kind) {
    HWND button = Make(parent, L"BUTTON", text, WS_TABSTOP | BS_OWNERDRAW | BS_NOTIFY, id);
    SetPropW(button, kKind, reinterpret_cast<HANDLE>(static_cast<INT_PTR>(kind) + 1));
    SetWindowSubclass(button, TrackProc, 0, 0);
    return button;
}

bool MeasureChoice(MEASUREITEMSTRUCT& item, HWND parent) {
    if (item.CtlType != ODT_COMBOBOX) {
        return false;
    }
    // the box 32 with its edges, which Windows draws at the window's own DPI (6 pixels at 96, also when the UI test
    // forced another DPI for the app); a row of the list 32
    int edges = look::Scale(6, GetDpiForWindow(parent));
    item.itemHeight = static_cast<UINT>(item.itemID == static_cast<UINT>(-1) ? Px(parent, 32) - edges : Px(parent, 32));
    return true;
}

bool DrawChoiceItem(const DRAWITEMSTRUCT& item) {
    if (item.CtlType != ODT_COMBOBOX) {
        return false;
    }
    if (item.itemState & ODS_COMBOBOXEDIT) {
        // the box is ChoiceProc's
        return true;
    }
    UINT dpi = look::WindowDpi(item.hwndItem);
    look::Canvas canvas(item.hDC, item.rcItem, false, look::Color(look::Role::Card));
    RECT row = item.rcItem;
    if (item.itemState & ODS_SELECTED) {
        RECT pill = {row.left + look::Scale(4, dpi), row.top + look::Scale(2, dpi), row.right - look::Scale(4, dpi), row.bottom - look::Scale(2, dpi)};
        canvas.Fill(pill, look::fill::Hot(look::Dark()), look::Scale(4, dpi));
    }
    std::wstring words;
    if (item.itemID != static_cast<UINT>(-1)) {
        auto length = SendMessageW(item.hwndItem, CB_GETLBTEXTLEN, item.itemID, 0);
        if (length > 0) {
            words.resize(static_cast<size_t>(length) + 1);
            SendMessageW(item.hwndItem, CB_GETLBTEXT, item.itemID, reinterpret_cast<LPARAM>(words.data()));
            words.resize(static_cast<size_t>(length));
        }
    }
    RECT text = {row.left + look::Scale(12, dpi), row.top, row.right - look::Scale(8, dpi), row.bottom};
    canvas.Text(words, text, look::Color(look::Role::Text), FontOf(item.hwndItem), DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
    return true;
}

void Tip(HWND control, const std::wstring& text) {
    SetTip(control, text);
}

HWND CheckBox(HWND parent, const std::wstring& text, int id) {
    HWND box = Make(parent, L"BUTTON", text, WS_TABSTOP | BS_AUTOCHECKBOX | BS_NOTIFY, id);
    SetWindowSubclass(box, TrackProc, 0, 0);
    SetWindowSubclass(box, CheckProc, 0, 0);
    return box;
}

int CheckBoxWidth(HWND box) {
    HDC dc = GetDC(box);
    int words = look::TextWidth(dc, FontOf(box), GetWindowString(box));
    ReleaseDC(box, dc);
    return Px(box, 20) + Px(box, 8) + words + Px(box, 4);
}

HWND Switch(HWND parent, const std::wstring& name, int id) {
    HWND toggle = Make(parent, L"BUTTON", name, WS_TABSTOP | BS_AUTOCHECKBOX | BS_NOTIFY, id);
    SetWindowSubclass(toggle, TrackProc, 0, 0);
    SetWindowSubclass(toggle, SwitchProc, 0, 0);
    return toggle;
}

HWND Field(HWND parent, int id, DWORD style) {
    // a field of one line scrolls sideways, one of several wraps its words
    HWND field = Make(parent, L"EDIT", L"", WS_TABSTOP | ((style & ES_MULTILINE) ? 0 : ES_AUTOHSCROLL) | style, id);
    SetWindowSubclass(field, FieldProc, 0, reinterpret_cast<DWORD_PTR>(new Cue()));
    return field;
}

void Placeholder(HWND field, const std::wstring& text, const std::wstring& name) {
    SendMessageW(field, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(text.c_str()));
    AccessibleName(field, name.empty() ? text : name);
}

HWND Label(HWND parent, const std::wstring& text, int id, DWORD style) {
    return Make(parent, L"STATIC", text, SS_NOPREFIX | style, id);
}

HWND Choice(HWND parent, int id) {
    // owner-drawn, so its box is 32 pixels high like the buttons and text boxes beside it (MeasureChoice: a drop-down
    // list's own box keeps the font's height) and its list's rows are drawn as WinUI's (DrawChoiceItem)
    HWND choice = Make(parent, L"COMBOBOX", L"", WS_TABSTOP | WS_VSCROLL | CBS_DROPDOWNLIST | CBS_OWNERDRAWFIXED | CBS_HASSTRINGS, id);
    SetWindowSubclass(choice, TrackProc, 0, 0);
    SetWindowSubclass(choice, ChoiceProc, 0, 0);
    return choice;
}

void SetButtonKind(HWND button, look::ButtonKind kind) {
    if (GetPropW(button, kKind) != reinterpret_cast<HANDLE>(static_cast<INT_PTR>(kind) + 1)) {
        SetPropW(button, kKind, reinterpret_cast<HANDLE>(static_cast<INT_PTR>(kind) + 1));
        InvalidateRect(button, nullptr, FALSE);
    }
}

HWND IconButton(HWND parent, const char* icon, const std::wstring& name, int id) {
    HWND button = Button(parent, name, id, look::ButtonKind::Subtle);
    SetPropW(button, kIcon, const_cast<char*>(icon));
    SetTip(button, name);
    return button;
}

void SearchField(HWND field, const std::wstring& placeholder, const std::wstring& name) {
    Placeholder(field, placeholder, name);
    DWORD_PTR data = 0;
    if (!GetWindowSubclass(field, FieldProc, 0, &data) || !data) {
        return;
    }
    auto* cue = reinterpret_cast<Cue*>(data);
    // WinUI's AutoSuggestBox: a clear button while there are words (no tab stop, as WinUI's), the search glyph
    cue->clear = IconButton(field, "dismiss", L"Clear the search", kClearId);
    SetWindowLongPtrW(cue->clear, GWL_STYLE, GetWindowLongPtrW(cue->clear, GWL_STYLE) & ~WS_TABSTOP);
    PlaceSearchParts(field, *cue);
}

void SetLeadingIcon(HWND button, const char* icon) {
    SetPropW(button, kLead, const_cast<char*>(icon));
    InvalidateRect(button, nullptr, FALSE);
}

void SetIcon(HWND button, const char* icon, const std::wstring& name) {
    SetPropW(button, kIcon, const_cast<char*>(icon));
    if (GetWindowString(button) != name) {
        SetWindowTextW(button, name.c_str());
        SetTip(button, name);
    }
    InvalidateRect(button, nullptr, FALSE);
}

bool IsButton(HWND control) {
    return GetPropW(control, kKind) != nullptr;
}

int ButtonWidth(HWND button) {
    if (GetPropW(button, kIcon)) {
        return Px(button, 36) + 2 * Px(button, kRingSpace);
    }
    return ButtonWidthFor(GetWindowString(button), FontOf(button), look::WindowDpi(button), GetPropW(button, kLead) != nullptr);
}

int ButtonWidthFor(const std::wstring& text, HFONT font, UINT dpi, bool lead) {
    HDC dc = GetDC(nullptr);
    int words = look::TextWidth(dc, font, text);
    ReleaseDC(nullptr, dc);
    // a leading glyph: its 12 pixels and the gap after it
    if (lead) {
        words += look::Scale(18, dpi);
    }
    return std::max(look::Scale(72, dpi), words + look::Scale(24, dpi)) + 2 * look::Scale(kRingSpace, dpi);
}

int ButtonHeight(UINT dpi) {
    return look::Scale(32 + 2 * kRingSpace, dpi);
}

int RingSpace(UINT dpi) {
    return look::Scale(kRingSpace, dpi);
}

bool DrawButton(const DRAWITEMSTRUCT& item) {
    auto kind = reinterpret_cast<INT_PTR>(GetPropW(item.hwndItem, kKind));
    if (item.CtlType != ODT_BUTTON || !kind) {
        return false;
    }
    HDC dc = item.hDC;
    look::Canvas canvas(dc, item.rcItem, false, BackgroundOf(item.hwndItem, dc));
    RECT face = item.rcItem;
    int ring = Px(item.hwndItem, kRingSpace);
    InflateRect(&face, -ring, -ring);
    look::ControlState state = StateOf(item.hwndItem, (item.itemState & ODS_SELECTED) != 0,
                                       (item.itemState & ODS_FOCUS) && !(item.itemState & ODS_NOFOCUSRECT));
    auto* icon = static_cast<const char*>(GetPropW(item.hwndItem, kIcon));
    auto* lead = static_cast<const char*>(GetPropW(item.hwndItem, kLead));
    UINT dpi = look::WindowDpi(item.hwndItem);
    look::DrawButton(canvas, face, static_cast<look::ButtonKind>(kind - 1), state, icon || lead ? std::wstring() : GetWindowString(item.hwndItem),
                     FontOf(item.hwndItem), dpi, ring);
    if (lead && !icon) {
        // the glyph and the words together in the middle of the face
        std::wstring words = GetWindowString(item.hwndItem);
        const look::AlphaMask& mark = CachedIcon(lead, look::Scale(12, dpi));
        int gap = look::Scale(6, dpi);
        int wordsWidth = look::TextWidth(canvas.dc(), FontOf(item.hwndItem), words);
        int x = (face.left + face.right - mark.size - gap - wordsWidth) / 2;
        COLORREF ink = look::Color(state.disabled ? look::Role::Disabled : look::Role::Text);
        canvas.Mask(mark, x, (face.top + face.bottom - mark.size) / 2, ink);
        RECT text = {x + mark.size + gap, face.top, face.right, face.bottom};
        canvas.Text(words, text, ink, FontOf(item.hwndItem), DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
    }
    if (icon) {
        const look::AlphaMask& mask = CachedIcon(icon, look::Scale(20, dpi));
        canvas.Mask(mask, (face.left + face.right - mask.size) / 2, (face.top + face.bottom - mask.size) / 2,
                    look::Color(state.disabled ? look::Role::Disabled : look::Role::Text));
    }
    return true;
}

void FieldFrame(look::Canvas& canvas, HWND field, HWND parent) {
    if (!IsWindowVisible(field)) {
        return;
    }
    RECT box;
    GetWindowRect(field, &box);
    MapWindowPoints(nullptr, parent, reinterpret_cast<POINT*>(&box), 2);
    UINT dpi = look::WindowDpi(field);
    // the field's words lie in the frame, a few pixels in from its edges
    InflateRect(&box, look::Scale(8, dpi), look::Scale(6, dpi));
    int radius = look::Scale(4, dpi);
    bool enabled = IsWindowEnabled(field);
    // a disabled text box as WinUI's: no fill of its own, a faint edge, no lower edge
    if (enabled) {
        canvas.Fill(box, look::Argb(255, look::Color(look::Role::Field)), radius);
    }
    canvas.Stroke(box, look::Argb(255, look::Color(enabled ? look::Role::FieldStroke : look::Role::CardStroke)), radius);
    // the lower edge: the accent and two pixels while it has the keyboard, as WinUI's text boxes
    bool focused = GetFocus() == field;
    COLORREF edge = focused ? look::Color(look::Role::Accent) : look::Color(look::Role::FieldEdge);
    if (enabled) {
        RECT bottom = {box.left + radius / 2, box.bottom - look::Scale(focused ? 2 : 1, dpi), box.right - radius / 2, box.bottom};
        canvas.Fill(bottom, look::Argb(255, edge));
    }
}

}  // namespace ui
