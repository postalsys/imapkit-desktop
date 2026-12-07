// Client (docs/design.md): the plaintext client, like telnet or openssl s_client. The connection line (the server, the
// host, the port, TLS, Connect or Disconnect), the state, the session (typed lines in the accent color, the server's in
// the text color, the client's own notes quieter and errors in red, each with its marker so color is not the only
// sign, a wrapped line going on under its text) and the command line with Send; Enter sends, Up and Down recall
// earlier lines. The sidecar does the connecting (clientConnect, clientSend, clientDisconnect) and sends the client
// events; the session is kept here while other sections show
#include "app.h"

#include <richedit.h>

#include <algorithm>

namespace {

struct Entry {
    // sent (C:), data (S:), info or error notes
    std::string kind;
    std::wstring text;
};

// at most this many lines, the oldest go first
constexpr size_t kMaxLines = 20000;

struct Store {
    std::vector<Entry> transcript;
    // whether the session is shown up to date
    int generation = 0;
    bool connected = false;
    std::wstring state = L"Not connected";
    std::vector<std::wstring> history;
    size_t historyIndex = 0;
    // the connection line as the user left it
    int preset = 0;
    std::wstring host, port;
    bool tls = false;
    bool filled = false;
    ClientView* view = nullptr;
};

Store g_client;

void Append(const std::string& kind, const std::wstring& text) {
    g_client.transcript.push_back({kind, text});
    if (g_client.transcript.size() > kMaxLines) {
        g_client.transcript.erase(g_client.transcript.begin(), g_client.transcript.begin() + static_cast<long long>(g_client.transcript.size() - kMaxLines));
    }
    g_client.generation++;
}

const wchar_t* Marker(const std::string& kind) {
    return kind == "sent" ? L"C: " : kind == "data" ? L"S: " : kind == "error" ? L"!  " : L"   ";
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

DWORD CALLBACK StreamIn(DWORD_PTR cookie, LPBYTE buffer, LONG size, LONG* read) {
    auto* source = reinterpret_cast<std::pair<const std::string*, size_t>*>(cookie);
    size_t left = source->first->size() - source->second;
    *read = static_cast<LONG>(std::min<size_t>(left, static_cast<size_t>(size)));
    memcpy(buffer, source->first->data() + source->second, static_cast<size_t>(*read));
    source->second += static_cast<size_t>(*read);
    return 0;
}

enum { kSave = 450, kClear };

}  // namespace

void ClientEvent(const json& data) {
    std::string type = JsonString(data, "type");
    if (type == "state") {
        g_client.connected = data.value("connected", false);
        bool connecting = data.value("connecting", false);
        std::wstring target = JsonText(data, "host") + L":" + (data.contains("port") ? JsonWords(data["port"]) : L"");
        g_client.state = g_client.connected ? L"Connected to " + target + (data.value("secure", false) ? L" with TLS" : L", plaintext")
                         : connecting       ? L"Connecting to " + target + L"\u2026"
                                            : L"Not connected";
    } else {
        // a chunk can hold several lines
        std::wstring text = JsonText(data, "text");
        size_t start = 0;
        while (start < text.size()) {
            size_t end = text.find(L'\n', start);
            std::wstring line = text.substr(start, end == std::wstring::npos ? std::wstring::npos : end - start);
            if (!line.empty() && line.back() == L'\r') {
                line.pop_back();
            }
            Append(type, line);
            if (end == std::wstring::npos) {
                break;
            }
            start = end + 1;
        }
    }
    if (g_client.view) {
        g_client.view->Refresh();
    }
}

struct ClientView::Impl {
    HWND parent = nullptr;
    Fonts fonts;
    HWND preset = nullptr, host = nullptr, port = nullptr, tlsLabel = nullptr, tls = nullptr, connect = nullptr, save = nullptr, clear = nullptr;
    HWND state = nullptr, session = nullptr, command = nullptr, send = nullptr;
    RECT card = {};
    json presets = json::array();
    int shownGeneration = -1;
    COLORREF themedCard = CLR_INVALID;
    bool wasConnected = false;

    int Px(int pixels) const { return look::Scale(pixels, fonts.dpi); }

    void ApplyPreset() {
        auto index = SendMessageW(preset, CB_GETCURSEL, 0, 0);
        g_client.preset = static_cast<int>(index);
        if (index < 0 || static_cast<size_t>(index) >= presets.size()) {
            return;
        }
        const json& item = presets[static_cast<size_t>(index)];
        SetWindowTextW(host, JsonText(item, "host").c_str());
        SetWindowTextW(port, item.contains("port") ? JsonWords(item["port"]).c_str() : L"");
        SendMessageW(tls, BM_SETCHECK, item.value("tls", false) ? BST_CHECKED : BST_UNCHECKED, 0);
    }

    // the connection line as the user leaves it, for the next time the section shows
    void Remember() {
        g_client.host = GetWindowString(host);
        g_client.port = GetWindowString(port);
        g_client.tls = SendMessageW(tls, BM_GETCHECK, 0, 0) == BST_CHECKED;
        g_client.preset = static_cast<int>(SendMessageW(preset, CB_GETCURSEL, 0, 0));
    }

    void UpdateControls() {
        bool connected = g_client.connected;
        SetWindowTextW(connect, connected ? L"Disconnect" : L"Connect");
        // Connect is what to do while not connected, Send once connected
        ui::SetButtonKind(connect, connected ? look::ButtonKind::Standard : look::ButtonKind::Accent);
        for (HWND control : {preset, host, port, tls}) {
            EnableWindow(control, !connected);
        }
        EnableWindow(command, connected);
        EnableWindow(send, connected);
        if (GetWindowString(state) != g_client.state) {
            SetWindowTextW(state, g_client.state.c_str());
        }
        // once connected the keyboard goes to the command line
        if (connected && !wasConnected && IsChild(parent, GetFocus())) {
            SetFocus(command);
        }
        wasConnected = connected;
        InvalidateRect(parent, nullptr, FALSE);
    }

    void ShowSession() {
        shownGeneration = g_client.generation;
        COLORREF quiet = look::Color(look::Role::GrayText), accent = look::Color(look::Role::Accent), text = look::Color(look::Role::Text),
                 error = look::Color(look::Role::ErrorText);
        // a wrapped line goes on under its text, not under the marker: the marker's width, in twips
        HDC dc = GetDC(session);
        int marker = look::TextWidth(dc, fonts.mono, L"C: ") * 1440 / static_cast<int>(fonts.dpi);
        ReleaseDC(session, dc);
        std::string rtf = "{\\rtf1\\ansi\\deff0{\\fonttbl{\\f0\\fmodern Cascadia Mono;}}{\\colortbl;" + RtfColor(quiet) + RtfColor(accent) + RtfColor(text) +
                          RtfColor(error) + "}\\f0\\fs18\\li" + std::to_string(marker) + "\\fi-" + std::to_string(marker) + " ";
        for (const Entry& entry : g_client.transcript) {
            int color = entry.kind == "sent" ? 2 : entry.kind == "data" ? 3 : entry.kind == "error" ? 4 : 1;
            rtf += "\\cf1 " + Rtf(Marker(entry.kind)) + "\\cf" + std::to_string(color) + " " + Rtf(entry.text) + "\\par\n";
        }
        if (g_client.transcript.empty()) {
            rtf += "\\cf1 " + Rtf(L"Choose a server and Connect, then type commands below.") + "\\par\n";
        }
        rtf += "}";
        SCROLLINFO info = {sizeof(info), SIF_ALL};
        bool atEnd = !GetScrollInfo(session, SB_VERT, &info) || info.nPos + static_cast<int>(info.nPage) >= info.nMax - Px(20);
        SendMessageW(session, WM_SETREDRAW, FALSE, 0);
        std::pair<const std::string*, size_t> source = {&rtf, 0};
        EDITSTREAM stream = {reinterpret_cast<DWORD_PTR>(&source), 0, StreamIn};
        SendMessageW(session, EM_STREAMIN, SF_RTF, reinterpret_cast<LPARAM>(&stream));
        if (atEnd) {
            SendMessageW(session, WM_VSCROLL, SB_BOTTOM, 0);
        }
        SendMessageW(session, WM_SETREDRAW, TRUE, 0);
        InvalidateRect(session, nullptr, TRUE);
    }

    void Theme() {
        COLORREF back = look::Color(look::Role::Card);
        if (back == themedCard) {
            return;
        }
        themedCard = back;
        SendMessageW(session, EM_SETBKGNDCOLOR, 0, back);
        SetWindowTheme(session, look::Dark() ? L"DarkMode_Explorer" : nullptr, nullptr);
        shownGeneration = -1;
    }

    void Connect() {
        if (g_client.connected) {
            TheSidecar().Call("clientDisconnect", json::object(), [](const json&, const std::string& error) {
                if (!error.empty()) {
                    ReportError(error);
                }
            });
            return;
        }
        Remember();
        long long number = 0;
        std::wstring portText = GetWindowString(port), hostText = GetWindowString(host);
        bool valid = !portText.empty() && portText.size() < 6 && portText.find_first_not_of(L"0123456789") == std::wstring::npos;
        if (valid) {
            number = std::stoll(portText);
        }
        if (!valid || number < 1 || number > 65535 || hostText.empty()) {
            Append("info", L"Enter a host and a port from 1 to 65535.");
            ShowSession();
            return;
        }
        json params = {{"host", Narrow(hostText)}, {"port", number}, {"tls", SendMessageW(tls, BM_GETCHECK, 0, 0) == BST_CHECKED}};
        TheSidecar().Call("clientConnect", params, [](const json&, const std::string& error) {
            if (!error.empty()) {
                Append("error", Widen(error));
                if (g_client.view) {
                    g_client.view->Refresh();
                }
            }
        });
    }

    void Send() {
        std::wstring line = GetWindowString(command);
        if (!g_client.connected || line.empty()) {
            return;
        }
        TheSidecar().Call("clientSend", {{"data", Narrow(line)}}, [](const json&, const std::string& error) {
            if (!error.empty()) {
                Append("error", Widen(error));
                if (g_client.view) {
                    g_client.view->Refresh();
                }
            }
        });
        if (g_client.history.empty() || g_client.history.back() != line) {
            g_client.history.push_back(line);
        }
        g_client.historyIndex = g_client.history.size();
        SetWindowTextW(command, L"");
    }

    void Save() {
        std::wstring file = SaveFileDialog(MainWindow(), L"Save the session", L"Text files (*.txt)\0*.txt\0All files (*.*)\0*.*\0", L"txt", L"client-session");
        if (file.empty()) {
            return;
        }
        std::wstring text;
        for (const Entry& entry : g_client.transcript) {
            text += std::wstring(entry.kind == "sent" ? L"C: " : entry.kind == "data" ? L"S: " : L"   ") + entry.text + L"\r\n";
        }
        if (!WriteTextFile(file, text)) {
            ReportError("Could not write " + Narrow(file));
        }
    }

    // the command line: Enter sends, Up and Down recall earlier lines
    static LRESULT CALLBACK CommandProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR self) {
        auto* impl = reinterpret_cast<Impl*>(self);
        switch (message) {
            case WM_GETDLGCODE:
                if (lParam && reinterpret_cast<MSG*>(lParam)->message == WM_KEYDOWN &&
                    (reinterpret_cast<MSG*>(lParam)->wParam == VK_RETURN || reinterpret_cast<MSG*>(lParam)->wParam == VK_UP ||
                     reinterpret_cast<MSG*>(lParam)->wParam == VK_DOWN)) {
                    return DLGC_WANTMESSAGE;
                }
                break;
            case WM_KEYDOWN:
                if (wParam == VK_RETURN) {
                    impl->Send();
                    return 0;
                }
                if (wParam == VK_UP || wParam == VK_DOWN) {
                    auto& history = g_client.history;
                    size_t& index = g_client.historyIndex;
                    if (wParam == VK_UP && index > 0) {
                        index--;
                    } else if (wParam == VK_DOWN && index < history.size()) {
                        index++;
                    } else {
                        return 0;
                    }
                    std::wstring text = index < history.size() ? history[index] : L"";
                    SetWindowTextW(hwnd, text.c_str());
                    SendMessageW(hwnd, EM_SETSEL, text.size(), text.size());
                    return 0;
                }
                break;
            case WM_CHAR:
                // no beep for the Enter that sent
                if (wParam == L'\r') {
                    return 0;
                }
                break;
            case WM_NCDESTROY:
                RemoveWindowSubclass(hwnd, CommandProc, 0);
                break;
        }
        return DefSubclassProc(hwnd, message, wParam, lParam);
    }
};

ClientView::ClientView(HWND parent, const Fonts& fonts) : impl_(std::make_unique<Impl>()) {
    static HMODULE richEdit = LoadLibraryExW(L"Msftedit.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    (void)richEdit;
    Impl& v = *impl_;
    v.parent = parent;
    v.fonts = fonts;
    v.preset = ui::Choice(parent, IDC_CLIENT_PRESET);
    v.host = ui::Field(parent, IDC_CLIENT_HOST);
    SendMessageW(v.host, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(L"Host"));
    v.port = ui::Field(parent, IDC_CLIENT_PORT, ES_NUMBER);
    SendMessageW(v.port, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(L"Port"));
    v.tlsLabel = ui::Label(parent, L"TLS", 0, SS_LEFTNOWORDWRAP);
    v.tls = ui::Switch(parent, L"TLS", IDC_CLIENT_TLS);
    v.connect = ui::Button(parent, L"Connect", IDC_CLIENT_CONNECT, look::ButtonKind::Accent);
    v.save = ui::Button(parent, L"Save\u2026", kSave);
    v.clear = ui::Button(parent, L"Clear", kClear);
    v.state = ui::Label(parent, g_client.state, IDC_CLIENT_STATE, SS_LEFTNOWORDWRAP | SS_ENDELLIPSIS);
    v.session = CreateWindowExW(0, MSFTEDIT_CLASS, L"", WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | ES_MULTILINE | ES_READONLY | ES_NOHIDESEL, 0, 0, 0,
                                0, parent, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_CLIENT_SESSION)), GetModuleHandleW(nullptr), nullptr);
    SendMessageW(v.session, EM_SETTEXTMODE, TM_RICHTEXT, 0);
    SendMessageW(v.session, EM_SETMARGINS, EC_LEFTMARGIN | EC_RIGHTMARGIN, MAKELPARAM(v.Px(8), v.Px(8)));
    v.command = ui::Field(parent, IDC_CLIENT_COMMAND);
    SendMessageW(v.command, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(L"Type an IMAP or SMTP command"));
    SetWindowSubclass(v.command, Impl::CommandProc, 0, reinterpret_cast<DWORD_PTR>(&v));
    v.send = ui::Button(parent, L"Send", IDC_CLIENT_SEND, look::ButtonKind::Accent);
    SetFonts(fonts);
    if (g_client.filled) {
        SetWindowTextW(v.host, g_client.host.c_str());
        SetWindowTextW(v.port, g_client.port.c_str());
        SendMessageW(v.tls, BM_SETCHECK, g_client.tls ? BST_CHECKED : BST_UNCHECKED, 0);
    }
    g_client.view = this;
    // the servers of this app first, then any other
    TheSidecar().Call("clientPresets", json::object(), [](const json& result, const std::string& error) {
        if (!g_client.view || !error.empty()) {
            return;
        }
        Impl& w = *g_client.view->impl_;
        w.presets = result.is_array() ? result : json::array();
        SendMessageW(w.preset, CB_RESETCONTENT, 0, 0);
        for (const json& item : w.presets) {
            SendMessageW(w.preset, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(JsonText(item, "name").c_str()));
        }
        SendMessageW(w.preset, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"Other server"));
        SendMessageW(w.preset, CB_SETCURSEL, g_client.filled ? g_client.preset : 0, 0);
        if (!g_client.filled) {
            w.ApplyPreset();
            g_client.filled = true;
            w.Remember();
        }
    });
    v.Theme();
    v.UpdateControls();
    v.ShowSession();
}

ClientView::~ClientView() {
    Impl& v = *impl_;
    v.Remember();
    if (g_client.view == this) {
        g_client.view = nullptr;
    }
    for (HWND window : {v.preset, v.host, v.port, v.tlsLabel, v.tls, v.connect, v.save, v.clear, v.state, v.session, v.command, v.send}) {
        DestroyWindow(window);
    }
}

void ClientView::SetFonts(const Fonts& fonts) {
    Impl& v = *impl_;
    v.fonts = fonts;
    for (HWND window : {v.preset, v.host, v.port, v.tlsLabel, v.tls, v.connect, v.save, v.clear, v.state, v.send}) {
        SendMessageW(window, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.text), FALSE);
    }
    SendMessageW(v.command, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.mono), FALSE);
    v.shownGeneration = -1;
}

std::vector<RECT> ClientView::Cards() const {
    return {impl_->card};
}

std::vector<HWND> ClientView::Fields() const {
    return {impl_->host, impl_->port, impl_->command};
}

void ClientView::Layout(const RECT& area) {
    Impl& v = *impl_;
    int buttonHeight = ui::ButtonHeight(v.fonts.dpi), ring = ui::RingSpace(v.fonts.dpi);
    HDWP moves = BeginDeferWindowPos(16);
    auto place = [&](HWND window, int x, int y, int w, int h) { moves = DeferWindowPos(moves, window, nullptr, x, y, std::max(0, w), std::max(0, h), SWP_NOZORDER | SWP_NOACTIVATE); };
    // the connection line: the server, host, port, TLS, Connect; on two lines when the window is narrow
    int y = area.top - v.Px(12);
    int width = area.right - area.left;
    int connectWidth = std::max(ui::ButtonWidth(v.connect), v.Px(104));
    int tlsWidth = v.Px(30) + v.Px(80) + v.Px(12);
    int presetWidth = v.Px(170), hostWidth = v.Px(140), portWidth = v.Px(56);
    int firstLine = presetWidth + v.Px(18) + hostWidth + v.Px(26) + portWidth + v.Px(20);
    bool twoLines = firstLine + tlsWidth + connectWidth > width;
    if (twoLines) {
        // the server and the host share what the port leaves
        int free = width - portWidth - v.Px(18) - v.Px(26) - v.Px(8);
        presetWidth = std::max(v.Px(110), free * 5 / 9);
        hostWidth = std::max(v.Px(80), free - presetWidth);
    }
    int middle = y + buttonHeight / 2;
    int x = area.left;
    place(v.preset, x, middle - v.Px(15), presetWidth, v.Px(300));
    x += presetWidth + v.Px(18);
    // a field's frame lies 8 pixels around its words (ui::FieldFrame)
    place(v.host, x, middle - v.Px(10), hostWidth, v.Px(20));
    x += hostWidth + v.Px(26);
    place(v.port, x, middle - v.Px(10), portWidth, v.Px(20));
    x += portWidth + v.Px(20);
    if (twoLines) {
        y += buttonHeight + v.Px(6);
        middle = y + buttonHeight / 2;
        x = area.left;
    }
    place(v.tlsLabel, x, middle - v.Px(9), v.Px(30), v.Px(18));
    place(v.tls, x + v.Px(30), middle - v.Px(16), v.Px(80), v.Px(32));
    x += tlsWidth;
    place(v.connect, x - ring, y, connectWidth, buttonHeight);
    // the state, with Save and Clear of the session at the right
    y += buttonHeight + v.Px(6);
    int right = area.right + ring;
    for (HWND button : {v.clear, v.save}) {
        int w = ui::ButtonWidth(button);
        right -= w;
        place(button, right, y, w, buttonHeight);
        right -= v.Px(4);
    }
    place(v.state, area.left, y + (buttonHeight - v.Px(18)) / 2, right - area.left - v.Px(8), v.Px(18));
    y += buttonHeight + v.Px(6);
    // the session, then the command line with Send
    int bottom = area.bottom - buttonHeight - v.Px(10);
    v.card = {area.left, y, area.right, bottom};
    place(v.session, area.left + v.Px(4), y + v.Px(6), area.right - area.left - v.Px(8), bottom - y - v.Px(12));
    int sendWidth = std::max(ui::ButtonWidth(v.send), v.Px(96));
    int line = bottom + v.Px(10);
    place(v.send, area.right + ring - sendWidth, line, sendWidth, buttonHeight);
    place(v.command, area.left + v.Px(8), line + (buttonHeight - v.Px(20)) / 2, area.right - area.left - sendWidth - v.Px(24), v.Px(20));
    EndDeferWindowPos(moves);
}

void ClientView::Refresh() {
    Impl& v = *impl_;
    v.Theme();
    v.UpdateControls();
    if (v.shownGeneration != g_client.generation) {
        v.ShowSession();
    }
}

bool ClientView::Command(int id, int code) {
    Impl& v = *impl_;
    switch (id) {
        case IDC_CLIENT_PRESET:
            if (code == CBN_SELCHANGE) {
                v.ApplyPreset();
            }
            return true;
        case IDC_CLIENT_CONNECT:
            if (code == BN_CLICKED) {
                v.Connect();
            }
            return true;
        case IDC_CLIENT_SEND:
            if (code == BN_CLICKED) {
                v.Send();
            }
            return true;
        case kSave:
            if (code == BN_CLICKED) {
                v.Save();
            }
            return true;
        case kClear:
            if (code == BN_CLICKED) {
                g_client.transcript.clear();
                g_client.generation++;
                v.ShowSession();
            }
            return true;
    }
    return false;
}
