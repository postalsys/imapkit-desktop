// The palette of the self-drawn parts (look.h): Windows 11's light or dark colors with the user's accent (the system's
// under high contrast), Mica behind the title bar, the menu bar and the sidebar, and the dark themes of the controls.
// Dark mode: the documented title bar (DWM), and for the rest uxtheme's unnamed exports, loaded by ordinal and used only
// on Windows builds known to have them, as File Explorer, Notepad++ and others do; no other file knows of them. Adapted
// from Inbox Classic (../PostalExpress, app/src/look.cpp).
#include "look.h"

#include <dwmapi.h>
#include <objidl.h>
#include <vssym32.h>

#include <algorithm>
#include <array>
#include <memory>

// GDI+ uses min and max, which NOMINMAX keeps out of the Windows headers
namespace Gdiplus {
using std::max;
using std::min;
}  // namespace Gdiplus
#include <gdiplus.h>

namespace look {

namespace {

constexpr size_t kRoles = static_cast<size_t>(Role::Count);
using Colors = std::array<COLORREF, kRoles>;

Colors g_colors = {};
std::array<HBRUSH, kRoles> g_brushes = {};
bool g_built = false;
bool g_dark = false;
bool g_glass = false;
std::vector<void (*)()> g_listeners;
Appearance g_appearance = Appearance::System;

size_t Index(Role role) {
    return static_cast<size_t>(role);
}

bool HighContrast() {
    HIGHCONTRASTW contrast = {sizeof(contrast)};
    return SystemParametersInfoW(SPI_GETHIGHCONTRAST, sizeof(contrast), &contrast, 0) && (contrast.dwFlags & HCF_HIGHCONTRASTON);
}

// Windows' build number (10.0.x for Windows 10 and 11), 0 when it can not be read
DWORD WindowsBuild() {
    using GetVersionFn = void(WINAPI*)(DWORD*, DWORD*, DWORD*);
    auto get = reinterpret_cast<GetVersionFn>(GetProcAddress(GetModuleHandleW(L"ntdll.dll"), "RtlGetNtVersionNumbers"));
    DWORD major = 0, minor = 0, build = 0;
    if (get) {
        get(&major, &minor, &build);
    }
    return major == 10 ? (build & ~0xF0000000) : 0;
}

// Mica as a window's backdrop (DWMWA_SYSTEMBACKDROP_TYPE) came with Windows 11 22H2, build 22621
bool MicaSupported() {
    static const bool supported = WindowsBuild() >= 22621;
    return supported;
}

// the darker and lighter steps of the user's accent (Settings > Personalization > Colors), Windows' blue when it names
// none
struct AccentSteps {
    COLORREF darker, lighter;
};

AccentSteps Accent() {
    BYTE palette[32] = {};
    DWORD size = sizeof(palette);
    if (RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\Accent", L"AccentPalette", RRF_RT_REG_BINARY, nullptr,
                     palette, &size) != ERROR_SUCCESS ||
        size < sizeof(palette)) {
        return {light::kAccentDark, dark::kAccentLight};
    }
    // eight colors, light to dark, as R, G, B and a byte unused: the accent is the fourth, its darker step the fifth,
    // the second its lighter step that dark apps draw selections and links in
    auto at = [&](int i) { return RGB(palette[i * 4], palette[i * 4 + 1], palette[i * 4 + 2]); };
    return {at(4), at(1)};
}

Colors SystemColors() {
    Colors colors = {};
    auto set = [&](Role role, int system) { colors[Index(role)] = GetSysColor(system); };
    set(Role::Mica, COLOR_BTNFACE);
    set(Role::Layer, COLOR_WINDOW);
    set(Role::LayerStroke, COLOR_WINDOWTEXT);
    set(Role::Text, COLOR_WINDOWTEXT);
    set(Role::GrayText, COLOR_GRAYTEXT);
    set(Role::Accent, COLOR_HIGHLIGHT);
    set(Role::Card, COLOR_WINDOW);
    set(Role::CardStroke, COLOR_WINDOWTEXT);
    set(Role::Divider, COLOR_GRAYTEXT);
    set(Role::Field, COLOR_WINDOW);
    set(Role::FieldStroke, COLOR_WINDOWTEXT);
    set(Role::FieldEdge, COLOR_WINDOWTEXT);
    set(Role::ErrorText, COLOR_WINDOWTEXT);
    set(Role::Note, COLOR_INFOBK);
    set(Role::Disabled, COLOR_GRAYTEXT);
    return colors;
}

Colors ThemeColors(bool dark) {
    Colors colors = {};
    AccentSteps accent = Accent();
    auto set = [&](Role role, COLORREF color) { colors[Index(role)] = color; };
    set(Role::Mica, dark ? dark::kMica : light::kMica);
    set(Role::Layer, dark ? dark::kLayer : light::kLayer);
    set(Role::LayerStroke, dark ? dark::kLayerStroke : light::kLayerStroke);
    set(Role::Text, dark ? dark::kText : light::kText);
    set(Role::GrayText, dark ? dark::kGrayText : light::kGrayText);
    set(Role::Accent, dark ? DarkLinkColor(accent.lighter) : LinkColor(accent.darker));
    set(Role::Card, dark ? dark::kCard : light::kCard);
    set(Role::CardStroke, dark ? dark::kCardStroke : light::kCardStroke);
    set(Role::Divider, dark ? dark::kDivider : light::kDivider);
    set(Role::Field, dark ? dark::kField : light::kField);
    set(Role::FieldStroke, dark ? dark::kFieldStroke : light::kFieldStroke);
    set(Role::FieldEdge, dark ? dark::kFieldEdge : light::kFieldEdge);
    set(Role::ErrorText, dark ? kErrorDark : kErrorLight);
    set(Role::Note, NoteTint(colors[Index(Role::Accent)], colors[Index(Role::Layer)], dark));
    // WinUI's TextFillColorDisabled (black at 36 percent, white at 36 percent in dark) over the card
    set(Role::Disabled, dark ? RGB(0x7A, 0x7A, 0x7A) : RGB(0xA0, 0xA0, 0xA0));
    return colors;
}

void Build(const Colors& colors, bool dark, bool glass) {
    for (size_t i = 0; i < kRoles; ++i) {
        if (g_brushes[i]) {
            DeleteObject(g_brushes[i]);
        }
        g_colors[i] = colors[i];
        g_brushes[i] = CreateSolidBrush(colors[i]);
    }
    g_built = true;
    g_dark = dark;
    g_glass = glass;
}

// ---- dark mode: uxtheme's unnamed exports ----

// SetPreferredAppMode (135): 1 lets the app's menus and scroll bars be dark when Windows' app mode is, 2 always, 3 never
using SetPreferredAppModeFn = int(WINAPI*)(int mode);
// AllowDarkModeForWindow (133): a window's dark themes (its scroll bars, its controls' DarkMode_ classes) allowed
using AllowDarkModeForWindowFn = BOOL(WINAPI*)(HWND window, BOOL allow);
// RefreshImmersiveColorPolicyState (104) and FlushMenuThemes (136): the app mode read again, menus drawn in it
using RefreshFn = void(WINAPI*)();

struct DarkApi {
    SetPreferredAppModeFn setPreferredAppMode = nullptr;
    AllowDarkModeForWindowFn allowForWindow = nullptr;
    RefreshFn refreshPolicy = nullptr;
    RefreshFn flushMenuThemes = nullptr;
    bool loaded = false;
};
DarkApi g_api;

int PreferredAppMode() {
    constexpr int kAllowDark = 1, kForceDark = 2, kForceLight = 3;
    switch (g_appearance) {
        case Appearance::Light:
            return kForceLight;
        case Appearance::Dark:
            return kForceDark;
        case Appearance::System:
            break;
    }
    return kAllowDark;
}

// the exports loaded on Windows 10 1809 (build 17763) and newer, where they all are; anything else stays light and the
// reason goes to the debugger's output
void LoadDarkApi() {
    constexpr DWORD kFirstBuild = 17763;
    if (WindowsBuild() < kFirstBuild) {
        OutputDebugStringW(L"ImapKit Desktop: dark mode needs Windows 10 1809 or newer, staying light\n");
        return;
    }
    HMODULE uxtheme = LoadLibraryExW(L"uxtheme.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!uxtheme) {
        OutputDebugStringW(L"ImapKit Desktop: uxtheme.dll not loaded, staying light\n");
        return;
    }
    auto ordinal = [uxtheme](WORD number) { return GetProcAddress(uxtheme, MAKEINTRESOURCEA(number)); };
    g_api.setPreferredAppMode = reinterpret_cast<SetPreferredAppModeFn>(ordinal(135));
    g_api.allowForWindow = reinterpret_cast<AllowDarkModeForWindowFn>(ordinal(133));
    g_api.refreshPolicy = reinterpret_cast<RefreshFn>(ordinal(104));
    g_api.flushMenuThemes = reinterpret_cast<RefreshFn>(ordinal(136));
    g_api.loaded = g_api.setPreferredAppMode && g_api.allowForWindow && g_api.refreshPolicy && g_api.flushMenuThemes;
    if (!g_api.loaded) {
        OutputDebugStringW(L"ImapKit Desktop: uxtheme's dark mode exports are missing, staying light\n");
        return;
    }
    g_api.setPreferredAppMode(PreferredAppMode());
    g_api.refreshPolicy();
    g_api.flushMenuThemes();
}

// Windows' app mode (Settings > Personalization > Colors > Choose your app mode) is dark
bool AppModeDark() {
    DWORD light = 1, size = sizeof(light);
    return RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize", L"AppsUseLightTheme", RRF_RT_REG_DWORD,
                        nullptr, &light, &size) == ERROR_SUCCESS &&
           light == 0;
}

// the colors of the moment, whether they are dark and whether Mica is behind
Colors CurrentColors(bool& dark, bool& glass) {
    dark = false;
    glass = false;
    if (HighContrast()) {
        return SystemColors();
    }
    glass = MicaSupported();
    bool wanted = g_appearance == Appearance::Dark || (g_appearance == Appearance::System && AppModeDark());
    dark = g_api.loaded && wanted;
    return ThemeColors(dark);
}

void Get() {
    if (!g_built) {
        bool dark = false, glass = false;
        Colors colors = CurrentColors(dark, glass);
        Build(colors, dark, glass);
    }
}

// ---- the window thread's hook ----

HHOOK g_createHook = nullptr;

// the messages Windows sends a window to draw its menu bar (uxtheme's, as Notepad++ and others draw it dark), and what
// they carry
constexpr UINT WM_UAHDRAWMENU = 0x0091;
constexpr UINT WM_UAHDRAWMENUITEM = 0x0092;
struct UahMenu {
    HMENU menu;
    HDC dc;
    DWORD flags;
};
union UahMenuItemMetrics {
    struct {
        DWORD cx, cy;
    } bar[2];
    struct {
        DWORD cx, cy;
    } popup[4];
};
struct UahMenuPopupMetrics {
    DWORD widths[4];
    DWORD update : 2;
};
struct UahMenuItem {
    int position;
    UahMenuItemMetrics metrics;
    UahMenuPopupMetrics popup;
};
struct UahDrawMenuItem {
    DRAWITEMSTRUCT item;
    UahMenu menu;
    UahMenuItem entry;
};

bool ClassIs(HWND window, const wchar_t* name) {
    wchar_t own[64] = L"";
    GetClassNameW(window, own, static_cast<int>(std::size(own)));
    return _wcsicmp(own, name) == 0;
}

// a window of the app's own classes (ImapKitDesktopMain, its panes)
bool AppClass(const wchar_t* name) {
    return _wcsnicmp(name, L"ImapKitDesktop", 14) == 0;
}

// whether a window is in one of Windows' own dialogs (a message box, a file dialog: class #32770), which keep the
// look Windows gives them
bool InSystemDialog(HWND window) {
    HWND root = window ? GetAncestor(window, GA_ROOT) : nullptr;
    return root && ClassIs(root, L"#32770");
}

void AllowDark(HWND window) {
    if (g_api.loaded) {
        g_api.allowForWindow(window, g_dark);
    }
}

// the title bar dark or light (DWMWA_USE_IMMERSIVE_DARK_MODE: 20, 19 before Windows 10 20H1)
void DarkTitle(HWND window) {
    BOOL on = g_dark;
    if (FAILED(DwmSetWindowAttribute(window, 20, &on, sizeof(on)))) {
        DwmSetWindowAttribute(window, 19, &on, sizeof(on));
    }
}

// a control's theme for the mode: Windows' dark class of the themes (DarkMode_Explorer), their own light themes back
// in light
void ThemeControl(HWND window) {
    wchar_t name[64] = L"";
    GetClassNameW(window, name, static_cast<int>(std::size(name)));
    const wchar_t* explorer = g_dark ? L"DarkMode_Explorer" : nullptr;
    if (_wcsicmp(name, WC_LISTVIEWW) == 0) {
        AllowDark(window);
        ThemeList(window);
    } else if (_wcsicmp(name, WC_LISTBOXW) == 0 || _wcsicmp(name, WC_SCROLLBARW) == 0 || _wcsicmp(name, TOOLTIPS_CLASSW) == 0 ||
               _wcsicmp(name, WC_BUTTONW) == 0) {
        AllowDark(window);
        SetWindowTheme(window, explorer, nullptr);
    } else if ((_wcsicmp(name, WC_EDITW) == 0 && (GetWindowLongPtrW(window, GWL_STYLE) & WS_BORDER)) || _wcsicmp(name, WC_COMBOBOXW) == 0) {
        // (a field without a border lies in a frame its window draws, ui::FieldFrame, on the field's color)
        // fields and drop-downs: the dark theme of the common file dialog's, the drop-down's list dark too
        AllowDark(window);
        SetWindowTheme(window, g_dark ? L"DarkMode_CFD" : nullptr, nullptr);
        COMBOBOXINFO combo = {sizeof(combo)};
        if (_wcsicmp(name, WC_COMBOBOXW) == 0 && GetComboBoxInfo(window, &combo) && combo.hwndList) {
            AllowDark(combo.hwndList);
            SetWindowTheme(combo.hwndList, explorer, nullptr);
        }
    } else if (AppClass(name)) {
        AllowDark(window);
        if (GetWindowLongPtrW(window, GWL_STYLE) & (WS_VSCROLL | WS_HSCROLL)) {
            SetWindowTheme(window, g_dark ? explorer : L"Explorer", nullptr);
        }
        if (!(GetWindowLongPtrW(window, GWL_STYLE) & WS_CHILD)) {
            DarkTitle(window);
        }
    }
}

// a window made while the app is dark takes its dark theme once it is made (WM_CREATE)
LRESULT CreatedDark(HWND hwnd, WPARAM wParam, LPARAM lParam) {
    LRESULT result = DefSubclassProc(hwnd, WM_CREATE, wParam, lParam);
    if (g_dark && result != -1) {
        ThemeControl(hwnd);
    }
    return result;
}

LRESULT CALLBACK ControlProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR) {
    switch (message) {
        case WM_CREATE:
            return CreatedDark(hwnd, wParam, lParam);
        case WM_NCDESTROY:
            RemoveWindowSubclass(hwnd, ControlProc, 0);
            break;
    }
    return DefSubclassProc(hwnd, message, wParam, lParam);
}

// the font of the menu bar at the window's DPI: Windows lays the bar's items out at the window's own DPI, also when the
// UI test forced another for the app's content
HFONT MenuFont(HWND hwnd) {
    static HFONT font = nullptr;
    static UINT fontDpi = 0;
    UINT dpi = GetDpiForWindow(hwnd);
    if (!font || fontDpi != dpi) {
        NONCLIENTMETRICSW metrics = {sizeof(metrics)};
        if (!SystemParametersInfoForDpi(SPI_GETNONCLIENTMETRICS, sizeof(metrics), &metrics, 0, dpi)) {
            return static_cast<HFONT>(GetStockObject(DEFAULT_GUI_FONT));
        }
        if (font) {
            DeleteObject(font);
        }
        font = CreateFontIndirectW(&metrics.lfMenuFont);
        fontDpi = dpi;
    }
    return font;
}

// the menu bar over Mica, or on the dark face without it (WM_UAHDRAWMENU, WM_UAHDRAWMENUITEM): each item's words in
// the text's color, a rounded tint under the mouse or while its menu is open
bool PaintMenuBar(HWND hwnd, UINT message, LPARAM lParam) {
    if (message == WM_UAHDRAWMENU) {
        auto* menu = reinterpret_cast<UahMenu*>(lParam);
        MENUBARINFO bar = {sizeof(bar)};
        if (!GetMenuBarInfo(hwnd, OBJID_MENU, 0, &bar)) {
            return false;
        }
        RECT window;
        GetWindowRect(hwnd, &window);
        OffsetRect(&bar.rcBar, -window.left, -window.top);
        // one pixel more at the bottom: the line Windows draws under the bar
        bar.rcBar.bottom += 1;
        // black is no color at all over Mica
        FillRect(menu->dc, &bar.rcBar, g_glass ? static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)) : Brush(Role::Mica));
        return true;
    }
    auto* draw = reinterpret_cast<UahDrawMenuItem*>(lParam);
    wchar_t text[256] = L"";
    MENUITEMINFOW info = {sizeof(info), MIIM_STRING};
    info.dwTypeData = text;
    info.cch = static_cast<UINT>(std::size(text) - 1);
    GetMenuItemInfoW(draw->menu.menu, static_cast<UINT>(draw->entry.position), TRUE, &info);
    UINT state = draw->item.itemState;
    RECT item = draw->item.rcItem;
    UINT dpi = GetDpiForWindow(hwnd);
    Canvas canvas(draw->item.hDC, item, g_glass, Color(Role::Mica));
    if (state & (ODS_HOTLIGHT | ODS_SELECTED)) {
        RECT tint = item;
        InflateRect(&tint, 0, -Scale(2, dpi));
        canvas.Fill(tint, (state & ODS_SELECTED) ? fill::Selected(g_dark) : fill::Hot(g_dark), Scale(4, dpi));
    }
    bool gray = (state & (ODS_INACTIVE | ODS_GRAYED | ODS_DISABLED)) != 0;
    UINT flags = DT_CENTER | DT_SINGLELINE | DT_VCENTER | ((state & ODS_NOACCEL) ? DT_HIDEPREFIX : 0);
    canvas.Text(text, item, Color(gray ? Role::GrayText : Role::Text), MenuFont(hwnd), flags);
    return true;
}

// the line Windows draws under a menu bar, painted over in what lies behind the bar
void MenuBarLine(HWND hwnd) {
    MENUBARINFO bar = {sizeof(bar)};
    if (!GetMenuBarInfo(hwnd, OBJID_MENU, 0, &bar)) {
        return;
    }
    RECT client, window;
    GetClientRect(hwnd, &client);
    MapWindowPoints(hwnd, nullptr, reinterpret_cast<POINT*>(&client), 2);
    GetWindowRect(hwnd, &window);
    OffsetRect(&client, -window.left, -window.top);
    RECT line = {client.left, client.top - 1, client.right, client.top};
    HDC dc = GetWindowDC(hwnd);
    FillRect(dc, &line, g_glass ? static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)) : Brush(Role::Mica));
    ReleaseDC(hwnd, dc);
}

// the colors a window gives its controls in dark: what it chose itself stays, but what it left to Windows (the
// system's light brushes) becomes the layer's dark one, and the words light
LRESULT DarkControlColor(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam) {
    auto dc = reinterpret_cast<HDC>(wParam);
    LRESULT result = DefSubclassProc(hwnd, message, wParam, lParam);
    auto brush = reinterpret_cast<HBRUSH>(result);
    if (brush && brush != GetSysColorBrush(COLOR_WINDOW) && brush != GetSysColorBrush(COLOR_BTNFACE)) {
        return result;
    }
    SetTextColor(dc, Color(Role::Text));
    SetBkColor(dc, Color(Role::Layer));
    return reinterpret_cast<LRESULT>(Brush(Role::Layer));
}

// every window of the app's own classes: in dark its controls' colors and its title bar, over Mica or in dark its
// menu bar
LRESULT CALLBACK AppProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR) {
    switch (message) {
        case WM_CREATE:
            return CreatedDark(hwnd, wParam, lParam);
        case WM_CTLCOLOREDIT:
        case WM_CTLCOLORLISTBOX:
        case WM_CTLCOLORSTATIC:
        case WM_CTLCOLORBTN:
        case WM_CTLCOLORDLG:
            if (g_dark) {
                return DarkControlColor(hwnd, message, wParam, lParam);
            }
            break;
        case WM_UAHDRAWMENU:
        case WM_UAHDRAWMENUITEM:
            if ((g_dark || g_glass) && PaintMenuBar(hwnd, message, lParam)) {
                return TRUE;
            }
            break;
        case WM_NCPAINT:
        case WM_NCACTIVATE: {
            if (!(g_dark || g_glass) || !GetMenu(hwnd)) {
                break;
            }
            LRESULT result = DefSubclassProc(hwnd, message, wParam, lParam);
            MenuBarLine(hwnd);
            return result;
        }
        case WM_NCDESTROY:
            RemoveWindowSubclass(hwnd, AppProc, 0);
            break;
    }
    return DefSubclassProc(hwnd, message, wParam, lParam);
}

// every window the window thread makes: one of the app's classes AppProc, the controls ControlProc (their dark themes)
LRESULT CALLBACK CreateHook(int code, WPARAM wParam, LPARAM lParam) {
    if (code == HCBT_CREATEWND) {
        auto* window = reinterpret_cast<HWND>(wParam);
        const CREATESTRUCTW* create = reinterpret_cast<CBT_CREATEWNDW*>(lParam)->lpcs;
        wchar_t name[64] = L"";
        GetClassNameW(window, name, static_cast<int>(std::size(name)));
        if (AppClass(name)) {
            SetWindowSubclass(window, AppProc, 0, 0);
        } else if (g_api.loaded && !InSystemDialog(create->hwndParent)) {
            SetWindowSubclass(window, ControlProc, 0, 0);
        }
    }
    return CallNextHookEx(g_createHook, code, wParam, lParam);
}

BOOL CALLBACK ThemeChild(HWND window, LPARAM) {
    ThemeControl(window);
    return TRUE;
}

// a window of the thread and its controls in the mode of the moment, and drawn again
BOOL CALLBACK FollowMode(HWND window, LPARAM) {
    if (InSystemDialog(window)) {
        return TRUE;
    }
    ThemeControl(window);
    EnumChildWindows(window, ThemeChild, 0);
    RedrawWindow(window, nullptr, nullptr, RDW_INVALIDATE | RDW_ERASE | RDW_ALLCHILDREN | RDW_FRAME);
    return TRUE;
}

}  // namespace

void ThemeScrollHost(HWND window) {
    AllowDark(window);
    SetWindowTheme(window, g_dark ? L"DarkMode_Explorer" : L"Explorer", nullptr);
    // the scroll bars are drawn in the frame: drawn again with the theme
    SetWindowPos(window, nullptr, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
}

void Start() {
    BufferedPaintInit();
    LoadDarkApi();
    g_createHook = SetWindowsHookExW(WH_CBT, CreateHook, nullptr, GetCurrentThreadId());
}

bool Dark() {
    Get();
    return g_dark;
}

bool Glass() {
    Get();
    return g_glass;
}

void OnChange(void (*listener)()) {
    if (std::find(g_listeners.begin(), g_listeners.end(), listener) == g_listeners.end()) {
        g_listeners.push_back(listener);
    }
}

COLORREF Color(Role role) {
    Get();
    return g_colors[Index(role)];
}

HBRUSH Brush(Role role) {
    Get();
    return g_brushes[Index(role)];
}

void SetAppearance(Appearance appearance) {
    g_appearance = appearance;
    if (g_api.loaded) {
        g_api.setPreferredAppMode(PreferredAppMode());
    }
    if (g_built) {
        Refresh();
    }
}

void ThemeChanged();

void Refresh() {
    ThemeChanged();
    bool dark = false, glass = false;
    Colors colors = CurrentColors(dark, glass);
    if (g_built && colors == g_colors && dark == g_dark && glass == g_glass) {
        return;
    }
    bool redraw = g_built;
    if (g_api.loaded && dark != g_dark) {
        // the menus and scroll bars in the new mode
        g_api.refreshPolicy();
        g_api.flushMenuThemes();
    }
    Build(colors, dark, glass);
    if (redraw) {
        for (auto listener : g_listeners) {
            listener();
        }
        EnumThreadWindows(GetCurrentThreadId(), FollowMode, 0);
    }
}

void DecorateWindow(HWND window, int left, int top) {
    Get();
    DarkTitle(window);
    // DWMWA_SYSTEMBACKDROP_TYPE: DWMSBT_MAINWINDOW (Mica) or DWMSBT_NONE
    constexpr DWORD kBackdropType = 38;
    int backdrop = g_glass ? 2 : 1;
    if (MicaSupported()) {
        DwmSetWindowAttribute(window, kBackdropType, &backdrop, sizeof(backdrop));
    }
    MARGINS margins = {};
    if (g_glass) {
        margins = {left, 0, top, 0};
    }
    DwmExtendFrameIntoClientArea(window, &margins);
    if (GetMenu(window)) {
        DrawMenuBar(window);
    }
}

namespace {
UINT g_forcedDpi = 0;
}  // namespace

void ForceDpi(UINT dpi) {
    g_forcedDpi = dpi;
}

UINT ForcedDpi() {
    return g_forcedDpi;
}

UINT WindowDpi(HWND window) {
    return g_forcedDpi ? g_forcedDpi : GetDpiForWindow(window);
}

RECT FrameRect(HWND window, int width, int height, DWORD exStyle) {
    UINT dpi = WindowDpi(window);
    RECT frame = {0, 0, Scale(width, dpi), Scale(height, dpi)};
    AdjustWindowRectExForDpi(&frame, WS_OVERLAPPEDWINDOW, TRUE, exStyle, GetDpiForWindow(window));
    return frame;
}

HFONT MakeFont(double points, int weight, UINT dpi, const wchar_t* face) {
    int height = -static_cast<int>(points * dpi / 72.0 + 0.5);
    return CreateFontW(height, 0, 0, 0, weight, FALSE, FALSE, FALSE, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                       DEFAULT_PITCH | FF_DONTCARE, face);
}

void DrawButton(Canvas& canvas, RECT face, ButtonKind kind, const ControlState& state, const std::wstring& text, HFONT font, UINT dpi, int ring) {
    bool dark = Dark();
    int radius = Scale(4, dpi);
    COLORREF ink;
    if (kind == ButtonKind::Subtle) {
        if (state.pressed || (state.hot && !state.disabled)) {
            canvas.Fill(face, state.pressed ? fill::Selected(dark) : fill::Hot(dark), radius);
        }
        ink = Color(state.disabled ? Role::Disabled : Role::Text);
    } else if (kind == ButtonKind::Accent) {
        if (state.disabled) {
            // WinUI's AccentFillColorDisabled (black at 22 percent, white at 16 in dark) with its pale words
            canvas.Fill(face, dark ? Argb(41, RGB(255, 255, 255)) : Argb(56, RGB(0, 0, 0)), radius);
            ink = dark ? RGB(0x87, 0x87, 0x87) : RGB(255, 255, 255);
        } else {
            int alpha = state.pressed ? fill::kAccentPressed : state.hot ? fill::kAccentHot : fill::kAccentRest;
            canvas.Fill(face, Argb(alpha, Color(Role::Accent)), radius);
            canvas.Stroke(face, fill::AccentStroke(dark), radius);
            if (!state.pressed) {
                canvas.BottomEdge(face, fill::AccentEdge(), radius);
            }
            ink = TextOnAccent(dark);
        }
    } else {
        if (state.disabled) {
            // WinUI's disabled button: no fill of its own, a faint edge, the disabled words
            canvas.Stroke(face, fill::ControlStroke(dark), radius);
            ink = Color(Role::Disabled);
        } else {
            uint32_t back = state.pressed ? fill::ButtonPressed(dark) : state.hot ? fill::ButtonHot(dark) : fill::Button(dark);
            canvas.Fill(face, back, radius);
            // WinUI's control edge: a faint line around, a stronger one at the bottom in light
            canvas.Stroke(face, fill::ControlStroke(dark), radius);
            if (!dark && !state.pressed) {
                canvas.BottomEdge(face, fill::ButtonEdge(dark), radius);
            }
            ink = Color(state.pressed ? Role::GrayText : Role::Text);
        }
    }
    canvas.Text(text, face, ink, font, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
    if (state.focus) {
        RECT around = face;
        InflateRect(&around, ring, ring);
        canvas.FocusRing(around, radius + ring);
    }
}

void DrawSwitch(Canvas& canvas, RECT box, bool on, const ControlState& state, HFONT font, UINT dpi) {
    bool dark = Dark();
    int width = Scale(40, dpi), height = Scale(20, dpi);
    int middle = (box.top + box.bottom) / 2;
    RECT track = {box.right - Scale(3, dpi) - width, middle - height / 2, box.right - Scale(3, dpi), middle - height / 2 + height};
    // a disabled switch in WinUI's disabled colors
    COLORREF accent = Color(Role::Accent), gray = Color(state.disabled ? Role::Disabled : Role::GrayText);
    if (on) {
        COLORREF fill = state.disabled ? gray : accent;
        canvas.Fill(track, Argb(state.hot && !state.disabled ? fill::kAccentHot : fill::kAccentRest, fill), height / 2);
    } else {
        canvas.Fill(track, state.hot && !state.disabled ? fill::ButtonHot(dark) : Argb(0, 0), height / 2);
        canvas.Stroke(track, Argb(255, gray), height / 2);
    }
    // the knob, larger under the mouse
    int knob = Scale(state.hot || state.pressed ? 14 : 12, dpi);
    int inset = (height - knob) / 2;
    int left = on ? track.right - inset - knob : track.left + inset;
    RECT dot = {left, track.top + inset, left + knob, track.top + inset + knob};
    canvas.Ellipse(dot, Argb(255, on ? TextOnAccent(dark) : gray));
    RECT words = {box.left, box.top, track.left - Scale(10, dpi), box.bottom};
    canvas.Text(on ? L"On" : L"Off", words, Color(state.disabled ? Role::Disabled : Role::Text), font, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
    if (state.focus) {
        RECT around = track;
        InflateRect(&around, Scale(3, dpi), Scale(3, dpi));
        canvas.FocusRing(around, height / 2 + Scale(3, dpi));
    }
}

int TextWidth(HDC dc, HFONT font, const std::wstring& text) {
    HGDIOBJ old = SelectObject(dc, font);
    SIZE size = {};
    GetTextExtentPoint32W(dc, text.c_str(), static_cast<int>(text.size()), &size);
    SelectObject(dc, old);
    return size.cx;
}

// ---- Canvas ----

namespace {

enum ShapeKind { kFill, kStroke, kEllipse, kBottom };

// the theme the words are drawn with (any part, they take their color and font), opened once; closed when the colors
// or the theme change (Refresh)
HTHEME g_textTheme = nullptr;

HTHEME TextTheme() {
    if (!g_textTheme) {
        g_textTheme = OpenThemeData(nullptr, L"WINDOW");
    }
    return g_textTheme;
}

// a rectangle with corners of `radius` as a GDI+ path, in the buffer's coordinates
void RoundPath(Gdiplus::GraphicsPath& path, Gdiplus::RectF box, float radius) {
    if (radius <= 0) {
        path.AddRectangle(box);
        return;
    }
    float d = radius * 2;
    path.AddArc(box.X, box.Y, d, d, 180, 90);
    path.AddArc(box.X + box.Width - d, box.Y, d, d, 270, 90);
    path.AddArc(box.X + box.Width - d, box.Y + box.Height - d, d, d, 0, 90);
    path.AddArc(box.X, box.Y + box.Height - d, d, d, 90, 90);
    path.CloseFigure();
}

}  // namespace

void ThemeChanged() {
    if (g_textTheme) {
        CloseThemeData(g_textTheme);
        g_textTheme = nullptr;
    }
}

Canvas::Canvas(HDC target, const RECT& rect, bool glass, COLORREF under) : rect_(rect) {
    BP_PAINTPARAMS params = {sizeof(params)};
    buffer_ = BeginBufferedPaint(target, &rect, BPBF_TOPDOWNDIB, &params, &dc_);
    if (!buffer_) {
        // without a buffer the words and shapes go straight to the window, opaque
        dc_ = target;
        FillRect(dc_, &rect, glass ? static_cast<HBRUSH>(GetStockObject(BLACK_BRUSH)) : nullptr);
        return;
    }
    int row = 0;
    if (FAILED(GetBufferedPaintBits(buffer_, &bits_, &row))) {
        bits_ = nullptr;
    }
    stride_ = row;
    if (glass) {
        BufferedPaintClear(buffer_, &rect);
    } else {
        HBRUSH brush = CreateSolidBrush(under);
        FillRect(dc_, &rect, brush);
        DeleteObject(brush);
        // FillRect leaves alpha at nothing, the buffer is opaque now
        BufferedPaintSetAlpha(buffer_, &rect, 255);
    }
}

Canvas::~Canvas() {
    // the shapes into the buffer before it goes to the window
    graphics_.reset();
    bitmap_.reset();
    if (buffer_) {
        EndBufferedPaint(buffer_, TRUE);
    }
}

Gdiplus::Graphics* Canvas::Graphics() {
    if (!graphics_) {
        int width = rect_.right - rect_.left, height = rect_.bottom - rect_.top;
        bitmap_ = std::make_unique<Gdiplus::Bitmap>(width, height, stride_ * 4, PixelFormat32bppPARGB, reinterpret_cast<BYTE*>(bits_));
        graphics_ = std::make_unique<Gdiplus::Graphics>(bitmap_.get());
        graphics_->SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
        graphics_->SetPixelOffsetMode(Gdiplus::PixelOffsetModeHalf);
    }
    // what GDI drew on the buffer is there before GDI+ draws over it
    GdiFlush();
    return graphics_.get();
}

void Canvas::FlushShapes() {
    if (graphics_) {
        graphics_->Flush(Gdiplus::FlushIntentionSync);
    }
}

void Canvas::Shape(const RECT& rect, uint32_t argb, int radius, int kind) {
    if (!bits_) {
        return;
    }
    Gdiplus::Graphics& graphics = *Graphics();
    Gdiplus::RectF box(static_cast<float>(rect.left - rect_.left), static_cast<float>(rect.top - rect_.top), static_cast<float>(rect.right - rect.left),
                       static_cast<float>(rect.bottom - rect.top));
    Gdiplus::Color color(static_cast<Gdiplus::ARGB>(argb));
    switch (kind) {
        case kFill: {
            Gdiplus::SolidBrush brush(color);
            Gdiplus::GraphicsPath path;
            RoundPath(path, box, static_cast<float>(radius));
            graphics.FillPath(&brush, &path);
            break;
        }
        case kStroke: {
            // the line's middle half a pixel inside the edge
            Gdiplus::Pen pen(color, 1.0f);
            Gdiplus::GraphicsPath path;
            box.Inflate(-0.5f, -0.5f);
            RoundPath(path, box, std::max(0.0f, radius - 0.5f));
            graphics.DrawPath(&pen, &path);
            break;
        }
        case kBottom: {
            // the lower edge only: the shape's outline clipped to its last pixel row and its rounded corners
            Gdiplus::Pen pen(color, 1.0f);
            Gdiplus::GraphicsPath path;
            Gdiplus::RectF inner = box;
            inner.Inflate(-0.5f, -0.5f);
            RoundPath(path, inner, std::max(0.0f, radius - 0.5f));
            graphics.SetClip(Gdiplus::RectF(box.X, box.Y + box.Height - static_cast<float>(radius), box.Width, static_cast<float>(radius)));
            graphics.DrawPath(&pen, &path);
            graphics.ResetClip();
            break;
        }
        case kEllipse: {
            Gdiplus::SolidBrush brush(color);
            graphics.FillEllipse(&brush, box);
            break;
        }
    }
}

void Canvas::Fill(const RECT& rect, uint32_t argb, int radius) {
    Shape(rect, argb, radius, kFill);
}

void Canvas::Stroke(const RECT& rect, uint32_t argb, int radius) {
    Shape(rect, argb, radius, kStroke);
}

void Canvas::BottomEdge(const RECT& rect, uint32_t argb, int radius) {
    Shape(rect, argb, radius, kBottom);
}

void Canvas::Ellipse(const RECT& rect, uint32_t argb) {
    Shape(rect, argb, 0, kEllipse);
}

void Canvas::FocusRing(RECT rect, int radius) {
    uint32_t ink = Argb(255, Color(Role::Text));
    Stroke(rect, ink, radius);
    InflateRect(&rect, -1, -1);
    Stroke(rect, ink, std::max(0, radius - 1));
}

void Canvas::Text(const std::wstring& text, RECT rect, COLORREF color, HFONT font, UINT format) {
    FlushShapes();
    HGDIOBJ old = SelectObject(dc_, font);
    HTHEME theme = buffer_ ? TextTheme() : nullptr;
    if (theme) {
        // composited: the words keep their alpha, so they read over Mica
        DTTOPTS options = {sizeof(options), DTT_TEXTCOLOR | DTT_COMPOSITED};
        options.crText = color;
        DrawThemeTextEx(theme, dc_, 0, 0, text.c_str(), static_cast<int>(text.size()), format, &rect, &options);
    } else {
        SetBkMode(dc_, TRANSPARENT);
        SetTextColor(dc_, color);
        DrawTextW(dc_, text.c_str(), static_cast<int>(text.size()), &rect, format);
    }
    SelectObject(dc_, old);
}

void Canvas::Mask(const AlphaMask& mask, int x, int y, COLORREF ink) {
    if (!bits_ || mask.size == 0) {
        return;
    }
    FlushShapes();
    GdiFlush();
    int width = rect_.right - rect_.left, height = rect_.bottom - rect_.top;
    const uint32_t r = GetRValue(ink), g = GetGValue(ink), b = GetBValue(ink);
    for (int row = 0; row < mask.size; row++) {
        int by = y - rect_.top + row;
        if (by < 0 || by >= height) {
            continue;
        }
        for (int column = 0; column < mask.size; column++) {
            int bx = x - rect_.left + column;
            uint32_t a = mask.alpha[static_cast<size_t>(row * mask.size + column)];
            if (bx < 0 || bx >= width || a == 0) {
                continue;
            }
            // the ink over what is there, premultiplied
            RGBQUAD& pixel = bits_[by * stride_ + bx];
            uint32_t keep = 255 - a;
            pixel.rgbRed = static_cast<BYTE>((r * a + pixel.rgbRed * keep + 127) / 255);
            pixel.rgbGreen = static_cast<BYTE>((g * a + pixel.rgbGreen * keep + 127) / 255);
            pixel.rgbBlue = static_cast<BYTE>((b * a + pixel.rgbBlue * keep + 127) / 255);
            pixel.rgbReserved = static_cast<BYTE>(a + (pixel.rgbReserved * keep + 127) / 255);
        }
    }
}

int TextHeight(HWND window, HFONT font, const std::wstring& text, int width) {
    HDC dc = GetDC(window);
    HGDIOBJ old = SelectObject(dc, font);
    RECT rect = {0, 0, width, 0};
    DrawTextW(dc, text.empty() ? L" " : text.c_str(), -1, &rect, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
    SelectObject(dc, old);
    ReleaseDC(window, dc);
    return rect.bottom;
}

bool ShowsFocus(HWND window) {
    return !(SendMessageW(window, WM_QUERYUISTATE, 0, 0) & UISF_HIDEFOCUS);
}

void ThemeList(HWND list) {
    // Explorer's theme, dark in dark: its scroll bars too (the items view's dark theme leaves them light); the header
    // in the items view's dark theme; the rows on the card
    ThemeScrollHost(list);
    if (HWND header = ListView_GetHeader(list)) {
        AllowDark(header);
        SetWindowTheme(header, g_dark ? L"DarkMode_ItemsView" : nullptr, nullptr);
    }
    COLORREF back = Color(Role::Card);
    ListView_SetBkColor(list, back);
    ListView_SetTextBkColor(list, back);
    ListView_SetTextColor(list, Color(Role::Text));
}

bool HeaderInk(HWND list, LPARAM lParam, LRESULT& result) {
    auto* draw = reinterpret_cast<NMCUSTOMDRAW*>(lParam);
    if (draw->hdr.hwndFrom != ListView_GetHeader(list) || draw->hdr.code != NM_CUSTOMDRAW) {
        return false;
    }
    if (draw->dwDrawStage == CDDS_PREPAINT) {
        result = CDRF_NOTIFYITEMDRAW;
        return true;
    }
    if (draw->dwDrawStage == CDDS_ITEMPREPAINT) {
        SetTextColor(draw->hdc, Color(Role::Text));
        result = CDRF_DODEFAULT;
        return true;
    }
    return false;
}

void ListRowBack(Canvas& canvas, const RECT& box, bool selected, bool hot, UINT dpi, int inset, int markInset) {
    bool dark = Dark();
    RECT pill = {box.left + Scale(4, dpi), box.top + Scale(inset, dpi), box.right - Scale(4, dpi), box.bottom - Scale(inset, dpi)};
    if (selected) {
        canvas.Fill(pill, fill::Selected(dark), Scale(4, dpi));
        RECT mark = {pill.left, pill.top + Scale(markInset, dpi), pill.left + Scale(3, dpi), pill.bottom - Scale(markInset, dpi)};
        canvas.Fill(mark, Argb(255, Color(Role::Accent)), Scale(2, dpi));
    } else if (hot) {
        canvas.Fill(pill, fill::Hot(dark), Scale(4, dpi));
    }
}

bool ListCustomDraw(HWND list, NMLVCUSTOMDRAW* draw, LRESULT& result) {
    // the themes draw a line down between the columns, also under the last row: painted over before and after the
    // rows, as File Explorer's lists have none
    if (draw->nmcd.dwDrawStage != CDDS_PREPAINT && draw->nmcd.dwDrawStage != CDDS_POSTPAINT) {
        return false;
    }
    RECT area = draw->nmcd.rc, edge;
    int count = ListView_GetItemCount(list);
    if (draw->nmcd.dwDrawStage == CDDS_POSTPAINT && count > 0 && ListView_GetItemRect(list, count - 1, &edge, LVIR_BOUNDS)) {
        area.top = std::max(area.top, edge.bottom);
    } else {
        GetWindowRect(ListView_GetHeader(list), &edge);
        MapWindowPoints(nullptr, list, reinterpret_cast<POINT*>(&edge), 2);
        area.top = std::max(area.top, edge.bottom);
    }
    FillRect(draw->nmcd.hdc, &area, Brush(Role::Card));
    result = draw->nmcd.dwDrawStage == CDDS_PREPAINT ? CDRF_NOTIFYITEMDRAW | CDRF_NOTIFYPOSTPAINT : CDRF_DODEFAULT;
    return true;
}

}  // namespace look
