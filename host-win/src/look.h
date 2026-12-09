// The colors and the Windows 11 conventions of what the app draws itself, named by what they are for, so that the look
// follows the appearance chosen in View > Appearance (or Windows' app mode) from look.cpp alone. The common controls
// are version 6 (app.manifest), dark through uxtheme's unnamed exports (look.cpp, behind a check of Windows' build).
// The title bar, the menu bar and the sidebar lie on Mica on Windows 11; what is drawn there goes through a Canvas,
// which keeps the alpha that lets Mica show. Adapted from Inbox Classic (../PostalExpress, app/src/look.h).
#pragma once

#include <windows.h>

#include <uxtheme.h>

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

#include "lookrules.h"

namespace Gdiplus {
class Bitmap;
class Graphics;
}  // namespace Gdiplus

namespace look {

// View > Appearance
enum class Appearance { System, Light, Dark };

// what a color is for (Windows 11's light and dark values in lookrules.h; the system's colors under high contrast)
enum class Role {
    Mica,         // the sidebar where Mica is off, and the menu bar painted dark without it
    Layer,        // the content: the layer over Mica
    LayerStroke,  // the layer's edge
    Text,         // the words on them
    GrayText,     // quiet words: what a section is for, notes
    Accent,       // the marks of a selection, links
    Card,         // a card of settings rows on the layer
    CardStroke,   // its edge
    Divider,      // the line between the rows of a card
    Field,        // a text field
    FieldStroke,  // its edge
    FieldEdge,    // its lower edge
    ErrorText,    // words that say what is wrong
    Note,         // an InfoBar: the restart bar
    Disabled,     // the words of a row that is off (TextFillColorDisabled)
    Count
};

// the window thread's hooks set up, before any window (wWinMain): the windows of the app's classes get their dark
// colors and the menu bar drawn over Mica, the controls their dark themes while the app is dark
void Start();
// whether the app is drawn dark now: the appearance chosen (or, for the system's, Windows' app mode) is dark, high
// contrast is off and this Windows has the dark themes of the controls
bool Dark();
// whether the title bar, the menu bar and the sidebar lie on Mica: Windows 11 22H2 or newer, high contrast off
bool Glass();
// the appearance chosen; when it changes every window takes the colors of it (Refresh)
void SetAppearance(Appearance appearance);
// called after the colors changed (Refresh), before every window is drawn again
void OnChange(void (*listener)());
COLORREF Color(Role role);
// a brush of `role`'s color, owned here: never deleted by the caller, good until the next Refresh()
HBRUSH Brush(Role role);
// the colors read again after the system's changed (WM_SYSCOLORCHANGE, WM_SETTINGCHANGE: the app mode, the accent,
// high contrast); when they differ every window of the thread takes the controls' themes of the mode and is drawn again
void Refresh();
// the main window's frame: the title bar dark or light, Mica behind it, and the client area left of `left` and above
// `top` (pixels) on Mica too. Again after the colors or the DPI changed
void DecorateWindow(HWND window, int left, int top);

// the DPI the app lays out and draws a window at: the window's, or the one the UI test forced (--test-dpi), so the
// test can see 150 percent without changing the desktop's scaling
UINT WindowDpi(HWND window);
// a window of the app's that scrolls: its scroll bars in the mode's theme, also while they are hidden (Windows drops
// WS_VSCROLL then); when it is made and after every change of the look
void ThemeScrollHost(HWND window);
// the main window's frame around a client area of width by height 96 DPI pixels: the client at WindowDpi, the frame
// (title bar, menu bar, borders) at the window's own DPI, as Windows draws it
RECT FrameRect(HWND window, int width, int height, DWORD exStyle);
void ForceDpi(UINT dpi);
UINT ForcedDpi();

// pixels at 96 DPI to pixels at `dpi`
inline int Scale(int pixels, UINT dpi) {
    return MulDiv(pixels, static_cast<int>(dpi), 96);
}

// Segoe UI (or `face`) at `points` and `weight` for `dpi`
HFONT MakeFont(double points, int weight, UINT dpi, const wchar_t* face = L"Segoe UI");

// the coverage of a picture, 0 to 255 per pixel, `size` by `size`: an icon drawn in any ink (icons.cpp)
struct AlphaMask {
    int size = 0;
    std::vector<uint8_t> alpha;
};

// Paints a part of a window through a buffer that keeps alpha, so what lies on Mica shows it through: cleared to
// nothing where Mica is behind (glass), else filled with `under`. Its DC has the target's coordinates. Fills and shapes
// are antialiased, the words composited, so they read on Mica as on an opaque face
class Canvas {
public:
    Canvas(HDC target, const RECT& rect, bool glass, COLORREF under);
    ~Canvas();
    Canvas(const Canvas&) = delete;
    Canvas& operator=(const Canvas&) = delete;

    HDC dc() const { return dc_; }
    // a rectangle of `argb` (0xAARRGGBB) with corners of `radius`
    void Fill(const RECT& rect, uint32_t argb, int radius = 0);
    // a line of `argb` along the inside of the rectangle's edge, corners of `radius`
    void Stroke(const RECT& rect, uint32_t argb, int radius = 0);
    // a line of `argb` along the bottom of the rectangle only, inside it (a button's lower edge)
    void BottomEdge(const RECT& rect, uint32_t argb, int radius);
    void Ellipse(const RECT& rect, uint32_t argb);
    // words in `font` and `color`, DrawText's `format`
    void Text(const std::wstring& text, RECT rect, COLORREF color, HFONT font, UINT format);
    // a picture's coverage in `ink`, its top left at (x, y)
    void Mask(const AlphaMask& mask, int x, int y, COLORREF ink);
    // Windows 11's focus ring: two pixels in the text's color along the inside of `rect`
    void FocusRing(RECT rect, int radius);

private:
    void Shape(const RECT& rect, uint32_t argb, int radius, int kind);
    // GDI+ over the buffer, made at the first shape; flushed before GDI draws on the buffer again
    Gdiplus::Graphics* Graphics();
    void FlushShapes();

    std::unique_ptr<Gdiplus::Bitmap> bitmap_;
    std::unique_ptr<Gdiplus::Graphics> graphics_;
    HPAINTBUFFER buffer_ = nullptr;
    HDC dc_ = nullptr;
    RECT rect_ = {};
    RGBQUAD* bits_ = nullptr;
    int stride_ = 0;
};

// a button as WinUI draws it: the standard one (a face over what it lies on), the accent one (the primary action) or
// the subtle one of a toolbar (a tint only under the mouse)
enum class ButtonKind { Standard, Accent, Subtle };
struct ControlState {
    bool hot = false;
    bool pressed = false;
    bool disabled = false;
    // the keyboard is on it and the focus is shown: a ring around it, `ring` pixels out
    bool focus = false;
};
// a button's face in `face`, its words in `font`; the ring of the focus `ring` pixels around the face
void DrawButton(Canvas& canvas, RECT face, ButtonKind kind, const ControlState& state, const std::wstring& text, HFONT font, UINT dpi, int ring);
// a toggle switch (WinUI's ToggleSwitch) in `box`: On or Off in `font` before a 40 by 20 track at the right
void DrawSwitch(Canvas& canvas, RECT box, bool on, const ControlState& state, HFONT font, UINT dpi);

// the width of `text` in `font`
int TextWidth(HDC dc, HFONT font, const std::wstring& text);
// a list view in the app's look: its theme for the mode, its rows on the card's color (also done for every list view
// when the look changes)
void ThemeList(HWND list);
// a list view's header draws its words in the text's color (its dark theme draws them black): the list's WM_NOTIFY
// from its header, true when handled
bool HeaderInk(HWND list, LPARAM lParam, LRESULT& result);
// the back of a list view row as WinUI's lists: a tint under the mouse, the selection a subtle fill with 4 pixel
// corners and an accent mark at its left (the Sessions and the Accounts tables, the account picker). The fill lies
// `inset` pixels in from the row's top and bottom, the mark `markInset` pixels in from the fill's
void ListRowBack(Canvas& canvas, const RECT& box, bool selected, bool hot, UINT dpi, int inset = 1, int markInset = 5);
// a list view's custom draw before and after its rows: no column lines down the card; true when handled
bool ListCustomDraw(HWND list, NMLVCUSTOMDRAW* draw, LRESULT& result);
// the height `text` takes in `font` in `window` when it wraps at `width`
int TextHeight(HWND window, HFONT font, const std::wstring& text, int width);
// whether `window` shows where the keyboard is: its focus cues are on (the keyboard was used)
bool ShowsFocus(HWND window);

}  // namespace look
