// A small modal form for the items of the lists (test accounts, rejected recipients, OAuth clients), drawn as Windows
// 11's content dialogs: the title, a label over each field, what is wrong in red under them, OK (the accent) and
// Cancel in the footer. OK checks the values and keeps the form open with the reason when they do not do
#include "app.h"

#include <uxtheme.h>

#include <algorithm>

namespace {

const wchar_t* kEditorClass = L"ImapKitDesktopEditor";
constexpr int kFirstField = 100;
constexpr int kError = 50;
// sizes at 96 DPI
// the width of the form at 96 DPI, given by EditDialog
int g_width = 420;
constexpr int kPadding = 24;
constexpr int kFooter = 80;

struct Editor;
void Resize(HWND window, Editor& editor);

struct Editor {
    const std::vector<EditorField>* fields = nullptr;
    json* values = nullptr;
    const std::function<std::wstring(const json&)>* check = nullptr;
    std::vector<HWND> controls;
    HWND error = nullptr;
    HWND note = nullptr;
    std::vector<HWND> labels;
    HFONT font = nullptr;
    UINT dpi = 96;
    bool done = false;
    bool accepted = false;
    // the user changed a field: from then on what is wrong shows under the fields as it is typed
    bool touched = false;
    // the fields are filled: their changes are the user's from now on
    bool ready = false;

    int Px(int pixels) const { return look::Scale(pixels, dpi); }

    json Read() const {
        json result = *values;
        for (size_t i = 0; i < fields->size(); i++) {
            const EditorField& field = (*fields)[i];
            if (!field.choices.empty()) {
                auto index = SendMessageW(controls[i], CB_GETCURSEL, 0, 0);
                result[field.key] = index >= 0 ? field.choices[static_cast<size_t>(index)].first : field.choices[0].first;
            } else {
                std::wstring text = GetWindowString(controls[i]);
                text.erase(0, text.find_first_not_of(L' '));
                text.erase(text.find_last_not_of(L' ') + 1);
                result[field.key] = Narrow(text);
            }
        }
        return result;
    }

    // the window's height for its fields and, when there is one, the reason under them
    int Layout(HWND window) {
        int width = Px(g_width) - 2 * Px(kPadding);
        // the caption names the form, no heading repeats it
        int y = Px(kPadding);
        if (note) {
            int noteHeight = look::TextHeight(note, font, GetWindowString(note), width);
            MoveWindow(note, Px(kPadding), y, width, noteHeight, FALSE);
            y += noteHeight + Px(14);
        }
        for (size_t i = 0; i < controls.size(); i++) {
            MoveWindow(labels[i], Px(kPadding), y, width, Px(18), FALSE);
            y += Px(22);
            if ((*fields)[i].multiline) {
                MoveWindow(controls[i], Px(kPadding) + Px(8), y + Px(6), width - Px(16), Px(160), FALSE);
                y += Px(172) + Px(14);
            } else if ((*fields)[i].choices.empty()) {
                // the field's frame lies 8 pixels around its words (ui::FieldFrame)
                MoveWindow(controls[i], Px(kPadding) + Px(8), y + Px(6), width - Px(16), Px(20), FALSE);
                y += Px(32) + Px(14);
            } else {
                MoveWindow(controls[i], Px(kPadding), y, width, Px(300), FALSE);
                y += Px(32) + Px(14);
            }
        }
        std::wstring problem = GetWindowString(error);
        ShowWindow(error, problem.empty() ? SW_HIDE : SW_SHOWNA);
        if (!problem.empty()) {
            int height = look::TextHeight(error, font, problem, width);
            MoveWindow(error, Px(kPadding), y, width, height, FALSE);
            y += height + Px(12);
        }
        int footer = y + Px(8);
        int buttonHeight = ui::ButtonHeight(dpi), buttonWidth = (width - Px(8)) / 2 + 2 * ui::RingSpace(dpi);
        int ring = ui::RingSpace(dpi);
        int top = footer + (Px(kFooter) - buttonHeight) / 2;
        MoveWindow(GetDlgItem(window, IDOK), Px(kPadding) - ring, top, buttonWidth, buttonHeight, FALSE);
        MoveWindow(GetDlgItem(window, IDCANCEL), Px(g_width) - Px(kPadding) + ring - buttonWidth, top, buttonWidth, buttonHeight, FALSE);
        footer_ = footer;
        InvalidateRect(window, nullptr, TRUE);
        return footer + Px(kFooter);
    }

    int footer_ = 0;

    // the primary button only while the values are good; what is wrong shows once the user typed
    void Check(HWND window) {
        std::wstring problem = (*check)(Read());
        EnableWindow(GetDlgItem(window, IDOK), problem.empty());
        std::wstring shown = touched ? problem : L"";
        if (GetWindowString(error) != shown) {
            SetWindowTextW(error, shown.c_str());
            Resize(window, *this);
        }
    }
};

void Resize(HWND window, Editor& editor) {
    int height = editor.Layout(window);
    RECT frame = {0, 0, editor.Px(g_width), height};
    AdjustWindowRectExForDpi(&frame, static_cast<DWORD>(GetWindowLongPtrW(window, GWL_STYLE)), FALSE,
                             static_cast<DWORD>(GetWindowLongPtrW(window, GWL_EXSTYLE)), editor.dpi);
    RECT now;
    GetWindowRect(window, &now);
    SetWindowPos(window, nullptr, 0, 0, now.right - now.left, frame.bottom - frame.top, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
}

LRESULT CALLBACK EditorProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam) {
    auto* editor = reinterpret_cast<Editor*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    switch (message) {
        case WM_ERASEBKGND:
            return 1;
        case WM_PAINT: {
            PAINTSTRUCT paint;
            HDC dc = BeginPaint(hwnd, &paint);
            RECT client;
            GetClientRect(hwnd, &client);
            if (editor) {
                look::Canvas canvas(dc, client, false, look::Color(look::Role::Layer));
                RECT footer = {client.left, editor->footer_, client.right, client.bottom};
                canvas.Fill(footer, look::Argb(255, look::Color(look::Role::Mica)));
                RECT line = {client.left, editor->footer_, client.right, editor->footer_ + 1};
                canvas.Fill(line, look::Argb(255, look::Color(look::Role::CardStroke)));
                for (size_t i = 0; i < editor->controls.size(); i++) {
                    if ((*editor->fields)[i].choices.empty()) {
                        ui::FieldFrame(canvas, editor->controls[i], hwnd);
                    }
                }
            }
            EndPaint(hwnd, &paint);
            return 0;
        }
        case WM_CTLCOLORSTATIC:
        case WM_CTLCOLOREDIT: {
            auto dc = reinterpret_cast<HDC>(wParam);
            auto control = reinterpret_cast<HWND>(lParam);
            wchar_t name[16] = L"";
            GetClassNameW(control, name, 16);
            bool field = message == WM_CTLCOLOREDIT || _wcsicmp(name, L"Edit") == 0;
            // the buttons lie on the footer
            look::Role back = field                                                                                                ? look::Role::Field
                              : (editor && control == GetDlgItem(hwnd, IDOK)) || (editor && control == GetDlgItem(hwnd, IDCANCEL)) ? look::Role::Mica
                                                                                                                                   : look::Role::Layer;
            SetTextColor(dc, look::Color(editor && control == editor->error ? look::Role::ErrorText : look::Role::Text));
            SetBkColor(dc, look::Color(back));
            return reinterpret_cast<LRESULT>(look::Brush(back));
        }
        case WM_CTLCOLORLISTBOX:
            SetTextColor(reinterpret_cast<HDC>(wParam), look::Color(look::Role::Text));
            SetBkColor(reinterpret_cast<HDC>(wParam), look::Color(look::Role::Card));
            return reinterpret_cast<LRESULT>(look::Brush(look::Role::Card));
        case WM_DRAWITEM:
            if (ui::DrawButton(*reinterpret_cast<DRAWITEMSTRUCT*>(lParam)) || ui::DrawChoiceItem(*reinterpret_cast<DRAWITEMSTRUCT*>(lParam))) {
                return TRUE;
            }
            break;
        case WM_MEASUREITEM:
            if (ui::MeasureChoice(*reinterpret_cast<MEASUREITEMSTRUCT*>(lParam), hwnd)) {
                return TRUE;
            }
            break;
        case WM_COMMAND:
            if (!editor) {
                break;
            }
            if (HIWORD(wParam) == EN_SETFOCUS || HIWORD(wParam) == EN_KILLFOCUS) {
                InvalidateRect(hwnd, nullptr, FALSE);
            }
            if ((HIWORD(wParam) == EN_CHANGE || HIWORD(wParam) == CBN_SELCHANGE) && editor->ready) {
                editor->touched = true;
                editor->Check(hwnd);
                return 0;
            }
            if (LOWORD(wParam) == IDOK && HIWORD(wParam) == BN_CLICKED) {
                json values = editor->Read();
                std::wstring problem = (*editor->check)(values);
                if (!problem.empty()) {
                    SetWindowTextW(editor->error, problem.c_str());
                    Resize(hwnd, *editor);
                    return 0;
                }
                *editor->values = values;
                editor->accepted = true;
                editor->done = true;
            } else if (LOWORD(wParam) == IDCANCEL) {
                editor->done = true;
            }
            return 0;
        case WM_CLOSE:
            if (editor) {
                editor->done = true;
            }
            return 0;
    }
    return DefWindowProcW(hwnd, message, wParam, lParam);
}

}  // namespace

bool EditDialog(HWND owner, const std::wstring& title, const std::vector<EditorField>& fields, json& values,
                const std::function<std::wstring(const json&)>& check, const wchar_t* accept, int width, const std::wstring& note) {
    g_width = width;
    HINSTANCE instance = GetModuleHandleW(nullptr);
    WNDCLASSW wc = {};
    if (!GetClassInfoW(instance, kEditorClass, &wc)) {
        wc.lpfnWndProc = EditorProc;
        wc.hInstance = instance;
        wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
        wc.lpszClassName = kEditorClass;
        RegisterClassW(&wc);
    }
    HWND root = GetAncestor(owner, GA_ROOT);
    Editor editor;
    editor.fields = &fields;
    editor.values = &values;
    editor.check = &check;
    editor.dpi = look::WindowDpi(root);
    editor.font = look::MakeFont(10.5, FW_NORMAL, editor.dpi);
    HFONT labelFont = look::MakeFont(9, FW_NORMAL, editor.dpi);

    DWORD style = WS_POPUP | WS_CAPTION | WS_SYSMENU | WS_CLIPCHILDREN;
    HWND dialog = CreateWindowExW(WS_EX_DLGMODALFRAME | WS_EX_CONTROLPARENT, kEditorClass, title.c_str(), style, 0, 0, editor.Px(g_width), editor.Px(200), root,
                                  nullptr, instance, nullptr);
    SetWindowLongPtrW(dialog, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(&editor));
    auto make = [&](HWND control, HFONT font) {
        SendMessageW(control, WM_SETFONT, reinterpret_cast<WPARAM>(font), FALSE);
        return control;
    };
    if (!note.empty()) {
        editor.note = make(ui::Label(dialog, note, 0, SS_LEFT), labelFont);
    }
    for (size_t i = 0; i < fields.size(); i++) {
        const EditorField& field = fields[i];
        editor.labels.push_back(make(ui::Label(dialog, field.label, 0, SS_LEFTNOWORDWRAP), labelFont));
        HWND control;
        int id = kFirstField + static_cast<int>(i);
        if (field.choices.empty()) {
            control = make(ui::Field(dialog, id, field.multiline ? ES_MULTILINE | ES_WANTRETURN | ES_AUTOVSCROLL | WS_VSCROLL : 0), editor.font);
            if (field.multiline) {
                // Windows 11's thin scroll bar that widens under the mouse, as WinUI's overlay scroll bar
                SetWindowTheme(control, look::Dark() ? L"DarkMode_Explorer" : L"Explorer", nullptr);
            }
            SetWindowTextW(control, JsonWords(values.value(field.key, json(""))).c_str());
        } else {
            control = make(ui::Choice(dialog, id), editor.font);
            int selected = 0;
            for (size_t c = 0; c < field.choices.size(); c++) {
                SendMessageW(control, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(field.choices[c].second.c_str()));
                if (values.value(field.key, json()) == json(field.choices[c].first)) {
                    selected = static_cast<int>(c);
                }
            }
            SendMessageW(control, CB_SETCURSEL, selected, 0);
        }
        editor.controls.push_back(control);
    }
    editor.error = make(ui::Label(dialog, L"", kError, SS_LEFT), labelFont);
    make(ui::Button(dialog, accept, IDOK, look::ButtonKind::Accent), labelFont);
    make(ui::Button(dialog, gen::words::Cancel, IDCANCEL), labelFont);
    Resize(dialog, editor);
    editor.Check(dialog);
    editor.ready = true;

    // over the middle of the main window
    RECT ownerRect, frame;
    GetWindowRect(root, &ownerRect);
    GetWindowRect(dialog, &frame);
    int frameWidth = frame.right - frame.left, frameHeight = frame.bottom - frame.top;
    SetWindowPos(dialog, nullptr, ownerRect.left + (ownerRect.right - ownerRect.left - frameWidth) / 2,
                 ownerRect.top + (ownerRect.bottom - ownerRect.top - frameHeight) / 3, 0, 0, SWP_NOSIZE | SWP_NOZORDER);
    EnableWindow(root, FALSE);
    ShowWindow(dialog, SW_SHOW);
    if (!editor.controls.empty()) {
        SetFocus(editor.controls[0]);
        SendMessageW(editor.controls[0], EM_SETSEL, 0, -1);
    }
    MSG msg = {};
    while (!editor.done && GetMessageW(&msg, nullptr, 0, 0) > 0) {
        if (!IsDialogMessageW(dialog, &msg)) {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
    if (msg.message == WM_QUIT) {
        // keep the quit for the main loop
        PostQuitMessage(static_cast<int>(msg.wParam));
    }
    EnableWindow(root, TRUE);
    SetWindowLongPtrW(dialog, GWLP_USERDATA, 0);
    DestroyWindow(dialog);
    SetActiveWindow(root);
    for (HFONT font : {editor.font, labelFont}) {
        DeleteObject(font);
    }
    return editor.accepted;
}
