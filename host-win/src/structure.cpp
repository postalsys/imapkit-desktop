// Structure (docs/design.md, Messages): a message the way IMAP describes it to a client, for client developers. The
// parts as a tree with their section numbers (what BODY[1.2] fetches), type, encoding, size and lines, and the header
// fields in their order, in list views of the reading pane (messages.cpp shows them, with the BODYSTRUCTURE as a FETCH
// sends it). The sidecar's messageStructure gives all of it from ImapKit, so it never differs from what a client reads.
#include "app.h"

#include <algorithm>

namespace {


std::wstring Number(const json& value, const char* key) {
    return value.is_object() && value.contains(key) && value[key].is_number_integer() ? std::to_wstring(value[key].get<long long>()) : L"";
}

void AddColumn(HWND list, int index, const wchar_t* title, int width, int format = LVCFMT_LEFT) {
    LVCOLUMNW column = {};
    column.mask = LVCF_TEXT | LVCF_WIDTH | LVCF_FMT;
    column.fmt = format;
    column.cx = width;
    column.pszText = const_cast<wchar_t*>(title);
    ListView_InsertColumn(list, index, &column);
}

void SetCell(HWND list, int row, int column, const std::wstring& text) {
    ListView_SetItemText(list, row, column, const_cast<wchar_t*>(text.c_str()));
}

HWND MakeList(HWND parent, int id, const wchar_t* name) {
    HWND list = CreateWindowExW(0, WC_LISTVIEWW, name, WS_CHILD | WS_TABSTOP | LVS_REPORT | LVS_SHOWSELALWAYS | LVS_SINGLESEL | LVS_NOSORTHEADER, 0, 0, 0, 0,
                                parent, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
    ListView_SetExtendedListViewStyle(list, LVS_EX_FULLROWSELECT | LVS_EX_DOUBLEBUFFER | LVS_EX_LABELTIP);
    return list;
}


}  // namespace


HWND MakePartsList(HWND parent, int id, UINT dpi) {
    HWND list = MakeList(parent, id, L"Parts");
    // drawn here (DrawPart): one line of columns, or in a narrow pane a second, dim line with the details
    SetWindowLongPtrW(list, GWL_STYLE, GetWindowLongPtrW(list, GWL_STYLE) | LVS_OWNERDRAWFIXED);
    AddColumn(list, 0, L"Part", look::Scale(64, dpi));
    AddColumn(list, 1, L"Type", look::Scale(120, dpi));
    AddColumn(list, 2, L"Encoding", look::Scale(100, dpi));
    AddColumn(list, 3, L"Size", look::Scale(60, dpi), LVCFMT_RIGHT);
    AddColumn(list, 4, L"Lines", look::Scale(48, dpi), LVCFMT_RIGHT);
    AddColumn(list, 5, L"Details", look::Scale(200, dpi));
    return list;
}

HWND MakeHeadersList(HWND parent, int id, UINT dpi) {
    HWND list = MakeList(parent, id, L"Headers");
    AddColumn(list, 0, L"Name", look::Scale(150, dpi));
    AddColumn(list, 1, L"Value", look::Scale(400, dpi));
    return list;
}

void FillStructure(HWND parts, HWND headers, const json& structure) {
    SendMessageW(parts, WM_SETREDRAW, FALSE, 0);
    SendMessageW(headers, WM_SETREDRAW, FALSE, 0);
    ListView_DeleteAllItems(parts);
    ListView_DeleteAllItems(headers);
    // the parts in tree order with their depth and details, as the sidecar lists them (flat)
    int row = 0;
    for (const json& part : structure.is_object() ? structure.value("flat", json::array()) : json::array()) {
        // the multipart that is the message's body has no section number
        std::wstring section = JsonText(part, "part");
        if (section.empty()) {
            section = L"Body";
        }
        LVITEMW item = {};
        item.mask = LVIF_TEXT | LVIF_INDENT;
        item.iItem = row;
        item.iIndent = part.value("depth", 0);
        item.pszText = section.data();
        ListView_InsertItem(parts, &item);
        SetCell(parts, row, 1, JsonText(part, "type"));
        SetCell(parts, row, 2, JsonText(part, "encoding"));
        SetCell(parts, row, 3, part.contains("size") && part["size"].is_number_integer() ? SizeText(part["size"].get<long long>()) : L"");
        SetCell(parts, row, 4, Number(part, "lines"));
        SetCell(parts, row, 5, JsonText(part, "details"));
        row++;
    }
    row = 0;
    if (structure.is_object() && structure.contains("headers") && structure["headers"].is_array()) {
        for (const auto& field : structure["headers"]) {
            std::wstring name = JsonText(field, "name");
            LVITEMW item = {};
            item.mask = LVIF_TEXT;
            item.iItem = row;
            item.pszText = name.data();
            ListView_InsertItem(headers, &item);
            SetCell(headers, row, 1, JsonText(field, "value"));
            row++;
        }
    }
    SendMessageW(parts, WM_SETREDRAW, TRUE, 0);
    SendMessageW(headers, WM_SETREDRAW, TRUE, 0);
}

void SizeStructureColumns(HWND parts, HWND headers, int width, int mode) {
    // never wider than the pane: the Details, then the Encoding go to the second line in a narrow one, and the last
    // column takes the rest
    int scroll = GetSystemMetrics(SM_CXVSCROLL);
    UINT dpi = GetDpiForWindow(parts);
    int room = std::max(0, width - scroll);
    int part = look::Scale(64, dpi), encoding = mode < 2 ? look::Scale(100, dpi) : 0, size = look::Scale(64, dpi), lines = look::Scale(52, dpi);
    int type = mode == 0 ? look::Scale(130, dpi) : std::max(look::Scale(80, dpi), room - part - encoding - size - lines);
    int details = mode == 0 ? std::max(look::Scale(120, dpi), room - part - type - encoding - size - lines) : 0;
    int widths[] = {part, type, encoding, size, lines, details};
    for (int column = 0; column < 6; column++) {
        ListView_SetColumnWidth(parts, column, widths[column]);
    }
    ListView_SetColumnWidth(headers, 1, std::max<int>(look::Scale(200, dpi), width - ListView_GetColumnWidth(headers, 0) - scroll));
}

int PartsMode(int width, UINT dpi) {
    return width < look::Scale(480, dpi) ? 2 : width < look::Scale(560, dpi) ? 1 : 0;
}

int PartsRowHeight(int mode, UINT dpi) {
    return look::Scale(mode == 0 ? 28 : 46, dpi);
}

void DrawPart(const DRAWITEMSTRUCT& item, int mode, HFONT font) {
    HWND list = item.hwndItem;
    UINT dpi = GetDpiForWindow(list);
    RECT row = item.rcItem;
    bool dark = look::Dark();
    look::Canvas canvas(item.hDC, row, false, look::Color(look::Role::Card));
    if (item.itemState & ODS_SELECTED) {
        RECT pill = {row.left + look::Scale(2, dpi), row.top + look::Scale(1, dpi), row.right - look::Scale(2, dpi), row.bottom - look::Scale(1, dpi)};
        canvas.Fill(pill, look::fill::Selected(dark), look::Scale(4, dpi));
    }
    auto cell = [&](int column) {
        wchar_t text[512] = L"";
        ListView_GetItemText(list, static_cast<int>(item.itemID), column, text, static_cast<int>(std::size(text)));
        return std::wstring(text);
    };
    LVITEMW data = {};
    data.mask = LVIF_INDENT;
    data.iItem = static_cast<int>(item.itemID);
    ListView_GetItem(list, &data);
    int line = mode == 0 ? row.bottom - row.top : (row.bottom - row.top) / 2;
    int pad = look::Scale(6, dpi), x = row.left;
    COLORREF ink = look::Color(look::Role::Text), quiet = look::Color(look::Role::GrayText);
    for (int column = 0; column < 5; column++) {
        int width = ListView_GetColumnWidth(list, column);
        if (width <= 0) {
            continue;
        }
        // the part's section number indented under its multipart
        int indent = column == 0 ? data.iIndent * look::Scale(12, dpi) : 0;
        UINT align = column >= 3 ? DT_RIGHT : DT_LEFT;
        RECT box = {x + pad + indent, row.top, x + width - pad, row.top + line};
        canvas.Text(cell(column), box, ink, font, align | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
        x += width;
    }
    std::wstring details = cell(5);
    if (mode == 0) {
        RECT box = {x + pad, row.top, row.right - pad, row.bottom};
        canvas.Text(details, box, quiet, font, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
        return;
    }
    // the second line: the encoding (in the narrowest pane) and the details, dim
    std::wstring second = mode == 2 ? cell(2) : L"";
    if (!details.empty()) {
        second += (second.empty() ? L"" : L"  \u00B7  ") + details;
    }
    RECT box = {row.left + pad + data.iIndent * look::Scale(12, dpi), row.top + line - look::Scale(3, dpi), row.right - pad, row.bottom - look::Scale(3, dpi)};
    canvas.Text(second, box, quiet, font, DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
}

