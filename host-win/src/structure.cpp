// Structure (docs/design.md, Messages): a message the way IMAP describes it to a client, for client developers. The
// parts as a tree with their section numbers (what BODY[1.2] fetches), type, encoding, size and lines, and the header
// fields in their order, in list views of the reading pane (messages.cpp shows them, with the BODYSTRUCTURE as a FETCH
// sends it). The sidecar's messageStructure gives all of it from ImapKit, so it never differs from what a client reads.
#include "app.h"

#include <uxtheme.h>

#include <algorithm>

namespace {

std::wstring Text(const json& value, const char* key) {
    return value.is_object() && value.contains(key) && value[key].is_string() ? Widen(value[key].get<std::string>()) : L"";
}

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

// the parts in tree order with their depth
void Flatten(const json& part, int depth, std::vector<std::pair<int, json>>& out) {
    out.emplace_back(depth, part);
    if (part.is_object() && part.contains("parts") && part["parts"].is_array()) {
        for (const auto& child : part["parts"]) {
            Flatten(child, depth + 1, out);
        }
    }
}

}  // namespace

std::wstring StructureDetails(const json& part) {
    std::vector<std::wstring> items;
    if (std::wstring disposition = Text(part, "disposition"); !disposition.empty()) {
        items.push_back(disposition);
    }
    if (std::wstring filename = Text(part, "filename"); !filename.empty()) {
        items.push_back(L"“" + filename + L"”");
    }
    const json parameters = part.is_object() && part.contains("parameters") ? part["parameters"] : json();
    for (const char* key : {"charset", "boundary"}) {
        if (std::wstring value = Text(parameters, key); !value.empty()) {
            items.push_back(Widen(key) + L" " + value);
        }
    }
    if (std::wstring id = Text(part, "id"); !id.empty()) {
        items.push_back(L"Content-ID " + id);
    }
    std::wstring text;
    for (const auto& item : items) {
        text += (text.empty() ? L"" : L", ") + item;
    }
    return text;
}

HWND MakePartsList(HWND parent, int id, UINT dpi) {
    HWND list = MakeList(parent, id, L"Parts");
    // the tree as indented rows: a part sits under its multipart (the indent is a step of the small images' width)
    ListView_SetImageList(list, ImageList_Create(look::Scale(16, dpi), 1, ILC_COLOR32, 0, 1), LVSIL_SMALL);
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
    std::vector<std::pair<int, json>> flat;
    if (structure.is_object() && structure.contains("structure") && structure["structure"].is_object()) {
        Flatten(structure["structure"], 0, flat);
    }
    int row = 0;
    for (const auto& [depth, part] : flat) {
        // the multipart that is the message's body has no section number
        std::wstring section = Text(part, "part");
        if (section.empty()) {
            section = L"Body";
        }
        LVITEMW item = {};
        item.mask = LVIF_TEXT | LVIF_INDENT | LVIF_IMAGE;
        item.iItem = row;
        item.iIndent = depth;
        item.iImage = I_IMAGENONE;
        item.pszText = section.data();
        ListView_InsertItem(parts, &item);
        SetCell(parts, row, 1, Text(part, "type"));
        SetCell(parts, row, 2, Text(part, "encoding"));
        SetCell(parts, row, 3, Number(part, "size"));
        SetCell(parts, row, 4, Number(part, "lines"));
        SetCell(parts, row, 5, StructureDetails(part));
        row++;
    }
    row = 0;
    if (structure.is_object() && structure.contains("headers") && structure["headers"].is_array()) {
        for (const auto& field : structure["headers"]) {
            std::wstring name = Text(field, "name");
            LVITEMW item = {};
            item.mask = LVIF_TEXT;
            item.iItem = row;
            item.pszText = name.data();
            ListView_InsertItem(headers, &item);
            SetCell(headers, row, 1, Text(field, "value"));
            row++;
        }
    }
    SendMessageW(parts, WM_SETREDRAW, TRUE, 0);
    SendMessageW(headers, WM_SETREDRAW, TRUE, 0);
}

void SizeStructureColumns(HWND parts, HWND headers, int width) {
    // the last column takes the rest of the width
    int fixed = 0;
    for (int column = 0; column < 5; column++) {
        fixed += ListView_GetColumnWidth(parts, column);
    }
    int scroll = GetSystemMetrics(SM_CXVSCROLL);
    UINT dpi = GetDpiForWindow(parts);
    ListView_SetColumnWidth(parts, 5, std::max<int>(look::Scale(160, dpi), width - fixed - scroll));
    ListView_SetColumnWidth(headers, 1, std::max<int>(look::Scale(200, dpi), width - ListView_GetColumnWidth(headers, 0) - scroll));
}

void ThemeStructureList(HWND list) {
    bool dark = look::Dark();
    SetWindowTheme(list, dark ? L"DarkMode_ItemsView" : L"Explorer", nullptr);
    if (HWND header = ListView_GetHeader(list)) {
        SetWindowTheme(header, dark ? L"DarkMode_ItemsView" : nullptr, nullptr);
    }
    COLORREF back = look::Color(look::Role::Card);
    ListView_SetBkColor(list, back);
    ListView_SetTextBkColor(list, back);
    ListView_SetTextColor(list, look::Color(look::Role::Text));
}
