// The file dialogs of File > Import and Export mailboxes
#include "app.h"

#include <commdlg.h>

namespace {

// the common settings of the file dialogs, `buffer` takes the file name and returns the chosen one
OPENFILENAMEW FileDialog(HWND owner, const wchar_t* title, const wchar_t* filter, wchar_t* buffer, DWORD size, DWORD flags) {
    OPENFILENAMEW dialog = {sizeof(dialog)};
    dialog.hwndOwner = owner;
    dialog.lpstrFilter = filter;
    dialog.lpstrFile = buffer;
    dialog.nMaxFile = size;
    dialog.lpstrTitle = title;
    dialog.Flags = OFN_EXPLORER | flags;
    return dialog;
}

}  // namespace

std::wstring OpenFileDialog(HWND owner, const wchar_t* title, const wchar_t* filter) {
    wchar_t buffer[MAX_PATH] = L"";
    OPENFILENAMEW dialog = FileDialog(owner, title, filter, buffer, MAX_PATH, OFN_FILEMUSTEXIST);
    return GetOpenFileNameW(&dialog) ? buffer : L"";
}

std::wstring SaveFileDialog(HWND owner, const wchar_t* title, const wchar_t* filter, const wchar_t* extension, const std::wstring& name) {
    wchar_t buffer[MAX_PATH] = L"";
    // characters Windows does not allow in file names
    std::wstring clean = name;
    for (auto& c : clean) {
        if (wcschr(L"\\/:*?\"<>|", c) || c < 32) {
            c = L'_';
        }
    }
    wcsncpy_s(buffer, clean.c_str(), _TRUNCATE);
    OPENFILENAMEW dialog = FileDialog(owner, title, filter, buffer, MAX_PATH, OFN_OVERWRITEPROMPT);
    dialog.lpstrDefExt = extension;
    return GetSaveFileNameW(&dialog) ? buffer : L"";
}
