// Client (docs/design.md): the plaintext client, like telnet or openssl s_client. The connection line (the server, the
// host, the port, TLS, Connect or Disconnect), the state, the session (typed lines in the accent color, the server's in
// the text color, the client's own notes quieter and errors in red, each with its marker so color is not the only
// sign, a wrapped line going on under its text) and the command line with Send; Enter sends, Up and Down recall
// earlier lines. The sidecar does the connecting (clientConnect, clientSend, clientDisconnect) and sends the client
// events; the session is kept here while other sections show
#include "app.h"

#include <richedit.h>

#include <deque>

#include <algorithm>

namespace {

struct Entry {
    // sent (C:), data (S:), info or error notes
    std::string kind;
    std::wstring text;
    // the entry's number: the session view appends the entries after the last one it shows
    long long seq = 0;
};

// past this many lines the oldest go, in a batch down to the second number
constexpr size_t kMaxLines = 20000;
constexpr size_t kKeptLines = 18000;

struct Store {
    std::deque<Entry> transcript;
    long long nextSeq = 0;
    // changes when entries went away (trimmed, cleared): the view then shows the session anew
    int dropped = 0;
    // the view is told at most every 100 milliseconds
    UINT_PTR timer = 0;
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
    g_client.transcript.push_back({kind, text, g_client.nextSeq++});
    if (g_client.transcript.size() > kMaxLines) {
        g_client.transcript.erase(g_client.transcript.begin(), g_client.transcript.begin() + static_cast<std::ptrdiff_t>(g_client.transcript.size() - kKeptLines));
        g_client.dropped++;
    }
}

const wchar_t* Marker(const std::string& kind) {
    return kind == "sent" ? L"C: " : kind == "data" ? L"S: " : kind == "error" ? L"!  " : L"   ";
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
    // what comes in a burst is shown together
    if (!g_client.timer) {
        g_client.timer = SetTimer(nullptr, 0, 100, [](HWND, UINT, UINT_PTR timer, DWORD) {
            KillTimer(nullptr, timer);
            g_client.timer = 0;
            if (g_client.view) {
                g_client.view->Refresh();
            }
        });
    }
}

struct ClientView::Impl {
    HWND parent = nullptr;
    Fonts fonts;
    HWND preset = nullptr, host = nullptr, port = nullptr, tls = nullptr, connect = nullptr, save = nullptr, clear = nullptr;
    HWND state = nullptr, session = nullptr, command = nullptr, send = nullptr;
    RECT card = {};
    json presets = json::array();
    // what the session shows: the number of the last entry, and the drop of entries it shows the session after
    long long shownSeq = -1;
    int shownDropped = -1;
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

    // the characters of a note before its value: its leading spaces and a "Label: " (as in "    SHA-256: B6:B5:...")
    static size_t NoteIndent(const Entry& entry) {
        if (entry.kind != "info" && entry.kind != "error") {
            return 0;
        }
        size_t start = entry.text.find_first_not_of(L' ');
        if (start == std::wstring::npos) {
            return 0;
        }
        size_t colon = entry.text.find(L": ", start);
        bool label = colon != std::wstring::npos && colon - start <= 24 && entry.text.find(L' ', start) >= colon;
        return label ? colon + 2 : start;
    }

    // the RTF of entries: the marker (C:, S:) dim, a wrapped line on under its text, not under the marker
    std::string SessionRtf(const std::deque<Entry>& entries, long long after, bool whole) const {
        COLORREF quiet = look::Color(look::Role::GrayText), accent = look::Color(look::Role::Accent), text = look::Color(look::Role::Text),
                 error = look::Color(look::Role::ErrorText);
        // the width of a character of the monospace font, in twips
        HDC dc = GetDC(session);
        int character = look::TextWidth(dc, fonts.mono, L"0000000000") * 144 / static_cast<int>(fonts.dpi);
        ReleaseDC(session, dc);
        int marker = character * 3;
        std::string rtf = "{\\rtf1\\ansi\\deff0{\\fonttbl{\\f0\\fmodern Cascadia Mono;}}{\\colortbl;" + RtfColor(quiet) + RtfColor(accent) + RtfColor(text) +
                          RtfColor(error) + "}\\f0\\fs18\\li" + std::to_string(marker) + "\\fi-" + std::to_string(marker) + " ";
        // the entries with a paragraph mark between them: the document's own last mark ends the last one, and entries
        // added at the end start with a mark of their own
        bool first = whole;
        for (const Entry& entry : entries) {
            if (entry.seq <= after) {
                continue;
            }
            rtf += first ? "" : "\\par\n";
            first = false;
            // a wrapped line goes on under the start of its words: after the marker, and for a note (the TLS details)
            // after its leading spaces and its "Label: " too
            int hang = marker + character * static_cast<int>(NoteIndent(entry));
            rtf += "\\pard\\li" + std::to_string(hang) + "\\fi-" + std::to_string(hang) + " ";
            int color = entry.kind == "sent" ? 2 : entry.kind == "data" ? 3 : entry.kind == "error" ? 4 : 1;
            rtf += "\\cf1 " + Rtf(Marker(entry.kind)) + "\\cf" + std::to_string(color) + " " + Rtf(entry.text);
        }
        if (whole && entries.empty()) {
            rtf += "\\cf1 " + Rtf(gen::words::ClientEmpty);
        }
        return rtf + "}";
    }

    // the session anew (after a clear, a trim or a change of the look), else only the entries that came since
    void ShowSession() {
        bool whole = shownDropped != g_client.dropped || shownSeq < 0 || (shownSeq >= 0 && g_client.transcript.empty());
        if (whole) {
            ShowRtf(session, SessionRtf(g_client.transcript, -1, true));
        } else if (g_client.nextSeq - 1 > shownSeq) {
            AppendRtf(session, SessionRtf(g_client.transcript, shownSeq, false));
        }
        shownDropped = g_client.dropped;
        shownSeq = g_client.transcript.empty() ? -1 : g_client.nextSeq - 1;
    }

    void Theme() {
        COLORREF back = look::Color(look::Role::Card);
        if (back == themedCard) {
            return;
        }
        themedCard = back;
        SendMessageW(session, EM_SETBKGNDCOLOR, 0, back);
        SetWindowTheme(session, look::Dark() ? L"DarkMode_Explorer" : nullptr, nullptr);
        shownDropped = -1;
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
            text += Marker(entry.kind) + entry.text + L"\r\n";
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
    // SSL/TLS: a check box with its words, not a switch (it says how to connect, it does not turn something on)
    v.tls = ui::CheckBox(parent, gen::words::ClientTls, IDC_CLIENT_TLS);
    v.connect = ui::Button(parent, L"Connect", IDC_CLIENT_CONNECT, look::ButtonKind::Accent);
    v.save = ui::Button(parent, L"Save\u2026", kSave);
    v.clear = ui::Button(parent, L"Clear", kClear);
    v.state = ui::Label(parent, g_client.state, IDC_CLIENT_STATE, SS_LEFTNOWORDWRAP | SS_ENDELLIPSIS);
    v.session = CreateWindowExW(0, MSFTEDIT_CLASS, L"", WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | ES_MULTILINE | ES_READONLY | ES_NOHIDESEL, 0, 0, 0,
                                0, parent, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_CLIENT_SESSION)), GetModuleHandleW(nullptr), nullptr);
    SendMessageW(v.session, EM_SETTEXTMODE, TM_RICHTEXT, 0);
    // past the default 32K characters a rich edit cuts what it is given
    SendMessageW(v.session, EM_EXLIMITTEXT, 0, 0x7FFFFFFE);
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
    for (HWND window : {v.preset, v.host, v.port, v.tls, v.connect, v.save, v.clear, v.state, v.session, v.command, v.send}) {
        DestroyWindow(window);
    }
}

void ClientView::SetFonts(const Fonts& fonts) {
    Impl& v = *impl_;
    v.fonts = fonts;
    for (HWND window : {v.preset, v.host, v.port, v.tls, v.connect, v.save, v.clear, v.state, v.send}) {
        SendMessageW(window, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.text), FALSE);
    }
    SendMessageW(v.command, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.mono), FALSE);
    v.shownDropped = -1;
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
    // the label as wide as its words (SSL/TLS), then the switch
    int tlsWidth = ui::CheckBoxWidth(v.tls) + v.Px(16);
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
    place(v.tls, x, middle - v.Px(16), ui::CheckBoxWidth(v.tls), v.Px(32));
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
    v.ShowSession();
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
                g_client.dropped++;
                v.ShowSession();
            }
            return true;
    }
    return false;
}
