// The account picker of Messages: a flyout under the account box with a search field over the accounts, as a
// drop-down of WinUI's AutoSuggestBox. With thousands of accounts a plain drop-down is no way to find one: the field
// filters the list as it is typed (the name holds the words, case ignored), Up and Down move in the list while the
// keyboard stays in the field, Enter or a click picks, Esc or a click elsewhere closes. The accounts come from the
// sidecar's accountList (accounts.cpp), which opens no mailboxes
#include "app.h"

#include <dwmapi.h>

#include <algorithm>

namespace {

const wchar_t* kPickerClass = L"ImapKitDesktopAccountPicker";
// posted to close the flyout once the message that asked for it is done
constexpr UINT WM_PICKER_CLOSE = WM_APP + 40;
// sizes at 96 DPI
constexpr int kRow = 36;
constexpr int kMostRows = 10;
constexpr int kInset = 8;

struct Picker {
    HWND window = nullptr, field = nullptr, list = nullptr, anchor = nullptr;
    HFONT font = nullptr, semibold = nullptr;
    UINT dpi = 96;
    // the rows: indexes into AccountList()
    std::vector<size_t> shown;
    std::string current;
    std::function<void(const std::string&)> chosen;
    int listener = 0;
    int hot = -1;
    // closed by a pick or Esc, not because something else was used
    bool closing = false;

    int Px(int pixels) const { return look::Scale(pixels, dpi); }

    void Fill() {
        const std::vector<AccountRow>& accounts = AccountList();
        bool searching = GetWindowTextLengthW(field) > 0;
        shown = MatchingAccounts(GetWindowString(field));
        SendMessageW(list, WM_SETREDRAW, FALSE, 0);
        SendMessageW(list, LB_RESETCONTENT, 0, 0);
        SendMessageW(list, LB_INITSTORAGE, shown.size(), static_cast<LPARAM>(shown.size() * 32));
        int selected = shown.empty() ? -1 : 0;
        for (size_t i = 0; i < shown.size(); i++) {
            const AccountRow& row = accounts[shown[i]];
            // screen readers read the row's words
            std::wstring words = row.user == DefaultAccount() ? row.name + L", " + gen::words::DefaultBadge : row.name;
            SendMessageW(list, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(words.c_str()));
            if (!searching && row.user == current) {
                selected = static_cast<int>(i);
            }
        }
        SendMessageW(list, LB_SETCURSEL, selected, 0);
        SendMessageW(list, WM_SETREDRAW, TRUE, 0);
        ShowWindow(list, shown.empty() ? SW_HIDE : SW_SHOWNA);
        InvalidateRect(list, nullptr, TRUE);
        Size();
    }

    // as tall as its rows, ten at most, under the account box (over it when the screen has no room below)
    void Size() {
        RECT anchorBox;
        GetWindowRect(anchor, &anchorBox);
        int width = std::max<int>(anchorBox.right - anchorBox.left, Px(300));
        int rows = std::clamp(static_cast<int>(shown.size()), 1, kMostRows);
        int fieldBottom = Px(kInset) + Px(32);
        int height = fieldBottom + Px(6) + rows * Px(kRow) + Px(6);
        MONITORINFO screen = {sizeof(screen)};
        GetMonitorInfoW(MonitorFromWindow(anchor, MONITOR_DEFAULTTONEAREST), &screen);
        int top = anchorBox.bottom + Px(4);
        if (top + height > screen.rcWork.bottom) {
            top = std::max<int>(screen.rcWork.top, anchorBox.top - Px(4) - height);
        }
        int left = std::min<int>(anchorBox.left, screen.rcWork.right - width);
        SetWindowPos(window, nullptr, left, top, width, height, SWP_NOZORDER | SWP_NOACTIVATE);
        // the field's words 8 pixels in from its frame (ui::FieldFrame)
        MoveWindow(field, Px(kInset) + Px(8), Px(kInset) + Px(6), width - 2 * Px(kInset) - Px(16), Px(20), TRUE);
        MoveWindow(list, Px(4), fieldBottom + Px(6), width - Px(8), rows * Px(kRow), TRUE);
        InvalidateRect(window, nullptr, FALSE);
    }

    void Move(int by) {
        int count = static_cast<int>(shown.size());
        if (count == 0) {
            return;
        }
        int now = static_cast<int>(SendMessageW(list, LB_GETCURSEL, 0, 0));
        SendMessageW(list, LB_SETCURSEL, std::clamp(now < 0 ? 0 : now + by, 0, count - 1), 0);
    }

    void Pick() {
        int index = static_cast<int>(SendMessageW(list, LB_GETCURSEL, 0, 0));
        if (index < 0 || static_cast<size_t>(index) >= shown.size() || shown[static_cast<size_t>(index)] >= AccountList().size()) {
            return;
        }
        std::string user = AccountList()[shown[static_cast<size_t>(index)]].user;
        auto picked = chosen;
        Close();
        if (picked) {
            picked(user);
        }
    }

    // closed by the user: the keyboard back to the account box (this goes with the window)
    void Close() {
        closing = true;
        HWND back = anchor;
        DestroyWindow(window);
        SetFocus(back);
    }

    void DrawRow(const DRAWITEMSTRUCT& item) {
        look::Canvas canvas(item.hDC, item.rcItem, false, look::Color(look::Role::Card));
        if (item.itemID >= shown.size() || shown[item.itemID] >= AccountList().size()) {
            return;
        }
        const AccountRow& row = AccountList()[shown[item.itemID]];
        bool dark = look::Dark();
        RECT pill = {item.rcItem.left + Px(4), item.rcItem.top + Px(2), item.rcItem.right - Px(4), item.rcItem.bottom - Px(2)};
        if (item.itemState & ODS_SELECTED) {
            canvas.Fill(pill, look::fill::Selected(dark), Px(4));
            int bar = std::max(2, Px(3)), middle = (pill.top + pill.bottom) / 2;
            canvas.Fill({pill.left, middle - Px(8), pill.left + bar, middle + Px(8)}, look::Argb(255, look::Color(look::Role::Accent)), bar / 2);
        } else if (static_cast<int>(item.itemID) == hot) {
            canvas.Fill(pill, look::fill::Hot(dark), Px(4));
        }
        RECT words = {pill.left + Px(12), pill.top, pill.right - Px(10), pill.bottom};
        if (row.user == DefaultAccount()) {
            // the Default tag at the right, as in the Accounts table
            int left = words.right - DefaultTagWidth(canvas.dc(), font, dpi);
            DrawDefaultTag(canvas, left, (pill.top + pill.bottom) / 2, font, dpi);
            words.right = left - Px(8);
        }
        // the open account in semibold
        canvas.Text(row.name, words, look::Color(look::Role::Text), row.user == current ? semibold : font,
                    DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
    }
};

Picker* g_picker = nullptr;
// when the last picker closed because something else was used, and the box it was under
HWND g_closedAnchor = nullptr;
ULONGLONG g_closedAt = 0;

// the field keeps the keyboard: Up, Down, Page Up and Page Down move in the list, Enter picks, Esc closes
LRESULT CALLBACK FieldKeys(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR) {
    if (g_picker && message == WM_KEYDOWN) {
        switch (wParam) {
            case VK_DOWN:
                g_picker->Move(1);
                return 0;
            case VK_UP:
                g_picker->Move(-1);
                return 0;
            case VK_NEXT:
                g_picker->Move(kMostRows - 1);
                return 0;
            case VK_PRIOR:
                g_picker->Move(-(kMostRows - 1));
                return 0;
            case VK_RETURN:
                g_picker->Pick();
                return 0;
            case VK_ESCAPE:
                g_picker->Close();
                return 0;
        }
    } else if (message == WM_CHAR && (wParam == L'\r' || wParam == 0x1B)) {
        // no beep for the keys handled above
        return 0;
    } else if (message == WM_NCDESTROY) {
        RemoveWindowSubclass(hwnd, FieldKeys, 0);
    }
    return DefSubclassProc(hwnd, message, wParam, lParam);
}

// a click on a row picks it; the row under the mouse is tinted
LRESULT CALLBACK ListMouse(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR) {
    if (g_picker) {
        if (message == WM_MOUSEMOVE) {
            LRESULT hit = SendMessageW(hwnd, LB_ITEMFROMPOINT, 0, lParam);
            int row = HIWORD(hit) ? -1 : LOWORD(hit);
            if (row != g_picker->hot) {
                g_picker->hot = row;
                InvalidateRect(hwnd, nullptr, FALSE);
                TRACKMOUSEEVENT track = {sizeof(track), TME_LEAVE, hwnd, 0};
                TrackMouseEvent(&track);
            }
        } else if (message == WM_MOUSELEAVE) {
            g_picker->hot = -1;
            InvalidateRect(hwnd, nullptr, FALSE);
        } else if (message == WM_LBUTTONUP) {
            LRESULT result = DefSubclassProc(hwnd, message, wParam, lParam);
            LRESULT hit = SendMessageW(hwnd, LB_ITEMFROMPOINT, 0, lParam);
            if (!HIWORD(hit)) {
                PostMessageW(g_picker->window, WM_COMMAND, MAKEWPARAM(IDOK, BN_CLICKED), 0);
            }
            return result;
        } else if (message == WM_MOUSEACTIVATE) {
            // the keyboard stays in the field
            return MA_NOACTIVATE;
        }
    }
    if (message == WM_NCDESTROY) {
        RemoveWindowSubclass(hwnd, ListMouse, 0);
    }
    return DefSubclassProc(hwnd, message, wParam, lParam);
}

LRESULT CALLBACK PickerProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam) {
    auto* picker = reinterpret_cast<Picker*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    switch (message) {
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            PAINTSTRUCT paint;
            HDC dc = BeginPaint(hwnd, &paint);
            RECT client;
            GetClientRect(hwnd, &client);
            {
                look::Canvas canvas(dc, client, false, look::Color(look::Role::Card));
                canvas.Fill(client, look::Argb(255, look::Color(look::Role::Card)));
                if (picker) {
                    ui::FieldFrame(canvas, picker->field, hwnd);
                    if (picker->shown.empty() && AccountListLoaded()) {
                        RECT words = {client.left, picker->Px(kInset) + picker->Px(38), client.right, client.bottom};
                        canvas.Text(gen::words::AccountsNoMatch, words, look::Color(look::Role::GrayText), picker->font,
                                    DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
                    }
                }
            }
            EndPaint(hwnd, &paint);
            return 0;
        }
        case WM_CTLCOLOREDIT:
            SetTextColor(reinterpret_cast<HDC>(wParam), look::Color(look::Role::Text));
            SetBkColor(reinterpret_cast<HDC>(wParam), look::Color(look::Role::Field));
            return reinterpret_cast<LRESULT>(look::Brush(look::Role::Field));
        case WM_CTLCOLORLISTBOX:
            SetBkColor(reinterpret_cast<HDC>(wParam), look::Color(look::Role::Card));
            return reinterpret_cast<LRESULT>(look::Brush(look::Role::Card));
        case WM_MEASUREITEM:
            if (picker) {
                reinterpret_cast<MEASUREITEMSTRUCT*>(lParam)->itemHeight = static_cast<UINT>(picker->Px(kRow));
                return TRUE;
            }
            break;
        case WM_DRAWITEM:
            if (picker) {
                picker->DrawRow(*reinterpret_cast<DRAWITEMSTRUCT*>(lParam));
                return TRUE;
            }
            break;
        case WM_COMMAND:
            if (picker && LOWORD(wParam) == IDC_ACC_PICKER_SEARCH && HIWORD(wParam) == EN_CHANGE) {
                picker->Fill();
            } else if (picker && LOWORD(wParam) == IDC_ACC_PICKER_SEARCH && (HIWORD(wParam) == EN_SETFOCUS || HIWORD(wParam) == EN_KILLFOCUS)) {
                InvalidateRect(hwnd, nullptr, FALSE);
            } else if (picker && LOWORD(wParam) == IDOK) {
                picker->Pick();
            }
            return 0;
        case WM_ACTIVATE:
            // something else was used: the flyout closes; the folders' flyout it lay over closes with it unless it
            // was what took the keyboard
            if (picker && LOWORD(wParam) == WA_INACTIVE && !picker->closing) {
                // (a click on the account box that closed it does not open it again)
                g_closedAnchor = picker->anchor;
                g_closedAt = GetTickCount64();
                PostMessageW(hwnd, WM_PICKER_CLOSE, 0, 0);
                HWND root = GetAncestor(picker->anchor, GA_ROOT);
                if (root != MainWindow() && reinterpret_cast<HWND>(lParam) != root) {
                    PostMessageW(root, WM_ACTIVATE, WA_INACTIVE, lParam);
                }
            }
            break;
        case WM_PICKER_CLOSE:
            DestroyWindow(hwnd);
            return 0;
        case WM_DESTROY:
            if (picker) {
                picker->closing = true;
                StopListening(picker->listener);
                if (g_picker == picker) {
                    g_picker = nullptr;
                }
            }
            return 0;
        case WM_NCDESTROY:
            // after its controls: the fonts they used go with it
            if (picker) {
                SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
                DeleteObject(picker->font);
                DeleteObject(picker->semibold);
                delete picker;
            }
            break;
    }
    return DefWindowProcW(hwnd, message, wParam, lParam);
}

}  // namespace

bool AccountPickerShown() {
    return g_picker != nullptr;
}

void OpenAccountPicker(HWND anchor, const std::string& current, std::function<void(const std::string&)> chosen, const std::wstring& typed) {
    if (anchor == g_closedAnchor && GetTickCount64() - g_closedAt < 300) {
        return;
    }
    if (g_picker) {
        g_picker->closing = true;
        DestroyWindow(g_picker->window);
    }
    HINSTANCE instance = GetModuleHandleW(nullptr);
    WNDCLASSW wc = {};
    if (!GetClassInfoW(instance, kPickerClass, &wc)) {
        wc.lpfnWndProc = PickerProc;
        wc.hInstance = instance;
        wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
        wc.lpszClassName = kPickerClass;
        wc.style = CS_DROPSHADOW;
        RegisterClassW(&wc);
    }
    auto* picker = new Picker();
    picker->anchor = anchor;
    picker->current = current;
    picker->chosen = std::move(chosen);
    HWND root = GetAncestor(anchor, GA_ROOT);
    picker->dpi = look::WindowDpi(root);
    picker->font = look::MakeFont(9, FW_NORMAL, picker->dpi);
    picker->semibold = look::MakeFont(9, FW_SEMIBOLD, picker->dpi);
    g_picker = picker;
    picker->window = CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_CONTROLPARENT, kPickerClass, gen::words::AccountsSearch, WS_POPUP | WS_CLIPCHILDREN, 0, 0,
                                     picker->Px(300), picker->Px(200), root, nullptr, instance, nullptr);
    SetWindowLongPtrW(picker->window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(picker));
    DWORD round = 2;  // DWMWCP_ROUND: 8 pixel corners, as the system's flyouts
    DwmSetWindowAttribute(picker->window, 33, &round, sizeof(round));
    picker->field = ui::Field(picker->window, IDC_ACC_PICKER_SEARCH);
    ui::SearchField(picker->field, gen::words::AccountsSearch);
    SetWindowSubclass(picker->field, FieldKeys, 0, 0);
    picker->list = CreateWindowExW(0, WC_LISTBOXW, L"Accounts",
                                   WS_CHILD | WS_VISIBLE | WS_VSCROLL | LBS_OWNERDRAWFIXED | LBS_HASSTRINGS | LBS_NOTIFY | LBS_NOINTEGRALHEIGHT, 0, 0, 0, 0,
                                   picker->window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_ACC_PICKER_LIST)), instance, nullptr);
    AccessibleName(picker->list, L"Accounts");
    // its scroll bar in the look (dark in dark)
    look::ThemeScrollHost(picker->list);
    SetWindowSubclass(picker->list, ListMouse, 0, 0);
    for (HWND control : {picker->field, picker->list}) {
        SendMessageW(control, WM_SETFONT, reinterpret_cast<WPARAM>(picker->font), FALSE);
    }
    // (the counters of the accounts are not shown here)
    picker->listener = ListenToAccounts([](bool list) {
        if (g_picker && list) {
            g_picker->Fill();
        }
    });
    LoadAccountList();
    // what was typed on the account box starts the search
    SetWindowTextW(picker->field, typed.c_str());
    SendMessageW(picker->field, EM_SETSEL, typed.size(), static_cast<LPARAM>(typed.size()));
    picker->Fill();
    // over the window, also when it is topmost
    HWND above = (GetWindowLongPtrW(root, GWL_EXSTYLE) & WS_EX_TOPMOST) ? HWND_TOPMOST : HWND_TOP;
    SetWindowPos(picker->window, above, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
    SetFocus(picker->field);
}
