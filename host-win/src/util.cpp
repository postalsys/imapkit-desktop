// String and window helpers
#include "app.h"

#include <oleacc.h>
#include <wrl/client.h>

#include <richedit.h>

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

namespace {

DWORD CALLBACK StreamRtf(DWORD_PTR cookie, LPBYTE buffer, LONG size, LONG* read) {
    auto* source = reinterpret_cast<std::pair<const std::string*, size_t>*>(cookie);
    size_t left = source->first->size() - source->second;
    *read = static_cast<LONG>(std::min<size_t>(left, static_cast<size_t>(size)));
    memcpy(buffer, source->first->data() + source->second, static_cast<size_t>(*read));
    source->second += static_cast<size_t>(*read);
    return 0;
}

}  // namespace

namespace {

// streams RTF into a rich edit (all of it, or at the end with `append`), then follows the end when the reader was there
void StreamInto(HWND edit, const std::string& rtf, bool append) {
    // at the end (or with nothing to scroll) before: at the end after
    SCROLLINFO info = {sizeof(info), SIF_ALL};
    bool scrolls = GetScrollInfo(edit, SB_VERT, &info) && info.nPage > 0 && info.nMax >= static_cast<int>(info.nPage);
    bool atEnd = !scrolls || info.nPos + static_cast<int>(info.nPage) >= info.nMax - look::Scale(20, look::WindowDpi(edit));
    POINT place = {};
    SendMessageW(edit, EM_GETSCROLLPOS, 0, reinterpret_cast<LPARAM>(&place));
    SendMessageW(edit, WM_SETREDRAW, FALSE, 0);
    std::pair<const std::string*, size_t> source = {&rtf, 0};
    EDITSTREAM stream = {reinterpret_cast<DWORD_PTR>(&source), 0, StreamRtf};
    if (append) {
        SendMessageW(edit, EM_SETSEL, static_cast<WPARAM>(-1), -1);
    }
    SendMessageW(edit, EM_STREAMIN, append ? SF_RTF | SFF_SELECTION : SF_RTF, reinterpret_cast<LPARAM>(&stream));
    SendMessageW(edit, WM_SETREDRAW, TRUE, 0);
    if (atEnd) {
        // the caret to the end scrolls the newest line into view
        SendMessageW(edit, EM_SETSEL, static_cast<WPARAM>(-1), -1);
        SendMessageW(edit, EM_SCROLLCARET, 0, 0);
        SendMessageW(edit, WM_VSCROLL, SB_BOTTOM, 0);
    } else {
        SendMessageW(edit, EM_SETSCROLLPOS, 0, reinterpret_cast<LPARAM>(&place));
    }
    InvalidateRect(edit, nullptr, TRUE);
}

}  // namespace

void ShowRtf(HWND edit, const std::string& rtf) {
    StreamInto(edit, rtf, false);
}

void AppendRtf(HWND edit, const std::string& rtf) {
    StreamInto(edit, rtf, true);
}

std::wstring Words(std::wstring text, std::initializer_list<std::pair<const wchar_t*, std::wstring>> values) {
    for (const auto& [name, value] : values) {
        for (size_t at = 0; (at = text.find(name, at)) != std::wstring::npos; at += value.size()) {
            text.replace(at, wcslen(name), value);
        }
    }
    return text;
}

std::string Rtf(const std::wstring& text) {
    std::string out;
    for (wchar_t c : text) {
        if (c == L'\\' || c == L'{' || c == L'}') {
            out += '\\';
            out += static_cast<char>(c);
        } else if (c < 0x80 && c >= 0x20) {
            out += static_cast<char>(c);
        } else if (c == L'\t') {
            out += "\\tab ";
        } else if (c >= 0x80) {
            out += "\\u" + std::to_string(static_cast<short>(c)) + "?";
        }
    }
    return out;
}

std::string RtfColor(COLORREF color) {
    return "\\red" + std::to_string(GetRValue(color)) + "\\green" + std::to_string(GetGValue(color)) + "\\blue" + std::to_string(GetBValue(color)) + ";";
}

bool IsoToLocal(const std::string& iso, SYSTEMTIME& local) {
    int year, month, day, hour, minute, second, millis = 0;
    if (sscanf_s(iso.c_str(), "%d-%d-%dT%d:%d:%d.%d", &year, &month, &day, &hour, &minute, &second, &millis) < 6) {
        return false;
    }
    SYSTEMTIME utc = {static_cast<WORD>(year),   static_cast<WORD>(month), 0, static_cast<WORD>(day), static_cast<WORD>(hour), static_cast<WORD>(minute),
                      static_cast<WORD>(second), static_cast<WORD>(millis)};
    if (!SystemTimeToTzSpecificLocalTime(nullptr, &utc, &local)) {
        local = utc;
    }
    return true;
}

std::wstring SizeText(long long bytes) {
    wchar_t buffer[32] = L"";
    StrFormatByteSizeW(bytes, buffer, static_cast<UINT>(std::size(buffer)));
    return buffer;
}

int RichHalfPoints(HWND edit, int halfPoints) {
    return MulDiv(halfPoints, static_cast<int>(look::WindowDpi(edit)), static_cast<int>(GetDpiForWindow(edit)));
}

int RichTwips(HWND edit, int pixels) {
    return MulDiv(pixels, 1440, static_cast<int>(GetDpiForWindow(edit)));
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

namespace {

// the annotation service of the UI thread, made once COM runs (StartAnnotations) and let go at shutdown; the
// annotations are made on that thread only
Microsoft::WRL::ComPtr<IAccPropServices> g_annotations;

void Annotate(HWND control, DWORD child, const std::wstring& name) {
    if (g_annotations) {
        g_annotations->SetHwndPropStr(control, static_cast<DWORD>(OBJID_CLIENT), child, PROPID_ACC_NAME, name.c_str());
    }
}

void SetNumber(HWND control, MSAAPROPID property, LONG value) {
    if (g_annotations) {
        VARIANT number = {};
        number.vt = VT_I4;
        number.lVal = value;
        g_annotations->SetHwndProp(control, static_cast<DWORD>(OBJID_CLIENT), CHILDID_SELF, property, number);
    }
}

void SetRole(HWND control, LONG role) {
    SetNumber(control, PROPID_ACC_ROLE, role);
}

}  // namespace

void StartAnnotations() {
    CoCreateInstance(CLSID_AccPropServices, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(g_annotations.ReleaseAndGetAddressOf()));
}

void StopAnnotations() {
    g_annotations.Reset();
}

void AccessibleName(HWND control, const std::wstring& name) {
    Annotate(control, CHILDID_SELF, name);
}

void AccessibleRowName(HWND list, int row, const std::wstring& name) {
    Annotate(list, static_cast<DWORD>(row + 1), name);
}

void AccessibleTab(HWND control) {
    SetRole(control, ROLE_SYSTEM_PAGETAB);
}

void AccessibleSelected(HWND control, bool selected) {
    SetNumber(control, PROPID_ACC_STATE, STATE_SYSTEM_FOCUSABLE | STATE_SYSTEM_SELECTABLE | (selected ? STATE_SYSTEM_SELECTED : 0));
}

void AccessibleGroup(HWND control, const std::wstring& name) {
    Annotate(control, CHILDID_SELF, name);
    SetRole(control, ROLE_SYSTEM_GROUPING);
}
