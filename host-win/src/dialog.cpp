// File dialogs and the clipboard
#include "app.h"

#include <commdlg.h>
#include <shlobj.h>

#include <fstream>

namespace {

// the common settings of the file dialogs, `buffer` takes the file name (and returns the chosen ones)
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
    std::vector<std::wstring> files = OpenFilesDialog(owner, title, filter);
    return files.size() == 1 ? files[0] : L"";
}

std::vector<std::wstring> OpenFilesDialog(HWND owner, const wchar_t* title, const wchar_t* filter) {
    std::vector<wchar_t> buffer(32768, L'\0');
    OPENFILENAMEW dialog = FileDialog(owner, title, filter, buffer.data(), static_cast<DWORD>(buffer.size()), OFN_FILEMUSTEXIST | OFN_ALLOWMULTISELECT);
    if (!GetOpenFileNameW(&dialog)) {
        return {};
    }
    // one file is a full path, several are the directory followed by the names
    std::vector<std::wstring> parts;
    for (const wchar_t* part = buffer.data(); *part; part += wcslen(part) + 1) {
        parts.push_back(part);
    }
    if (parts.size() <= 1) {
        return parts;
    }
    std::vector<std::wstring> files;
    for (size_t i = 1; i < parts.size(); i++) {
        files.push_back(parts[0] + L"\\" + parts[i]);
    }
    return files;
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

std::wstring FolderDialog(HWND owner, const wchar_t* title) {
    BROWSEINFOW browse = {};
    browse.hwndOwner = owner;
    browse.lpszTitle = title;
    browse.ulFlags = BIF_RETURNONLYFSDIRS | BIF_NEWDIALOGSTYLE;
    PIDLIST_ABSOLUTE list = SHBrowseForFolderW(&browse);
    if (!list) {
        return {};
    }
    wchar_t path[MAX_PATH] = L"";
    SHGetPathFromIDListW(list, path);
    CoTaskMemFree(list);
    return path;
}

void CopyToClipboard(HWND owner, const std::wstring& text) {
    if (!OpenClipboard(owner)) {
        return;
    }
    EmptyClipboard();
    size_t bytes = (text.size() + 1) * sizeof(wchar_t);
    HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE, bytes);
    if (memory) {
        memcpy(GlobalLock(memory), text.c_str(), bytes);
        GlobalUnlock(memory);
        if (!SetClipboardData(CF_UNICODETEXT, memory)) {
            GlobalFree(memory);
        }
    }
    CloseClipboard();
}

bool WriteTextFile(const std::wstring& file, const std::wstring& text) {
    std::ofstream stream(file, std::ios::binary);
    std::string utf8 = Narrow(text);
    stream.write(utf8.data(), static_cast<std::streamsize>(utf8.size()));
    return stream.good();
}
