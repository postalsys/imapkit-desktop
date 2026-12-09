// Accounts (docs/design.md): the test accounts in a table that stays quick with thousands of them. A list view in
// owner-data mode asks for the words of the rows it draws, so only the visible rows cost anything; the rows are drawn
// as the Sessions list's (the Windows 11 look). Above it the search, the count and the toolbar: Add, Remove and More
// (Add several, Import and Export a users file, Copy credentials, Make default). Account changes apply at once
// through the sidecar (docs/protocol.md, Accounts); its accounts and accountCounters events keep the table current
#include "app.h"

#include <algorithm>
#include <set>

namespace {

// ---- the accounts as the sidecar listed them, shared with Messages' account picker ----

struct Model {
    std::vector<AccountRow> rows;
    std::map<std::string, size_t> byUser;
    std::string defaultAccount;
    json version;
    bool loaded = false;
    // asked once: from then on every change of the list is asked again
    bool asked = false;
    SingleFlight requests;
    std::map<int, std::function<void(bool)>> listeners;
    int nextListener = 1;
};

Model g_model;

void Tell(bool list) {
    // a listener may stop listening while it is told
    auto listeners = g_model.listeners;
    for (auto& [id, changed] : listeners) {
        if (g_model.listeners.count(id)) {
            changed(list);
        }
    }
}

long long Count(const json& value) {
    return value.is_number() ? value.get<long long>() : -1;
}

// the messages (null: not opened yet) and the sessions of an account, of accountList or accountCounters
void ReadCounters(AccountRow& row, const json& item) {
    row.messages = Count(item.value("messages", json()));
    row.sessions = std::max(0LL, Count(item.value("sessions", json())));
}

int CompareNames(const std::wstring& a, const std::wstring& b);

void Fetch() {
    g_model.asked = true;
    g_model.requests.Run([](std::function<void()> done) {
        TheSidecar().Call("accountList", json::object(), [done](const json& result, const std::string& error) {
            if (error.empty() && result.is_object()) {
                g_model.rows.clear();
                g_model.byUser.clear();
                for (const json& item : result.value("accounts", json::array())) {
                    AccountRow row;
                    row.user = JsonString(item, "user");
                    row.name = Widen(row.user);
                    row.lower = LowerCase(row.name);
                    row.password = JsonText(item, "password");
                    ReadCounters(row, item);
                    g_model.byUser[row.user] = g_model.rows.size();
                    g_model.rows.push_back(std::move(row));
                }
                // the place of each name in the natural order, once per list: the tables sort by it and break ties
                // with it without comparing names again
                std::vector<size_t> byName(g_model.rows.size());
                for (size_t i = 0; i < byName.size(); i++) {
                    byName[i] = i;
                }
                std::sort(byName.begin(), byName.end(), [](size_t a, size_t b) { return CompareNames(g_model.rows[a].name, g_model.rows[b].name) < 0; });
                for (size_t place = 0; place < byName.size(); place++) {
                    g_model.rows[byName[place]].rank = static_cast<int>(place);
                }
                g_model.defaultAccount = JsonString(result, "defaultAccount");
                g_model.version = result.value("version", json());
                g_model.loaded = true;
                Tell(true);
            }
            done();
        });
    });
}

// the sidecar's sentence of what a change did, or its error, where the user looks
void ShowResult(const json& result, const std::string& error);

}  // namespace

int DefaultTagWidth(HDC dc, HFONT font, UINT dpi) {
    return look::TextWidth(dc, font, gen::words::DefaultBadge) + look::Scale(14, dpi);
}

void DrawDefaultTag(look::Canvas& canvas, int left, int middle, HFONT font, UINT dpi) {
    RECT tag = {left, middle - look::Scale(10, dpi), left + DefaultTagWidth(canvas.dc(), font, dpi), middle + look::Scale(10, dpi)};
    canvas.Fill(tag, look::Argb(look::Dark() ? 56 : 28, look::Color(look::Role::Accent)), look::Scale(10, dpi));
    canvas.Text(gen::words::DefaultBadge, tag, look::Color(look::Role::Accent), font, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
}

std::wstring LowerCase(std::wstring text) {
    std::transform(text.begin(), text.end(), text.begin(), towlower);
    return text;
}

std::wstring CountText(long long count) {
    std::wstring digits = std::to_wstring(count);
    // the user's separator of thousands, read once (the rows draw their counts on every paint)
    static wchar_t separator[8] = L"";
    if (!separator[0] && !GetLocaleInfoEx(LOCALE_NAME_USER_DEFAULT, LOCALE_STHOUSAND, separator, static_cast<int>(std::size(separator)))) {
        wcscpy_s(separator, L",");
    }
    NUMBERFMTW format = {};
    format.Grouping = 3;
    format.lpDecimalSep = const_cast<wchar_t*>(L".");
    format.lpThousandSep = separator;
    format.NegativeOrder = 1;
    wchar_t text[64];
    return GetNumberFormatEx(LOCALE_NAME_USER_DEFAULT, 0, digits.c_str(), &format, text, static_cast<int>(std::size(text))) > 0 ? std::wstring(text) : digits;
}

const std::vector<AccountRow>& AccountList() {
    return g_model.rows;
}

bool HasAccount(const std::string& user) {
    return g_model.byUser.count(user) > 0;
}

const std::string& DefaultAccount() {
    return g_model.defaultAccount;
}

bool AccountListLoaded() {
    return g_model.loaded;
}

void LoadAccountList() {
    if (!g_model.asked) {
        Fetch();
    }
}

int ListenToAccounts(std::function<void(bool)> changed) {
    int id = g_model.nextListener++;
    g_model.listeners[id] = std::move(changed);
    return id;
}

void StopListening(int id) {
    g_model.listeners.erase(id);
}

void AccountsEvent(const std::string& name, const json& data) {
    json version = data.is_object() ? data.value("version", json()) : json();
    if (name == "accounts") {
        // the list changed: asked again, when something uses it
        if (g_model.asked && version != g_model.version) {
            Fetch();
        }
        return;
    }
    // the counters of some accounts, of the list this shell has (a newer list brings its own)
    if (!g_model.loaded || version != g_model.version) {
        return;
    }
    bool changed = false;
    for (const json& item : data.value("accounts", json::array())) {
        auto found = g_model.byUser.find(JsonString(item, "user"));
        if (found == g_model.byUser.end()) {
            continue;
        }
        ReadCounters(g_model.rows[found->second], item);
        changed = true;
    }
    if (changed) {
        Tell(false);
    }
}

// ---- the view ----

namespace {

AccountsView* g_view = nullptr;

enum Column { kUser, kPassword, kMessages, kSessions, kColumns };
constexpr const wchar_t* kTitles[kColumns] = {gen::words::ColumnUser, gen::words::ColumnPassword, gen::words::ColumnMessages, gen::words::ColumnSessions};

// the columns of counts, their words at the right
bool IsCount(int column) {
    return column == kMessages || column == kSessions;
}
// sizes at 96 DPI
constexpr int kSearchWidth = 280;
// how long what a change did shows after the count
constexpr UINT kStatusFor = 6000;

// the words of a cell, "-" for messages of an account not opened yet
std::wstring CellText(const AccountRow& row, int column) {
    switch (column) {
        case kUser:
            return row.name;
        case kPassword:
            return row.password;
        case kMessages:
            return row.messages < 0 ? L"-" : CountText(row.messages);
        default:
            return CountText(row.sessions);
    }
}

// whether the user name of `row` holds `needle` (lower case), every row for an empty one
bool Matches(const AccountRow& row, const std::wstring& needle) {
    return needle.empty() || row.lower.find(needle) != std::wstring::npos;
}

}  // namespace

std::vector<size_t> MatchingAccounts(const std::wstring& text) {
    std::wstring needle = LowerCase(text);
    std::vector<size_t> found;
    found.reserve(g_model.rows.size());
    for (size_t i = 0; i < g_model.rows.size(); i++) {
        if (Matches(g_model.rows[i], needle)) {
            found.push_back(i);
        }
    }
    return found;
}

namespace {

// names in the natural order of File Explorer (user2 before user10), case ignored; the same names in code point order
int CompareNames(const std::wstring& a, const std::wstring& b) {
    int order = CompareStringEx(LOCALE_NAME_USER_DEFAULT, SORT_DIGITSASNUMBERS | LINGUISTIC_IGNORECASE, a.c_str(), static_cast<int>(a.size()), b.c_str(),
                                static_cast<int>(b.size()), nullptr, nullptr, 0);
    if (order == CSTR_EQUAL || order == 0) {
        return a.compare(b);
    }
    return order == CSTR_LESS_THAN ? -1 : 1;
}

LRESULT CALLBACK ListProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR);

}  // namespace

struct AccountsView::Impl {
    HWND parent = nullptr;
    Fonts fonts;
    HWND list = nullptr, search = nullptr, count = nullptr, add = nullptr, remove = nullptr, more = nullptr, tip = nullptr;
    RECT card = {};
    // the rows shown: indexes into the model's, filtered and sorted
    std::vector<size_t> shown;
    // every account in the order of the table, and whether it is in that order (not after a new list or sort)
    std::vector<size_t> order;
    bool sorted = false;
    // the width the columns were sized for
    int sizedFor = -1;
    int sortColumn = kUser;
    bool ascending = true;
    int listener = 0;
    // the selection changes while the rows are set: not the user's
    bool filling = false;
    // what the last change did, shown after the count for a while
    std::wstring status;
    UINT_PTR statusTimer = 0;
    // the cell under the mouse whose tooltip shows ("Not opened yet")
    long long tipCell = -1;
    COLORREF themedCard = CLR_INVALID;

    int Px(int pixels) const { return look::Scale(pixels, fonts.dpi); }

    const AccountRow* RowAt(int index) const {
        if (index < 0 || static_cast<size_t>(index) >= shown.size() || shown[static_cast<size_t>(index)] >= g_model.rows.size()) {
            return nullptr;
        }
        return &g_model.rows[shown[static_cast<size_t>(index)]];
    }

    std::vector<std::string> SelectedUsers() const {
        std::vector<std::string> users;
        for (int index = ListView_GetNextItem(list, -1, LVNI_SELECTED); index >= 0; index = ListView_GetNextItem(list, index, LVNI_SELECTED)) {
            if (const AccountRow* row = RowAt(index)) {
                users.push_back(row->user);
            }
        }
        return users;
    }

    // ---- the rows ----

    bool Before(size_t a, size_t b) const {
        const AccountRow& x = g_model.rows[a];
        const AccountRow& y = g_model.rows[b];
        int diff = 0;
        switch (sortColumn) {
            case kUser:
                diff = x.rank - y.rank;
                break;
            case kPassword:
                diff = CompareNames(x.password, y.password);
                break;
            case kMessages:
                // not opened (-1) before 0
                diff = x.messages < y.messages ? -1 : x.messages > y.messages ? 1 : 0;
                break;
            default:
                diff = x.sessions < y.sessions ? -1 : x.sessions > y.sessions ? 1 : 0;
                break;
        }
        if (diff != 0) {
            return ascending ? diff < 0 : diff > 0;
        }
        // ties by user name, from A
        return x.rank < y.rank;
    }

    // the rows for the search and the order, keeping the selection, the focused row and the scrolling. Every account
    // in the order is kept (`order`) and sorted again only when the list, the order or the counts it goes by changed,
    // so a keystroke in the search only filters
    void Rebuild() {
        std::vector<std::string> selectedUsers = SelectedUsers();
        std::set<std::string> selected(selectedUsers.begin(), selectedUsers.end());
        const AccountRow* focusedRow = RowAt(ListView_GetNextItem(list, -1, LVNI_FOCUSED));
        std::string focused = focusedRow ? focusedRow->user : std::string();
        // the row Shift extends a selection from
        const AccountRow* markRow = RowAt(ListView_GetSelectionMark(list));
        std::string mark = markRow ? markRow->user : std::string();
        if (!sorted) {
            order = MatchingAccounts(L"");
            std::sort(order.begin(), order.end(), [this](size_t a, size_t b) { return Before(a, b); });
            sorted = true;
        }
        std::wstring needle = LowerCase(GetWindowString(search));
        shown.clear();
        for (size_t index : order) {
            if (Matches(g_model.rows[index], needle)) {
                shown.push_back(index);
            }
        }
        filling = true;
        ListView_SetItemCountEx(list, static_cast<int>(shown.size()), LVSICF_NOSCROLL | LVSICF_NOINVALIDATEALL);
        // the rows may have brought or taken the scroll bar
        SizeColumns();
        ListView_SetItemState(list, -1, 0, LVIS_SELECTED | LVIS_FOCUSED);
        for (size_t i = 0; i < shown.size() && (!selected.empty() || !focused.empty() || !mark.empty()); i++) {
            const std::string& user = g_model.rows[shown[i]].user;
            UINT state = (selected.count(user) ? LVIS_SELECTED : 0) | (user == focused ? LVIS_FOCUSED : 0);
            if (state) {
                ListView_SetItemState(list, static_cast<int>(i), state, state);
            }
            if (user == mark) {
                ListView_SetSelectionMark(list, static_cast<int>(i));
            }
        }
        filling = false;
        InvalidateRect(list, nullptr, FALSE);
        UpdateCount();
        UpdateButtons();
    }

    // the counters of some accounts changed: drawn again, sorted again when the order is by them
    void CountersChanged() {
        if (IsCount(sortColumn) && !std::is_sorted(order.begin(), order.end(), [this](size_t a, size_t b) { return Before(a, b); })) {
            sorted = false;
            Rebuild();
        } else {
            InvalidateRect(list, nullptr, FALSE);
        }
    }

    void UpdateCount() {
        size_t total = g_model.rows.size();
        std::wstring text;
        if (!g_model.loaded) {
            text.clear();
        } else if (GetWindowTextLengthW(search) > 0) {
            text = Words(gen::words::AccountsFiltered,
                         {{L"{shown}", CountText(static_cast<long long>(shown.size()))}, {L"{n}", CountText(static_cast<long long>(total))}});
        } else {
            text = total == 1 ? std::wstring(gen::words::AccountsCountOne)
                              : Words(gen::words::AccountsCount, {{L"{n}", CountText(static_cast<long long>(total))}});
        }
        if (!status.empty()) {
            text += L"  ·  " + status;
        }
        if (GetWindowString(count) != text) {
            SetWindowTextW(count, text.c_str());
        }
    }

    void UpdateButtons() {
        UINT selected = ListView_GetSelectedCount(list);
        // at least one account stays
        EnableWindow(remove, selected > 0 && selected < g_model.rows.size());
    }

    void ShowStatus(const std::wstring& text) {
        status = text;
        UpdateCount();
        if (statusTimer) {
            KillTimer(nullptr, statusTimer);
        }
        statusTimer = SetTimer(nullptr, 0, kStatusFor, [](HWND, UINT, UINT_PTR timer, DWORD) {
            KillTimer(nullptr, timer);
            if (g_view && g_view->impl().statusTimer == timer) {
                g_view->impl().statusTimer = 0;
                g_view->impl().status.clear();
                g_view->impl().UpdateCount();
            }
        });
    }

    void SortBy(int column) {
        if (column == sortColumn) {
            ascending = !ascending;
        } else {
            sortColumn = column;
            // names from A, counts from the largest
            ascending = column == kUser || column == kPassword;
        }
        ShowSortArrow();
        sorted = false;
        Rebuild();
        int focused = ListView_GetNextItem(list, -1, LVNI_FOCUSED);
        ListView_EnsureVisible(list, focused >= 0 ? focused : 0, FALSE);
    }

    void ShowSortArrow() {
        HWND header = ListView_GetHeader(list);
        for (int column = 0; column < kColumns; column++) {
            HDITEMW item = {HDI_FORMAT};
            Header_GetItem(header, column, &item);
            item.fmt &= ~(HDF_SORTUP | HDF_SORTDOWN);
            if (column == sortColumn) {
                item.fmt |= ascending ? HDF_SORTUP : HDF_SORTDOWN;
            }
            Header_SetItem(header, column, &item);
        }
    }

    // ---- drawing ----

    // a row drawn as the Sessions list's: a tint under the mouse, the selection a subtle fill with 4 pixel corners and
    // an accent pill at its left; the default account's name with a Default tag after it, "-" for messages not
    // counted yet in the quiet color, the counts at the right of their columns
    void DrawRow(NMLVCUSTOMDRAW* draw) {
        int index = static_cast<int>(draw->nmcd.dwItemSpec);
        const AccountRow* row = RowAt(index);
        RECT box;
        if (!row || !ListView_GetItemRect(list, index, &box, LVIR_BOUNDS)) {
            return;
        }
        RECT client;
        GetClientRect(list, &client);
        box.left = client.left;
        box.right = client.right;
        bool selected = ListView_GetItemState(list, index, LVIS_SELECTED) != 0;
        bool hot = (draw->nmcd.uItemState & CDIS_HOT) != 0;
        look::Canvas canvas(draw->nmcd.hdc, box, false, look::Color(look::Role::Card));
        look::ListRowBack(canvas, box, selected, hot, fonts.dpi);
        COLORREF ink = look::Color(look::Role::Text), quiet = look::Color(look::Role::GrayText);
        for (int column = 0; column < kColumns; column++) {
            RECT cell;
            if (ListView_GetColumnWidth(list, column) <= 0 || !Header_GetItemRect(ListView_GetHeader(list), column, &cell)) {
                continue;
            }
            bool number = IsCount(column);
            RECT text = CellWords(cell, box);
            std::wstring words = CellText(*row, column);
            UINT format = DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS | (number ? DT_RIGHT : DT_LEFT);
            if (column == kUser && row->user == g_model.defaultAccount) {
                // the tag after the name, the name cut short before it when the column is narrow
                int tagWidth = DefaultTagWidth(canvas.dc(), fonts.text, fonts.dpi);
                int room = text.right - text.left - tagWidth - Px(8);
                RECT name = text;
                name.right = name.left + std::min(look::TextWidth(canvas.dc(), fonts.text, words), std::max(0, room));
                canvas.Text(words, name, ink, fonts.text, format);
                DrawDefaultTag(canvas, name.right + Px(8), (box.top + box.bottom) / 2, fonts.text, fonts.dpi);
                continue;
            }
            canvas.Text(words, text, column == kMessages && row->messages < 0 ? quiet : ink, fonts.text, format);
        }
    }

    // where a column's words lie, in the header and in the rows alike: 12 pixels in from its edges (the names from the
    // left, the counts from the right)
    RECT CellWords(const RECT& column, const RECT& row) const { return {column.left + Px(12), row.top, column.right - Px(12), row.bottom}; }

    // a column's heading as the rows' cells: its words where theirs are, a tint under the mouse, a line between the
    // headings, and the order's chevron above the words of the column the rows go by
    void DrawHeading(const NMCUSTOMDRAW& draw) {
        int column = static_cast<int>(draw.dwItemSpec);
        RECT box = draw.rc;
        look::Canvas canvas(draw.hdc, box, false, look::Color(look::Role::Card));
        if (draw.uItemState & (CDIS_HOT | CDIS_SELECTED)) {
            canvas.Fill({box.left + Px(2), box.top + Px(2), box.right - Px(2), box.bottom - Px(2)}, look::fill::Hot(look::Dark()), Px(4));
        }
        if (column < kColumns - 1) {
            canvas.Fill({box.right - 1, box.top + Px(6), box.right, box.bottom - Px(6)}, look::Argb(255, look::Color(look::Role::Divider)));
        }
        if (column == sortColumn) {
            const look::AlphaMask& chevron = CachedIcon(ascending ? "chevron_up" : "chevron_down", Px(10));
            canvas.Mask(chevron, (box.left + box.right - chevron.size) / 2, box.top, look::Color(look::Role::GrayText));
        }
        canvas.Text(column < kColumns ? kTitles[column] : L"", CellWords(box, box), look::Color(look::Role::Text), fonts.text,
                    DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS | (IsCount(column) ? DT_RIGHT : DT_LEFT));
    }

    // nothing matches the search: said in the middle of the empty list
    void DrawNoMatch(HDC dc) {
        RECT area, columns;
        GetClientRect(list, &area);
        GetWindowRect(ListView_GetHeader(list), &columns);
        area.top += columns.bottom - columns.top + Px(24);
        area.bottom = area.top + Px(24);
        look::Canvas canvas(dc, area, false, look::Color(look::Role::Card));
        canvas.Text(gen::words::AccountsNoMatch, area, look::Color(look::Role::GrayText), fonts.text, DT_CENTER | DT_SINGLELINE | DT_NOPREFIX);
    }

    // the words for screen readers and for the list's own search: the cells', "Not opened yet" for a "-"
    void DispInfo(NMLVDISPINFOW* info) {
        const AccountRow* row = RowAt(info->item.iItem);
        if (!row || !(info->item.mask & LVIF_TEXT) || !info->item.pszText || info->item.cchTextMax <= 0) {
            return;
        }
        std::wstring words = CellText(*row, info->item.iSubItem);
        if (info->item.iSubItem == kUser && row->user == g_model.defaultAccount) {
            words += L", " + std::wstring(gen::words::DefaultBadge);
        } else if (info->item.iSubItem == kMessages && row->messages < 0) {
            words = gen::words::NotOpened;
        }
        wcsncpy_s(info->item.pszText, static_cast<size_t>(info->item.cchTextMax), words.c_str(), _TRUNCATE);
    }

    // typing a name in the list goes to the first row from the focused one on that starts with it
    int FindItem(const NMLVFINDITEMW* find) const {
        if (!(find->lvfi.flags & (LVFI_STRING | LVFI_PARTIAL)) || !find->lvfi.psz || shown.empty()) {
            return -1;
        }
        std::wstring prefix = LowerCase(find->lvfi.psz);
        int start = std::max(0, find->iStart);
        for (size_t step = 0; step < shown.size(); step++) {
            size_t index = (static_cast<size_t>(start) + step) % shown.size();
            if (g_model.rows[shown[index]].lower.compare(0, prefix.size(), prefix) == 0) {
                return static_cast<int>(index);
            }
        }
        return -1;
    }

    // the tooltip of a "-": the cell under the mouse, a tool of its own while it is one
    void TrackTip(POINT at) {
        LVHITTESTINFO hit = {};
        hit.pt = at;
        ListView_SubItemHitTest(list, &hit);
        const AccountRow* row = hit.iItem >= 0 && hit.iSubItem == kMessages ? RowAt(hit.iItem) : nullptr;
        long long cell = row && row->messages < 0 ? hit.iItem : -1;
        if (cell == tipCell) {
            return;
        }
        tipCell = cell;
        TOOLINFOW tool = {sizeof(tool)};
        tool.hwnd = list;
        tool.uId = 1;
        SendMessageW(tip, TTM_DELTOOL, 0, reinterpret_cast<LPARAM>(&tool));
        if (cell < 0) {
            return;
        }
        ListView_GetSubItemRect(list, hit.iItem, kMessages, LVIR_LABEL, &tool.rect);
        tool.uFlags = TTF_SUBCLASS;
        tool.lpszText = const_cast<wchar_t*>(gen::words::NotOpened);
        SendMessageW(tip, TTM_ADDTOOL, 0, reinterpret_cast<LPARAM>(&tool));
    }

    // ---- layout and look ----

    // User name takes the width the others leave (the list's client area, without the scroll bar when it shows)
    void SizeColumns() {
        RECT client;
        GetClientRect(list, &client);
        if (client.right == sizedFor) {
            return;
        }
        sizedFor = client.right;
        const int widths[] = {0, 180, 110, 100};
        int used = 0;
        for (int column = kPassword; column < kColumns; column++) {
            ListView_SetColumnWidth(list, column, Px(widths[column]));
            used += Px(widths[column]);
        }
        ListView_SetColumnWidth(list, kUser, std::max(Px(160), static_cast<int>(client.right) - used));
    }

    void Theme() {
        if (themedCard == look::Color(look::Role::Card)) {
            return;
        }
        themedCard = look::Color(look::Role::Card);
        look::ThemeList(list);
    }

    // ---- the commands ----

    void Edit(int index) {
        const AccountRow* row = index >= 0 ? RowAt(index) : nullptr;
        std::string original = row ? row->user : std::string();
        json values = row ? json{{"username", row->user}, {"password", Narrow(row->password)}} : json::object();
        bool ok = EditDialog(
            MainWindow(), row ? L"Edit test account" : L"Add test account",
            {{gen::words::ColumnUser, "username", {}}, {gen::words::ColumnPassword, "password", {}}}, values,
            [original](const json& v) -> std::wstring {
                std::wstring name = JsonText(v, "username");
                if (name.empty()) {
                    return gen::words::UserNameMissing;
                }
                if (name.find_first_of(L" \t") != std::wstring::npos) {
                    return gen::words::UserNameSpaces;
                }
                std::string user = Narrow(name);
                if (user != original && g_model.byUser.count(user)) {
                    return Words(gen::words::AccountExists, {{L"{name}", name}});
                }
                if (JsonText(v, "password").empty()) {
                    return gen::words::PasswordMissing;
                }
                return L"";
            },
            // the primary button says what it does: Add a new account, Save the changes
            row ? gen::words::SaveItem : gen::words::AddItem);
        if (!ok) {
            return;
        }
        std::string username = JsonString(values, "username"), password = JsonString(values, "password");
        if (!row) {
            TheSidecar().Call("addAccount", {{"username", username}, {"password", password}}, ShowResult);
            return;
        }
        json params = {{"user", original}};
        if (username != original) {
            params["username"] = username;
        }
        if (Widen(password) != row->password) {
            params["password"] = password;
        }
        if (params.size() > 1) {
            TheSidecar().Call("updateAccount", params, ShowResult);
        }
    }

    void Remove() {
        std::vector<std::string> users = SelectedUsers();
        if (users.empty() || users.size() >= g_model.rows.size()) {
            return;
        }
        // asked first only when connected sessions go with them
        TheSidecar().Call("accountSessions", {{"users", users}}, [users](const json& result, const std::string& error) {
            if (!error.empty()) {
                ReportError(error);
                return;
            }
            // the app's own dialog, Cancel the default: removing is for good
            if (result.value("sessions", 0LL) > 0 &&
                !ConfirmDialog(MainWindow(), JsonText(result, "title"), JsonText(result, "text"), gen::words::RemoveAction)) {
                return;
            }
            TheSidecar().Call("removeAccounts", {{"users", users}}, ShowResult);
        });
    }

    void MakeDefault() {
        std::vector<std::string> users = SelectedUsers();
        if (users.size() == 1 && users[0] != g_model.defaultAccount) {
            TheSidecar().Call("setDefaultAccount", {{"user", users[0]}}, ShowResult);
        }
    }

    void CopyCredentials() {
        std::vector<std::string> users = SelectedUsers();
        json params = json::object();
        if (!users.empty()) {
            params["users"] = users;
        }
        TheSidecar().Call("accountCredentials", params, [](const json& result, const std::string& error) {
            if (!error.empty()) {
                ReportError(error);
                return;
            }
            CopyToClipboard(MainWindow(), JsonText(result, "text"));
            if (g_view) {
                g_view->impl().ShowStatus(gen::words::CredentialsCopied);
            }
        });
    }

    // the menu of More, or of the rows (a right click): the commands that apply, by their ids (Edit has its own)
    void Menu(POINT at, bool rows) {
        constexpr int kEdit = 1;
        auto id = [](gen::Command command) { return 100 + static_cast<int>(command); };
        std::vector<std::string> users = SelectedUsers();
        bool oneOther = users.size() == 1 && users[0] != g_model.defaultAccount;
        struct Item {
            gen::Command command;
            bool enabled;
            bool separatorBefore;
        };
        std::vector<Item> items;
        if (rows) {
            items = {{gen::Command::MakeDefault, oneOther, false},
                     {gen::Command::CopyCredentials, true, false},
                     {gen::Command::RemoveAccounts, IsWindowEnabled(remove) != FALSE, true}};
        } else {
            items = {{gen::Command::AddAccounts, true, false},
                     {gen::Command::ImportUsers, true, false},
                     {gen::Command::ExportUsers, true, false},
                     {gen::Command::CopyCredentials, true, true},
                     {gen::Command::MakeDefault, oneOther, false}};
        }
        HMENU menu = CreatePopupMenu();
        std::wstring used;
        if (rows) {
            AppendMenuW(menu, MF_STRING | (users.size() == 1 ? 0 : MF_GRAYED), kEdit, MenuItemWords(gen::words::Edit, used).c_str());
        }
        for (const Item& item : items) {
            if (item.separatorBefore) {
                AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
            }
            const gen::CommandInfo& info = CommandInfoOf(item.command);
            // Copy credentials says whose: of the selected accounts, else of all (the command's label)
            std::wstring label = info.label;
            if (item.command == gen::Command::CopyCredentials && !users.empty()) {
                label = users.size() == 1 ? gen::words::CopyCredentialsOne
                                          : Words(gen::words::CopyCredentialsSome, {{L"{n}", CountText(static_cast<long long>(users.size()))}});
            }
            std::wstring words = MenuItemWords(label, used, info.accessKey) + (item.command == gen::Command::RemoveAccounts ? L"\tDel" : L"");
            AppendMenuW(menu, MF_STRING | (item.enabled ? 0 : MF_GRAYED), id(item.command), words.c_str());
        }
        // More's menu hangs from its right edge, inside the window
        UINT align = rows ? TPM_LEFTALIGN : TPM_RIGHTALIGN;
        int chosen = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | align, at.x, at.y, 0, parent, nullptr);
        DestroyMenu(menu);
        if (chosen == kEdit) {
            Edit(ListView_GetNextItem(list, -1, LVNI_SELECTED));
        } else if (chosen >= id(gen::Command::StartServer)) {
            RunCommand(static_cast<gen::Command>(chosen - id(gen::Command::StartServer)));
        }
    }
};

namespace {

void ShowResult(const json& result, const std::string& error) {
    if (!error.empty()) {
        ReportError(error);
    } else if (g_view && result.is_object() && !JsonText(result, "text").empty()) {
        g_view->impl().ShowStatus(JsonText(result, "text"));
    }
}

// the list keeps Enter and Delete (the dialog keys of the window would take them), its header draws its words in the
// text's color (its dark theme draws them black)
LRESULT CALLBACK ListProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR) {
    switch (message) {
        case WM_GETDLGCODE:
            if (const auto* key = reinterpret_cast<const MSG*>(lParam);
                key && key->message == WM_KEYDOWN && (key->wParam == VK_RETURN || key->wParam == VK_DELETE)) {
                return DLGC_WANTMESSAGE;
            }
            break;
        case WM_MOUSEMOVE:
            if (g_view) {
                g_view->impl().TrackTip({GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam)});
            }
            break;
        case WM_NOTIFY: {
            // the header's headings drawn here, lined up with the cells
            auto* draw = reinterpret_cast<NMCUSTOMDRAW*>(lParam);
            if (g_view && draw->hdr.hwndFrom == ListView_GetHeader(hwnd) && draw->hdr.code == NM_CUSTOMDRAW) {
                if (draw->dwDrawStage == CDDS_PREPAINT) {
                    return CDRF_NOTIFYITEMDRAW;
                }
                if (draw->dwDrawStage == CDDS_ITEMPREPAINT) {
                    g_view->impl().DrawHeading(*draw);
                    return CDRF_SKIPDEFAULT;
                }
            }
            break;
        }
        case WM_NCDESTROY:
            RemoveWindowSubclass(hwnd, ListProc, 0);
            break;
    }
    return DefSubclassProc(hwnd, message, wParam, lParam);
}

// ---- the dialogs ----

void AddSeveral() {
    json values = {
        {"pattern", Narrow(gen::words::AddSeveralPatternDefault)}, {"count", "10"}, {"start", "1"}, {"pad", false}, {"mode", "same"}, {"password", "testpass"}};
    auto sameFor = [](const json& v) { return JsonString(v, "mode") == "same"; };
    // the request of the values: numbers as numbers, the password only when it is the same for all
    auto request = [sameFor](const json& v) {
        // (a pasted value may hold more than digits: the sidecar says what is wrong with -1)
        auto number = [&](const char* key) {
            std::string digits = JsonString(v, key);
            bool valid = !digits.empty() && digits.size() <= 10 && std::all_of(digits.begin(), digits.end(), [](char c) { return c >= '0' && c <= '9'; });
            return valid ? std::stoll(digits) : -1LL;
        };
        json params = {{"pattern", JsonString(v, "pattern")}, {"count", number("count")}, {"start", number("start")}, {"pad", v.value("pad", false)}};
        if (sameFor(v)) {
            params["password"] = JsonString(v, "password");
        }
        return params;
    };
    std::vector<EditorField> fields = {
        {.label = gen::words::AddSeveralPattern, .key = "pattern", .note = gen::words::AddSeveralPatternNote},
        {.label = gen::words::AddSeveralCount, .key = "count", .number = true},
        {.label = gen::words::AddSeveralFirst, .key = "start", .number = true},
        {.label = gen::words::AddSeveralPad, .key = "pad", .toggle = true, .note = gen::words::AddSeveralPadNote},
        {.label = gen::words::ColumnPassword,
         .key = "mode",
         .choices = {{"same", gen::words::AddSeveralSamePassword}, {"generate", gen::words::AddSeveralGenerate}}},
        // under its choice, named for screen readers as it has no label
        {.key = "password", .enabled = sameFor, .accessibleName = gen::words::ColumnPassword},
    };
    bool ok = EditDialog(
        MainWindow(), gen::words::AddSeveralTitle, fields, values,
        [sameFor](const json& v) -> std::wstring {
            if (sameFor(v) && JsonText(v, "password").empty()) {
                return gen::words::PasswordMissing;
            }
            return L"";
        },
        gen::words::AddSeveralAction, 440, L"",
        // the first and last names and how many exist, from the sidecar as the values change
        [request](const json& v, std::function<void(const std::wstring&, const std::wstring&)> show) {
            TheSidecar().Call("previewAccounts", request(v), [show](const json& result, const std::string& error) {
                if (!error.empty()) {
                    show(L"", Widen(error));
                    return;
                }
                long long count = result.value("count", 0LL);
                std::wstring text = count == 1
                                        ? Words(gen::words::AddSeveralPreviewOne, {{L"{first}", JsonText(result, "first")}})
                                        : Words(
                                              gen::words::AddSeveralPreview,
                                              {{L"{count}", CountText(count)}, {L"{first}", JsonText(result, "first")}, {L"{last}", JsonText(result, "last")}});
                std::wstring existing = JsonText(result, "text");
                show(existing.empty() ? text : text + L"\n" + existing, L"");
            });
        });
    if (ok) {
        TheSidecar().Call("addAccounts", request(values), ShowResult);
    }
}

const wchar_t kUsersFilter[] = L"Users files (*.csv, *.json)\0*.csv;*.json;*.txt\0All files (*.*)\0*.*\0";

void ImportUsers() {
    std::wstring file = OpenFileDialog(MainWindow(), CommandInfoOf(gen::Command::ImportUsers).label, kUsersFilter);
    if (file.empty()) {
        return;
    }
    // Add or Replace, with what Replace does under them
    enum { kAdd = 100, kReplace };
    TASKDIALOG_BUTTON buttons[] = {{kAdd, gen::words::ImportUsersAdd}, {kReplace, gen::words::ImportUsersReplace}};
    TASKDIALOGCONFIG dialog = {sizeof(dialog)};
    dialog.hwndParent = MainWindow();
    dialog.dwFlags = TDF_POSITION_RELATIVE_TO_WINDOW | TDF_ALLOW_DIALOG_CANCELLATION;
    dialog.dwCommonButtons = TDCBF_CANCEL_BUTTON;
    dialog.pszWindowTitle = gen::words::AppName;
    dialog.pszMainInstruction = gen::words::ImportUsersTitle;
    dialog.pszContent = gen::words::ImportUsersText;
    dialog.pszFooterIcon = TD_WARNING_ICON;
    dialog.pszFooter = gen::words::ImportUsersReplaceNote;
    dialog.cButtons = static_cast<UINT>(std::size(buttons));
    dialog.pButtons = buttons;
    dialog.nDefaultButton = kAdd;
    int pressed = 0;
    if (FAILED(TaskDialogIndirect(&dialog, &pressed, nullptr, nullptr)) || (pressed != kAdd && pressed != kReplace)) {
        return;
    }
    TheSidecar().Call("importUsers", {{"file", Narrow(file)}, {"mode", pressed == kAdd ? "add" : "replace"}}, ShowResult);
}

void ExportUsers() {
    std::wstring file = SaveFileDialog(MainWindow(), CommandInfoOf(gen::Command::ExportUsers).label, L"CSV (*.csv)\0*.csv\0JSON (*.json)\0*.json\0", L"csv",
                                       L"users");
    if (!file.empty()) {
        TheSidecar().Call("exportUsers", {{"file", Narrow(file)}}, ErrorReporter(MainWindow(), L"Export"));
    }
}

}  // namespace

void AccountsCommand(gen::Command command) {
    AccountsView::Impl* view = g_view ? &g_view->impl() : nullptr;
    switch (command) {
        case gen::Command::AddAccounts:
            AddSeveral();
            break;
        case gen::Command::ImportUsers:
            ImportUsers();
            break;
        case gen::Command::ExportUsers:
            ExportUsers();
            break;
        // the selection's commands, of the table that shows
        case gen::Command::CopyCredentials:
            if (view) {
                view->CopyCredentials();
            }
            break;
        case gen::Command::MakeDefault:
            if (view) {
                view->MakeDefault();
            }
            break;
        case gen::Command::RemoveAccounts:
            if (view) {
                view->Remove();
            }
            break;
        default:
            break;
    }
}

AccountsView::AccountsView(HWND parent, const Fonts& fonts) : impl_(std::make_unique<Impl>()) {
    Impl& v = *impl_;
    v.parent = parent;
    v.fonts = fonts;
    HINSTANCE instance = GetModuleHandleW(nullptr);
    v.search = ui::Field(parent, IDC_ACC_SEARCH);
    ui::SearchField(v.search, gen::words::AccountsSearch);
    v.count = ui::Label(parent, L"", IDC_ACC_COUNT, SS_LEFTNOWORDWRAP | SS_ENDELLIPSIS);
    v.add = ui::Button(parent, gen::words::Add, IDC_ACC_ADD);
    ui::SetLeadingIcon(v.add, "add");
    v.remove = ui::Button(parent, gen::words::Remove, IDC_ACC_REMOVE);
    ui::SetLeadingIcon(v.remove, "delete");
    v.more = ui::IconButton(parent, "more_horizontal", gen::words::More, IDC_ACC_MORE);
    v.list = CreateWindowExW(0, WC_LISTVIEWW, L"Accounts", WS_CHILD | WS_VISIBLE | WS_TABSTOP | LVS_REPORT | LVS_OWNERDATA | LVS_SHOWSELALWAYS, 0, 0, 0, 0,
                             parent, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_ACC_LIST)), instance, nullptr);
    ListView_SetExtendedListViewStyle(v.list, LVS_EX_FULLROWSELECT | LVS_EX_DOUBLEBUFFER);
    SetWindowSubclass(v.list, ListProc, 0, 0);
    AccessibleName(v.list, L"Accounts");
    for (int i = 0; i < kColumns; i++) {
        LVCOLUMNW column = {LVCF_TEXT | LVCF_WIDTH | LVCF_FMT};
        column.fmt = IsCount(i) ? LVCFMT_RIGHT : LVCFMT_LEFT;
        column.pszText = const_cast<wchar_t*>(kTitles[i]);
        column.cx = v.Px(120);
        ListView_InsertColumn(v.list, i, &column);
    }
    v.tip = CreateWindowExW(WS_EX_TOPMOST, TOOLTIPS_CLASSW, nullptr, WS_POPUP | TTS_NOPREFIX | TTS_ALWAYSTIP, CW_USEDEFAULT, CW_USEDEFAULT, CW_USEDEFAULT,
                            CW_USEDEFAULT, v.list, nullptr, instance, nullptr);
    SetFonts(fonts);
    v.Theme();
    v.ShowSortArrow();
    g_view = this;
    v.listener = ListenToAccounts([](bool list) {
        if (!g_view) {
            return;
        }
        if (list) {
            g_view->impl().sorted = false;
            g_view->impl().Rebuild();
        } else {
            g_view->impl().CountersChanged();
        }
    });
    LoadAccountList();
    if (AccountListLoaded()) {
        v.Rebuild();
    }
    v.UpdateButtons();
}

AccountsView::~AccountsView() {
    Impl& v = *impl_;
    if (g_view == this) {
        g_view = nullptr;
    }
    StopListening(v.listener);
    if (v.statusTimer) {
        KillTimer(nullptr, v.statusTimer);
    }
    for (HWND window : {v.tip, v.list, v.search, v.count, v.add, v.remove, v.more}) {
        DestroyWindow(window);
    }
}

void AccountsView::SetFonts(const Fonts& fonts) {
    Impl& v = *impl_;
    v.fonts = fonts;
    // rows of 32 pixels, as WinUI's lists: the height of an image list the rows have no picture of (the list owns it)
    if (HIMAGELIST old = ListView_SetImageList(v.list, ImageList_Create(1, v.Px(32), ILC_COLOR32, 1, 0), LVSIL_SMALL)) {
        ImageList_Destroy(old);
    }
    for (HWND window : {v.list, v.search, v.count, v.add, v.remove, v.more, v.tip}) {
        SendMessageW(window, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.text), FALSE);
    }
}

std::vector<RECT> AccountsView::Cards() const {
    return {impl_->card};
}

std::vector<HWND> AccountsView::Fields() const {
    return {impl_->search};
}

bool AccountsView::Quiet(HWND label) const {
    return label == impl_->count;
}

void AccountsView::Layout(const RECT& area) {
    Impl& v = *impl_;
    int buttonHeight = ui::ButtonHeight(v.fonts.dpi), ring = ui::RingSpace(v.fonts.dpi);
    HDWP moves = BeginDeferWindowPos(8);
    auto place = [&](HWND window, int x, int y, int w, int h) {
        moves = DeferWindowPos(moves, window, nullptr, x, y, std::max(0, w), std::max(0, h), SWP_NOZORDER | SWP_NOACTIVATE);
    };
    // the toolbar: the search and the count at the left, Add, Remove and More at the right, on the cards' edges
    int y = area.top - v.Px(4);
    int right = area.right + ring;
    for (HWND button : {v.more, v.remove, v.add}) {
        int w = ui::ButtonWidth(button);
        right -= w;
        place(button, right, y, w, buttonHeight);
        right -= v.Px(4);
    }
    int middle = y + buttonHeight / 2;
    // the field's frame lies 8 pixels around its words (ui::FieldFrame)
    int searchWidth = std::min(v.Px(kSearchWidth), std::max(v.Px(120), right - static_cast<int>(area.left) - v.Px(140)));
    place(v.search, area.left + v.Px(8), middle - v.Px(10), searchWidth - v.Px(16), v.Px(20));
    int countLeft = area.left + searchWidth + v.Px(16);
    place(v.count, countLeft, middle - v.Px(9), right - countLeft - v.Px(8), v.Px(18));
    y += buttonHeight + v.Px(10);
    v.card = {area.left, y, area.right, area.bottom};
    place(v.list, area.left + 1, y + v.Px(4), area.right - area.left - 2, area.bottom - y - v.Px(8));
    EndDeferWindowPos(moves);
    v.SizeColumns();
}

void AccountsView::Refresh() {
    impl_->Theme();
}

bool AccountsView::Command(int id, int code) {
    Impl& v = *impl_;
    if (id == IDC_ACC_SEARCH) {
        if (code == EN_CHANGE) {
            // the rows follow every keystroke: filtering a few thousand names takes no time
            v.Rebuild();
            ListView_EnsureVisible(v.list, 0, FALSE);
        }
        return true;
    }
    if (code != BN_CLICKED) {
        return id == IDC_ACC_ADD || id == IDC_ACC_REMOVE || id == IDC_ACC_MORE;
    }
    switch (id) {
        case IDC_ACC_ADD:
            v.Edit(-1);
            return true;
        case IDC_ACC_REMOVE:
            v.Remove();
            return true;
        case IDC_ACC_MORE: {
            RECT box;
            GetWindowRect(v.more, &box);
            v.Menu({box.right - ui::RingSpace(v.fonts.dpi), box.bottom}, false);
            return true;
        }
    }
    return false;
}

bool AccountsView::Notify(NMHDR* header, LRESULT& result) {
    Impl& v = *impl_;
    if (header->hwndFrom != v.list) {
        return false;
    }
    switch (header->code) {
        case LVN_GETDISPINFOW:
            v.DispInfo(reinterpret_cast<NMLVDISPINFOW*>(header));
            return true;
        case LVN_ODFINDITEMW:
            result = v.FindItem(reinterpret_cast<NMLVFINDITEMW*>(header));
            return true;
        case LVN_ITEMCHANGED:
        case LVN_ODSTATECHANGED:
            if (!v.filling) {
                v.UpdateButtons();
            }
            return true;
        case LVN_COLUMNCLICK:
            v.SortBy(reinterpret_cast<NMLISTVIEW*>(header)->iSubItem);
            return true;
        case NM_DBLCLK: {
            int index = reinterpret_cast<NMITEMACTIVATE*>(header)->iItem;
            if (index >= 0) {
                v.Edit(index);
            }
            return true;
        }
        case NM_RETURN: {
            int index = ListView_GetNextItem(v.list, -1, LVNI_FOCUSED);
            if (index >= 0 && ListView_GetItemState(v.list, index, LVIS_SELECTED)) {
                v.Edit(index);
            }
            return true;
        }
        case NM_RCLICK: {
            POINT at;
            GetCursorPos(&at);
            v.Menu(at, true);
            return true;
        }
        case LVN_KEYDOWN: {
            WORD key = reinterpret_cast<NMLVKEYDOWN*>(header)->wVKey;
            if (key == VK_DELETE) {
                v.Remove();
            } else if (key == 'A' && (GetKeyState(VK_CONTROL) & 0x8000)) {
                ListView_SetItemState(v.list, -1, LVIS_SELECTED, LVIS_SELECTED);
            } else if (key == VK_APPS || (key == VK_F10 && (GetKeyState(VK_SHIFT) & 0x8000))) {
                // the menu of the rows at the focused one
                RECT box = {};
                int focused = ListView_GetNextItem(v.list, -1, LVNI_FOCUSED);
                if (focused < 0 || !ListView_GetItemRect(v.list, focused, &box, LVIR_LABEL)) {
                    GetClientRect(v.list, &box);
                }
                POINT at = {box.left + v.Px(24), box.bottom};
                ClientToScreen(v.list, &at);
                v.Menu(at, true);
            }
            return true;
        }
        case NM_CUSTOMDRAW: {
            auto* draw = reinterpret_cast<NMLVCUSTOMDRAW*>(header);
            if (look::ListCustomDraw(v.list, draw, result)) {
                if (draw->nmcd.dwDrawStage == CDDS_POSTPAINT && v.shown.empty() && AccountListLoaded() && !AccountList().empty()) {
                    v.DrawNoMatch(draw->nmcd.hdc);
                }
                return true;
            }
            if (draw->nmcd.dwDrawStage == CDDS_ITEMPREPAINT) {
                v.DrawRow(draw);
                result = CDRF_SKIPDEFAULT;
                return true;
            }
            return false;
        }
    }
    return false;
}
