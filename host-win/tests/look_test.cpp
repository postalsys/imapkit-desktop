// The rules of the look (src/lookrules.h): Windows 11 light's and dark's colors read on each other and over Mica. Built
// with the app and run by scripts/win-build.cmd; prints each failure and exits with 1 when there is one.
#include "lookrules.h"

#include <cstdio>

namespace {

int g_failures = 0;

void Check(bool ok, const char* what) {
    if (!ok) {
        std::printf("FAILED: %s\n", what);
        g_failures++;
    }
}

// the rules that hold in both modes, with the colors of one
void Mode(bool dark) {
    using namespace look;
    COLORREF text = dark ? dark::kText : light::kText;
    COLORREF gray = dark ? dark::kGrayText : light::kGrayText;
    COLORREF mica = dark ? dark::kMica : light::kMica;
    COLORREF layer = dark ? dark::kLayer : light::kLayer;
    COLORREF stroke = dark ? dark::kLayerStroke : light::kLayerStroke;
    COLORREF accent = dark ? DarkLinkColor(dark::kAccentLight) : LinkColor(light::kAccentDark);

    // words read on the layer and on the sidebar (WCAG AA 4.5 to 1, the text AAA)
    Check(Contrast(text, layer) >= 7, dark ? "dark: text on the layer" : "text on the layer");
    Check(Contrast(text, mica) >= 7, dark ? "dark: text on Mica" : "text on Mica");
    Check(Contrast(gray, layer) >= 4.5, dark ? "dark: gray text on the layer" : "gray text on the layer");
    Check(Contrast(gray, mica) >= 4.5, dark ? "dark: gray text on Mica" : "gray text on Mica");

    // a card of rows: its words read on it, it and its fields stand apart from the layer, the field's lower edge shows
    COLORREF card = dark ? dark::kCard : light::kCard;
    COLORREF field = dark ? dark::kField : light::kField;
    Check(Contrast(text, card) >= 7 && Contrast(gray, card) >= 4.5, dark ? "dark: words on a card" : "words on a card");
    Check(Contrast(text, field) >= 7 && Contrast(gray, field) >= 4.5, dark ? "dark: words in a field" : "words in a field");
    Check(card != layer && (dark ? dark::kCardStroke : light::kCardStroke) != card, dark ? "dark: a card shows on the layer" : "a card shows on the layer");
    Check(Contrast(dark ? dark::kFieldEdge : light::kFieldEdge, field) >= 3, dark ? "dark: a field's lower edge shows" : "a field's lower edge shows");
    Check(Contrast(dark ? kErrorDark : kErrorLight, card) >= 4.5, dark ? "dark: error words on a card" : "error words on a card");
    // the restart bar: its words read on the accent's tint
    COLORREF note = NoteTint(accent, layer, dark);
    Check(Contrast(text, note) >= 7 && note != layer, dark ? "dark: words on the restart bar" : "words on the restart bar");
    // the layer stands apart from Mica, and its edge from both
    Check(layer != mica, dark ? "dark: the layer differs from Mica" : "the layer differs from Mica");
    Check(stroke != layer && stroke != mica, dark ? "dark: the layer's edge shows" : "the layer's edge shows");

    // a selected row and a row under the mouse: the words still read, and the two differ from each other and from Mica
    COLORREF selected = Over(fill::Selected(dark), mica);
    COLORREF hot = Over(fill::Hot(dark), mica);
    Check(Contrast(text, selected) >= 7 && Contrast(gray, selected) >= 4.5, dark ? "dark: words on a selected row" : "words on a selected row");
    Check(selected != hot && selected != mica && hot != mica, dark ? "dark: selection, hot row and Mica differ" : "selection, hot row and Mica differ");
    // the accent's bar beside the selection (a mark, 3 to 1)
    Check(Contrast(accent, selected) >= 3, dark ? "dark: the selection's bar shows" : "the selection's bar shows");

    // the button's face: its words read on it in every state, its states differ
    for (uint32_t face : {fill::Button(dark), fill::ButtonHot(dark), fill::ButtonPressed(dark)}) {
        Check(Contrast(text, Over(face, mica)) >= 7, dark ? "dark: words on a button" : "words on a button");
    }
    Check(fill::Button(dark) != fill::ButtonHot(dark) && fill::ButtonHot(dark) != fill::ButtonPressed(dark),
          dark ? "dark: a button's states differ" : "a button's states differ");

    // Start, the accent button: its words read on the accent at rest, under the mouse (90 percent) and pressed (85)
    for (int alpha : {fill::kAccentRest, fill::kAccentHot, fill::kAccentPressed}) {
        Check(Contrast(TextOnAccent(dark), Over(Argb(alpha, accent), mica)) >= 4.5, dark ? "dark: words on the accent button" : "words on the accent button");
    }
    // the buttons' lines show on their faces: the standard one's on Mica, the accent one's lower edge on the accent
    Check(Over(fill::ControlStroke(dark), Over(fill::Button(dark), mica)) != Over(fill::Button(dark), mica),
          dark ? "dark: a button's line shows" : "a button's line shows");
    Check(Over(fill::AccentEdge(), accent) != accent && Over(fill::AccentStroke(dark), accent) != accent,
          dark ? "dark: the accent button's lines show" : "the accent button's lines show");
    // the state's dot shows on Mica (3 to 1), and each state has its own color
    ServerState states[] = {ServerState::Running, ServerState::Starting, ServerState::Failed, ServerState::Stopped};
    for (ServerState state : states) {
        Check(Contrast(StatusColor(state, dark), mica) >= 3, dark ? "dark: the state's dot shows" : "the state's dot shows");
        for (ServerState other : states) {
            Check(state == other || StatusColor(state, dark) != StatusColor(other, dark), dark ? "dark: the dots differ" : "the dots differ");
        }
    }
}

void Rules() {
    using namespace look;
    // the mixing ends
    Check(Mix(RGB(0, 0, 0), RGB(255, 255, 255), 0) == RGB(0, 0, 0), "a mix of nothing");
    Check(Mix(RGB(0, 0, 0), RGB(255, 255, 255), 255) == RGB(255, 255, 255), "a mix of all");
    Check(Over(Argb(255, RGB(1, 2, 3)), RGB(200, 200, 200)) == RGB(1, 2, 3), "an opaque color covers");
    Check(Over(Argb(0, RGB(1, 2, 3)), RGB(200, 200, 200)) == RGB(200, 200, 200), "a clear color shows what is under");
    Check(Argb(0x80, RGB(0x12, 0x34, 0x56)) == 0x80123456u, "a color with an opacity is AARRGGBB");
    // the accent: the user's while it reads, Windows' blue when it does not (a yellow accent in light, a dark one in dark)
    Check(LinkColor(light::kAccentDark) == light::kAccentDark, "Windows' blue is the accent in light");
    Check(Contrast(LinkColor(RGB(0xFF, 0xD7, 0x00)), light::kLayer) >= 4.5, "a light accent still reads");
    Check(LinkColor(RGB(0x8E, 0x00, 0x38)) == RGB(0x8E, 0x00, 0x38), "a dark accent is the accent in light");
    Check(DarkLinkColor(dark::kAccentLight) == dark::kAccentLight, "Windows' light blue is the accent in dark");
    Check(Contrast(DarkLinkColor(RGB(0x30, 0x10, 0x60)), dark::kLayer) >= 4.5, "a dark accent still reads in dark");
}

}  // namespace

int main() {
    Mode(false);
    Mode(true);
    Rules();
    if (g_failures == 0) {
        std::printf("look tests passed\n");
    }
    return g_failures == 0 ? 0 : 1;
}
