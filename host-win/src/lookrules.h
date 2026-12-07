// The rules of the look that need no window (look.h): the colors of Windows 11 light and dark and how they are mixed.
// Kept apart from look.cpp so the small test exe (tests/look_test.cpp) checks them without the app. Adapted from Inbox
// Classic (../PostalExpress, app/src/lookrules.h).
#pragma once

#include <windows.h>

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace look {

// `a` mixed with `b`, `weight` of 255 parts `b`
inline COLORREF Mix(COLORREF a, COLORREF b, int weight) {
    auto channel = [&](int shift) {
        int x = static_cast<int>((a >> shift) & 0xFF), y = static_cast<int>((b >> shift) & 0xFF);
        return static_cast<COLORREF>((x * (255 - weight) + y * weight + 127) / 255) << shift;
    };
    return channel(0) | channel(8) | channel(16);
}

// Windows 11's light colors, as its own apps draw them (WinUI's light theme)
namespace light {
constexpr COLORREF kText = RGB(0x1A, 0x1A, 0x1A);
constexpr COLORREF kGrayText = RGB(0x5F, 0x5F, 0x5F);
// Mica's base without the wallpaper's tint: the sidebar's color where Mica is off (Windows 10, transparency off)
constexpr COLORREF kMica = RGB(0xF3, 0xF3, 0xF3);
// the layer the content lies on, over Mica (LayerFillColorDefault), and its edge (CardStrokeColorDefault)
constexpr COLORREF kLayer = RGB(0xF9, 0xF9, 0xF9);
constexpr COLORREF kLayerStroke = RGB(0xE5, 0xE5, 0xE5);
// a card of rows on the layer (Settings' cards), its edge, and the line between its rows
constexpr COLORREF kCard = RGB(0xFF, 0xFF, 0xFF);
constexpr COLORREF kCardStroke = RGB(0xE5, 0xE5, 0xE5);
constexpr COLORREF kDivider = RGB(0xEB, 0xEB, 0xEB);
// a text field on a card, its edge, and its lower edge (stronger, as WinUI's text boxes)
constexpr COLORREF kField = RGB(0xFF, 0xFF, 0xFF);
constexpr COLORREF kFieldStroke = RGB(0xE5, 0xE5, 0xE5);
constexpr COLORREF kFieldEdge = RGB(0x86, 0x86, 0x86);
// the darker step of Windows 11's default blue, the accent in light when Windows names none
constexpr COLORREF kAccentDark = RGB(0x00, 0x5F, 0xB8);
}  // namespace light

// Windows 11's dark colors, as File Explorer and Settings draw them in dark mode
namespace dark {
constexpr COLORREF kText = RGB(0xFF, 0xFF, 0xFF);
constexpr COLORREF kGrayText = RGB(0xC5, 0xC5, 0xC5);
constexpr COLORREF kMica = RGB(0x20, 0x20, 0x20);
constexpr COLORREF kLayer = RGB(0x27, 0x27, 0x27);
constexpr COLORREF kLayerStroke = RGB(0x1C, 0x1C, 0x1C);
constexpr COLORREF kCard = RGB(0x2F, 0x2F, 0x2F);
constexpr COLORREF kCardStroke = RGB(0x1C, 0x1C, 0x1C);
constexpr COLORREF kDivider = RGB(0x25, 0x25, 0x25);
constexpr COLORREF kField = RGB(0x38, 0x38, 0x38);
constexpr COLORREF kFieldStroke = RGB(0x40, 0x40, 0x40);
constexpr COLORREF kFieldEdge = RGB(0x9A, 0x9A, 0x9A);
// the accent's lighter step when Windows names none (Windows' blue), the color links are drawn in
constexpr COLORREF kAccentLight = RGB(0x4C, 0xC2, 0xFF);
}  // namespace dark

// Windows' red, lightened in dark (WinUI's critical colors): the dot of a server that could not start, words that say
// what is wrong
constexpr COLORREF kErrorLight = RGB(0xC4, 0x2B, 0x1C);
constexpr COLORREF kErrorDark = RGB(0xFF, 0x99, 0xA4);

// the server's state, as the sidecar names it (docs/protocol.md, status)
enum class ServerState { Starting, Running, Stopped, Failed };

// the dot of the server's state, WinUI's status colors: success, caution, critical, and a quiet gray for stopped
inline COLORREF StatusColor(ServerState state, bool dark) {
    switch (state) {
        case ServerState::Running:
            return dark ? RGB(0x6C, 0xCB, 0x5F) : RGB(0x0F, 0x7B, 0x0F);
        case ServerState::Starting:
            return dark ? RGB(0xFC, 0xE1, 0x00) : RGB(0x9D, 0x5D, 0x00);
        case ServerState::Failed:
            return dark ? kErrorDark : kErrorLight;
        case ServerState::Stopped:
            return dark ? RGB(0x9D, 0x9D, 0x9D) : RGB(0x7A, 0x7A, 0x7A);
    }
    return 0;
}

// an InfoBar (the restart bar): the accent faded into the layer
inline COLORREF NoteTint(COLORREF accent, COLORREF layer, bool dark) {
    return Mix(layer, accent, dark ? 0x30 : 0x1C);
}

// the relative luminance of a color (WCAG 2), 0 to 1
inline double Luminance(COLORREF color) {
    auto linear = [](int value) {
        double c = value / 255.0;
        return c <= 0.03928 ? c / 12.92 : std::pow((c + 0.055) / 1.055, 2.4);
    };
    return 0.2126 * linear(GetRValue(color)) + 0.7152 * linear(GetGValue(color)) + 0.0722 * linear(GetBValue(color));
}

// the contrast of two colors (WCAG 2), 1 to 21
inline double Contrast(COLORREF a, COLORREF b) {
    double x = Luminance(a), y = Luminance(b);
    return (std::max(x, y) + 0.05) / (std::min(x, y) + 0.05);
}

// the accent in light: the darker step of the user's accent while it reads on the layer (4.5 to 1), else Windows'
// own blue
inline COLORREF LinkColor(COLORREF accentDark) {
    return Contrast(accentDark, light::kLayer) >= 4.5 ? accentDark : light::kAccentDark;
}

// the accent in dark: the lighter step of the user's accent while it reads on the dark layer, else the lighter step
// of Windows' blue
inline COLORREF DarkLinkColor(COLORREF accentLight) {
    return Contrast(accentLight, dark::kLayer) >= 4.5 ? accentLight : dark::kAccentLight;
}

// the words on an accent button (WinUI's TextOnAccentFillColorPrimary): white on the darker accent of light, black on
// the lighter one of dark
inline COLORREF TextOnAccent(bool dark) {
    return dark ? RGB(0, 0, 0) : RGB(0xFF, 0xFF, 0xFF);
}

// a color with an opacity, for what is drawn over Mica (WinUI's translucent fills): 0xAARRGGBB, as GDI+ takes it
constexpr uint32_t Argb(int alpha, COLORREF color) {
    return (static_cast<uint32_t>(alpha) << 24) | (static_cast<uint32_t>(GetRValue(color)) << 16) |
           (static_cast<uint32_t>(GetGValue(color)) << 8) | GetBValue(color);
}

// `argb` laid over the opaque `under`, the color it shows as
inline COLORREF Over(uint32_t argb, COLORREF under) {
    COLORREF color = RGB((argb >> 16) & 0xFF, (argb >> 8) & 0xFF, argb & 0xFF);
    return Mix(under, color, static_cast<int>(argb >> 24));
}

// the fills of the sidebar's rows and buttons over Mica, as WinUI's subtle and control fills
namespace fill {
// a row under the mouse, a selected row
inline uint32_t Hot(bool dark) {
    return dark ? Argb(0x0F, RGB(0xFF, 0xFF, 0xFF)) : Argb(0x0A, RGB(0, 0, 0));
}
inline uint32_t Selected(bool dark) {
    return dark ? Argb(0x17, RGB(0xFF, 0xFF, 0xFF)) : Argb(0x10, RGB(0, 0, 0));
}
// a button: its face at rest, under the mouse, pressed; and its edge
inline uint32_t Button(bool dark) {
    return dark ? Argb(0x12, RGB(0xFF, 0xFF, 0xFF)) : Argb(0xB3, RGB(0xFF, 0xFF, 0xFF));
}
inline uint32_t ButtonHot(bool dark) {
    return dark ? Argb(0x1C, RGB(0xFF, 0xFF, 0xFF)) : Argb(0x80, RGB(0xF9, 0xF9, 0xF9));
}
inline uint32_t ButtonPressed(bool dark) {
    return dark ? Argb(0x0A, RGB(0xFF, 0xFF, 0xFF)) : Argb(0x4D, RGB(0xF9, 0xF9, 0xF9));
}
inline uint32_t ButtonEdge(bool dark) {
    return dark ? Argb(0x17, RGB(0xFF, 0xFF, 0xFF)) : Argb(0x29, RGB(0, 0, 0));
}
// a standard control's faint line around it (ControlStrokeColorDefault)
inline uint32_t ControlStroke(bool dark) {
    return dark ? Argb(0x12, RGB(0xFF, 0xFF, 0xFF)) : Argb(0x0F, RGB(0, 0, 0));
}
// an accent button's line around it, and its darker lower edge (ControlStrokeColorOnAccent)
inline uint32_t AccentStroke(bool dark) {
    return dark ? Argb(0x14, RGB(0, 0, 0)) : Argb(0x14, RGB(0xFF, 0xFF, 0xFF));
}
inline uint32_t AccentEdge() {
    return Argb(0x66, RGB(0, 0, 0));
}
// an accent button's face at rest, under the mouse and pressed: the accent in these opacities
constexpr int kAccentRest = 0xFF, kAccentHot = 0xE6, kAccentPressed = 0xD9;
}  // namespace fill

}  // namespace look
