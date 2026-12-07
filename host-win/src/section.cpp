// The selected section on the right of the main window (docs/design.md): its title, the line that says what it is
// for, and its content, on the layer that lies over Mica. Phase 1 shows only that the section is being built
#include "app.h"

#include <algorithm>

namespace {

const wchar_t* kSectionClass = L"ImapKitDesktopSection";
// what a section's words may be wide at most, at 96 DPI, so lines stay readable in a wide window
constexpr int kTextWidth = 640;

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
    hwnd_ = CreateWindowExW(WS_EX_CONTROLPARENT, kSectionClass, L"", WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_CLIPCHILDREN, 0, 0, 0, 0, parent,
                            reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_SECTION)), instance, this);
    auto label = [&](DWORD style, int id) {
        return CreateWindowExW(0, L"STATIC", L"", WS_CHILD | WS_VISIBLE | SS_NOPREFIX | style, 0, 0, 0, 0, hwnd_,
                               reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), instance, nullptr);
    };
    title_ = label(SS_LEFTNOWORDWRAP | SS_ENDELLIPSIS, IDC_TITLE);
    subtitle_ = label(SS_LEFT, IDC_SUBTITLE);
    body_ = label(SS_LEFT, IDC_BODY);
    SetFonts(fonts_);
}

void SectionView::SetFonts(const Fonts& fonts) {
    fonts_ = fonts;
    if (!hwnd_) {
        return;
    }
    SendMessageW(title_, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.title), FALSE);
    SendMessageW(subtitle_, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.text), FALSE);
    SendMessageW(body_, WM_SETFONT, reinterpret_cast<WPARAM>(fonts_.text), FALSE);
    LayoutChildren();
}

void SectionView::Show(gen::Section section) {
    for (const gen::SectionInfo& info : gen::kSections) {
        if (info.id == section) {
            SetWindowTextW(title_, info.title);
            SetWindowTextW(subtitle_, info.subtitle);
            SetWindowTextW(body_, gen::words::ComingSoon);
        }
    }
    LayoutChildren();
    InvalidateRect(hwnd_, nullptr, TRUE);
}

void SectionView::Layout(const RECT& area) {
    MoveWindow(hwnd_, area.left, area.top, area.right - area.left, area.bottom - area.top, TRUE);
    LayoutChildren();
}

void SectionView::LayoutChildren() {
    RECT client;
    GetClientRect(hwnd_, &client);
    // the window starts 8 pixels into the layer: the words 36 pixels from its left edge and 28 from its top
    int left = Px(28), top = Px(20);
    int width = std::max(Px(120), std::min<int>(Px(kTextWidth), client.right - left - Px(36)));
    int titleHeight = look::TextHeight(title_, fonts_.title, GetWindowString(title_), width);
    MoveWindow(title_, left, top, width, titleHeight, TRUE);
    top += titleHeight + Px(4);
    int subtitleHeight = look::TextHeight(subtitle_, fonts_.text, GetWindowString(subtitle_), width);
    MoveWindow(subtitle_, left, top, width, subtitleHeight, TRUE);
    top += subtitleHeight + Px(28);
    MoveWindow(body_, left, top, width, look::TextHeight(body_, fonts_.text, GetWindowString(body_), width), TRUE);
    InvalidateRect(hwnd_, nullptr, FALSE);
}

LRESULT CALLBACK SectionView::Proc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam) {
    if (message == WM_NCCREATE) {
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(reinterpret_cast<CREATESTRUCTW*>(lParam)->lpCreateParams));
    }
    auto* view = reinterpret_cast<SectionView*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    switch (message) {
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            PAINTSTRUCT paint;
            HDC dc = BeginPaint(hwnd, &paint);
            RECT client;
            GetClientRect(hwnd, &client);
            {
                look::Canvas canvas(dc, client, false, look::Color(look::Role::Layer));
                // F6 brought the keyboard here: Windows 11's focus ring around the section's heading
                if (view && GetFocus() == hwnd && look::ShowsFocus(hwnd)) {
                    RECT title, subtitle, ring;
                    GetWindowRect(view->title_, &title);
                    GetWindowRect(view->subtitle_, &subtitle);
                    UnionRect(&ring, &title, &subtitle);
                    MapWindowPoints(nullptr, hwnd, reinterpret_cast<POINT*>(&ring), 2);
                    InflateRect(&ring, view->Px(8), view->Px(6));
                    canvas.FocusRing(ring, view->Px(4));
                }
            }
            EndPaint(hwnd, &paint);
            return 0;
        }
        case WM_CTLCOLORSTATIC: {
            auto dc = reinterpret_cast<HDC>(wParam);
            bool title = view && reinterpret_cast<HWND>(lParam) == view->title_;
            SetTextColor(dc, look::Color(title ? look::Role::Text : look::Role::GrayText));
            SetBkColor(dc, look::Color(look::Role::Layer));
            return reinterpret_cast<LRESULT>(look::Brush(look::Role::Layer));
        }
        case WM_SETFOCUS:
        case WM_KILLFOCUS:
        case WM_UPDATEUISTATE:
            InvalidateRect(hwnd, nullptr, FALSE);
            break;
        case WM_LBUTTONDOWN:
            SetFocus(hwnd);
            return 0;
    }
    return DefWindowProcW(hwnd, message, wParam, lParam);
}
