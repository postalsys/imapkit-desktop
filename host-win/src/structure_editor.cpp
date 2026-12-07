// Messages > Structure: the editor of a message's parts (structure_editor.h). Outline and Wire are owner-drawn list
// boxes (a row per part, a row per laid out line), so screen readers read their rows' words and only the rows in view
// are drawn; the gutter (section numbers, fold arrows, problem marks), the indent guides, the type chips and size bars
// and the syntax colors are drawn here in the colors of gen::structure_colors. The inspector shows a part's content as
// text, a picture (decoded by WIC, PNG, JPEG, GIF and WebP only) or hex rows, never as a document
#include "structure_editor.h"

#include <shlwapi.h>
#include <wincodec.h>
#include <windowsx.h>
#include <wrl/client.h>

#include <algorithm>
#include <cmath>
#include <set>

using Microsoft::WRL::ComPtr;
using structure::Family;
using structure::Token;

namespace {

const wchar_t* kEditorClass = L"ImapKitDesktopStructure";

enum class Mode { Outline, Wire, Headers };

// what is remembered while the app runs: the mode, the hints, the inspector's height and whether it is open
Mode g_mode = Mode::Outline;
bool g_hints = true;
int g_inspectorHeight = 0;  // 96 DPI pixels, 0 for the default
bool g_inspectorOpen = false;

COLORREF Rgb(unsigned int value) {
    return RGB((value >> 16) & 0xFF, (value >> 8) & 0xFF, value & 0xFF);
}

COLORREF Theme(const gen::ThemeColor& color) {
    return Rgb(look::Dark() ? color.dark : color.light);
}

COLORREF FamilyColor(Family family) {
    switch (family) {
        case Family::Text:
            return Theme(gen::structure_colors::Text);
        case Family::Image:
            return Theme(gen::structure_colors::Image);
        case Family::AudioVideo:
            return Theme(gen::structure_colors::AudioVideo);
        case Family::Application:
            return Theme(gen::structure_colors::Application);
        case Family::Message:
            return Theme(gen::structure_colors::Message);
        case Family::Multipart:
            return Theme(gen::structure_colors::Multipart);
    }
    return Theme(gen::structure_colors::Multipart);
}

std::vector<std::pair<std::string, std::string>> ProblemWords() {
    std::vector<std::pair<std::string, std::string>> words;
    for (const gen::StructureProblem& problem : gen::kStructureProblems) {
        words.push_back({problem.id, Narrow(problem.text)});
    }
    return words;
}

std::wstring ProblemText(const structure::Problem& problem) {
    std::wstring words = Widen(problem.id);
    for (const gen::StructureProblem& known : gen::kStructureProblems) {
        if (problem.id == known.id) {
            words = known.text;
        }
    }
    return problem.detail.empty() ? words : words + L": " + Widen(problem.detail);
}

std::wstring LowerW(std::wstring text) {
    std::transform(text.begin(), text.end(), text.begin(), towlower);
    return text;
}

std::vector<uint8_t> Base64(const std::string& text) {
    std::vector<uint8_t> out;
    int value = 0, bits = -8;
    for (char c : text) {
        int digit = c >= 'A' && c <= 'Z' ? c - 'A' : c >= 'a' && c <= 'z' ? c - 'a' + 26 : c >= '0' && c <= '9' ? c - '0' + 52 : c == '+' ? 62 : c == '/' ? 63 : -1;
        if (digit < 0) {
            continue;
        }
        value = (value << 6) | digit;
        bits += 6;
        if (bits >= 0) {
            out.push_back(static_cast<uint8_t>((value >> bits) & 0xFF));
            bits -= 8;
        }
    }
    return out;
}

// a picture's octets as a 32 bit premultiplied bitmap, through WIC; nullptr for anything it cannot read or that is
// larger than 8192 pixels a side
HBITMAP DecodePicture(const std::vector<uint8_t>& octets, SIZE& size) {
    ComPtr<IWICImagingFactory> wic;
    if (FAILED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(wic.GetAddressOf())))) {
        return nullptr;
    }
    ComPtr<IStream> stream;
    stream.Attach(SHCreateMemStream(octets.data(), static_cast<UINT>(octets.size())));
    ComPtr<IWICBitmapDecoder> decoder;
    ComPtr<IWICBitmapFrameDecode> frame;
    ComPtr<IWICFormatConverter> converter;
    UINT width = 0, height = 0;
    if (!stream || FAILED(wic->CreateDecoderFromStream(stream.Get(), nullptr, WICDecodeMetadataCacheOnDemand, decoder.GetAddressOf())) ||
        FAILED(decoder->GetFrame(0, frame.GetAddressOf())) || FAILED(frame->GetSize(&width, &height)) || width == 0 || height == 0 || width > 8192 || height > 8192 ||
        FAILED(wic->CreateFormatConverter(converter.GetAddressOf())) ||
        FAILED(converter->Initialize(frame.Get(), GUID_WICPixelFormat32bppPBGRA, WICBitmapDitherTypeNone, nullptr, 0, WICBitmapPaletteTypeCustom))) {
        return nullptr;
    }
    BITMAPINFO info = {};
    info.bmiHeader.biSize = sizeof(info.bmiHeader);
    info.bmiHeader.biWidth = static_cast<LONG>(width);
    info.bmiHeader.biHeight = -static_cast<LONG>(height);
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    void* bits = nullptr;
    HBITMAP bitmap = CreateDIBSection(nullptr, &info, DIB_RGB_COLORS, &bits, nullptr, 0);
    if (!bitmap || FAILED(converter->CopyPixels(nullptr, width * 4, width * height * 4, static_cast<BYTE*>(bits)))) {
        if (bitmap) {
            DeleteObject(bitmap);
        }
        return nullptr;
    }
    size = {static_cast<LONG>(width), static_cast<LONG>(height)};
    return bitmap;
}

// a row of Outline: a part, the Envelope heading of an embedded message, or one of its fields
struct OutlineRow {
    int part = -1;
    int field = -1;  // -1: the part's row, -2: the Envelope heading, else the index of the envelope field
};

// a laid out line of Wire: the pieces of one line of WireLines that fit the width
struct VisualLine {
    int line = -1;
    std::vector<structure::Piece> pieces;
    bool first = true;  // the first row of its line (the number and the problem mark)
    bool last = true;   // its last row (the end rule)
};

LRESULT CALLBACK EditorProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam);
LRESULT CALLBACK ListProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR id, DWORD_PTR data);

}  // namespace

struct StructureEditor::Impl {
    StructureEditor* owner = nullptr;
    HWND host = nullptr;
    Fonts fonts;
    HFONT hintFont = nullptr;
    HBRUSH surface = nullptr;
    COLORREF surfaceColor = CLR_INVALID;

    HWND outlineTab = nullptr, wireTab = nullptr, headersTab = nullptr, hints = nullptr, expand = nullptr, collapse = nullptr, copy = nullptr;
    HWND filter = nullptr, problems = nullptr, outline = nullptr, wire = nullptr, headers = nullptr, noMatch = nullptr;
    HWND title = nullptr, close = nullptr, fetch[4] = {}, fetchCopy[4] = {}, command = nullptr, commandCopy = nullptr, raw = nullptr, decoded = nullptr;
    HWND info = nullptr, content = nullptr, image = nullptr, problemList = nullptr;

    structure::Model model;
    std::string path, account;
    bool outbox = false;
    std::set<int> folded;        // parts folded
    std::set<int> envelopeOpen;  // embedded messages with their envelope unfolded
    std::vector<OutlineRow> rows;
    std::vector<structure::WireLine> wireLines;
    std::vector<VisualLine> visual;
    std::vector<int> partStart, partEnd;  // the WireLines of each part: its opening and its closing line
    int selected = -1;
    bool narrow = false, narrowest = false;
    int typeColumn = 0;  // where the encoding starts in Outline, from the row's left
    int gutter = 0;      // the width of the section numbers
    RECT editorBox = {}, splitBox = {}, inspectorBox = {}, barBox = {};
    bool dragging = false;
    int dragFrom = 0, dragHeight = 0;
    // the inspector's content: Raw or Decoded, the picture shown, and which part's content is loaded
    bool showDecoded = true;
    HBITMAP picture = nullptr;
    SIZE pictureSize = {};
    std::string loadedFor;
    int request = 0;
    int laidOutWidth = -1;  // the width Wire was laid out for
    std::wstring pendingFile, pendingType;

    int Px(int pixels) const { return look::Scale(pixels, fonts.dpi); }

    // ---- making ----

    HWND Button(const std::wstring& text, int id, look::ButtonKind kind = look::ButtonKind::Standard) {
        HWND button = ui::Button(host, text, id, kind);
        return button;
    }

    HWND List(int id, const wchar_t* name) {
        HWND list = CreateWindowExW(0, L"LISTBOX", name,
                                    WS_CHILD | WS_TABSTOP | WS_VSCROLL | LBS_OWNERDRAWFIXED | LBS_HASSTRINGS | LBS_NOTIFY | LBS_NOINTEGRALHEIGHT | LBS_WANTKEYBOARDINPUT,
                                    0, 0, 0, 0, host, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
        SetWindowSubclass(list, ListProc, static_cast<UINT_PTR>(id), reinterpret_cast<DWORD_PTR>(this));
        return list;
    }

    void Make(HWND parent) {
        HINSTANCE instance = GetModuleHandleW(nullptr);
        WNDCLASSW wc = {};
        if (!GetClassInfoW(instance, kEditorClass, &wc)) {
            wc.lpfnWndProc = EditorProc;
            wc.hInstance = instance;
            wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
            wc.lpszClassName = kEditorClass;
            RegisterClassW(&wc);
        }
        host = CreateWindowExW(WS_EX_CONTROLPARENT, kEditorClass, L"Structure", WS_CHILD | WS_CLIPCHILDREN, 0, 0, 0, 0, parent, nullptr, instance, this);
        outlineTab = Button(gen::words::StructureOutline, IDC_STRUCT_OUTLINE_TAB, look::ButtonKind::Subtle);
        wireTab = Button(gen::words::StructureWire, IDC_STRUCT_WIRE_TAB, look::ButtonKind::Subtle);
        headersTab = Button(gen::words::StructureHeaders, IDC_STRUCT_HEADERS_TAB, look::ButtonKind::Subtle);
        hints = ui::CheckBox(host, gen::words::ShowHints, IDC_STRUCT_HINTS);
        expand = Button(gen::words::ExpandAll, IDC_STRUCT_EXPAND);
        collapse = Button(gen::words::CollapseAll, IDC_STRUCT_COLLAPSE);
        copy = Button(gen::words::CopyBodystructure, IDC_STRUCT_COPY);
        filter = ui::Field(host, IDC_STRUCT_FILTER);
        SendMessageW(filter, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(gen::words::StructureFilter));
        SetWindowTextW(filter, L"");
        problems = ui::Label(host, L"", IDC_STRUCT_PROBLEMS);
        outline = List(IDC_STRUCT_OUTLINE, gen::words::StructureOutline);
        wire = List(IDC_STRUCT_WIRE, gen::words::StructureWire);
        headers = MakeHeadersList(host, IDC_MSG_HEADERS, fonts.dpi);
        SetWindowSubclass(headers, ListProc, IDC_MSG_HEADERS, reinterpret_cast<DWORD_PTR>(this));
        noMatch = ui::Label(host, gen::words::StructureNoMatch, IDC_STRUCT_NO_MATCH, SS_CENTER);
        title = ui::Label(host, L"", IDC_STRUCT_INSPECTOR_TITLE, SS_LEFT | SS_ENDELLIPSIS | SS_NOPREFIX);
        close = ui::IconButton(host, "dismiss", gen::words::CloseInspector, IDC_STRUCT_INSPECTOR_CLOSE);
        for (int i = 0; i < 4; i++) {
            fetch[i] = ui::Label(host, L"", IDC_STRUCT_FETCH + i, SS_LEFT | SS_NOPREFIX);
            fetchCopy[i] = ui::IconButton(host, "copy", gen::words::Copy, IDC_STRUCT_FETCH_COPY + i);
        }
        command = ui::Label(host, L"", IDC_STRUCT_COMMAND, SS_LEFT | SS_NOPREFIX | SS_ENDELLIPSIS);
        commandCopy = ui::IconButton(host, "copy", gen::words::Copy, IDC_STRUCT_COMMAND_COPY);
        raw = Button(gen::words::PartRaw, IDC_STRUCT_RAW, look::ButtonKind::Subtle);
        decoded = Button(gen::words::PartDecoded, IDC_STRUCT_DECODED, look::ButtonKind::Subtle);
        info = ui::Label(host, L"", IDC_STRUCT_PART_INFO, SS_LEFT | SS_NOPREFIX | SS_ENDELLIPSIS);
        content = CreateWindowExW(0, L"EDIT", L"", WS_CHILD | WS_TABSTOP | WS_VSCROLL | WS_HSCROLL | ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL | ES_AUTOHSCROLL, 0, 0, 0,
                                  0, host, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_STRUCT_CONTENT)), instance, nullptr);
        SendMessageW(content, EM_SETLIMITTEXT, 0, 0);
        image = CreateWindowExW(0, L"STATIC", L"", WS_CHILD | SS_OWNERDRAW, 0, 0, 0, 0, host, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_STRUCT_IMAGE)), instance, nullptr);
        problemList = ui::Label(host, L"", IDC_STRUCT_PROBLEM_LIST, SS_LEFT | SS_NOPREFIX);
        SendMessageW(hints, BM_SETCHECK, g_hints ? BST_CHECKED : BST_UNCHECKED, 0);
        ThemeChanged();
    }

    void SetFonts(const Fonts& next) {
        fonts = next;
        if (hintFont) {
            DeleteObject(hintFont);
        }
        LOGFONTW mono = {};
        GetObjectW(fonts.mono, sizeof(mono), &mono);
        mono.lfItalic = TRUE;
        hintFont = CreateFontIndirectW(&mono);
        if (!host) {
            return;
        }
        for (HWND window : {outlineTab, wireTab, headersTab, hints, expand, collapse, copy, filter, problems, headers, noMatch, close, command, raw, decoded, info, problemList,
                            commandCopy}) {
            SendMessageW(window, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.text), FALSE);
        }
        for (int i = 0; i < 4; i++) {
            SendMessageW(fetch[i], WM_SETFONT, reinterpret_cast<WPARAM>(fonts.mono), FALSE);
        }
        SendMessageW(command, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.mono), FALSE);
        SendMessageW(title, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.semibold), FALSE);
        SendMessageW(content, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.mono), FALSE);
        SendMessageW(outline, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.text), FALSE);
        SendMessageW(wire, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.mono), FALSE);
        UpdateRowHeights();
    }

    void ThemeChanged() {
        COLORREF color = Theme(gen::structure_colors::Background);
        if (color != surfaceColor) {
            if (surface) {
                DeleteObject(surface);
            }
            surface = CreateSolidBrush(color);
            surfaceColor = color;
        }
        look::ThemeList(headers);
        const wchar_t* theme = look::Dark() ? L"DarkMode_Explorer" : L"Explorer";
        for (HWND window : {outline, wire, content}) {
            SetWindowTheme(window, theme, nullptr);
        }
        if (host) {
            InvalidateRect(host, nullptr, TRUE);
            for (HWND window : {outline, wire, content, image}) {
                InvalidateRect(window, nullptr, TRUE);
            }
        }
    }

    int LineHeight(HFONT font) const {
        HDC dc = GetDC(host);
        HGDIOBJ old = SelectObject(dc, font);
        TEXTMETRICW metrics = {};
        GetTextMetricsW(dc, &metrics);
        SelectObject(dc, old);
        ReleaseDC(host, dc);
        return metrics.tmHeight;
    }

    void UpdateRowHeights() {
        if (!outline) {
            return;
        }
        int outlineRow = narrow ? Px(44) : Px(28);
        SendMessageW(outline, LB_SETITEMHEIGHT, 0, outlineRow);
        SendMessageW(wire, LB_SETITEMHEIGHT, 0, LineHeight(fonts.mono) + Px(4));
    }

    // ---- data ----

    void SetData(const json& result, const std::string& where, const std::string& user, bool isOutbox) {
        path = where;
        account = user;
        outbox = isOutbox;
        model = structure::Parse(result);
        folded.clear();
        envelopeOpen.clear();
        selected = model.parts.empty() ? -1 : 0;
        loadedFor.clear();
        ClearContent();
        // the gutter fits the longest section number
        gutter = Px(24);
        HDC dc = GetDC(host);
        for (const structure::Part& part : model.parts) {
            gutter = std::max(gutter, look::TextWidth(dc, fonts.mono, Widen(part.number)) + Px(6));
        }
        ReleaseDC(host, dc);
        FillHeaders(result);
        std::wstring count = Widen(structure::ProblemCount(model));
        SetWindowTextW(problems, count.empty() ? gen::words::StructureNoProblems : count.c_str());
        if (!pendingFile.empty()) {
            std::wstring file = pendingFile, type = pendingType;
            pendingFile.clear();
            owner->SelectFile(file, type);
        }
        Rebuild();
        ShowSelection();
    }

    void Clear() {
        model = structure::Model();
        rows.clear();
        visual.clear();
        selected = -1;
        SendMessageW(outline, LB_RESETCONTENT, 0, 0);
        SendMessageW(wire, LB_RESETCONTENT, 0, 0);
        ListView_DeleteAllItems(headers);
        ClearContent();
    }

    void FillHeaders(const json& result) {
        SendMessageW(headers, WM_SETREDRAW, FALSE, 0);
        ListView_DeleteAllItems(headers);
        int row = 0;
        for (const json& field : result.value("headers", json::array())) {
            std::wstring name = JsonText(field, "name"), value = JsonText(field, "value");
            LVITEMW item = {};
            item.mask = LVIF_TEXT;
            item.iItem = row;
            item.pszText = name.data();
            ListView_InsertItem(headers, &item);
            ListView_SetItemText(headers, row, 1, value.data());
            row++;
        }
        SendMessageW(headers, WM_SETREDRAW, TRUE, 0);
    }

    // ---- the rows ----

    bool Matches(const structure::Part& part, const std::wstring& query) const {
        for (const std::string& text : {part.type, part.filename, part.id}) {
            if (!text.empty() && LowerW(Widen(text)).find(query) != std::wstring::npos) {
                return true;
            }
        }
        return false;
    }

    // the parts that show: every part not inside a folded one, or with a filter the parts that match it and the parts
    // they are in
    std::vector<bool> ShownParts() const {
        std::vector<bool> shown(model.parts.size(), true);
        std::wstring query = LowerW(GetWindowString(filter));
        if (!query.empty()) {
            std::fill(shown.begin(), shown.end(), false);
            for (size_t i = 0; i < model.parts.size(); i++) {
                if (Matches(model.parts[i], query)) {
                    for (int at = static_cast<int>(i); at >= 0; at = model.parts[static_cast<size_t>(at)].parent) {
                        shown[static_cast<size_t>(at)] = true;
                    }
                }
            }
            return shown;
        }
        for (size_t i = 0; i < model.parts.size(); i++) {
            for (int at = model.parts[i].parent; at >= 0; at = model.parts[static_cast<size_t>(at)].parent) {
                if (folded.count(at)) {
                    shown[i] = false;
                }
            }
        }
        return shown;
    }

    bool Filtering() const { return GetWindowTextLengthW(filter) > 0; }

    void Rebuild() {
        RebuildOutline();
        RebuildWire();
        bool none = Filtering() && rows.empty();
        ShowWindow(noMatch, none && g_mode != Mode::Headers ? SW_SHOWNA : SW_HIDE);
    }

    void RebuildOutline() {
        std::vector<bool> shown = ShownParts();
        rows.clear();
        for (size_t i = 0; i < model.parts.size(); i++) {
            if (!shown[i]) {
                continue;
            }
            const structure::Part& part = model.parts[i];
            rows.push_back({static_cast<int>(i), -1});
            if (part.hasEnvelope && !Filtering()) {
                rows.push_back({static_cast<int>(i), -2});
                if (envelopeOpen.count(static_cast<int>(i))) {
                    for (size_t f = 0; f < part.envelope.size(); f++) {
                        if (!part.envelope[f].nil) {
                            rows.push_back({static_cast<int>(i), static_cast<int>(f)});
                        }
                    }
                }
            }
        }
        // the type column: as far right as the deepest type needs, at most half the width
        HDC dc = GetDC(host);
        int widest = 0;
        for (const OutlineRow& row : rows) {
            if (row.field == -1) {
                const structure::Part& part = model.parts[static_cast<size_t>(row.part)];
                widest = std::max(widest, Indent(part.depth) + Px(14) + look::TextWidth(dc, fonts.text, Widen(part.type)));
            }
        }
        ReleaseDC(host, dc);
        RECT client;
        GetClientRect(outline, &client);
        typeColumn = std::min<int>(widest + Px(16), std::max<int>(Px(160), (client.right - client.left) / 2));
        SendMessageW(outline, WM_SETREDRAW, FALSE, 0);
        SendMessageW(outline, LB_RESETCONTENT, 0, 0);
        auto words = ProblemWords();
        for (const OutlineRow& row : rows) {
            const structure::Part& part = model.parts[static_cast<size_t>(row.part)];
            std::wstring text;
            if (row.field == -1) {
                text = Widen(structure::Spoken(part, words));
            } else if (row.field == -2) {
                text = gen::words::StructureEnvelope;
            } else {
                text = Widen(part.envelope[static_cast<size_t>(row.field)].label + ": " + part.envelope[static_cast<size_t>(row.field)].value);
            }
            SendMessageW(outline, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(text.c_str()));
        }
        SendMessageW(outline, WM_SETREDRAW, TRUE, 0);
        InvalidateRect(outline, nullptr, TRUE);
    }

    // the left of a row's content at `depth`: past the gutter, its problem mark and its fold arrow
    int Indent(int depth) const { return Px(6) + gutter + Px(18) + Px(16) + depth * Px(16); }

    void RebuildWire() {
        wireLines = structure::WireLines(model, g_hints);
        partStart.assign(model.parts.size(), -1);
        partEnd.assign(model.parts.size(), -1);
        for (size_t i = 0; i < wireLines.size(); i++) {
            int part = wireLines[i].part;
            if (part < 0) {
                continue;
            }
            if (wireLines[i].opens && partStart[static_cast<size_t>(part)] < 0) {
                partStart[static_cast<size_t>(part)] = static_cast<int>(i);
            }
            if (wireLines[i].closes) {
                partEnd[static_cast<size_t>(part)] = static_cast<int>(i);
            }
        }
        LayoutWire();
    }

    // the lines of Wire laid out in the list's width: a folded part is its first line and "…)", a long line goes on
    // on rows one level further in
    void LayoutWire() {
        visual.clear();
        RECT client;
        GetClientRect(wire, &client);
        int room = std::max<int>(Px(120), client.right - client.left - WireLeft() - Px(8));
        std::vector<bool> shown = ShownParts();
        HDC dc = GetDC(host);
        HGDIOBJ old = SelectObject(dc, fonts.mono);
        SIZE one = {};
        GetTextExtentPoint32W(dc, L"0", 1, &one);
        int character = std::max<LONG>(1, one.cx);
        SelectObject(dc, old);
        ReleaseDC(host, dc);
        int indentWidth = character * 2;
        for (size_t i = 0; i < wireLines.size(); i++) {
            const structure::WireLine& line = wireLines[i];
            int part = line.part;
            // inside a folded part, or a part the filter leaves out: skipped
            bool hidden = part >= 0 && !shown[static_cast<size_t>(part)];
            for (int at = part >= 0 ? model.parts[static_cast<size_t>(part)].parent : -1; at >= 0 && !hidden; at = model.parts[static_cast<size_t>(at)].parent) {
                hidden = !Filtering() && folded.count(at) > 0;
            }
            if (part >= 0 && !line.opens && folded.count(part) && !Filtering()) {
                hidden = true;
            }
            if (hidden) {
                continue;
            }
            std::vector<structure::Piece> pieces = line.pieces;
            if (part >= 0 && line.opens && folded.count(part) && !Filtering() && !line.closes) {
                pieces.push_back({" ", Token::Space});
                pieces.push_back({"…", Token::Nil});
                pieces.push_back({")", Token::Bracket, Family::Multipart, part});
            }
            // wrapped at the pieces, a piece longer than a row cut by characters
            int width = room - line.indent * indentWidth;
            int columns = std::max(8, width / character);
            VisualLine row;
            row.line = static_cast<int>(i);
            int used = 0;
            auto flush = [&](bool last) {
                row.last = last;
                visual.push_back(row);
                row = VisualLine();
                row.line = static_cast<int>(i);
                row.first = false;
                used = 2;  // the rows a line goes on on are one level further in
            };
            for (structure::Piece piece : pieces) {
                std::wstring text = Widen(piece.text);
                int start = row.first ? 0 : 2;
                if (piece.kind == Token::Space) {
                    if (used > start && used + 1 <= columns) {
                        row.pieces.push_back(piece);
                        used++;
                    }
                    continue;
                }
                // on the next row when it fits there, cut by characters when it fits on none
                if (used + static_cast<int>(text.size()) > columns && used > start && static_cast<int>(text.size()) <= columns - 2) {
                    flush(false);
                }
                while (used + static_cast<int>(text.size()) > columns) {
                    int fits = std::max(1, columns - used);
                    structure::Piece head = piece;
                    head.text = Narrow(text.substr(0, static_cast<size_t>(fits)));
                    row.pieces.push_back(head);
                    text = text.substr(static_cast<size_t>(fits));
                    flush(false);
                }
                piece.text = Narrow(text);
                row.pieces.push_back(piece);
                used += static_cast<int>(text.size());
            }
            flush(true);
        }
        SendMessageW(wire, WM_SETREDRAW, FALSE, 0);
        SendMessageW(wire, LB_RESETCONTENT, 0, 0);
        for (const VisualLine& row : visual) {
            std::string text;
            for (const structure::Piece& piece : row.pieces) {
                if (piece.kind != Token::Hint) {
                    text += piece.text;
                }
            }
            std::wstring words = Widen(text);
            SendMessageW(wire, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(words.c_str()));
        }
        SendMessageW(wire, WM_SETREDRAW, TRUE, 0);
        InvalidateRect(wire, nullptr, TRUE);
    }

    int WireLeft() const {
        return Px(6) + gutter + Px(18) + Px(8);
    }

    // ---- the selection ----

    // the selected part's row in both lists: its row in Outline, the first row of its part in Wire
    void SyncRows() {
        int outlineRow = -1;
        for (size_t i = 0; i < rows.size(); i++) {
            if (rows[i].part == selected && rows[i].field == -1) {
                outlineRow = static_cast<int>(i);
                break;
            }
        }
        SendMessageW(outline, LB_SETCURSEL, outlineRow, 0);
        ShowWireSelection();
        InvalidateRect(wire, nullptr, FALSE);
        InvalidateRect(outline, nullptr, FALSE);
    }

    void ShowSelection() {
        SyncRows();
        UpdateInspector();
        if (owner->onSelect) {
            owner->onSelect(Selected());
        }
    }

    const structure::Part* Selected() const { return selected >= 0 && static_cast<size_t>(selected) < model.parts.size() ? &model.parts[static_cast<size_t>(selected)] : nullptr; }

    void Select(int part) {
        if (part < 0 || static_cast<size_t>(part) >= model.parts.size()) {
            return;
        }
        // its parts unfolded, so it shows
        bool changed = false;
        for (int at = model.parts[static_cast<size_t>(part)].parent; at >= 0; at = model.parts[static_cast<size_t>(at)].parent) {
            changed = folded.erase(at) > 0 || changed;
        }
        selected = part;
        if (changed) {
            Rebuild();
        }
        ShowSelection();
    }

    // the part before or after the selected one among those that show
    void Step(int by) {
        std::vector<bool> shown = ShownParts();
        int at = selected;
        do {
            at += by;
        } while (at >= 0 && static_cast<size_t>(at) < model.parts.size() && !shown[static_cast<size_t>(at)]);
        if (at >= 0 && static_cast<size_t>(at) < model.parts.size()) {
            selected = at;
            ShowSelection();
        }
    }

    bool Foldable(int part) const {
        const structure::Part& item = model.parts[static_cast<size_t>(part)];
        return !item.children.empty() || item.hasEnvelope;
    }

    void Fold(int part, bool fold) {
        if (part < 0 || !Foldable(part)) {
            return;
        }
        if (fold) {
            folded.insert(part);
        } else {
            folded.erase(part);
        }
        Rebuild();
        ShowSelection();
    }

    void FoldAll(bool fold) {
        folded.clear();
        envelopeOpen.clear();
        if (fold) {
            for (size_t i = 0; i < model.parts.size(); i++) {
                if (!model.parts[i].children.empty() && model.parts[i].parent >= 0) {
                    folded.insert(static_cast<int>(i));
                }
            }
        } else {
            for (size_t i = 0; i < model.parts.size(); i++) {
                if (model.parts[i].hasEnvelope) {
                    envelopeOpen.insert(static_cast<int>(i));
                }
            }
        }
        // the selection stays in view: in the top-most folded part it is in
        for (int at = selected; at >= 0; at = model.parts[static_cast<size_t>(at)].parent) {
            if (folded.count(model.parts[static_cast<size_t>(at)].parent)) {
                selected = model.parts[static_cast<size_t>(at)].parent;
            }
        }
        Rebuild();
        ShowSelection();
    }

    void ToggleEnvelope(int part) {
        if (envelopeOpen.count(part)) {
            envelopeOpen.erase(part);
        } else {
            envelopeOpen.insert(part);
        }
        int top = static_cast<int>(SendMessageW(outline, LB_GETTOPINDEX, 0, 0));
        RebuildOutline();
        SendMessageW(outline, LB_SETTOPINDEX, top, 0);
        ShowSelection();
    }

    void CopySelected() {
        const structure::Part* part = Selected();
        if (!part) {
            return;
        }
        std::string text = part->wire;
        if (!part->hasWire && partStart.size() > static_cast<size_t>(selected) && partStart[static_cast<size_t>(selected)] >= 0) {
            // past the 1 MB of slices: the part's lines without their hints
            for (int i = partStart[static_cast<size_t>(selected)]; i <= std::max(partStart[static_cast<size_t>(selected)], partEnd[static_cast<size_t>(selected)]); i++) {
                text += (text.empty() ? "" : " ") + structure::PlainText(wireLines[static_cast<size_t>(i)]);
            }
        }
        CopyToClipboard(MainWindow(), Widen(text));
    }

    void SetMode(Mode next) {
        g_mode = next;
        UpdateBar();
        Layout();
        SyncRows();
        HWND view = g_mode == Mode::Outline ? outline : g_mode == Mode::Wire ? wire : headers;
        if (IsWindowVisible(host)) {
            SetFocus(view);
        }
    }

    // ---- the inspector ----

    void ClearContent() {
        if (picture) {
            DeleteObject(picture);
            picture = nullptr;
        }
        SetWindowTextW(content, L"");
        SetWindowTextW(info, L"");
        SetWindowTextW(image, L"");
        ShowWindow(image, SW_HIDE);
    }

    void OpenInspector(bool open) {
        g_inspectorOpen = open;
        Layout();
        if (open) {
            UpdateInspector();
        }
    }

    void UpdateInspector() {
        const structure::Part* part = Selected();
        if (!part) {
            SetWindowTextW(title, gen::words::StructureNoPart);
            for (int i = 0; i < 4; i++) {
                ShowWindow(fetch[i], SW_HIDE);
                ShowWindow(fetchCopy[i], SW_HIDE);
            }
            ClearContent();
            return;
        }
        std::wstring heading = (part->number.empty() ? std::wstring() : Widen(part->number) + L"  ") + Widen(part->type) +
                               (part->details.empty() ? L"" : L", " + Widen(part->details));
        SetWindowTextW(title, heading.c_str());
        for (int i = 0; i < 4; i++) {
            bool has = static_cast<size_t>(i) < part->fetch.size();
            SetWindowTextW(fetch[i], has ? Widen(part->fetch[static_cast<size_t>(i)]).c_str() : L"");
        }
        SetWindowTextW(command, Widen(part->command).c_str());
        std::wstring list;
        for (const structure::Problem& problem : part->problems) {
            list += (list.empty() ? L"" : L"\n") + std::wstring(problem.level == "warning" ? gen::words::ProblemWarning : gen::words::ProblemInfo) + L": " + ProblemText(problem);
        }
        SetWindowTextW(problemList, list.c_str());
        Layout();
        if (g_inspectorOpen) {
            LoadContent();
        }
    }

    void LoadContent() {
        const structure::Part* part = Selected();
        if (!part) {
            return;
        }
        std::string key = part->section + (showDecoded ? "|d" : "|r");
        if (key == loadedFor) {
            return;
        }
        loadedFor = key;
        ClearContent();
        int ticket = ++request;
        json params = {{"path", path}, {"uid", model.uid}, {"part", part->section}, {"decoded", showDecoded}};
        if (!account.empty()) {
            params["account"] = account;
        }
        HWND window = host;
        TheSidecar().Call("messagePart", params, [this, ticket, window](const json& result, const std::string& error) {
            if (!IsWindow(window) || ticket != request) {
                return;
            }
            ShowContent(result, error);
        });
    }

    void ShowContent(const json& result, const std::string& error) {
        ClearContent();
        if (!error.empty()) {
            SetWindowTextW(info, Widen(error).c_str());
            Layout();
            return;
        }
        std::string kind = result.value("kind", std::string());
        long long size = result.value("size", 0LL);
        std::wstring note = Widen(result.value("fetch", std::string())) + L", " + SizeText(size);
        if (result.value("truncated", false)) {
            note += L"  ·  " + std::wstring(gen::words::PartTruncated);
        }
        if (size == 0) {
            note = gen::words::PartEmpty;
        }
        if (kind == "image") {
            std::vector<uint8_t> octets = Base64(result.value("base64", std::string()));
            picture = DecodePicture(octets, pictureSize);
            if (picture) {
                std::wstring words = L"Picture, " + std::to_wstring(pictureSize.cx) + L" x " + std::to_wstring(pictureSize.cy) + L" px";
                SetWindowTextW(image, words.c_str());
                note += L"  ·  " + std::to_wstring(pictureSize.cx) + L" x " + std::to_wstring(pictureSize.cy) + L" px";
            } else {
                note += L"  ·  the picture could not be read";
            }
        } else if (kind == "text") {
            std::wstring text = Widen(result.value("text", std::string())), lines;
            lines.reserve(text.size() + text.size() / 32);
            for (size_t i = 0; i < text.size(); i++) {
                if (text[i] == L'\n' && (i == 0 || text[i - 1] != L'\r')) {
                    lines += L'\r';
                }
                lines += text[i];
            }
            SetWindowTextW(content, lines.c_str());
            note += L"  ·  " + Widen(result.value("charset", std::string()));
        } else if (kind == "hex") {
            std::wstring lines;
            for (const json& row : result.value("rows", json::array())) {
                wchar_t offset[16];
                swprintf_s(offset, L"%08llx", row.value("offset", 0LL));
                std::wstring hex = JsonText(row, "hex");
                hex.resize(std::max<size_t>(hex.size(), 47), L' ');
                lines += std::wstring(offset) + L"  " + hex + L"  " + JsonText(row, "text") + L"\r\n";
            }
            SetWindowTextW(content, lines.c_str());
        }
        SetWindowTextW(info, note.c_str());
        Layout();
        InvalidateRect(image, nullptr, TRUE);
    }

    void SetDecoded(bool next) {
        showDecoded = next;
        UpdateBar();
        LoadContent();
    }

    // ---- the bar and the layout ----

    void UpdateBar() {
        ui::SetButtonKind(outlineTab, g_mode == Mode::Outline ? look::ButtonKind::Standard : look::ButtonKind::Subtle);
        ui::SetButtonKind(wireTab, g_mode == Mode::Wire ? look::ButtonKind::Standard : look::ButtonKind::Subtle);
        ui::SetButtonKind(headersTab, g_mode == Mode::Headers ? look::ButtonKind::Standard : look::ButtonKind::Subtle);
        ui::SetButtonKind(raw, showDecoded ? look::ButtonKind::Subtle : look::ButtonKind::Standard);
        ui::SetButtonKind(decoded, showDecoded ? look::ButtonKind::Standard : look::ButtonKind::Subtle);
    }

    void Layout() {
        // not before the controls are made (the window's first WM_SIZE comes while it is created)
        if (!host || !problemList) {
            return;
        }
        RECT client;
        GetClientRect(host, &client);
        int width = client.right - client.left;
        bool wasNarrow = narrow;
        narrow = width < Px(560);
        narrowest = width < Px(480);
        if (narrow != wasNarrow) {
            UpdateRowHeights();
            ui::SetIcon(expand, narrow ? "chevron_down" : nullptr, gen::words::ExpandAll);
            ui::SetIcon(collapse, narrow ? "chevron_up" : nullptr, gen::words::CollapseAll);
            ui::SetIcon(copy, narrow ? "copy" : nullptr, gen::words::CopyBodystructure);
        }
        int buttonHeight = ui::ButtonHeight(fonts.dpi), ring = ui::RingSpace(fonts.dpi);
        HDWP moves = BeginDeferWindowPos(40);
        auto place = [&](HWND window, int x, int y, int w, int h, bool shown) {
            moves = DeferWindowPos(moves, window, nullptr, x, y, std::max(0, w), std::max(0, h), SWP_NOZORDER | SWP_NOACTIVATE | (shown ? SWP_SHOWWINDOW : SWP_HIDEWINDOW));
        };
        // the bar: the modes at the left, the actions at the right
        int y = Px(6);
        int x = Px(4);
        for (HWND tab : {outlineTab, wireTab}) {
            int w = ui::ButtonWidth(tab);
            place(tab, x, y, w, buttonHeight, true);
            x += w - ring * 2 + Px(2);
        }
        x += Px(8);
        int headersWidth = ui::ButtonWidth(headersTab);
        place(headersTab, x, y, headersWidth, buttonHeight, true);
        int right = width - Px(4);
        bool tree = g_mode != Mode::Headers;
        for (HWND button : {copy, collapse, expand}) {
            int w = ui::ButtonWidth(button);
            bool shown = button == copy || tree;
            if (shown) {
                right -= w;
                place(button, right, y, w, buttonHeight, true);
                right += ring * 2 - Px(6);
            } else {
                place(button, 0, 0, 0, 0, false);
            }
        }
        int hintsWidth = ui::CheckBoxWidth(hints);
        bool hintsShown = g_mode == Mode::Wire && right - hintsWidth - Px(8) > x + headersWidth;
        place(hints, right - hintsWidth - Px(8), y + (buttonHeight - Px(32)) / 2, hintsWidth, Px(32), hintsShown);
        barBox = {0, 0, width, y + buttonHeight + Px(2)};
        y = barBox.bottom + Px(2);
        // the second row: the filter and the count of problems
        int fieldHeight = Px(20);
        int filterWidth = std::min(Px(260), std::max(Px(140), width / 2 - Px(24)));
        place(filter, Px(14), y + Px(6), filterWidth, fieldHeight, tree);
        int countLeft = Px(14) + filterWidth + Px(20);
        place(problems, countLeft, y + Px(6), std::max(0, width - countLeft - Px(10)), fieldHeight, tree);
        y += tree ? fieldHeight + Px(16) : 0;
        // the inspector at the bottom, under a line that sizes it
        int bottom = client.bottom;
        bool inspector = g_inspectorOpen && tree;
        int inspectorHeight = 0;
        if (inspector) {
            int wanted = g_inspectorHeight > 0 ? Px(g_inspectorHeight) : Px(240);
            inspectorHeight = std::clamp(wanted, Px(120), std::max(Px(120), (bottom - y) * 2 / 3));
        }
        editorBox = {0, y, width, bottom - inspectorHeight - (inspector ? Px(6) : 0)};
        splitBox = inspector ? RECT{0, editorBox.bottom, width, editorBox.bottom + Px(6)} : RECT{};
        inspectorBox = inspector ? RECT{0, splitBox.bottom, width, bottom} : RECT{};
        RECT view = {editorBox.left + 1, editorBox.top + 1, editorBox.right - 1, editorBox.bottom - 1};
        place(outline, view.left, view.top, view.right - view.left, view.bottom - view.top, g_mode == Mode::Outline);
        place(wire, view.left, view.top, view.right - view.left, view.bottom - view.top, g_mode == Mode::Wire);
        place(headers, view.left, view.top, view.right - view.left, view.bottom - view.top, g_mode == Mode::Headers);
        place(noMatch, view.left, view.top + Px(24), view.right - view.left, Px(24), tree && Filtering() && rows.empty());
        LayoutInspector(place, inspector);
        EndDeferWindowPos(moves);
        ListView_SetColumnWidth(headers, 1, std::max<int>(Px(200), view.right - view.left - ListView_GetColumnWidth(headers, 0) - GetSystemMetrics(SM_CXVSCROLL)));
        RECT wireClient;
        GetClientRect(wire, &wireClient);
        if (wireClient.right != laidOutWidth) {
            laidOutWidth = wireClient.right;
            int top = static_cast<int>(SendMessageW(wire, LB_GETTOPINDEX, 0, 0));
            LayoutWire();
            SendMessageW(wire, LB_SETTOPINDEX, top, 0);
            ShowWireSelection();
        }
        InvalidateRect(host, nullptr, FALSE);
    }

    void ShowWireSelection() {
        for (size_t i = 0; i < visual.size(); i++) {
            int line = visual[i].line;
            if (line >= 0 && wireLines[static_cast<size_t>(line)].part == selected && wireLines[static_cast<size_t>(line)].opens && visual[i].first) {
                SendMessageW(wire, LB_SETCURSEL, i, 0);
                return;
            }
        }
        SendMessageW(wire, LB_SETCURSEL, static_cast<WPARAM>(-1), 0);
    }

    template <class Place>
    void LayoutInspector(Place& place, bool shown) {
        RECT box = inspectorBox;
        int left = box.left + Px(14), right = box.right - Px(10), y = box.top + Px(8);
        int buttonHeight = ui::ButtonHeight(fonts.dpi), ring = ui::RingSpace(fonts.dpi);
        int iconWidth = ui::ButtonWidth(close);
        place(close, right - iconWidth + ring, y - ring, iconWidth, buttonHeight, shown);
        place(title, left, y + Px(4), right - left - iconWidth - Px(8), Px(20), shown);
        y += Px(30);
        const structure::Part* part = Selected();
        // the FETCH names in a row, each with Copy, on more rows when they do not fit
        int x = left;
        HDC dc = GetDC(host);
        for (int i = 0; i < 4; i++) {
            bool has = shown && part && static_cast<size_t>(i) < part->fetch.size();
            int textWidth = has ? look::TextWidth(dc, fonts.mono, GetWindowString(fetch[i])) + Px(4) : 0;
            int copyWidth = ui::ButtonWidth(fetchCopy[i]);
            if (has && x > left && x + textWidth + copyWidth > right) {
                x = left;
                y += buttonHeight;
            }
            place(fetch[i], x, y + (buttonHeight - Px(20)) / 2 - ring + Px(2), textWidth, Px(20), has);
            place(fetchCopy[i], x + textWidth - ring, y - ring, copyWidth, buttonHeight, has);
            x += has ? textWidth + copyWidth + Px(10) : 0;
        }
        y += shown && part && !part->fetch.empty() ? buttonHeight - ring : 0;
        bool hasCommand = shown && part && part->hasCommand;
        int commandWidth = hasCommand ? std::min<int>(look::TextWidth(dc, fonts.mono, GetWindowString(command)) + Px(4), right - left - Px(40)) : 0;
        ReleaseDC(host, dc);
        place(command, left, y + (buttonHeight - Px(20)) / 2 - ring + Px(2), commandWidth, Px(20), hasCommand);
        place(commandCopy, left + commandWidth - ring, y - ring, ui::ButtonWidth(commandCopy), buttonHeight, hasCommand);
        y += hasCommand ? buttonHeight - ring : 0;
        // the problems of the part
        int problemsHeight = 0;
        if (shown && GetWindowTextLengthW(problemList) > 0) {
            problemsHeight = look::TextHeight(problemList, fonts.text, GetWindowString(problemList), right - left);
        }
        place(problemList, left, y + Px(4), right - left, problemsHeight, problemsHeight > 0);
        y += problemsHeight > 0 ? problemsHeight + Px(8) : 0;
        // Raw | Decoded and what the content is
        y += Px(2);
        int rawWidth = ui::ButtonWidth(raw), decodedWidth = ui::ButtonWidth(decoded);
        place(raw, left - ring, y - ring, rawWidth, buttonHeight, shown && part);
        place(decoded, left - ring + rawWidth - ring * 2 + Px(2), y - ring, decodedWidth, buttonHeight, shown && part);
        int infoLeft = left + rawWidth + decodedWidth - ring * 4 + Px(16);
        place(info, infoLeft, y + (buttonHeight - Px(20)) / 2 - ring + Px(2), right - infoLeft, Px(20), shown && part);
        y += buttonHeight - ring + Px(6);
        RECT area = {left, y, right, box.bottom - Px(8)};
        bool isPicture = picture != nullptr;
        place(content, area.left, area.top, area.right - area.left, area.bottom - area.top, shown && part && !isPicture);
        place(image, area.left, area.top, area.right - area.left, area.bottom - area.top, shown && part && isPicture);
    }

    // ---- drawing ----

    void DrawOutline(const DRAWITEMSTRUCT& item) {
        RECT box = item.rcItem;
        look::Canvas canvas(item.hDC, box, false, surfaceColor);
        if (item.itemID == static_cast<UINT>(-1) || item.itemID >= rows.size()) {
            return;
        }
        const OutlineRow& row = rows[item.itemID];
        const structure::Part& part = model.parts[static_cast<size_t>(row.part)];
        bool dark = look::Dark();
        bool focused = GetFocus() == outline;
        if (item.itemState & ODS_SELECTED) {
            RECT pill = {box.left + Px(2), box.top + Px(1), box.right - Px(2), box.bottom - Px(1)};
            canvas.Fill(pill, look::fill::Selected(dark), Px(4));
            if (focused) {
                RECT mark = {pill.left, pill.top + Px(6), pill.left + Px(3), pill.bottom - Px(6)};
                canvas.Fill(mark, look::Argb(255, look::Color(look::Role::Accent)), Px(2));
            }
        }
        COLORREF quiet = Theme(gen::structure_colors::Nil), ink = look::Color(look::Role::Text);
        int line = narrow ? Px(22) : box.bottom - box.top;
        int depth = row.field == -1 ? part.depth : part.depth + 1;
        // the gutter: the number, right-aligned, then the problem mark and the fold arrow
        if (row.field == -1) {
            RECT number = {box.left + Px(6), box.top, box.left + Px(6) + gutter, box.top + line};
            canvas.Text(Widen(part.number), number, quiet, fonts.mono, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
            if (!part.problems.empty()) {
                bool warning = std::any_of(part.problems.begin(), part.problems.end(), [](const structure::Problem& p) { return p.level == "warning"; });
                const look::AlphaMask& mark = CachedIcon(warning ? "warning" : "info", Px(14));
                canvas.Mask(mark, number.right + Px(3), box.top + (line - mark.size) / 2, warning ? Theme(gen::structure_colors::Problem) : quiet);
            }
        }
        // the indent guides: a line under the fold arrow of each part the row is in
        for (int level = 1; level <= depth; level++) {
            int x = Indent(level - 1) - Px(9);
            RECT guide = {x, box.top, x + 1, box.bottom};
            canvas.Fill(guide, look::Argb(255, look::Color(look::Role::Divider)));
        }
        int left = Indent(depth);
        bool foldable = row.field == -2 || (row.field == -1 && !part.children.empty());
        bool open = row.field == -2 ? envelopeOpen.count(row.part) > 0 : folded.count(row.part) == 0 || Filtering();
        if (foldable) {
            const look::AlphaMask& arrow = CachedIcon(open ? "chevron_down" : "chevron_right", Px(12));
            canvas.Mask(arrow, left - Px(15), box.top + (line - arrow.size) / 2, quiet);
        }
        UINT single = DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS;
        if (row.field == -2) {
            RECT words = {left, box.top, box.right - Px(8), box.top + line};
            canvas.Text(gen::words::StructureEnvelope, words, quiet, fonts.text, DT_LEFT | single);
            return;
        }
        if (row.field >= 0) {
            const structure::EnvelopeField& field = part.envelope[static_cast<size_t>(row.field)];
            RECT label = {left, box.top, left + Px(96), box.top + line};
            canvas.Text(Widen(field.label), label, quiet, fonts.text, DT_LEFT | single);
            RECT value = {label.right, box.top, box.right - Px(8), box.top + line};
            canvas.Text(Widen(field.value), value, ink, fonts.text, DT_LEFT | single);
            return;
        }
        // the chip and the type in its color
        COLORREF color = FamilyColor(part.family());
        RECT chip = {left, box.top + (line - Px(8)) / 2, left + Px(8), box.top + (line - Px(8)) / 2 + Px(8)};
        canvas.Fill(chip, look::Argb(255, color), Px(2));
        RECT type = {left + Px(14), box.top, narrow ? box.right - Px(110) : std::max<int>(left + Px(60), typeColumn - Px(8)), box.top + line};
        canvas.Text(Widen(part.type), type, color, fonts.text, DT_LEFT | single);
        // the encoding and the size with its bar
        std::wstring encoding = Widen(part.encoding), size = part.size >= 0 ? SizeText(part.size) : L"";
        int barWidth = Px(40);
        auto bar = [&](int x, int top) {
            if (part.size < 0 || part.multipart() || model.total <= 0) {
                return;
            }
            RECT track = {x, top - Px(2), x + barWidth, top + Px(2)};
            canvas.Fill(track, look::Argb(dark ? 40 : 28, color), Px(2));
            int filled = std::max(Px(2), static_cast<int>(barWidth * std::min(1.0, static_cast<double>(part.size) / static_cast<double>(model.total))));
            RECT used = {x, top - Px(2), x + filled, top + Px(2)};
            canvas.Fill(used, look::Argb(255, color), Px(2));
        };
        if (narrow) {
            // the size at the right of the first line, the encoding and the details on the second
            RECT sizeBox = {box.right - Px(60) - barWidth, box.top, box.right - Px(12) - barWidth, box.top + line};
            canvas.Text(size, sizeBox, ink, fonts.text, DT_RIGHT | single);
            bar(box.right - Px(6) - barWidth, box.top + line / 2);
            std::wstring second = encoding;
            if (!part.details.empty()) {
                second += (second.empty() ? L"" : L"  ·  ") + Widen(part.details);
            }
            RECT details = {left + Px(14), box.top + line - Px(4), box.right - Px(8), box.bottom - Px(4)};
            canvas.Text(second, details, quiet, fonts.text, DT_LEFT | single);
            return;
        }
        int x = typeColumn;
        RECT encodingBox = {x, box.top, x + Px(110), box.bottom};
        canvas.Text(encoding, encodingBox, ink, fonts.text, DT_LEFT | single);
        RECT sizeBox = {encodingBox.right, box.top, encodingBox.right + Px(64), box.bottom};
        canvas.Text(size, sizeBox, ink, fonts.text, DT_RIGHT | single);
        bar(sizeBox.right + Px(8), (box.top + box.bottom) / 2);
        RECT details = {sizeBox.right + Px(16) + barWidth, box.top, box.right - Px(8), box.bottom};
        canvas.Text(Widen(part.details), details, quiet, fonts.text, DT_LEFT | single);
    }

    void DrawWire(const DRAWITEMSTRUCT& item) {
        RECT box = item.rcItem;
        look::Canvas canvas(item.hDC, box, false, surfaceColor);
        if (item.itemID == static_cast<UINT>(-1) || item.itemID >= visual.size()) {
            return;
        }
        const VisualLine& row = visual[item.itemID];
        const structure::WireLine& line = wireLines[static_cast<size_t>(row.line)];
        bool dark = look::Dark();
        COLORREF quiet = Theme(gen::structure_colors::Nil), ink = look::Color(look::Role::Text);
        // the selected part's own lines lightly marked
        if (line.part == selected && selected >= 0) {
            RECT mark = {box.left + Px(2), box.top, box.right - Px(2), box.bottom};
            canvas.Fill(mark, look::fill::Hot(dark));
        }
        int gutterRight = box.left + Px(6) + gutter;
        if (line.part >= 0 && line.opens && row.first) {
            const structure::Part& part = model.parts[static_cast<size_t>(line.part)];
            RECT number = {box.left + Px(6), box.top, gutterRight, box.bottom};
            canvas.Text(Widen(part.number), number, quiet, fonts.mono, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
            if (!part.problems.empty()) {
                bool warning = std::any_of(part.problems.begin(), part.problems.end(), [](const structure::Problem& p) { return p.level == "warning"; });
                const look::AlphaMask& mark = CachedIcon(warning ? "warning" : "info", Px(14));
                canvas.Mask(mark, gutterRight + Px(3), box.top + (box.bottom - box.top - mark.size) / 2, warning ? Theme(gen::structure_colors::Problem) : quiet);
            }
        }
        // the end of a part: a faint rule at the gutter's edge
        if (line.closes && row.last) {
            RECT rule = {gutterRight - Px(10), box.bottom - Px(1), gutterRight + Px(2), box.bottom};
            canvas.Fill(rule, look::Argb(255, look::Color(look::Role::Divider)));
        }
        HDC dc = canvas.dc();
        SIZE one = {};
        HGDIOBJ old = SelectObject(dc, fonts.mono);
        GetTextExtentPoint32W(dc, L"0", 1, &one);
        SelectObject(dc, old);
        int x = WireLeft() + line.indent * one.cx * 2 + (row.first ? 0 : one.cx * 2);
        COLORREF bracketFill = look::Color(look::Role::Accent);
        double alpha = dark ? gen::structure_colors::Bracket.dark : gen::structure_colors::Bracket.light;
        for (const structure::Piece& piece : row.pieces) {
            std::wstring text = Widen(piece.text);
            HFONT font = piece.kind == Token::Hint ? hintFont : fonts.mono;
            HGDIOBJ previous = SelectObject(dc, font);
            SIZE extent = {};
            GetTextExtentPoint32W(dc, text.c_str(), static_cast<int>(text.size()), &extent);
            SelectObject(dc, previous);
            COLORREF color = ink;
            switch (piece.kind) {
                case Token::TypeString:
                    color = FamilyColor(piece.family);
                    break;
                case Token::Number:
                    color = Theme(gen::structure_colors::Number);
                    break;
                case Token::Nil:
                    color = Theme(gen::structure_colors::Nil);
                    break;
                case Token::Hint:
                    color = Theme(gen::structure_colors::Hint);
                    break;
                case Token::Bracket:
                case Token::String:
                case Token::Space:
                    break;
            }
            if (piece.bracketOf >= 0 && piece.bracketOf == selected) {
                RECT around = {x - Px(1), box.top + Px(1), x + extent.cx + Px(1), box.bottom - Px(1)};
                canvas.Fill(around, look::Argb(static_cast<int>(alpha * 255), bracketFill), Px(2));
            }
            RECT words = {x, box.top, x + extent.cx + Px(2), box.bottom};
            canvas.Text(text, words, color, font, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
            x += extent.cx;
        }
    }

    void DrawPicture(const DRAWITEMSTRUCT& item) {
        RECT box = item.rcItem;
        look::Canvas canvas(item.hDC, box, false, surfaceColor);
        if (!picture) {
            return;
        }
        // the picture at its size, larger by whole steps up to 8 times when it is small, smaller when it does not fit
        int width = box.right - box.left - Px(8), height = box.bottom - box.top - Px(8);
        double scale = std::min(static_cast<double>(width) / pictureSize.cx, static_cast<double>(height) / pictureSize.cy);
        scale = scale >= 1 ? std::min(8.0, std::floor(scale)) : scale;
        int w = std::max(1, static_cast<int>(pictureSize.cx * scale)), h = std::max(1, static_cast<int>(pictureSize.cy * scale));
        HDC source = CreateCompatibleDC(canvas.dc());
        HGDIOBJ old = SelectObject(source, picture);
        BLENDFUNCTION blend = {AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
        SetStretchBltMode(canvas.dc(), COLORONCOLOR);
        RECT frame = {box.left + Px(4) - 1, box.top + Px(4) - 1, box.left + Px(4) + w + 1, box.top + Px(4) + h + 1};
        canvas.Stroke(frame, look::Argb(255, look::Color(look::Role::Divider)));
        GdiAlphaBlend(canvas.dc(), box.left + Px(4), box.top + Px(4), w, h, source, 0, 0, pictureSize.cx, pictureSize.cy, blend);
        SelectObject(source, old);
        DeleteDC(source);
    }

    void Paint(HDC dc, const RECT& dirty) {
        RECT client;
        GetClientRect(host, &client);
        look::Canvas canvas(dc, dirty, false, look::Color(look::Role::Card));
        COLORREF line = look::Color(look::Role::Divider);
        // the bar's lower edge, the editor's surface, the line over the inspector
        RECT under = {client.left, barBox.bottom, client.right, barBox.bottom + 1};
        canvas.Fill(under, look::Argb(255, line));
        ui::FieldFrame(canvas, filter, host);
        if (editorBox.bottom > editorBox.top) {
            RECT top = {editorBox.left, editorBox.top, editorBox.right, editorBox.top + 1};
            canvas.Fill(top, look::Argb(255, line));
            canvas.Fill({editorBox.left, editorBox.top + 1, editorBox.right, editorBox.bottom}, look::Argb(255, surfaceColor));
        }
        if (splitBox.bottom > splitBox.top) {
            RECT split = {splitBox.left, splitBox.top + (splitBox.bottom - splitBox.top) / 2, splitBox.right, splitBox.top + (splitBox.bottom - splitBox.top) / 2 + 1};
            canvas.Fill(split, look::Argb(255, line));
            RECT grip = {(splitBox.left + splitBox.right) / 2 - Px(16), split.top - Px(1), (splitBox.left + splitBox.right) / 2 + Px(16), split.top + Px(2)};
            canvas.Fill(grip, look::Argb(255, look::Color(look::Role::GrayText)), Px(1));
        }
        if (inspectorBox.bottom > inspectorBox.top) {
            RECT area;
            GetWindowRect(IsWindowVisible(image) ? image : content, &area);
            MapWindowPoints(nullptr, host, reinterpret_cast<POINT*>(&area), 2);
            if (IsWindowVisible(content) || IsWindowVisible(image)) {
                InflateRect(&area, 1, 1);
                canvas.Fill(area, look::Argb(255, surfaceColor));
                canvas.Stroke(area, look::Argb(255, look::Color(look::Role::CardStroke)), Px(2));
            }
        }
    }

    LRESULT ControlColor(UINT message, HDC dc, HWND control) {
        bool onSurface = control == content || control == noMatch || message == WM_CTLCOLORLISTBOX;
        SetBkColor(dc, onSurface ? surfaceColor : look::Color(look::Role::Card));
        bool quiet = control == problems || control == info || control == noMatch;
        if (message == WM_CTLCOLOREDIT && control == filter) {
            SetBkColor(dc, look::Color(look::Role::Field));
            SetTextColor(dc, look::Color(look::Role::Text));
            return reinterpret_cast<LRESULT>(look::Brush(look::Role::Field));
        }
        SetTextColor(dc, quiet ? look::Color(look::Role::GrayText) : look::Color(look::Role::Text));
        return reinterpret_cast<LRESULT>(onSurface ? surface : look::Brush(look::Role::Card));
    }

    // ---- input ----

    bool Command(int id, int code) {
        switch (id) {
            case IDC_STRUCT_OUTLINE_TAB:
                SetMode(Mode::Outline);
                return true;
            case IDC_STRUCT_WIRE_TAB:
                SetMode(Mode::Wire);
                return true;
            case IDC_STRUCT_HEADERS_TAB:
                SetMode(Mode::Headers);
                return true;
            case IDC_STRUCT_HINTS:
                g_hints = SendMessageW(hints, BM_GETCHECK, 0, 0) == BST_CHECKED;
                RebuildWire();
                ShowWireSelection();
                return true;
            case IDC_STRUCT_EXPAND:
                FoldAll(false);
                return true;
            case IDC_STRUCT_COLLAPSE:
                FoldAll(true);
                return true;
            case IDC_STRUCT_COPY:
                CopyToClipboard(MainWindow(), Widen(model.bodystructure));
                return true;
            case IDC_STRUCT_FILTER:
                if (code == EN_CHANGE) {
                    Rebuild();
                    Layout();
                    ShowSelection();
                } else if (code == EN_SETFOCUS || code == EN_KILLFOCUS) {
                    InvalidateRect(host, nullptr, FALSE);
                }
                return true;
            case IDC_STRUCT_OUTLINE:
                if (code == LBN_SELCHANGE) {
                    int index = static_cast<int>(SendMessageW(outline, LB_GETCURSEL, 0, 0));
                    if (index >= 0 && static_cast<size_t>(index) < rows.size()) {
                        selected = rows[static_cast<size_t>(index)].part;
                        ShowSelection();
                    }
                } else if (code == LBN_SETFOCUS || code == LBN_KILLFOCUS) {
                    InvalidateRect(outline, nullptr, FALSE);
                }
                return true;
            case IDC_STRUCT_WIRE:
                if (code == LBN_SELCHANGE) {
                    int index = static_cast<int>(SendMessageW(wire, LB_GETCURSEL, 0, 0));
                    if (index >= 0 && static_cast<size_t>(index) < visual.size()) {
                        int part = wireLines[static_cast<size_t>(visual[static_cast<size_t>(index)].line)].part;
                        if (part >= 0 && part != selected) {
                            selected = part;
                            ShowSelection();
                        }
                        InvalidateRect(wire, nullptr, FALSE);
                    }
                }
                return true;
            case IDC_STRUCT_INSPECTOR_CLOSE:
                OpenInspector(false);
                return true;
            case IDC_STRUCT_COMMAND_COPY:
                CopyToClipboard(MainWindow(), GetWindowString(command));
                return true;
            case IDC_STRUCT_RAW:
                SetDecoded(false);
                return true;
            case IDC_STRUCT_DECODED:
                SetDecoded(true);
                return true;
        }
        if (id >= IDC_STRUCT_FETCH_COPY && id < IDC_STRUCT_FETCH_COPY + 4) {
            CopyToClipboard(MainWindow(), GetWindowString(fetch[id - IDC_STRUCT_FETCH_COPY]));
            return true;
        }
        return false;
    }

    // the keys of the editor, the same on every platform; true when taken
    bool Key(HWND list, UINT key) {
        bool control = GetKeyState(VK_CONTROL) < 0;
        if (control && key == '1') {
            SetMode(Mode::Outline);
            return true;
        }
        if (control && key == '2') {
            SetMode(Mode::Wire);
            return true;
        }
        if (control && key == 'C') {
            CopySelected();
            return true;
        }
        if (control && key == 'F') {
            SetFocus(filter);
            SendMessageW(filter, EM_SETSEL, 0, -1);
            return true;
        }
        if (control || list == headers) {
            return false;
        }
        int index = static_cast<int>(SendMessageW(outline, LB_GETCURSEL, 0, 0));
        const OutlineRow* row = list == outline && index >= 0 && static_cast<size_t>(index) < rows.size() ? &rows[static_cast<size_t>(index)] : nullptr;
        switch (key) {
            case VK_UP:
            case VK_DOWN:
                if (list == outline) {
                    return false;  // the list box moves between its rows (the envelope's rows too)
                }
                Step(key == VK_UP ? -1 : 1);
                return true;
            case VK_LEFT:
                if (row && row->field == -2 && envelopeOpen.count(row->part)) {
                    ToggleEnvelope(row->part);
                } else if (selected >= 0 && Foldable(selected) && !folded.count(selected) && !model.parts[static_cast<size_t>(selected)].children.empty()) {
                    Fold(selected, true);
                } else if (selected >= 0 && model.parts[static_cast<size_t>(selected)].parent >= 0) {
                    Select(model.parts[static_cast<size_t>(selected)].parent);
                }
                return true;
            case VK_RIGHT:
                if (row && row->field == -2) {
                    if (!envelopeOpen.count(row->part)) {
                        ToggleEnvelope(row->part);
                    }
                } else if (selected >= 0 && folded.count(selected)) {
                    Fold(selected, false);
                } else if (selected >= 0 && !model.parts[static_cast<size_t>(selected)].children.empty()) {
                    Select(model.parts[static_cast<size_t>(selected)].children.front());
                }
                return true;
            case VK_RETURN:
                if (row && row->field == -2) {
                    ToggleEnvelope(row->part);
                } else {
                    OpenInspector(true);
                }
                return true;
        }
        return false;
    }

    // a click on a fold arrow of Outline folds; true when taken
    bool Click(HWND list, POINT at, bool twice) {
        if (list != outline && list != wire) {
            return false;
        }
        LRESULT hit = SendMessageW(list, LB_ITEMFROMPOINT, 0, MAKELPARAM(at.x, at.y));
        if (HIWORD(hit)) {
            return false;
        }
        int index = LOWORD(hit);
        if (list == outline && static_cast<size_t>(index) < rows.size()) {
            const OutlineRow& row = rows[static_cast<size_t>(index)];
            const structure::Part& part = model.parts[static_cast<size_t>(row.part)];
            int depth = row.field == -1 ? part.depth : part.depth + 1;
            int arrow = Indent(depth) - Px(16);
            bool onArrow = at.x >= arrow - Px(2) && at.x < arrow + Px(16);
            if (row.field == -2 && (onArrow || twice)) {
                ToggleEnvelope(row.part);
                return true;
            }
            if (row.field == -1 && !part.children.empty() && onArrow) {
                selected = row.part;
                Fold(row.part, !folded.count(row.part));
                return true;
            }
            if (twice && row.field == -1) {
                selected = row.part;
                OpenInspector(true);
                return true;
            }
        }
        if (list == wire && twice) {
            OpenInspector(true);
            return true;
        }
        return false;
    }
};

namespace {

LRESULT CALLBACK ListProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR data) {
    auto* v = reinterpret_cast<StructureEditor::Impl*>(data);
    switch (message) {
        case WM_GETDLGCODE:
            if (lParam) {
                auto* msg = reinterpret_cast<MSG*>(lParam);
                if (msg->message == WM_KEYDOWN && (msg->wParam == VK_RETURN || msg->wParam == VK_LEFT || msg->wParam == VK_RIGHT)) {
                    return DLGC_WANTALLKEYS;
                }
            }
            break;
        case WM_KEYDOWN:
            if (v->Key(hwnd, static_cast<UINT>(wParam))) {
                return 0;
            }
            break;
        case WM_CHAR:
            // the keys taken above make no beep
            if (wParam == VK_RETURN || (GetKeyState(VK_CONTROL) < 0 && wParam < 32)) {
                return 0;
            }
            break;
        case WM_LBUTTONDOWN:
        case WM_LBUTTONDBLCLK: {
            POINT at = {GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam)};
            SetFocus(hwnd);
            if (v->Click(hwnd, at, message == WM_LBUTTONDBLCLK)) {
                return 0;
            }
            break;
        }
    }
    return DefSubclassProc(hwnd, message, wParam, lParam);
}

LRESULT CALLBACK EditorProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam) {
    if (message == WM_NCCREATE) {
        auto* create = reinterpret_cast<CREATESTRUCTW*>(lParam);
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
        reinterpret_cast<StructureEditor::Impl*>(create->lpCreateParams)->host = hwnd;
    }
    auto* v = reinterpret_cast<StructureEditor::Impl*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (!v) {
        return DefWindowProcW(hwnd, message, wParam, lParam);
    }
    switch (message) {
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            PAINTSTRUCT paint;
            HDC dc = BeginPaint(hwnd, &paint);
            v->Paint(dc, paint.rcPaint);
            EndPaint(hwnd, &paint);
            return 0;
        }
        case WM_SIZE:
            v->Layout();
            return 0;
        case WM_CTLCOLORSTATIC:
        case WM_CTLCOLOREDIT:
        case WM_CTLCOLORBTN:
        case WM_CTLCOLORLISTBOX:
            return v->ControlColor(message, reinterpret_cast<HDC>(wParam), reinterpret_cast<HWND>(lParam));
        case WM_MEASUREITEM: {
            auto* item = reinterpret_cast<MEASUREITEMSTRUCT*>(lParam);
            if (item->CtlID == IDC_STRUCT_OUTLINE) {
                item->itemHeight = static_cast<UINT>(v->Px(28));
                return TRUE;
            }
            if (item->CtlID == IDC_STRUCT_WIRE) {
                item->itemHeight = static_cast<UINT>(v->Px(18));
                return TRUE;
            }
            break;
        }
        case WM_DRAWITEM: {
            auto* item = reinterpret_cast<DRAWITEMSTRUCT*>(lParam);
            if (ui::DrawButton(*item)) {
                return TRUE;
            }
            if (item->CtlID == IDC_STRUCT_OUTLINE) {
                v->DrawOutline(*item);
                return TRUE;
            }
            if (item->CtlID == IDC_STRUCT_WIRE) {
                v->DrawWire(*item);
                return TRUE;
            }
            if (item->CtlID == IDC_STRUCT_IMAGE) {
                v->DrawPicture(*item);
                return TRUE;
            }
            break;
        }
        case WM_NOTIFY: {
            auto* header = reinterpret_cast<NMHDR*>(lParam);
            if (header->code == NM_CUSTOMDRAW && header->hwndFrom == v->headers) {
                LRESULT result = 0;
                if (look::ListCustomDraw(v->headers, reinterpret_cast<NMLVCUSTOMDRAW*>(lParam), result)) {
                    return result;
                }
            }
            break;
        }
        case WM_COMMAND:
            if (v->Command(LOWORD(wParam), HIWORD(wParam))) {
                return 0;
            }
            break;
        case WM_SETCURSOR: {
            POINT at;
            GetCursorPos(&at);
            ScreenToClient(hwnd, &at);
            if (reinterpret_cast<HWND>(wParam) == hwnd && PtInRect(&v->splitBox, at)) {
                SetCursor(LoadCursorW(nullptr, IDC_SIZENS));
                return TRUE;
            }
            break;
        }
        case WM_LBUTTONDOWN: {
            POINT at = {GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam)};
            if (PtInRect(&v->splitBox, at)) {
                v->dragging = true;
                v->dragFrom = at.y;
                v->dragHeight = v->inspectorBox.bottom - v->inspectorBox.top;
                SetCapture(hwnd);
            }
            return 0;
        }
        case WM_MOUSEMOVE:
            if (v->dragging) {
                int height = v->dragHeight - (GET_Y_LPARAM(lParam) - v->dragFrom);
                g_inspectorHeight = MulDiv(std::max(v->Px(120), height), 96, static_cast<int>(v->fonts.dpi));
                v->Layout();
            }
            return 0;
        case WM_LBUTTONUP:
            if (v->dragging) {
                v->dragging = false;
                ReleaseCapture();
            }
            return 0;
    }
    return DefWindowProcW(hwnd, message, wParam, lParam);
}

}  // namespace

StructureEditor::StructureEditor() : impl_(std::make_unique<Impl>()) {
    impl_->owner = this;
}

StructureEditor::~StructureEditor() {
    if (impl_->picture) {
        DeleteObject(impl_->picture);
    }
    if (impl_->hintFont) {
        DeleteObject(impl_->hintFont);
    }
    if (impl_->surface) {
        DeleteObject(impl_->surface);
    }
    if (impl_->host && IsWindow(impl_->host)) {
        DestroyWindow(impl_->host);
    }
}

void StructureEditor::Create(HWND parent, const Fonts& fonts) {
    impl_->fonts = fonts;
    impl_->Make(parent);
    impl_->SetFonts(fonts);
    impl_->UpdateBar();
}

void StructureEditor::SetFonts(const Fonts& fonts) {
    impl_->SetFonts(fonts);
    impl_->Layout();
}

HWND StructureEditor::hwnd() const {
    return impl_->host;
}

void StructureEditor::Place(const RECT& box, bool shown) {
    MoveWindow(impl_->host, box.left, box.top, std::max<int>(0, box.right - box.left), std::max<int>(0, box.bottom - box.top), TRUE);
    ShowWindow(impl_->host, shown ? SW_SHOWNA : SW_HIDE);
}

void StructureEditor::SetData(const json& result, const std::string& path, const std::string& account, bool outbox) {
    impl_->SetData(result, path, account, outbox);
    impl_->Layout();
}

void StructureEditor::Clear() {
    impl_->Clear();
}

void StructureEditor::ThemeChanged() {
    impl_->ThemeChanged();
}

void StructureEditor::Focus() {
    SetFocus(g_mode == Mode::Outline ? impl_->outline : g_mode == Mode::Wire ? impl_->wire : impl_->headers);
}

void StructureEditor::SelectFile(const std::wstring& filename, const std::wstring& type) {
    Impl& v = *impl_;
    if (v.model.parts.empty()) {
        v.pendingFile = filename;
        v.pendingType = type;
        return;
    }
    for (size_t i = 0; i < v.model.parts.size(); i++) {
        const structure::Part& part = v.model.parts[i];
        if (!filename.empty() && Widen(part.filename) == filename && (type.empty() || LowerW(Widen(part.type)) == LowerW(type))) {
            v.Select(static_cast<int>(i));
            return;
        }
    }
}

bool StructureEditor::TakeKey(const MSG& msg) {
    if (msg.message != WM_KEYDOWN || GetKeyState(VK_CONTROL) >= 0 || (msg.wParam != '1' && msg.wParam != '2')) {
        return false;
    }
    Impl& v = *impl_;
    HWND focus = GetFocus();
    if (!focus || !IsWindowVisible(v.host) || (focus != v.host && !IsChild(v.host, focus))) {
        return false;
    }
    v.SetMode(msg.wParam == '1' ? Mode::Outline : Mode::Wire);
    return true;
}
