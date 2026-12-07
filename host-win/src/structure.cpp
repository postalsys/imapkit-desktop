// Structure (docs/structure-view-plan.md): the Headers tab of the Structure editor (structure_editor.cpp), the header
// fields of a message in their order in a list view. The sidecar's messageStructure gives them from ImapKit.
#include "app.h"

namespace {

void AddColumn(HWND list, int index, const wchar_t* title, int width, int format = LVCFMT_LEFT) {
    LVCOLUMNW column = {};
    column.mask = LVCF_TEXT | LVCF_WIDTH | LVCF_FMT;
    column.fmt = format;
    column.cx = width;
    column.pszText = const_cast<wchar_t*>(title);
    ListView_InsertColumn(list, index, &column);
}

HWND MakeList(HWND parent, int id, const wchar_t* name) {
    HWND list = CreateWindowExW(0, WC_LISTVIEWW, name, WS_CHILD | WS_TABSTOP | LVS_REPORT | LVS_SHOWSELALWAYS | LVS_SINGLESEL | LVS_NOSORTHEADER, 0, 0, 0, 0,
                                parent, reinterpret_cast<HMENU>(static_cast<INT_PTR>(id)), GetModuleHandleW(nullptr), nullptr);
    ListView_SetExtendedListViewStyle(list, LVS_EX_FULLROWSELECT | LVS_EX_DOUBLEBUFFER | LVS_EX_LABELTIP);
    return list;
}

}  // namespace

HWND MakeHeadersList(HWND parent, int id, UINT dpi) {
    HWND list = MakeList(parent, id, L"Headers");
    AddColumn(list, 0, L"Name", look::Scale(150, dpi));
    AddColumn(list, 1, L"Value", look::Scale(400, dpi));
    return list;
}
