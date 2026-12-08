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

// what lies under the editor: nothing, the inspector of the selected part or the Problems list
enum class Bottom { None, Inspector, Problems };

// what is remembered while the app runs: the mode, the hints, the height of what lies under the editor and what it is
Mode g_mode = Mode::Outline;
bool g_hints = true;
int g_inspectorHeight = 0;  // 96 DPI pixels, 0 for the default
Bottom g_bottom = Bottom::None;

// the placeholder of the filter (its tooltip has the table's longer words)
const wchar_t* kFilterPlaceholder = L"Filter parts";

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

// a problem in words, its detail after a colon (the sidecar's)
std::wstring ProblemText(const structure::Problem& problem) {
    return Widen(problem.text);
}

std::wstring LowerW(std::wstring text) {
    std::transform(text.begin(), text.end(), text.begin(), towlower);
    return text;
}

std::vector<uint8_t> Base64(const std::string& text) {
    std::vector<uint8_t> out;
    int value = 0, bits = -8;
    for (char c : text) {
        int digit = c >= 'A' && c <= 'Z'   ? c - 'A'
                    : c >= 'a' && c <= 'z' ? c - 'a' + 26
                    : c >= '0' && c <= '9' ? c - '0' + 52
                    : c == '+'             ? 62
                    : c == '/'             ? 63
                                           : -1;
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
        FAILED(decoder->GetFrame(0, frame.GetAddressOf())) || FAILED(frame->GetSize(&width, &height)) || width == 0 || height == 0 || width > 8192 ||
        height > 8192 || FAILED(wic->CreateFormatConverter(converter.GetAddressOf())) ||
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

// the Headers tab: the header fields in their order, in a list view (Name, Value)
HWND MakeHeadersList(HWND parent, int id, UINT dpi) {
    HWND list = CreateWindowExW(0, WC_LISTVIEWW, L"Headers", WS_CHILD | WS_TABSTOP | LVS_REPORT | LVS_SHOWSELALWAYS | LVS_SINGLESEL | LVS_NOSORTHEADER, 0, 0, 0,
                                0, parent, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
    ListView_SetExtendedListViewStyle(list, LVS_EX_FULLROWSELECT | LVS_EX_DOUBLEBUFFER | LVS_EX_LABELTIP);
    const wchar_t* titles[] = {L"Name", L"Value"};
    int widths[] = {150, 400};
    for (int i = 0; i < 2; i++) {
        LVCOLUMNW column = {};
        column.mask = LVCF_TEXT | LVCF_WIDTH | LVCF_FMT;
        column.fmt = LVCFMT_LEFT;
        column.cx = look::Scale(widths[i], dpi);
        column.pszText = const_cast<wchar_t*>(titles[i]);
        ListView_InsertColumn(list, i, &column);
    }
    return list;
}

// a row of Outline: a part, the Envelope heading of an embedded message, or one of its fields
struct OutlineRow {
    int part = -1;
    int field = -1;  // -1: the part's row, -2: the Envelope heading, else the index of the envelope field
};

// a piece of Wire as it is drawn: its words (a literal's CRLF as a mark), its kind and color, and the part whose own
// bracket it is (the pair highlighted around the selection), else -1
struct Drawn {
    std::wstring text;
    Token kind = Token::Space;
    Family family = Family::Multipart;
    int bracketOf = -1;
};

// a laid out row of Wire: the pieces of one of the sidecar's lines that fit the width
struct VisualLine {
    int line = -1;
    std::vector<Drawn> pieces;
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
    HWND info = nullptr, content = nullptr, image = nullptr, problemList = nullptr, problemRows = nullptr;
    // the rows of the Problems list: a part and the index of its problem
    std::vector<std::pair<int, int>> problemEntries;
    // the widths of Outline's encoding and size columns, from the longest of the message
    int encodingWidth = 0, sizeWidth = 0;

    structure::Model model;
    std::string path, account;
    bool outbox = false;
    std::set<int> folded;        // parts folded
    std::set<int> envelopeOpen;  // embedded messages with their envelope unfolded
    std::vector<OutlineRow> rows;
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
    int outlineWidth = -1;  // the width Outline's rows were measured for
    std::wstring pendingFile, pendingType;

    int Px(int pixels) const { return look::Scale(pixels, fonts.dpi); }

    // ---- making ----

    HWND Button(const std::wstring& text, int id, look::ButtonKind kind = look::ButtonKind::Standard) {
        HWND button = ui::Button(host, text, id, kind);
        return button;
    }

    HWND List(int id, const wchar_t* name, DWORD drawing = LBS_OWNERDRAWFIXED) {
        HWND list = CreateWindowExW(0, L"LISTBOX", name,
                                    WS_CHILD | WS_TABSTOP | WS_VSCROLL | drawing | LBS_HASSTRINGS | LBS_NOTIFY | LBS_NOINTEGRALHEIGHT | LBS_WANTKEYBOARDINPUT,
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
        copy = ui::IconButton(host, "copy", gen::words::CopyBodystructure, IDC_STRUCT_COPY);
        filter = ui::Field(host, IDC_STRUCT_FILTER);
        ui::SearchField(filter, kFilterPlaceholder);
        ui::Tip(filter, gen::words::StructureFilter);
        SetWindowTextW(filter, L"");
        problems = Button(gen::words::ProblemsNone, IDC_STRUCT_PROBLEMS, look::ButtonKind::Subtle);
        ui::Tip(problems, gen::words::ShowProblems);
        // rows of their own heights: in a narrow pane the details wrap on the second line
        outline = List(IDC_STRUCT_OUTLINE, gen::words::StructureOutline, LBS_OWNERDRAWVARIABLE);
        wire = List(IDC_STRUCT_WIRE, gen::words::StructureWire);
        headers = MakeHeadersList(host, IDC_MSG_HEADERS, fonts.dpi);
        SetWindowSubclass(headers, ListProc, IDC_MSG_HEADERS, reinterpret_cast<DWORD_PTR>(this));
        noMatch = ui::Label(host, gen::words::StructureNoMatch, IDC_STRUCT_NO_MATCH, SS_CENTER);
        // drawn here: the number dim, the type in its color, the details
        title = ui::Label(host, L"", IDC_STRUCT_INSPECTOR_TITLE, SS_OWNERDRAW | SS_NOPREFIX);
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
        content = CreateWindowExW(0, L"EDIT", L"",
                                  WS_CHILD | WS_TABSTOP | WS_VSCROLL | WS_HSCROLL | ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL | ES_AUTOHSCROLL, 0, 0, 0, 0,
                                  host, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_STRUCT_CONTENT)), instance, nullptr);
        SendMessageW(content, EM_SETLIMITTEXT, 0, 0);
        image = CreateWindowExW(0, L"STATIC", L"", WS_CHILD | SS_OWNERDRAW, 0, 0, 0, 0, host, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_STRUCT_IMAGE)),
                                instance, nullptr);
        problemList = ui::Label(host, L"", IDC_STRUCT_PROBLEM_LIST, SS_LEFT | SS_NOPREFIX);
        problemRows = List(IDC_STRUCT_PROBLEM_ROWS, gen::words::StructureProblemsTitle);
        AccessibleGroup(host, gen::words::ViewStructure);
        // the segmented controls' items are page tabs; which is selected is told as it changes (UpdateBar)
        for (HWND tab : {outlineTab, wireTab, headersTab, raw, decoded}) {
            AccessibleTab(tab);
        }
        // the lists' names for screen readers (a list box takes none from its window's words)
        AccessibleName(outline, gen::words::StructureOutline);
        AccessibleName(wire, gen::words::StructureWire);
        AccessibleName(headers, gen::words::StructureHeaders);
        AccessibleName(problemRows, gen::words::StructureProblemsTitle);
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
        for (HWND window : {outlineTab, wireTab, headersTab, hints, expand, collapse, copy, filter, problems, headers, noMatch, close, command, raw, decoded,
                            info, problemList, commandCopy}) {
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
        MeasureCharacter();
        UpdateRowHeights();
    }

    void ThemeChanged() {
        MeasureCharacter();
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
        // Outline's rows are measured as they are added (OutlineRowHeight)
        int top = static_cast<int>(SendMessageW(outline, LB_GETTOPINDEX, 0, 0));
        RebuildOutline();
        SendMessageW(outline, LB_SETTOPINDEX, top, 0);
        SyncRows();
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
        // the content of the message before goes, and so does a reply for it still on its way
        loadedFor.clear();
        request++;
        ClearContent();
        // the gutter fits the longest section number
        gutter = Px(24);
        HDC dc = GetDC(host);
        for (const structure::Part& part : model.parts) {
            gutter = std::max(gutter, look::TextWidth(dc, fonts.mono, Widen(part.number)) + Px(6));
        }
        ReleaseDC(host, dc);
        IndexWire();
        FillHeaders(result);
        SetWindowTextW(problems, ProblemCountText().c_str());
        FillProblems();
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

    // "2 warnings, 1 info", or No problems
    std::wstring ProblemCountText() const {
        int warnings = model.warnings, infos = model.infos;
        auto count = [](int n, const wchar_t* one, const wchar_t* many) { return n == 1 ? std::wstring(one) : Words(many, {{L"{n}", std::to_wstring(n)}}); };
        std::wstring text;
        if (warnings) {
            text = count(warnings, gen::words::ProblemsWarningOne, gen::words::ProblemsWarnings);
        }
        if (infos) {
            text += (text.empty() ? L"" : L", ") + count(infos, gen::words::ProblemsInfoOne, gen::words::ProblemsInfos);
        }
        return text.empty() ? gen::words::ProblemsNone : text;
    }

    // the Problems list: a row per problem of the message, in tree order
    void FillProblems() {
        problemEntries.clear();
        SendMessageW(problemRows, LB_RESETCONTENT, 0, 0);
        for (size_t i = 0; i < model.parts.size(); i++) {
            const structure::Part& part = model.parts[i];
            for (size_t p = 0; p < part.problems.size(); p++) {
                problemEntries.push_back({static_cast<int>(i), static_cast<int>(p)});
                const structure::Problem& problem = part.problems[p];
                std::wstring words = (part.number.empty() ? std::wstring(gen::words::MessageBody) : Widen(part.number)) + L", " +
                                     (problem.level == "warning" ? gen::words::ProblemWarning : gen::words::ProblemInfo) + L", " + ProblemText(problem);
                SendMessageW(problemRows, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(words.c_str()));
            }
        }
        EnableWindow(problems, !problemEntries.empty());
        if (problemEntries.empty() && g_bottom == Bottom::Problems) {
            g_bottom = Bottom::None;
        }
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

    // the rows again after a fold or the filter: Outline's, and Wire laid out from the sidecar's lines
    void Rebuild() {
        RebuildOutline();
        LayoutWire();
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
                // every field of the envelope, NIL ones too
                if (envelopeOpen.count(static_cast<int>(i))) {
                    for (size_t f = 0; f < part.envelope.size(); f++) {
                        rows.push_back({static_cast<int>(i), static_cast<int>(f)});
                    }
                }
            }
        }
        // the type column: as far right as the deepest type needs, at most half the width
        // and the encoding and size columns as wide as their longest words, so they are never cut short
        HDC dc = GetDC(host);
        int widest = 0;
        encodingWidth = Px(40);
        sizeWidth = Px(40);
        for (const OutlineRow& row : rows) {
            if (row.field == -1) {
                const structure::Part& part = model.parts[static_cast<size_t>(row.part)];
                widest = std::max(widest, Indent(part.depth) + Px(14) + look::TextWidth(dc, fonts.text, Widen(part.type)));
                encodingWidth = std::max(encodingWidth, look::TextWidth(dc, fonts.text, Widen(part.encoding)) + Px(12));
                if (part.size >= 0) {
                    sizeWidth = std::max(sizeWidth, look::TextWidth(dc, fonts.text, SizeText(part.size)) + Px(4));
                }
            }
        }
        ReleaseDC(host, dc);
        RECT client;
        GetClientRect(outline, &client);
        int fixed = encodingWidth + sizeWidth + Px(64) + Px(80);
        typeColumn = std::min<int>(widest + Px(16), std::max<int>(Px(160), client.right - client.left - fixed));
        SendMessageW(outline, WM_SETREDRAW, FALSE, 0);
        SendMessageW(outline, LB_RESETCONTENT, 0, 0);
        for (const OutlineRow& row : rows) {
            const structure::Part& part = model.parts[static_cast<size_t>(row.part)];
            std::wstring text;
            if (row.field == -1) {
                text = Widen(part.label);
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

    // the gutter's columns, the same in Outline and Wire: the section number right-aligned, the problem mark (14
    // pixels in a 16 pixel column) and the fold chevron (12 pixels in a 16 pixel column) at the gutter's right; the
    // content after it, a level 16 pixels in
    int GlyphX() const { return Px(6) + gutter + Px(4); }
    int ChevronX() const { return GlyphX() + Px(16); }
    int ContentLeft() const { return ChevronX() + Px(16) + Px(6); }
    int Indent(int depth) const { return ContentLeft() + depth * Px(16); }

    // the sidecar's Wire lines of each part: its opening and its closing line
    void IndexWire() {
        partStart.assign(model.parts.size(), -1);
        partEnd.assign(model.parts.size(), -1);
        for (size_t i = 0; i < model.wireLines.size(); i++) {
            int part = model.wireLines[i].part;
            if (part < 0) {
                continue;
            }
            if (model.wireLines[i].opens && partStart[static_cast<size_t>(part)] < 0) {
                partStart[static_cast<size_t>(part)] = static_cast<int>(i);
            }
            if (model.wireLines[i].closes) {
                partEnd[static_cast<size_t>(part)] = static_cast<int>(i);
            }
        }
    }

    // the width of a character of the monospace font, measured when the fonts or the look change
    int charWidth = 8;
    void MeasureCharacter() {
        if (!host || !fonts.mono) {
            return;
        }
        HDC dc = GetDC(host);
        HGDIOBJ old = SelectObject(dc, fonts.mono);
        SIZE one = {};
        GetTextExtentPoint32W(dc, L"0", 1, &one);
        SelectObject(dc, old);
        ReleaseDC(host, dc);
        charWidth = std::max<int>(1, one.cx);
    }
    int Character() const { return charWidth; }

    // a line's pieces as units that never break: a hint with its value, a string, a number, a list of a value (unless
    // it is longer than a row); the spaces between units are where a line may wrap
    struct Unit {
        std::vector<Drawn> pieces;
        int length = 0;
    };

    static std::vector<Unit> Units(const std::vector<Drawn>& pieces) {
        std::vector<Unit> units(1);
        int depth = 0;  // inside a value's list
        bool afterHint = false;
        for (const Drawn& piece : pieces) {
            if (piece.kind == Token::Space) {
                if (depth == 0 && !afterHint && !units.back().pieces.empty()) {
                    units.emplace_back();
                    continue;
                }
            }
            if (piece.kind == Token::Bracket && piece.bracketOf < 0) {
                depth += piece.text == L"(" ? 1 : -1;
            }
            afterHint = piece.kind == Token::Hint;
            units.back().pieces.push_back(piece);
            units.back().length += static_cast<int>(piece.text.size());
        }
        if (units.back().pieces.empty()) {
            units.pop_back();
        }
        return units;
    }

    // the lines of Wire laid out in the list's width: a folded part is its first line and "…)"; a long line wraps only
    // between units and goes on one character in, under the first token after its bracket
    void LayoutWire() {
        visual.clear();
        RECT client;
        GetClientRect(wire, &client);
        int room = std::max<int>(Px(120), client.right - client.left - WireLeft() - Px(8));
        std::vector<bool> shown = ShownParts();
        int character = Character();
        int indentWidth = character * 2;
        for (size_t i = 0; i < model.wireLines.size(); i++) {
            const structure::WireLine& line = model.wireLines[i];
            int part = line.part;
            // a part the filter leaves out, or a line between the opening and the closing line of a folded part
            bool hidden = part >= 0 && !shown[static_cast<size_t>(part)];
            if (!Filtering()) {
                for (int at = part; at >= 0 && !hidden; at = model.parts[static_cast<size_t>(at)].parent) {
                    hidden = folded.count(at) > 0 && static_cast<int>(i) > partStart[static_cast<size_t>(at)] &&
                             static_cast<int>(i) < partEnd[static_cast<size_t>(at)];
                }
            }
            if (hidden) {
                continue;
            }
            // the pieces to draw: without the hints when they are off, a literal's CRLF as a mark, the part's own
            // brackets (the first on its opening line, the last on its closing line) marked
            std::vector<Drawn> pieces;
            int firstBracket = -1, lastBracket = -1;
            for (size_t k = 0; k < line.pieces.size(); k++) {
                if (line.pieces[k].kind == Token::Bracket) {
                    firstBracket = firstBracket < 0 ? static_cast<int>(k) : firstBracket;
                    lastBracket = static_cast<int>(k);
                }
            }
            for (size_t k = 0; k < line.pieces.size(); k++) {
                const structure::Piece& piece = line.pieces[k];
                if (piece.kind == Token::Hint && !g_hints) {
                    continue;
                }
                std::wstring text = Widen(piece.text);
                for (size_t at = text.find(L"\r\n"); at != std::wstring::npos; at = text.find(L"\r\n", at)) {
                    text.replace(at, 2, L"\u21B5");
                }
                bool own = (line.opens && static_cast<int>(k) == firstBracket) || (line.closes && static_cast<int>(k) == lastBracket);
                pieces.push_back({text, piece.kind, piece.family, own ? part : -1});
            }
            // a folded part: its opening line ends in a mark that more lies folded
            if (part >= 0 && line.opens && !line.closes && folded.count(part) && !Filtering()) {
                pieces.push_back({L" ", Token::Space});
                pieces.push_back({L"\u2026", Token::Nil});
            }
            int columns = std::max(12, (room - line.indent * indentWidth) / character);
            VisualLine row;
            row.line = static_cast<int>(i);
            int used = 0;
            auto flush = [&]() {
                row.last = false;
                visual.push_back(row);
                row = VisualLine();
                row.line = static_cast<int>(i);
                row.first = false;
                used = 1;
            };
            auto add = [&](const Unit& unit) {
                bool start = row.pieces.empty();
                if (!start) {
                    row.pieces.push_back({L" ", Token::Space});
                    used++;
                }
                for (const Drawn& piece : unit.pieces) {
                    row.pieces.push_back(piece);
                }
                used += unit.length;
            };
            for (const Unit& unit : Units(pieces)) {
                int need = unit.length + (row.pieces.empty() ? 0 : 1);
                if (used + need <= columns || row.pieces.empty()) {
                    if (used + need <= columns || unit.length <= columns - 1) {
                        add(unit);
                        continue;
                    }
                } else if (unit.length <= columns - 1) {
                    flush();
                    add(unit);
                    continue;
                }
                // a list longer than a row: broken between its own items, never inside a token
                if (!row.pieces.empty()) {
                    flush();
                }
                Unit token;
                auto place = [&]() {
                    if (token.pieces.empty()) {
                        return;
                    }
                    if (!row.pieces.empty() && used + 1 + token.length > columns) {
                        flush();
                    }
                    add(token);
                    token = Unit();
                };
                bool afterHint = false;
                for (const Drawn& piece : unit.pieces) {
                    // a hint stays with its value: the space after it is no place to break
                    if (piece.kind == Token::Space && !afterHint) {
                        place();
                        continue;
                    }
                    afterHint = piece.kind == Token::Hint;
                    token.pieces.push_back(piece);
                    token.length += static_cast<int>(piece.text.size());
                }
                place();
            }
            row.last = true;
            visual.push_back(row);
        }
        SendMessageW(wire, WM_SETREDRAW, FALSE, 0);
        SendMessageW(wire, LB_RESETCONTENT, 0, 0);
        for (const VisualLine& row : visual) {
            // what screen readers read: the row without its hints, one space between tokens
            std::wstring words;
            for (const Drawn& piece : row.pieces) {
                if (piece.kind == Token::Hint || (piece.kind == Token::Space && (words.empty() || words.back() == L' ' || words.back() == L'('))) {
                    continue;
                }
                words += piece.text;
            }
            SendMessageW(wire, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(words.c_str()));
        }
        SendMessageW(wire, WM_SETREDRAW, TRUE, 0);
        InvalidateRect(wire, nullptr, TRUE);
    }

    int WireLeft() const { return ContentLeft() + Px(4); }

    // where the details start in a wide Outline: after the encoding, the size and its bar
    int DetailsLeft() const { return typeColumn + encodingWidth + sizeWidth + Px(8) + Px(40) + Px(16); }

    // the height of words wrapped at a width
    int WrappedHeight(const std::wstring& words, int width) const {
        if (words.empty()) {
            return 0;
        }
        HDC dc = GetDC(outline);
        HGDIOBJ old = SelectObject(dc, fonts.text);
        RECT text = {0, 0, width, 0};
        DrawTextW(dc, words.c_str(), static_cast<int>(words.size()), &text, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
        SelectObject(dc, old);
        ReleaseDC(outline, dc);
        return text.bottom - text.top;
    }

    // the second line of a part's row in a narrow pane: the encoding and the details
    std::wstring SecondLine(const structure::Part& part) const {
        std::wstring second = Widen(part.encoding);
        if (!part.details.empty()) {
            second += (second.empty() ? L"" : L"  ·  ") + Widen(part.details);
        }
        return second;
    }

    // the height of a row of Outline: one line, or in a narrow pane the type and size, then the details wrapped
    int OutlineRowHeight(UINT index) const {
        if (index >= rows.size()) {
            return Px(28);
        }
        const OutlineRow& row = rows[index];
        if (!narrow) {
            // one line, and more when the details wrap in their column
            if (row.field != -1) {
                return Px(28);
            }
            const structure::Part& part = model.parts[static_cast<size_t>(row.part)];
            RECT client;
            GetClientRect(outline, &client);
            int height = WrappedHeight(Widen(part.details), std::max<int>(Px(60), client.right - Px(8) - DetailsLeft()));
            return std::max(Px(28), height + Px(10));
        }
        if (row.field != -1) {
            return Px(26);
        }
        const structure::Part& part = model.parts[static_cast<size_t>(row.part)];
        RECT client;
        GetClientRect(outline, &client);
        int width = std::max<int>(Px(80), client.right - Indent(part.depth) - Px(14) - Px(8));
        HDC dc = GetDC(outline);
        HGDIOBJ old = SelectObject(dc, fonts.text);
        RECT text = {0, 0, width, 0};
        std::wstring second = SecondLine(part);
        DrawTextW(dc, second.c_str(), static_cast<int>(second.size()), &text, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX);
        SelectObject(dc, old);
        ReleaseDC(outline, dc);
        return Px(22) + (second.empty() ? 0 : text.bottom - text.top) + Px(8);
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

    const structure::Part* Selected() const {
        return selected >= 0 && static_cast<size_t>(selected) < model.parts.size() ? &model.parts[static_cast<size_t>(selected)] : nullptr;
    }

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
            // a fold that hides the selected part selects the folded one (the inspector follows); unfolding leaves
            // the selection where it is
            if (selected > part && selected < model.parts[static_cast<size_t>(part)].end) {
                selected = part;
            }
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
            // past the 1 MB of slices: the part's lines without their hints, which give its BODYSTRUCTURE
            for (int i = partStart[static_cast<size_t>(selected)];
                 i <= std::max(partStart[static_cast<size_t>(selected)], partEnd[static_cast<size_t>(selected)]); i++) {
                for (const structure::Piece& piece : model.wireLines[static_cast<size_t>(i)].pieces) {
                    text += piece.kind == structure::Token::Hint ? std::string() : piece.text;
                }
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
        g_bottom = open ? Bottom::Inspector : Bottom::None;
        Layout();
        if (open) {
            UpdateInspector();
        }
    }

    // the Problems list under the editor, or not
    void OpenProblems(bool open) {
        g_bottom = open && !problemEntries.empty() ? Bottom::Problems : Bottom::None;
        Layout();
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
                               (part->details.empty() ? L"" : L" " + Widen(part->details));
        SetWindowTextW(title, heading.c_str());
        InvalidateRect(title, nullptr, FALSE);
        for (int i = 0; i < 4; i++) {
            bool has = static_cast<size_t>(i) < part->fetch.size();
            SetWindowTextW(fetch[i], has ? Widen(part->fetch[static_cast<size_t>(i)]).c_str() : L"");
        }
        SetWindowTextW(command, Widen(part->command).c_str());
        std::wstring list;
        for (const structure::Problem& problem : part->problems) {
            list += (list.empty() ? L"" : L"\n") + std::wstring(problem.level == "warning" ? gen::words::ProblemWarning : gen::words::ProblemInfo) + L": " +
                    ProblemText(problem);
        }
        SetWindowTextW(problemList, list.c_str());
        Layout();
        if (g_bottom == Bottom::Inspector) {
            LoadContent();
        }
    }

    void LoadContent() {
        const structure::Part* part = Selected();
        if (!part) {
            return;
        }
        // keyed by the message and the part: the top part of every message is TEXT
        std::string key = path + "|" + std::to_string(model.uid) + "|" + part->section + (showDecoded ? "|d" : "|r");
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
        // the sidecar's caption (BINARY[1.2.2], 70 bytes, image/png), and a picture's size
        std::wstring note = JsonText(result, "caption");
        if (result.value("truncated", false)) {
            note += L", " + std::wstring(gen::words::PartTruncated);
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
                note += L", " +
                        Words(gen::words::InspectorImageSize, {{L"{width}", std::to_wstring(pictureSize.cx)}, {L"{height}", std::to_wstring(pictureSize.cy)}});
            } else {
                note += L", the picture could not be read";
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
            note += L", " + Widen(result.value("charset", std::string()));
        } else if (kind == "hex") {
            std::wstring lines;
            for (const json& row : result.value("rows", json::array())) {
                lines += JsonText(row, "line") + L"\r\n";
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

    // the segmented controls (Outline, Wire, Headers and Raw, Decoded): the selected item's words semibold over a
    // 3 pixel accent line (Paint)
    void UpdateBar() {
        auto segment = [&](HWND button, bool on) {
            SendMessageW(button, WM_SETFONT, reinterpret_cast<WPARAM>(on ? fonts.semibold : fonts.text), FALSE);
            AccessibleSelected(button, on);
            InvalidateRect(button, nullptr, FALSE);
        };
        segment(outlineTab, g_mode == Mode::Outline);
        segment(wireTab, g_mode == Mode::Wire);
        segment(headersTab, g_mode == Mode::Headers);
        segment(raw, !showDecoded);
        segment(decoded, showDecoded);
        if (host) {
            InvalidateRect(host, nullptr, FALSE);
        }
    }

    HWND SelectedTab() const { return g_mode == Mode::Outline ? outlineTab : g_mode == Mode::Wire ? wireTab : headersTab; }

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
            // narrow: icons in the style of Copy BODYSTRUCTURE's (a toolbar's, no face of their own)
            ui::SetIcon(expand, narrow ? "expand_all" : nullptr, gen::words::ExpandAll);
            ui::SetIcon(collapse, narrow ? "collapse_all" : nullptr, gen::words::CollapseAll);
            ui::SetButtonKind(expand, narrow ? look::ButtonKind::Subtle : look::ButtonKind::Standard);
            ui::SetButtonKind(collapse, narrow ? look::ButtonKind::Subtle : look::ButtonKind::Standard);
        }
        int buttonHeight = ui::ButtonHeight(fonts.dpi), ring = ui::RingSpace(fonts.dpi);
        HDWP moves = BeginDeferWindowPos(40);
        auto place = [&](HWND window, int x, int y, int w, int h, bool shown) {
            moves = DeferWindowPos(moves, window, nullptr, x, y, std::max(0, w), std::max(0, h),
                                   SWP_NOZORDER | SWP_NOACTIVATE | (shown ? SWP_SHOWWINDOW : SWP_HIDEWINDOW));
        };
        // the bar: the modes as a segmented control at the left, the actions at the right. The tabs' faces, the filter's
        // frame and the reading pane's switcher above start on one inset, 16 pixels from the pane's edge (the editor lies
        // 1 pixel in from it)
        int inset = Px(16) - 1;
        int y = Px(6);
        int x = inset - ring;
        for (HWND tab : {outlineTab, wireTab, headersTab}) {
            int w = ui::ButtonWidth(tab);
            place(tab, x, y, w, buttonHeight, true);
            x += w - ring * 2;
        }
        x += ring * 2;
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
        bool hintsShown = g_mode == Mode::Wire && right - hintsWidth - Px(8) > x;
        place(hints, right - hintsWidth - Px(8), y + (buttonHeight - Px(32)) / 2, hintsWidth, Px(32), hintsShown);
        barBox = {0, 0, width, y + buttonHeight + Px(2)};
        y = barBox.bottom + Px(2);
        // the second row: the filter and the count of problems, which opens the Problems list
        int fieldHeight = Px(20);
        int filterWidth = std::min(Px(220), std::max(Px(120), width / 2 - Px(24)));
        place(filter, inset + Px(8), y + Px(8), filterWidth, fieldHeight, tree);
        int countWidth = CountWidth();
        place(problems, inset + Px(8) + filterWidth + Px(16), y + Px(8) + fieldHeight / 2 - buttonHeight / 2, countWidth, buttonHeight, tree);
        y += tree ? fieldHeight + Px(20) : 0;
        // what lies under the editor, under a line that sizes it: the inspector or the Problems list
        int bottom = client.bottom;
        bool lower = g_bottom != Bottom::None && tree;
        bool inspector = lower && g_bottom == Bottom::Inspector;
        int lowerHeight = 0;
        if (lower) {
            // at most 40 percent of the editor, and never so tall that fewer than four of Outline's rows show
            int wanted = g_inspectorHeight > 0 ? Px(g_inspectorHeight) : Px(240);
            int room = bottom - y;
            int most = std::min(room * 40 / 100, room - Px(6) - 4 * Px(28) - Px(2));
            lowerHeight = std::clamp(wanted, std::min(Px(120), std::max(0, most)), std::max(0, most));
        }
        editorBox = {0, y, width, bottom - lowerHeight - (lower ? Px(6) : 0)};
        splitBox = lower ? RECT{0, editorBox.bottom, width, editorBox.bottom + Px(6)} : RECT{};
        inspectorBox = lower ? RECT{0, splitBox.bottom, width, bottom} : RECT{};
        RECT view = {editorBox.left, editorBox.top + 1, editorBox.right, editorBox.bottom};
        place(outline, view.left, view.top, view.right - view.left, view.bottom - view.top, g_mode == Mode::Outline);
        place(wire, view.left, view.top, view.right - view.left, view.bottom - view.top, g_mode == Mode::Wire);
        place(headers, view.left, view.top, view.right - view.left, view.bottom - view.top, g_mode == Mode::Headers);
        place(noMatch, view.left, view.top + Px(24), view.right - view.left, Px(24), tree && Filtering() && rows.empty());
        // the Problems list: its heading drawn here, Close at its right
        bool problemsShown = lower && g_bottom == Bottom::Problems;
        place(problemRows, inspectorBox.left, inspectorBox.top + Px(40), inspectorBox.right - inspectorBox.left,
              inspectorBox.bottom - inspectorBox.top - Px(40), problemsShown);
        LayoutInspector(place, inspector, lower);
        EndDeferWindowPos(moves);
        ListView_SetColumnWidth(headers, 1,
                                std::max<int>(Px(200), view.right - view.left - ListView_GetColumnWidth(headers, 0) - GetSystemMetrics(SM_CXVSCROLL)));
        RECT outlineClient;
        GetClientRect(outline, &outlineClient);
        if (outlineClient.right != outlineWidth) {
            outlineWidth = outlineClient.right;
            UpdateRowHeights();
        }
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
            if (line >= 0 && model.wireLines[static_cast<size_t>(line)].part == selected && model.wireLines[static_cast<size_t>(line)].opens &&
                visual[i].first) {
                SendMessageW(wire, LB_SETCURSEL, i, 0);
                return;
            }
        }
        SendMessageW(wire, LB_SETCURSEL, static_cast<WPARAM>(-1), 0);
    }

    template <class Place>
    void LayoutInspector(Place& place, bool shown, bool lower) {
        RECT box = inspectorBox;
        int left = box.left + Px(14), right = box.right - Px(10), y = box.top + Px(8);
        int buttonHeight = ui::ButtonHeight(fonts.dpi), ring = ui::RingSpace(fonts.dpi);
        int iconWidth = ui::ButtonWidth(close);
        // Close closes the inspector and the Problems list alike
        place(close, right - iconWidth + ring, y - ring, iconWidth, buttonHeight, lower);
        place(title, left, y + Px(2), right - left - iconWidth - Px(8), Px(24), shown);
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
        // then Raw | Decoded as a segmented control with the caption of what was read at its right, then the content
        int rawWidth = ui::ButtonWidth(raw), decodedWidth = ui::ButtonWidth(decoded);
        place(raw, left - ring, y - ring, rawWidth, buttonHeight, shown && part);
        place(decoded, left - ring + rawWidth - ring * 2, y - ring, decodedWidth, buttonHeight, shown && part);
        int infoLeft = left + rawWidth + decodedWidth - ring * 4 + Px(14);
        place(info, infoLeft, y + (buttonHeight - Px(20)) / 2 - ring + Px(2), right - infoLeft, Px(20), shown && part);
        y += buttonHeight - ring + Px(2);
        y += Px(2);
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
            // the selection band 4 pixels in from the list's edges
            RECT pill = {box.left + Px(4), box.top + Px(1), box.right - Px(4), box.bottom - Px(1)};
            canvas.Fill(pill, look::fill::Selected(dark), Px(4));
            if (focused) {
                RECT mark = {pill.left, pill.top + Px(6), pill.left + Px(3), pill.bottom - Px(6)};
                canvas.Fill(mark, look::Argb(255, look::Color(look::Role::Accent)), Px(2));
            }
        }
        COLORREF quiet = Theme(gen::structure_colors::Nil), ink = look::Color(look::Role::Text);
        // the first line: where the gutter, the chip and the columns lie when a row grows
        int line = narrow ? Px(22) : Px(28);
        int depth = row.field == -1 ? part.depth : part.depth + 1;
        // the gutter: the number, the problem mark, the fold chevron
        if (row.field == -1) {
            RECT number = {box.left + Px(6), box.top, box.left + Px(6) + gutter, box.top + line};
            canvas.Text(Widen(part.number), number, quiet, fonts.mono, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
            DrawProblemMark(canvas, part, box.top, line);
        }
        bool foldable = row.field == -2 || (row.field == -1 && !part.children.empty());
        bool open = row.field == -2 ? envelopeOpen.count(row.part) > 0 : folded.count(row.part) == 0 || Filtering();
        if (foldable) {
            DrawChevron(canvas, open, box.top, line);
        }
        // the indent guides: a line per level the row is in, under the chip of that level's part
        for (int level = 1; level <= depth; level++) {
            int x = Indent(level - 1) + Px(4);
            RECT guide = {x, box.top, x + 1, box.bottom};
            canvas.Fill(guide, look::Argb(255, look::Color(look::Role::Divider)));
        }
        int left = Indent(depth);
        UINT single = DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS;
        if (row.field == -2) {
            RECT words = {left, box.top, box.right - Px(8), box.top + line};
            canvas.Text(gen::words::StructureEnvelope, words, quiet, fonts.text, DT_LEFT | single);
            return;
        }
        if (row.field >= 0) {
            // every field of the envelope, NIL in the NIL color
            const structure::EnvelopeField& field = part.envelope[static_cast<size_t>(row.field)];
            RECT label = {left, box.top, left + Px(96), box.top + line};
            canvas.Text(Widen(field.label), label, quiet, fonts.text, DT_LEFT | single);
            RECT value = {label.right, box.top, box.right - Px(8), box.top + line};
            if (field.nil) {
                canvas.Text(L"NIL", value, quiet, fonts.mono, DT_LEFT | single);
            } else {
                canvas.Text(Widen(field.value), value, ink, fonts.text, DT_LEFT | single);
            }
            return;
        }
        // the chip and the type in its color
        COLORREF color = FamilyColor(part.family());
        RECT chip = {left, box.top + (line - Px(8)) / 2, left + Px(8), box.top + (line - Px(8)) / 2 + Px(8)};
        canvas.Fill(chip, look::Argb(255, color), Px(2));
        // the size with its bar, never cut short: their room first, from the right in a narrow pane
        std::wstring encoding = Widen(part.encoding), size = part.size >= 0 ? SizeText(part.size) : L"";
        int barWidth = Px(40);
        auto bar = [&](int x, int top) {
            if (part.multipart() || model.total <= 0) {
                return;
            }
            RECT track = {x, top - Px(2), x + barWidth, top + Px(2)};
            canvas.Fill(track, look::Argb(dark ? 40 : 28, color), Px(2));
            int filled = std::max(Px(2), static_cast<int>(barWidth * std::clamp(part.share, 0.0, 1.0)));
            RECT used = {x, top - Px(2), x + filled, top + Px(2)};
            canvas.Fill(used, look::Argb(255, color), Px(2));
        };
        if (narrow) {
            // the size at the right of the first line, the encoding and the details on the second
            int barLeft = box.right - Px(8) - barWidth;
            RECT sizeBox = {barLeft - Px(8) - sizeWidth, box.top, barLeft - Px(8), box.top + line};
            canvas.Text(size, sizeBox, ink, fonts.text, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
            bar(barLeft, box.top + line / 2);
            RECT type = {left + Px(14), box.top, sizeBox.left - Px(8), box.top + line};
            canvas.Text(Widen(part.type), type, color, fonts.text, DT_LEFT | single);
            RECT details = {left + Px(14), box.top + line, box.right - Px(8), box.bottom};
            canvas.Text(SecondLine(part), details, quiet, fonts.text, DT_LEFT | DT_WORDBREAK | DT_NOPREFIX);
            return;
        }
        // the columns on the first line (28 pixels), the details wrapping in theirs, never cut short
        int first = Px(28);
        RECT type = {left + Px(14), box.top, std::max<int>(left + Px(60), typeColumn - Px(8)), box.top + first};
        canvas.Text(Widen(part.type), type, color, fonts.text, DT_LEFT | single);
        int x = typeColumn;
        RECT encodingBox = {x, box.top, x + encodingWidth, box.top + first};
        canvas.Text(encoding, encodingBox, ink, fonts.text, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
        RECT sizeBox = {encodingBox.right, box.top, encodingBox.right + sizeWidth, box.top + first};
        canvas.Text(size, sizeBox, ink, fonts.text, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
        bar(sizeBox.right + Px(8), box.top + first / 2);
        RECT details = {DetailsLeft(), box.top + Px(5), box.right - Px(8), box.bottom};
        canvas.Text(Widen(part.details), details, quiet, fonts.text, DT_LEFT | DT_WORDBREAK | DT_NOPREFIX);
    }

    // the problem mark of a part in the gutter: the warning one when any is a warning
    void DrawProblemMark(look::Canvas& canvas, const structure::Part& part, int top, int height) {
        if (part.problems.empty()) {
            return;
        }
        bool warning = std::any_of(part.problems.begin(), part.problems.end(), [](const structure::Problem& p) { return p.level == "warning"; });
        const look::AlphaMask& mark = CachedIcon(warning ? "warning" : "info", Px(14));
        canvas.Mask(mark, GlyphX() + (Px(16) - mark.size) / 2, top + (height - mark.size) / 2,
                    warning ? Theme(gen::structure_colors::Problem) : Theme(gen::structure_colors::Nil));
    }

    void DrawChevron(look::Canvas& canvas, bool open, int top, int height) {
        const look::AlphaMask& arrow = CachedIcon(open ? "chevron_down" : "chevron_right", Px(12));
        canvas.Mask(arrow, ChevronX() + (Px(16) - arrow.size) / 2, top + (height - arrow.size) / 2, Theme(gen::structure_colors::Nil));
    }

    void DrawWire(const DRAWITEMSTRUCT& item) {
        RECT box = item.rcItem;
        look::Canvas canvas(item.hDC, box, false, surfaceColor);
        if (item.itemID == static_cast<UINT>(-1) || item.itemID >= visual.size()) {
            return;
        }
        const VisualLine& row = visual[item.itemID];
        const structure::WireLine& line = model.wireLines[static_cast<size_t>(row.line)];
        bool dark = look::Dark();
        COLORREF quiet = Theme(gen::structure_colors::Nil), ink = look::Color(look::Role::Text);
        // the selected part's own lines lightly marked
        if (line.part == selected && selected >= 0) {
            RECT mark = {box.left + Px(2), box.top, box.right - Px(2), box.bottom};
            canvas.Fill(mark, look::fill::Hot(dark));
        }
        int height = box.bottom - box.top;
        if (line.part >= 0 && line.opens && row.first) {
            const structure::Part& part = model.parts[static_cast<size_t>(line.part)];
            RECT number = {box.left + Px(6), box.top, box.left + Px(6) + gutter, box.bottom};
            canvas.Text(Widen(part.number), number, quiet, fonts.mono, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
            DrawProblemMark(canvas, part, box.top, height);
            if (!part.children.empty()) {
                DrawChevron(canvas, !folded.count(line.part) || Filtering(), box.top, height);
            }
        }
        // the parts' extent: a 2 pixel bar on the gutter's edge, continuous, in the accent along the selected part's
        // lines from its opening to its closing line
        int edge = ContentLeft() - Px(4);
        bool inSelected = selected >= 0 && selected < static_cast<int>(partStart.size()) && row.line >= partStart[static_cast<size_t>(selected)] &&
                          row.line <= partEnd[static_cast<size_t>(selected)];
        RECT extent = {edge, box.top, edge + Px(2), box.bottom};
        canvas.Fill(extent, look::Argb(255, inSelected ? look::Color(look::Role::Accent) : look::Color(look::Role::Divider)));
        int character = Character();
        // the rows a line goes on on start under the first token after its bracket
        int x = WireLeft() + line.indent * character * 2 + (row.first ? 0 : character);
        COLORREF bracketFill = look::Color(look::Role::Accent);
        double alpha = dark ? gen::structure_colors::Bracket.dark : gen::structure_colors::Bracket.light;
        for (const Drawn& piece : row.pieces) {
            const std::wstring& text = piece.text;
            HFONT font = piece.kind == Token::Hint ? hintFont : fonts.mono;
            // monospace: a piece is as wide as its characters
            SIZE size = {static_cast<LONG>(text.size()) * character, 0};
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
                RECT around = {x - Px(1), box.top + Px(1), x + size.cx + Px(1), box.bottom - Px(1)};
                canvas.Fill(around, look::Argb(static_cast<int>(alpha * 255), bracketFill), Px(2));
            }
            RECT words = {x, box.top, x + size.cx + Px(2), box.bottom};
            canvas.Text(text, words, color, font, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
            x += size.cx;
        }
    }

    // the inspector's heading: the number, the type in its color, then the details
    void DrawTitle(const DRAWITEMSTRUCT& item) {
        RECT box = item.rcItem;
        look::Canvas canvas(item.hDC, box, false, look::Color(look::Role::Card));
        const structure::Part* part = Selected();
        UINT single = DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX;
        if (!part) {
            canvas.Text(gen::words::StructureNoPart, box, look::Color(look::Role::GrayText), fonts.text, single);
            return;
        }
        HDC dc = canvas.dc();
        int x = box.left;
        auto piece = [&](const std::wstring& text, COLORREF color, HFONT font, bool last) {
            RECT at = {x, box.top, last ? box.right : box.right, box.bottom};
            canvas.Text(text, at, color, font, single | (last ? DT_END_ELLIPSIS : 0));
            x += look::TextWidth(dc, font, text);
        };
        // as on the Mac and Linux: the number semibold (14 pixels) in the text color, the type in its color, the details
        // after a space in the regular weight and the secondary color
        if (!part->number.empty()) {
            piece(Widen(part->number) + L"  ", look::Color(look::Role::Text), fonts.heading, false);
        }
        piece(Widen(part->type), FamilyColor(part->family()), fonts.heading, part->details.empty());
        if (!part->details.empty()) {
            piece(L" " + Widen(part->details), look::Color(look::Role::GrayText), fonts.body, true);
        }
    }

    // the problem count: a button without a face of its own (a tint under the mouse, a deeper one pressed), the 14 pixel
    // mark of the worst level before its words
    void DrawCount(const DRAWITEMSTRUCT& item) {
        RECT box = item.rcItem;
        look::Canvas canvas(item.hDC, box, false, look::Color(look::Role::Card));
        int ring = ui::RingSpace(fonts.dpi);
        RECT face = box;
        InflateRect(&face, -ring, -ring);
        bool disabled = (item.itemState & ODS_DISABLED) != 0, pressed = (item.itemState & ODS_SELECTED) != 0;
        POINT cursor;
        GetCursorPos(&cursor);
        RECT screen;
        GetWindowRect(item.hwndItem, &screen);
        bool hot = PtInRect(&screen, cursor) != FALSE;
        bool dark = look::Dark();
        if (!disabled && (pressed || hot)) {
            canvas.Fill(face, pressed ? look::fill::Selected(dark) : look::fill::Hot(dark), Px(4));
        }
        int warnings = model.warnings, infos = model.infos;
        std::wstring words = GetWindowString(item.hwndItem);
        int glyph = warnings + infos > 0 ? Px(14) + Px(6) : 0;
        int x = face.left + Px(10);
        if (glyph) {
            const look::AlphaMask& mark = CachedIcon(warnings ? "warning" : "info", Px(14));
            canvas.Mask(mark, x, (face.top + face.bottom - mark.size) / 2,
                        warnings ? Theme(gen::structure_colors::Problem) : Theme(gen::structure_colors::Nil));
        }
        RECT text = {x + glyph, face.top, face.right - Px(8), face.bottom};
        canvas.Text(words, text, look::Color(disabled ? look::Role::GrayText : look::Role::Text), fonts.text,
                    DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
        if ((item.itemState & ODS_FOCUS) && !(item.itemState & ODS_NOFOCUSRECT)) {
            canvas.FocusRing(face, Px(4));
        }
    }

    // its width: the mark, the words and the padding
    int CountWidth() const {
        HDC dc = GetDC(problems);
        int words = look::TextWidth(dc, fonts.text, GetWindowString(problems));
        ReleaseDC(problems, dc);
        return words + Px(20) + Px(20) + 2 * ui::RingSpace(fonts.dpi);
    }

    // a row of the Problems list: the section number, the mark of its level and its words
    void DrawProblem(const DRAWITEMSTRUCT& item) {
        RECT box = item.rcItem;
        look::Canvas canvas(item.hDC, box, false, surfaceColor);
        if (item.itemID == static_cast<UINT>(-1) || item.itemID >= problemEntries.size()) {
            return;
        }
        auto [index, which] = problemEntries[item.itemID];
        const structure::Part& part = model.parts[static_cast<size_t>(index)];
        const structure::Problem& problem = part.problems[static_cast<size_t>(which)];
        if (item.itemState & ODS_SELECTED) {
            RECT pill = {box.left + Px(4), box.top + Px(1), box.right - Px(4), box.bottom - Px(1)};
            canvas.Fill(pill, look::fill::Selected(look::Dark()), Px(4));
        }
        COLORREF quiet = Theme(gen::structure_colors::Nil);
        UINT single = DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS;
        RECT number = {box.left + Px(14), box.top, box.left + Px(14) + gutter, box.bottom};
        canvas.Text(Widen(part.number), number, quiet, fonts.mono, DT_RIGHT | single);
        bool warning = problem.level == "warning";
        const look::AlphaMask& mark = CachedIcon(warning ? "warning" : "info", Px(14));
        canvas.Mask(mark, number.right + Px(8), (box.top + box.bottom - mark.size) / 2, warning ? Theme(gen::structure_colors::Problem) : quiet);
        RECT words = {number.right + Px(30), box.top, box.right - Px(10), box.bottom};
        canvas.Text(ProblemText(problem), words, look::Color(look::Role::Text), fonts.text, DT_LEFT | single);
    }

    // the picture on a checkerboard, at least 64 pixels on its longer side, larger by whole steps with nearest-neighbor
    // (every pixel a square), smaller when it does not fit; its true size is in the caption
    void DrawPicture(const DRAWITEMSTRUCT& item) {
        RECT box = item.rcItem;
        look::Canvas canvas(item.hDC, box, false, surfaceColor);
        if (!picture) {
            return;
        }
        int width = box.right - box.left - Px(16), height = box.bottom - box.top - Px(16);
        int longer = std::max(pictureSize.cx, pictureSize.cy);
        double scale = longer < Px(64) ? std::ceil(static_cast<double>(Px(64)) / longer) : 1.0;
        scale = std::min(scale, std::min(static_cast<double>(width) / pictureSize.cx, static_cast<double>(height) / pictureSize.cy));
        if (scale > 1) {
            scale = std::floor(scale);
        }
        int w = std::max(1, static_cast<int>(pictureSize.cx * scale)), h = std::max(1, static_cast<int>(pictureSize.cy * scale));
        RECT area = {box.left + Px(8), box.top + Px(8), box.left + Px(8) + w, box.top + Px(8) + h};
        // the checkerboard: 8 pixel squares in two greys
        int square = Px(8);
        for (int y = area.top; y < area.bottom; y += square) {
            for (int x = area.left; x < area.right; x += square) {
                bool odd = ((x - area.left) / square + (y - area.top) / square) % 2 == 1;
                RECT cell = {x, y, std::min<int>(x + square, area.right), std::min<int>(y + square, area.bottom)};
                canvas.Fill(cell, odd ? look::Argb(255, RGB(0xCC, 0xCC, 0xCC)) : look::Argb(255, RGB(0xFF, 0xFF, 0xFF)));
            }
        }
        HDC target = canvas.dc();
        BLENDFUNCTION blend = {AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
        // nearest-neighbor: the pixels copied into a bitmap at the size shown, then blended once
        BITMAPINFO layout = {};
        layout.bmiHeader.biSize = sizeof(layout.bmiHeader);
        layout.bmiHeader.biWidth = w;
        layout.bmiHeader.biHeight = -h;
        layout.bmiHeader.biPlanes = 1;
        layout.bmiHeader.biBitCount = 32;
        void* bits = nullptr;
        HBITMAP shown = CreateDIBSection(nullptr, &layout, DIB_RGB_COLORS, &bits, nullptr, 0);
        DIBSECTION from = {};
        if (shown && GetObjectW(picture, sizeof(from), &from) && from.dsBm.bmBits) {
            auto* in = static_cast<const uint32_t*>(from.dsBm.bmBits);
            auto* out = static_cast<uint32_t*>(bits);
            for (int y = 0; y < h; y++) {
                for (int x = 0; x < w; x++) {
                    out[y * w + x] = in[static_cast<size_t>(y) * pictureSize.cy / h * pictureSize.cx + static_cast<size_t>(x) * pictureSize.cx / w];
                }
            }
            HDC source = CreateCompatibleDC(target);
            HGDIOBJ old = SelectObject(source, shown);
            GdiAlphaBlend(target, area.left, area.top, w, h, source, 0, 0, w, h, blend);
            SelectObject(source, old);
            DeleteDC(source);
        }
        if (shown) {
            DeleteObject(shown);
        }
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
        // the selected items of the segmented controls
        COLORREF accent = look::Color(look::Role::Accent);
        for (HWND on : {SelectedTab(), showDecoded ? decoded : raw}) {
            if (!IsWindowVisible(on)) {
                continue;
            }
            RECT item;
            GetWindowRect(on, &item);
            MapWindowPoints(nullptr, host, reinterpret_cast<POINT*>(&item), 2);
            int ring = ui::RingSpace(fonts.dpi);
            // under the button, where it does not paint: on the bar's line for the modes
            RECT mark = {item.left + ring + Px(10), item.bottom - Px(1), item.right - ring - Px(10), item.bottom + Px(2)};
            canvas.Fill(mark, look::Argb(255, accent), Px(2));
        }
        // the Problems list's heading
        if (IsWindowVisible(problemRows)) {
            RECT heading = {inspectorBox.left + Px(14), inspectorBox.top + Px(8), inspectorBox.right - Px(48), inspectorBox.top + Px(36)};
            canvas.Text(gen::words::StructureProblemsTitle, heading, look::Color(look::Role::Text), fonts.semibold,
                        DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
        }
        if (editorBox.bottom > editorBox.top) {
            RECT top = {editorBox.left, editorBox.top, editorBox.right, editorBox.top + 1};
            canvas.Fill(top, look::Argb(255, line));
            canvas.Fill({editorBox.left, editorBox.top + 1, editorBox.right, editorBox.bottom}, look::Argb(255, surfaceColor));
        }
        if (splitBox.bottom > splitBox.top) {
            RECT split = {splitBox.left, splitBox.top + (splitBox.bottom - splitBox.top) / 2, splitBox.right,
                          splitBox.top + (splitBox.bottom - splitBox.top) / 2 + 1};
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
        // the buttons act on a click only (they also tell when they get and lose the keyboard)
        bool control = id == IDC_STRUCT_FILTER || id == IDC_STRUCT_OUTLINE || id == IDC_STRUCT_WIRE || id == IDC_STRUCT_PROBLEM_ROWS;
        if (!control && code != BN_CLICKED) {
            return false;
        }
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
                LayoutWire();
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
                        int part = model.wireLines[static_cast<size_t>(visual[static_cast<size_t>(index)].line)].part;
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
            case IDC_STRUCT_PROBLEMS:
                OpenProblems(g_bottom != Bottom::Problems);
                return true;
            case IDC_STRUCT_PROBLEM_ROWS:
                if (code == LBN_SELCHANGE) {
                    int index = static_cast<int>(SendMessageW(problemRows, LB_GETCURSEL, 0, 0));
                    if (index >= 0 && static_cast<size_t>(index) < problemEntries.size()) {
                        Select(problemEntries[static_cast<size_t>(index)].first);
                    }
                }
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
        // the fold chevrons lie in the gutter's last column
        bool onChevron = at.x >= ChevronX() - Px(2) && at.x < ChevronX() + Px(18);
        if (list == outline && static_cast<size_t>(index) < rows.size()) {
            const OutlineRow& row = rows[static_cast<size_t>(index)];
            const structure::Part& part = model.parts[static_cast<size_t>(row.part)];
            if (row.field == -2 && (onChevron || twice)) {
                ToggleEnvelope(row.part);
                return true;
            }
            if (row.field == -1 && !part.children.empty() && onChevron) {
                Fold(row.part, !folded.count(row.part));
                return true;
            }
            if (twice && row.field == -1) {
                selected = row.part;
                OpenInspector(true);
                return true;
            }
        }
        if (list == wire && onChevron && static_cast<size_t>(index) < visual.size()) {
            const structure::WireLine& line = model.wireLines[static_cast<size_t>(visual[static_cast<size_t>(index)].line)];
            if (line.part >= 0 && line.opens && visual[static_cast<size_t>(index)].first && !model.parts[static_cast<size_t>(line.part)].children.empty()) {
                Fold(line.part, !folded.count(line.part));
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
                item->itemHeight = static_cast<UINT>(v->OutlineRowHeight(item->itemID));
                return TRUE;
            }
            if (item->CtlID == IDC_STRUCT_WIRE) {
                item->itemHeight = static_cast<UINT>(v->Px(18));
                return TRUE;
            }
            if (item->CtlID == IDC_STRUCT_PROBLEM_ROWS) {
                item->itemHeight = static_cast<UINT>(v->Px(28));
                return TRUE;
            }
            break;
        }
        case WM_DRAWITEM: {
            auto* item = reinterpret_cast<DRAWITEMSTRUCT*>(lParam);
            if (item->CtlID == IDC_STRUCT_PROBLEMS) {
                v->DrawCount(*item);
                return TRUE;
            }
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
            if (item->CtlID == IDC_STRUCT_INSPECTOR_TITLE) {
                v->DrawTitle(*item);
                return TRUE;
            }
            if (item->CtlID == IDC_STRUCT_PROBLEM_ROWS) {
                v->DrawProblem(*item);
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
