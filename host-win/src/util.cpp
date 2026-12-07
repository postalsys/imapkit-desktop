// String and window helpers
#include "app.h"

#include <shlwapi.h>

std::wstring Widen(const std::string& text) {
    if (text.empty()) {
        return {};
    }
    int length = MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), nullptr, 0);
    std::wstring result(length, L'\0');
    MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), result.data(), length);
    return result;
}

std::string Narrow(const std::wstring& text) {
    if (text.empty()) {
        return {};
    }
    int length = WideCharToMultiByte(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), nullptr, 0, nullptr, nullptr);
    std::string result(length, '\0');
    WideCharToMultiByte(CP_UTF8, 0, text.data(), static_cast<int>(text.size()), result.data(), length, nullptr, nullptr);
    return result;
}

std::wstring JsonText(const json& value, const char* key) {
    return Widen(JsonString(value, key));
}

std::string JsonString(const json& value, const char* key) {
    auto found = value.find(key);
    return found != value.end() && found->is_string() ? found->get<std::string>() : std::string();
}

std::wstring GetWindowString(HWND hwnd) {
    int length = GetWindowTextLengthW(hwnd);
    std::wstring text(length + 1, L'\0');
    GetWindowTextW(hwnd, text.data(), length + 1);
    text.resize(length);
    return text;
}

std::wstring ExeDirectory() {
    wchar_t path[MAX_PATH];
    GetModuleFileNameW(nullptr, path, MAX_PATH);
    PathRemoveFileSpecW(path);
    return path;
}

Sidecar::Callback ErrorReporter(HWND owner, std::wstring action) {
    return [owner, action](const json&, const std::string& error) {
        if (!error.empty()) {
            MessageBoxW(owner, Widen(error).c_str(), (action + L" failed").c_str(), MB_ICONERROR);
        }
    };
}

namespace {

// the parts of a dotted path
std::vector<std::string> PathParts(const std::string& path) {
    std::vector<std::string> parts;
    size_t start = 0;
    for (size_t dot; (dot = path.find('.', start)) != std::string::npos; start = dot + 1) {
        parts.push_back(path.substr(start, dot - start));
    }
    parts.push_back(path.substr(start));
    return parts;
}

}  // namespace

const json* JsonAt(const json& root, const std::string& path) {
    const json* current = &root;
    for (const std::string& part : PathParts(path)) {
        if (!current->is_object()) {
            return nullptr;
        }
        auto found = current->find(part);
        if (found == current->end()) {
            return nullptr;
        }
        current = &*found;
    }
    return current->is_null() ? nullptr : current;
}

void JsonSet(json& root, const std::string& path, const json& value) {
    json* current = &root;
    std::vector<std::string> parts = PathParts(path);
    for (size_t i = 0; i + 1 < parts.size(); i++) {
        json& next = (*current)[parts[i]];
        if (!next.is_object()) {
            next = json::object();
        }
        current = &next;
    }
    (*current)[parts.back()] = value;
}

std::wstring JsonWords(const json& value) {
    return value.is_string() ? Widen(value.get<std::string>()) : value.is_null() ? std::wstring() : Widen(value.dump());
}

std::wstring Plural(long long count, const wchar_t* word) {
    return std::to_wstring(count) + L" " + word + (count == 1 ? L"" : L"s");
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
    HANDLE handle = CreateFileW(file.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (handle == INVALID_HANDLE_VALUE) {
        return false;
    }
    std::string utf8 = Narrow(text);
    DWORD written = 0;
    bool ok = WriteFile(handle, utf8.data(), static_cast<DWORD>(utf8.size()), &written, nullptr) && written == utf8.size();
    CloseHandle(handle);
    return ok;
}
