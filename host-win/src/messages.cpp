// Messages (docs/design.md): the mailboxes of the test accounts and the Outbox, as Windows 11's mail apps show mail.
// The toolbar of icon buttons over three panes: the account and its folders (the mailboxes with their unread counts,
// then the Outbox of what mail clients sent), the messages of the folder in two-line rows with a search and an order,
// and the reading pane: the header (the sender's initials, the subject, To, Cc, the date; for the Outbox the SMTP
// envelope with the Bcc recipients and who logged in), the bar while pictures from the internet are blocked, the
// attachments, and the message in the locked-down preview (preview.cpp). A switcher at the pane's top shows instead
// the message's Structure (its parts, its header fields and its BODYSTRUCTURE, structure.cpp) or its Source. Store
// events refresh what changed, at most every 120 milliseconds; the open folder and message stay while other sections
// show
#include "app.h"

#include <shellapi.h>

#include <algorithm>
#include <set>

#include "preview.h"

namespace {

// the path the sidecar takes for the Outbox (OUTBOX in sidecar/src/outbox.js)
const char* const kOutbox = "\\Outbox";
// the store events of a burst refresh once
constexpr UINT kStoreDelay = 120;

// sizes at 96 DPI
constexpr int kToolbar = 44;
constexpr int kFolderRow = 32;
constexpr int kMessageRow = 60;
constexpr int kFolderWidth = 210;
constexpr int kListWidth = 320;

struct Mailbox {
    std::string path;
    std::wstring name;
    std::string parent;
    long long unseen = 0;
    std::string specialUse;
    bool selectable = true;
    bool canRename = false;
    bool canDelete = false;
    int depth = 0;

    // the icon of shell/icons for the mailbox: by its special use, the Inbox by its path
    const char* Icon() const {
        std::string upper = path;
        std::transform(upper.begin(), upper.end(), upper.begin(), [](char c) { return static_cast<char>(toupper(static_cast<unsigned char>(c))); });
        if (upper == "INBOX") {
            return "mail_inbox";
        }
        if (specialUse == "\\Sent") {
            return "send";
        }
        if (specialUse == "\\Drafts") {
            return "drafts";
        }
        if (specialUse == "\\Trash") {
            return "delete";
        }
        if (specialUse == "\\Junk") {
            return "mail_prohibited";
        }
        if (specialUse == "\\Archive" || specialUse == "\\All") {
            return "archive";
        }
        return "folder";
    }
};

// a message of the sidecar's messages method, a row of the list
struct Summary {
    long long uid = 0;
    long long size = 0;
    std::wstring from, fromName, to, subject;
    std::string received;
    bool hasAttachments = false;
    bool seen = false;
    bool flagged = false;

    std::wstring Sender() const { return fromName.empty() ? from : fromName; }
};

enum class SortKey { Date, Sender, Subject, Size, Flagged, Unread };

// where the section is: the account, the folder and the open message, kept while other sections show
struct Place {
    std::string account;
    std::string path = "INBOX";
    long long uid = -1;
    SortKey sort = SortKey::Date;
    bool ascending = false;
};
Place g_place;

MessagesView* g_view = nullptr;

std::wstring Lower(std::wstring text) {
    std::transform(text.begin(), text.end(), text.begin(), towlower);
    return text;
}

// "2026-12-07T11:05:00.000Z" in local time
bool LocalTime(const std::string& iso, SYSTEMTIME& local) {
    int year, month, day, hour, minute, second;
    if (sscanf_s(iso.c_str(), "%d-%d-%dT%d:%d:%d", &year, &month, &day, &hour, &minute, &second) != 6) {
        return false;
    }
    SYSTEMTIME utc = {static_cast<WORD>(year), static_cast<WORD>(month), 0, static_cast<WORD>(day), static_cast<WORD>(hour), static_cast<WORD>(minute),
                      static_cast<WORD>(second), 0};
    return SystemTimeToTzSpecificLocalTime(nullptr, &utc, &local) != FALSE;
}

std::wstring Format(const SYSTEMTIME& time, bool date, DWORD flags) {
    wchar_t buffer[80] = L"";
    if (date) {
        GetDateFormatEx(LOCALE_NAME_USER_DEFAULT, flags, &time, nullptr, buffer, 80, nullptr);
    } else {
        GetTimeFormatEx(LOCALE_NAME_USER_DEFAULT, flags, &time, nullptr, buffer, 80);
    }
    return buffer;
}

// the date of a row: the time for today, Yesterday, then the short date
std::wstring ListDate(const std::string& iso) {
    SYSTEMTIME local, now;
    if (!LocalTime(iso, local)) {
        return L"";
    }
    GetLocalTime(&now);
    FILETIME a, b;
    SYSTEMTIME day = local, today = now;
    day.wHour = day.wMinute = day.wSecond = day.wMilliseconds = 0;
    today.wHour = today.wMinute = today.wSecond = today.wMilliseconds = 0;
    SystemTimeToFileTime(&day, &a);
    SystemTimeToFileTime(&today, &b);
    long long days = ((static_cast<long long>(b.dwHighDateTime) << 32 | b.dwLowDateTime) - (static_cast<long long>(a.dwHighDateTime) << 32 | a.dwLowDateTime)) /
                     (10000000LL * 86400);
    if (days == 0) {
        return Format(local, false, TIME_NOSECONDS);
    }
    if (days == 1) {
        return L"Yesterday";
    }
    return Format(local, true, DATE_SHORTDATE);
}

// the date of the header, with the time
std::wstring HeaderDate(const std::string& iso) {
    SYSTEMTIME local;
    return LocalTime(iso, local) ? Format(local, true, DATE_LONGDATE) + L" " + Format(local, false, TIME_NOSECONDS) : L"";
}

std::wstring SizeText(long long bytes) {
    wchar_t buffer[32];
    if (bytes < 1000) {
        swprintf_s(buffer, L"%lld bytes", bytes);
    } else if (bytes < 1000 * 1000) {
        swprintf_s(buffer, L"%lld KB", (bytes + 500) / 1000);
    } else {
        swprintf_s(buffer, L"%.1f MB", bytes / 1e6);
    }
    return buffer;
}

// a sender or recipient split into its display name and address: "Name" <a@b> is (Name, a@b)
std::pair<std::wstring, std::wstring> SplitAddress(std::wstring text) {
    size_t open = text.rfind(L'<'), close = text.rfind(L'>');
    if (open == std::wstring::npos || close == std::wstring::npos || open > close) {
        return {L"", text};
    }
    std::wstring name = text.substr(0, open);
    name.erase(std::remove(name.begin(), name.end(), L'"'), name.end());
    name.erase(0, name.find_first_not_of(L' '));
    name.erase(name.find_last_not_of(L' ') + 1);
    return {name, text.substr(open + 1, close - open - 1)};
}

// addresses as a header shows them: without the quotes around display names
std::wstring DisplayAddresses(std::wstring text) {
    text.erase(std::remove(text.begin(), text.end(), L'"'), text.end());
    return text;
}

// the initials of a sender: the first letters of the first two words of the name, or of the address
std::wstring Initials(const std::wstring& from) {
    auto [name, address] = SplitAddress(from);
    std::wstring initials;
    bool start = true;
    for (wchar_t c : name) {
        if (c == L' ' || c == L'.' || c == L'_') {
            start = true;
        } else if (start && iswalpha(c) && initials.size() < 2) {
            initials += static_cast<wchar_t>(towupper(c));
            start = false;
        } else {
            start = false;
        }
    }
    if (initials.empty() && !address.empty()) {
        initials = static_cast<wchar_t>(towupper(address[0]));
    }
    return initials.empty() ? L"?" : initials;
}

// a file name for a message saved as .eml: its subject without the characters a file name can not have
std::wstring EmlName(const std::wstring& subject) {
    std::wstring name;
    for (wchar_t c : subject) {
        name += (wcschr(L"/\\:*?\"<>|", c) || c < 32) ? L' ' : c;
    }
    name.erase(0, name.find_first_not_of(L' '));
    name.erase(name.find_last_not_of(L' ') + 1);
    return name.empty() ? L"message" : name.substr(0, 120);
}

// the address a test account writes from: its user name when that is an address, else the name at imapkit.local
std::wstring AccountAddress(const std::string& user) {
    std::wstring name = Widen(user.empty() ? "testuser" : user);
    return name.find(L'@') != std::wstring::npos ? name : name + L"@imapkit.local";
}

const wchar_t* kEmlFilter = L"Email messages (*.eml)\0*.eml\0All files (*.*)\0*.*\0";

enum MenuId {
    kSortBase = 100,
    kAscending = 120,
    kDescending,
    kMoveBase = 1000,
    kMarkRead = 2000,
    kMarkUnread,
    kFlagOn,
    kFlagOff,
    kSaveEml,
    kSource,
    kStructure,
    kDeleteIt,
    kNewFolder,
    kRenameFolder,
    kDeleteFolder,
    kEmptyOutbox,
};

}  // namespace

struct MessagesView::Impl {
    HWND parent = nullptr;
    Fonts fonts;
    HWND account = nullptr, folders = nullptr, title = nullptr, search = nullptr, sort = nullptr, list = nullptr;
    std::vector<HWND> tools;
    HWND from = nullptr, address = nullptr, subject = nullptr, details = nullptr, empty = nullptr, remoteText = nullptr, pictures = nullptr, saveAll = nullptr;
    std::vector<HWND> attachments;
    // the reading pane's switcher (Message, Structure, Source), Structure's own (Parts, Headers, BODYSTRUCTURE)
    HWND views[3] = {}, inner[3] = {};
    HWND copyList = nullptr, copyIcon = nullptr, parts = nullptr, headers = nullptr, bodystructure = nullptr;
    // what the pane shows: 0 the message, 1 its structure, 2 its source; and which of the structure
    int view = 0, innerView = 0;
    // whether Copy BODYSTRUCTURE shows its words (else its icon), as the pane's width allows
    bool copyWords = true;
    // the structure and the source of the open message, once loaded (their uid, -1 before)
    long long structureUid = -1, sourceUid = -1;
    std::wstring sourceHtml;
    Preview preview;
    RECT card = {}, folderPane = {}, listPane = {}, readerPane = {}, header = {}, remoteBar = {}, avatar = {};
    // under the selected item of each switcher, a pill in the accent color
    RECT viewPill = {}, innerPill = {}, structureCard = {};
    int toolbarTop = 0;

    std::vector<std::string> accounts;
    std::vector<Mailbox> mailboxes;
    // the rows of the folder list: an index into mailboxes, -1 for the Outbox, -2 for a heading
    std::vector<int> folderRows;
    long long outboxUnseen = 0, outboxTotal = 0;
    std::vector<Summary> all, rows;
    bool listLoaded = false;
    json message;
    long long shownUid = -1;
    std::string shownPath;
    bool remoteShown = false;
    std::wstring initials;
    int hot = -1;
    // store events gathered for the next refresh
    bool pendingMailboxes = false, pendingOutbox = false, pendingList = false;
    UINT_PTR storeTimer = 0;

    int Px(int pixels) const { return look::Scale(pixels, fonts.dpi); }
    bool IsOutbox() const { return g_place.path == kOutbox; }

    const Mailbox* Current() const {
        for (const Mailbox& mailbox : mailboxes) {
            if (mailbox.path == g_place.path) {
                return &mailbox;
            }
        }
        return nullptr;
    }

    // a request of the open account; a failure is shown unless `done` takes it
    void Call(const std::string& method, json params, std::function<void(const json&, const std::string&)> done = {}) {
        if (!g_place.account.empty()) {
            params["account"] = g_place.account;
        }
        TheSidecar().Call(method, params, [done](const json& result, const std::string& error) {
            if (done) {
                done(result, error);
            } else if (!error.empty()) {
                ReportError(error);
            }
        });
    }

    // ---- accounts and folders ----

    void LoadAccounts() {
        TheSidecar().Call("accounts", json::object(), [](const json& result, const std::string& error) {
            if (!g_view || !error.empty()) {
                return;
            }
            Impl& v = *g_view->impl_;
            v.accounts.clear();
            SendMessageW(v.account, CB_RESETCONTENT, 0, 0);
            for (const json& item : result) {
                v.accounts.push_back(JsonString(item, "user"));
                SendMessageW(v.account, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(JsonText(item, "user").c_str()));
            }
            // the account chosen earlier stays while it exists, else the first one, which gets unaddressed mail
            auto chosen = std::find(v.accounts.begin(), v.accounts.end(), g_place.account);
            if (chosen == v.accounts.end() && !v.accounts.empty()) {
                g_place = Place{v.accounts[0], "INBOX", -1, g_place.sort, g_place.ascending};
                chosen = v.accounts.begin();
            }
            SendMessageW(v.account, CB_SETCURSEL, chosen - v.accounts.begin(), 0);
            v.LoadMailboxes();
            v.LoadOutbox();
            v.LoadMessages();
        });
    }

    void AccountChanged() {
        auto index = SendMessageW(account, CB_GETCURSEL, 0, 0);
        if (index < 0 || static_cast<size_t>(index) >= accounts.size() || accounts[static_cast<size_t>(index)] == g_place.account) {
            return;
        }
        g_place = Place{accounts[static_cast<size_t>(index)], "INBOX", -1, g_place.sort, g_place.ascending};
        SetWindowTextW(search, L"");
        all.clear();
        listLoaded = false;
        ApplyRows({});
        ShowNothing(0);
        LoadMailboxes();
        LoadMessages();
    }

    void LoadMailboxes() {
        std::string forAccount = g_place.account;
        Call("mailboxes", json::object(), [forAccount](const json& result, const std::string& error) {
            if (!g_view || !error.empty() || forAccount != g_place.account) {
                return;
            }
            Impl& v = *g_view->impl_;
            v.mailboxes.clear();
            for (const json& item : result) {
                Mailbox mailbox;
                mailbox.path = JsonString(item, "path");
                mailbox.name = JsonText(item, "name");
                mailbox.parent = JsonString(item, "parent");
                mailbox.unseen = item.value("unseen", 0LL);
                mailbox.specialUse = JsonString(item, "specialUse");
                mailbox.selectable = item.value("selectable", true);
                mailbox.canRename = item.value("canRename", false);
                mailbox.canDelete = item.value("canDelete", false);
                v.mailboxes.push_back(mailbox);
            }
            v.OrderMailboxes();
            // the open folder went away (deleted, or renamed by a client): back to the Inbox
            if (!v.IsOutbox() && !v.Current()) {
                v.OpenFolder("INBOX");
            }
            v.FillFolders();
        });
    }

    // the mailboxes as a tree in the sidecar's order, each under its parent with its depth
    void OrderMailboxes() {
        std::vector<Mailbox> ordered;
        std::function<void(const std::string&, int)> add = [&](const std::string& parentPath, int depth) {
            for (Mailbox& mailbox : mailboxes) {
                bool hasParent = std::any_of(mailboxes.begin(), mailboxes.end(), [&](const Mailbox& m) { return m.path == mailbox.parent && m.path != mailbox.path; });
                if ((parentPath.empty() && !hasParent) || (!parentPath.empty() && mailbox.parent == parentPath && mailbox.path != parentPath)) {
                    mailbox.depth = depth;
                    ordered.push_back(mailbox);
                    add(mailbox.path, depth + 1);
                }
            }
        };
        add("", 0);
        mailboxes = std::move(ordered);
    }

    void LoadOutbox() {
        TheSidecar().Call("outboxStatus", json::object(), [](const json& result, const std::string& error) {
            if (!g_view || !error.empty()) {
                return;
            }
            Impl& v = *g_view->impl_;
            v.outboxUnseen = result.value("unseen", 0LL);
            v.outboxTotal = result.value("messages", 0LL);
            v.FillFolders();
        });
    }

    // the folder list: the mailboxes, then the Outbox under its heading; each row's words what screen readers read
    void FillFolders() {
        folderRows.clear();
        SendMessageW(folders, WM_SETREDRAW, FALSE, 0);
        SendMessageW(folders, LB_RESETCONTENT, 0, 0);
        int selected = -1;
        auto add = [&](int row, const std::wstring& text, bool current) {
            folderRows.push_back(row);
            auto index = SendMessageW(folders, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(text.c_str()));
            if (current) {
                selected = static_cast<int>(index);
            }
        };
        for (size_t i = 0; i < mailboxes.size(); i++) {
            const Mailbox& mailbox = mailboxes[i];
            add(static_cast<int>(i), mailbox.name + (mailbox.unseen ? L", " + std::to_wstring(mailbox.unseen) + L" unread" : L""), mailbox.path == g_place.path);
        }
        add(-2, L"SMTP", false);
        add(-1, std::wstring(L"Outbox") + (outboxUnseen ? L", " + std::to_wstring(outboxUnseen) + L" unread" : L""), IsOutbox());
        SendMessageW(folders, LB_SETCURSEL, selected, 0);
        SendMessageW(folders, WM_SETREDRAW, TRUE, 0);
        InvalidateRect(folders, nullptr, TRUE);
        UpdateTitle();
    }

    void FolderSelected() {
        auto index = SendMessageW(folders, LB_GETCURSEL, 0, 0);
        if (index < 0 || static_cast<size_t>(index) >= folderRows.size()) {
            return;
        }
        int row = folderRows[static_cast<size_t>(index)];
        if (row == -2 || (row >= 0 && !mailboxes[static_cast<size_t>(row)].selectable)) {
            // a heading is not a folder: the selection stays
            FillFolders();
            return;
        }
        OpenFolder(row == -1 ? kOutbox : mailboxes[static_cast<size_t>(row)].path);
    }

    void OpenFolder(const std::string& path) {
        if (path == g_place.path && listLoaded) {
            return;
        }
        g_place.path = path;
        g_place.uid = -1;
        all.clear();
        listLoaded = false;
        ApplyRows({});
        ShowNothing(0);
        FillFolders();
        LoadMessages();
    }

    void UpdateTitle() {
        const Mailbox* mailbox = Current();
        std::wstring name = IsOutbox() ? L"Outbox" : mailbox ? mailbox->name : Widen(g_place.path);
        long long unseen = std::count_if(all.begin(), all.end(), [](const Summary& s) { return !s.seen; });
        std::wstring counts = listLoaded ? (all.size() == 1 ? L"1 message" : std::to_wstring(all.size()) + L" messages") : L"";
        if (listLoaded && unseen > 0) {
            counts += L", " + std::to_wstring(unseen) + L" unread";
        }
        std::wstring text = name + (counts.empty() ? L"" : L"  ·  " + counts);
        if (GetWindowString(title) != text) {
            SetWindowTextW(title, text.c_str());
        }
    }

    // ---- the list ----

    void LoadMessages() {
        std::string path = g_place.path, forAccount = g_place.account;
        Call("messages", {{"path", path}}, [path, forAccount](const json& result, const std::string& error) {
            if (!g_view || path != g_place.path || forAccount != g_place.account) {
                return;
            }
            Impl& v = *g_view->impl_;
            std::vector<long long> keep = v.listLoaded ? v.SelectedUids() : std::vector<long long>{};
            if (!v.listLoaded && g_place.uid >= 0) {
                keep = {g_place.uid};
            }
            v.all.clear();
            if (error.empty()) {
                for (const json& item : result) {
                    Summary s;
                    s.uid = item.value("uid", 0LL);
                    s.size = item.value("size", 0LL);
                    s.from = JsonText(item, "from");
                    s.fromName = JsonText(item, "fromName");
                    s.to = JsonText(item, "to");
                    s.subject = JsonText(item, "subject");
                    s.received = JsonString(item, "received");
                    s.hasAttachments = item.value("hasAttachments", false);
                    for (const json& flag : item.value("flags", json::array())) {
                        s.seen = s.seen || flag == "\\Seen";
                        s.flagged = s.flagged || flag == "\\Flagged";
                    }
                    v.all.push_back(s);
                }
            }
            v.listLoaded = true;
            v.ApplyRows(keep);
            v.UpdateTitle();
            // the open message went away (moved, expunged by a client)
            if (v.shownUid >= 0 && std::none_of(v.all.begin(), v.all.end(), [&](const Summary& s) { return s.uid == v.shownUid; })) {
                v.ShowNothing(0);
                g_place.uid = -1;
            }
            v.SelectionChanged();
        });
    }

    std::vector<long long> SelectedUids() const {
        std::vector<long long> uids;
        int count = static_cast<int>(SendMessageW(list, LB_GETSELCOUNT, 0, 0));
        if (count <= 0) {
            return uids;
        }
        std::vector<int> indexes(static_cast<size_t>(count));
        SendMessageW(list, LB_GETSELITEMS, count, reinterpret_cast<LPARAM>(indexes.data()));
        for (int index : indexes) {
            if (index >= 0 && static_cast<size_t>(index) < rows.size()) {
                uids.push_back(rows[static_cast<size_t>(index)].uid);
            }
        }
        return uids;
    }

    std::vector<const Summary*> Selected() const {
        std::vector<const Summary*> selected;
        for (long long uid : SelectedUids()) {
            for (const Summary& row : rows) {
                if (row.uid == uid) {
                    selected.push_back(&row);
                }
            }
        }
        return selected;
    }

    // the rows of the list: the messages that match the search (every word in the sender, the subject or the
    // recipients), in the order chosen; ties by date, newest first
    void ApplyRows(const std::vector<long long>& keep) {
        std::vector<std::wstring> words;
        std::wstring query = Lower(GetWindowString(search));
        for (size_t start = 0; start < query.size();) {
            size_t end = query.find(L' ', start);
            std::wstring word = query.substr(start, end == std::wstring::npos ? std::wstring::npos : end - start);
            if (!word.empty()) {
                words.push_back(word);
            }
            if (end == std::wstring::npos) {
                break;
            }
            start = end + 1;
        }
        rows.clear();
        for (const Summary& s : all) {
            std::wstring haystack = Lower(s.fromName + L"\n" + s.from + L"\n" + s.subject + L"\n" + s.to);
            if (std::all_of(words.begin(), words.end(), [&](const std::wstring& w) { return haystack.find(w) != std::wstring::npos; })) {
                rows.push_back(s);
            }
        }
        SortKey key = g_place.sort;
        bool ascending = g_place.ascending;
        std::stable_sort(rows.begin(), rows.end(), [key, ascending](const Summary& a, const Summary& b) {
            int order = 0;
            switch (key) {
                case SortKey::Date:
                    order = a.received < b.received ? -1 : a.received > b.received ? 1 : 0;
                    break;
                case SortKey::Sender:
                    order = _wcsicmp(a.Sender().c_str(), b.Sender().c_str());
                    break;
                case SortKey::Subject:
                    order = _wcsicmp(a.subject.c_str(), b.subject.c_str());
                    break;
                case SortKey::Size:
                    order = a.size < b.size ? -1 : a.size > b.size ? 1 : 0;
                    break;
                case SortKey::Flagged:
                    order = a.flagged == b.flagged ? 0 : a.flagged ? 1 : -1;
                    break;
                case SortKey::Unread:
                    order = a.seen == b.seen ? 0 : a.seen ? -1 : 1;
                    break;
            }
            if (order == 0) {
                // newer first, then the higher UID
                return a.received != b.received ? a.received > b.received : a.uid > b.uid;
            }
            return ascending ? order < 0 : order > 0;
        });
        SendMessageW(list, WM_SETREDRAW, FALSE, 0);
        SendMessageW(list, LB_RESETCONTENT, 0, 0);
        int first = -1;
        for (size_t i = 0; i < rows.size(); i++) {
            const Summary& s = rows[i];
            // what screen readers read of a row
            std::wstring text = (s.subject.empty() ? L"(no subject)" : s.subject) + L", from " + s.Sender() + L", " + ListDate(s.received) +
                                (s.seen ? L"" : L", unread") + (s.flagged ? L", flagged" : L"") + (s.hasAttachments ? L", has attachments" : L"");
            SendMessageW(list, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(text.c_str()));
            if (std::find(keep.begin(), keep.end(), s.uid) != keep.end()) {
                SendMessageW(list, LB_SETSEL, TRUE, static_cast<LPARAM>(i));
                if (first < 0) {
                    first = static_cast<int>(i);
                }
            }
        }
        if (first >= 0) {
            SendMessageW(list, LB_SETCARETINDEX, first, FALSE);
        }
        SendMessageW(list, WM_SETREDRAW, TRUE, 0);
        InvalidateRect(list, nullptr, TRUE);
        UpdateTools();
        InvalidateRect(parent, &listPane, FALSE);
    }

    // what the list says while it has no rows
    std::wstring EmptyNote() const {
        if (!listLoaded || !rows.empty()) {
            return L"";
        }
        if (!all.empty()) {
            return L"No messages match “" + GetWindowString(search) + L"”.";
        }
        return IsOutbox() ? L"No mail sent yet. Mail that clients send after logging in shows here." : L"No messages. Drop .eml files here to import them.";
    }

    // one message selected opens it in the reading pane, marked as read
    void SelectionChanged() {
        UpdateTools();
        std::vector<long long> selected = SelectedUids();
        if (selected.size() == 1) {
            g_place.uid = selected[0];
            if (shownUid != selected[0] || shownPath != g_place.path) {
                Open(selected[0]);
            }
        } else {
            g_place.uid = -1;
            ShowNothing(static_cast<int>(selected.size()));
        }
    }

    // ---- the toolbar ----

    void UpdateTools() {
        auto selected = Selected();
        bool any = !selected.empty(), one = selected.size() == 1;
        for (int id : {IDC_MSG_DELETE, IDC_MSG_READ, IDC_MSG_FLAG, IDC_MSG_MOVE}) {
            EnableWindow(GetDlgItem(parent, id), any);
        }
        EnableWindow(GetDlgItem(parent, IDC_MSG_SAVE), one);
        EnableWindow(GetDlgItem(parent, IDC_MSG_SOURCE), one);
        EnableWindow(GetDlgItem(parent, IDC_MSG_STRUCTURE), one);
        // the toggles say what a click does
        bool markRead = selected.empty() || std::any_of(selected.begin(), selected.end(), [](const Summary* s) { return !s->seen; });
        ui::SetIcon(GetDlgItem(parent, IDC_MSG_READ), markRead ? "mail_read" : "mail_unread", markRead ? L"Mark as read (Ctrl+Q)" : L"Mark as unread (Ctrl+U)");
        bool flag = selected.empty() || std::any_of(selected.begin(), selected.end(), [](const Summary* s) { return !s->flagged; });
        ui::SetIcon(GetDlgItem(parent, IDC_MSG_FLAG), "flag", flag ? L"Flag (Insert)" : L"Unflag (Insert)");
        ui::SetIcon(GetDlgItem(parent, IDC_MSG_MOVE), "folder_arrow_right", IsOutbox() ? L"Deliver to a mailbox" : L"Move to");
    }

    void SetFlags(const std::vector<long long>& uids, const char* flag, bool add) {
        if (!uids.empty()) {
            Call("setFlags", {{"path", g_place.path}, {"uids", uids}, {"flags", {flag}}, {"mode", add ? "add" : "remove"}});
        }
    }

    void ToggleRead() {
        auto selected = Selected();
        std::vector<long long> uids = SelectedUids();
        SetFlags(uids, "\\Seen", std::any_of(selected.begin(), selected.end(), [](const Summary* s) { return !s->seen; }));
    }

    void ToggleFlag() {
        auto selected = Selected();
        SetFlags(SelectedUids(), "\\Flagged", std::any_of(selected.begin(), selected.end(), [](const Summary* s) { return !s->flagged; }));
    }

    // Delete moves to the Trash, deletes for good in the Trash and the Outbox; the row after goes selected
    void DeleteSelected() {
        std::vector<long long> uids = SelectedUids();
        if (uids.empty()) {
            return;
        }
        long long next = -1;
        int count = static_cast<int>(SendMessageW(list, LB_GETCOUNT, 0, 0));
        for (int i = count - 1; i >= 0; i--) {
            if (SendMessageW(list, LB_GETSEL, i, 0) > 0) {
                next = i + 1 < count ? rows[static_cast<size_t>(i + 1)].uid : i > 0 ? rows[static_cast<size_t>(i - 1)].uid : -1;
                break;
            }
        }
        Call("deleteMessages", {{"path", g_place.path}, {"uids", uids}}, [next](const json&, const std::string& error) {
            if (!error.empty()) {
                ReportError(error);
                return;
            }
            if (g_view && next >= 0) {
                g_place.uid = next;
                Impl& v = *g_view->impl_;
                SendMessageW(v.list, LB_SETSEL, FALSE, -1);
                for (size_t i = 0; i < v.rows.size(); i++) {
                    if (v.rows[i].uid == next) {
                        SendMessageW(v.list, LB_SETSEL, TRUE, static_cast<LPARAM>(i));
                    }
                }
            }
        });
    }

    // the mailboxes as a menu, each moving the selection there
    HMENU MoveMenu() const {
        HMENU menu = CreatePopupMenu();
        for (size_t i = 0; i < mailboxes.size(); i++) {
            const Mailbox& mailbox = mailboxes[i];
            std::wstring text = std::wstring(static_cast<size_t>(mailbox.depth) * 4, L' ') + mailbox.name;
            AppendMenuW(menu, MF_STRING | ((mailbox.selectable && mailbox.path != g_place.path) ? 0 : MF_GRAYED), kMoveBase + i, text.c_str());
        }
        return menu;
    }

    int PopUp(HMENU menu, POINT at) {
        int chosen = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, at.x, at.y, 0, parent, nullptr);
        DestroyMenu(menu);
        return chosen;
    }

    POINT Below(HWND control) {
        RECT box;
        GetWindowRect(control, &box);
        return {box.left, box.bottom};
    }

    void MoveTo(int chosen) {
        if (chosen >= kMoveBase && static_cast<size_t>(chosen - kMoveBase) < mailboxes.size()) {
            Call("moveMessages", {{"path", g_place.path}, {"uids", SelectedUids()}, {"target", mailboxes[static_cast<size_t>(chosen - kMoveBase)].path}});
        }
    }

    // where New message puts the message: the open folder (the Outbox too), else Drafts
    void Compose() {
        std::string path = g_place.path;
        std::wstring name = L"the Outbox";
        bool drafts = false;
        if (!IsOutbox()) {
            const Mailbox* mailbox = Current();
            if (!mailbox || !mailbox->selectable) {
                mailbox = nullptr;
                for (const Mailbox& m : mailboxes) {
                    if (m.specialUse == "\\Drafts") {
                        mailbox = &m;
                    }
                }
            }
            path = mailbox ? mailbox->path : "INBOX";
            name = mailbox ? mailbox->name : L"Inbox";
            drafts = mailbox && mailbox->specialUse == "\\Drafts";
        }
        json values = {{"from", Narrow(AccountAddress(g_place.account))}};
        bool ok = EditDialog(MainWindow(), L"New message in " + name,
                             {{L"From", "from", {}}, {L"To", "to", {}}, {L"Cc", "cc", {}}, {L"Subject", "subject", {}}, {L"Message", "text", {}, true}}, values,
                             [](const json&) { return std::wstring(); }, L"Add message", 560, L"The message is added to the folder as it is, nothing is sent.");
        if (!ok) {
            return;
        }
        json params = {{"path", path}, {"from", values.value("from", "")}, {"to", values.value("to", "")}, {"cc", values.value("cc", "")},
                       {"subject", values.value("subject", "")}, {"text", values.value("text", "")}};
        // a draft is a draft, and the writer has read it
        if (drafts) {
            params["flags"] = {"\\Draft", "\\Seen"};
        }
        Call("composeMessage", params);
    }

    void ImportFiles(std::vector<std::wstring> files) {
        if (files.empty()) {
            return;
        }
        json paths = json::array();
        for (const std::wstring& file : files) {
            paths.push_back(Narrow(file));
        }
        Call("importMessages", {{"path", g_place.path}, {"files", paths}});
    }

    void SaveSelected() {
        auto selected = Selected();
        if (selected.size() != 1) {
            return;
        }
        std::wstring file = SaveFileDialog(MainWindow(), L"Save as .eml", kEmlFilter, L"eml", EmlName(selected[0]->subject));
        if (!file.empty()) {
            Call("saveMessage", {{"path", g_place.path}, {"uid", selected[0]->uid}, {"file", Narrow(file)}});
        }
    }


    // ---- folders ----

    void NewFolder(const Mailbox* in) {
        json values = {{"name", ""}};
        std::wstring heading = in ? L"New folder in “" + in->name + L"”" : L"New folder";
        if (!EditDialog(MainWindow(), heading, {{L"Name", "name", {}}}, values, [](const json& v) {
                return JsonText(v, "name").empty() ? std::wstring(L"Enter a name for the folder.") : std::wstring();
            }, L"Create")) {
            return;
        }
        json params = {{"name", values.value("name", "")}, {"parent", in ? json(in->path) : json(nullptr)}};
        Call("createMailbox", params);
    }

    void RenameFolder(Mailbox mailbox) {
        json values = {{"name", Narrow(mailbox.name)}};
        if (!EditDialog(MainWindow(), L"Rename “" + mailbox.name + L"”", {{L"Name", "name", {}}}, values, [](const json& v) {
                return JsonText(v, "name").empty() ? std::wstring(L"Enter a name for the folder.") : std::wstring();
            }, L"Rename") ||
            values.value("name", "") == Narrow(mailbox.name)) {
            return;
        }
        Call("renameMailbox", {{"path", mailbox.path}, {"name", values.value("name", "")}}, [mailbox](const json& result, const std::string& error) {
            if (!error.empty()) {
                ReportError(error);
            } else if (g_place.path == mailbox.path) {
                g_place.path = JsonString(result, "path");
            }
        });
    }

    void FolderMenu(POINT at) {
        // a right click selects nothing: the menu is for the row under the mouse
        POINT client = at;
        ScreenToClient(folders, &client);
        LRESULT hit = SendMessageW(folders, LB_ITEMFROMPOINT, 0, MAKELPARAM(client.x, client.y));
        int index = HIWORD(hit) ? static_cast<int>(SendMessageW(folders, LB_GETCURSEL, 0, 0)) : static_cast<int>(LOWORD(hit));
        if (at.x == -1 && at.y == -1) {
            // the menu key: the selected row's
            index = static_cast<int>(SendMessageW(folders, LB_GETCURSEL, 0, 0));
            RECT box;
            SendMessageW(folders, LB_GETITEMRECT, index, reinterpret_cast<LPARAM>(&box));
            at = {box.left + Px(24), box.bottom};
            ClientToScreen(folders, &at);
        }
        int row = index >= 0 && static_cast<size_t>(index) < folderRows.size() ? folderRows[static_cast<size_t>(index)] : -2;
        HMENU menu = CreatePopupMenu();
        if (row == -1) {
            AppendMenuW(menu, MF_STRING | (outboxTotal > 0 ? 0 : MF_GRAYED), kEmptyOutbox, L"&Empty Outbox…");
        } else {
            const Mailbox* mailbox = row >= 0 ? &mailboxes[static_cast<size_t>(row)] : nullptr;
            std::string upper = mailbox ? mailbox->path : "";
            std::transform(upper.begin(), upper.end(), upper.begin(), [](char c) { return static_cast<char>(toupper(static_cast<unsigned char>(c))); });
            const Mailbox* parentBox = mailbox && upper != "INBOX" ? mailbox : nullptr;
            std::wstring newText = parentBox ? L"&New folder in “" + parentBox->name + L"”…" : L"&New folder…";
            AppendMenuW(menu, MF_STRING, kNewFolder, newText.c_str());
            if (mailbox) {
                AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
                AppendMenuW(menu, MF_STRING | (mailbox->canRename ? 0 : MF_GRAYED), kRenameFolder, L"&Rename…");
                AppendMenuW(menu, MF_STRING | (mailbox->canDelete ? 0 : MF_GRAYED), kDeleteFolder, L"&Delete…");
            }
        }
        int chosen = PopUp(menu, at);
        if (chosen == kEmptyOutbox) {
            if (Confirm(L"Empty the Outbox?", L"Every message mail clients sent is deleted.", L"Empty Outbox")) {
                TheSidecar().Call("emptyOutbox", json::object(), [](const json&, const std::string& error) {
                    if (!error.empty()) {
                        ReportError(error);
                    }
                });
            }
            return;
        }
        if (row < -1) {
            if (chosen == kNewFolder) {
                NewFolder(nullptr);
            }
            return;
        }
        Mailbox mailbox = mailboxes[static_cast<size_t>(row)];
        std::string upper = mailbox.path;
        std::transform(upper.begin(), upper.end(), upper.begin(), [](char c) { return static_cast<char>(toupper(static_cast<unsigned char>(c))); });
        switch (chosen) {
            case kNewFolder:
                NewFolder(upper == "INBOX" ? nullptr : &mailbox);
                break;
            case kRenameFolder:
                RenameFolder(mailbox);
                break;
            case kDeleteFolder:
                if (Confirm(L"Delete the folder “" + mailbox.name + L"”?", L"Every message in it is deleted too. Clients that have it open are told it went away.",
                            L"Delete")) {
                    Call("deleteMailbox", {{"path", mailbox.path}});
                }
                break;
        }
    }

    // the list's context menu: a right click on a row outside the selection selects that row first
    void ListMenu(POINT at) {
        if (at.x == -1 && at.y == -1) {
            int caret = static_cast<int>(SendMessageW(list, LB_GETCARETINDEX, 0, 0));
            RECT box = {};
            SendMessageW(list, LB_GETITEMRECT, caret, reinterpret_cast<LPARAM>(&box));
            at = {box.left + Px(24), box.bottom};
            ClientToScreen(list, &at);
        } else {
            POINT client = at;
            ScreenToClient(list, &client);
            LRESULT hit = SendMessageW(list, LB_ITEMFROMPOINT, 0, MAKELPARAM(client.x, client.y));
            int index = static_cast<int>(LOWORD(hit));
            if (!HIWORD(hit) && SendMessageW(list, LB_GETSEL, index, 0) <= 0) {
                SendMessageW(list, LB_SETSEL, FALSE, -1);
                SendMessageW(list, LB_SETSEL, TRUE, index);
                SelectionChanged();
            }
        }
        auto selected = Selected();
        if (selected.empty()) {
            return;
        }
        bool anyUnread = std::any_of(selected.begin(), selected.end(), [](const Summary* s) { return !s->seen; });
        bool anyRead = std::any_of(selected.begin(), selected.end(), [](const Summary* s) { return s->seen; });
        bool anyUnflagged = std::any_of(selected.begin(), selected.end(), [](const Summary* s) { return !s->flagged; });
        bool anyFlagged = std::any_of(selected.begin(), selected.end(), [](const Summary* s) { return s->flagged; });
        bool one = selected.size() == 1;
        const Mailbox* mailbox = Current();
        bool forGood = IsOutbox() || (mailbox && mailbox->specialUse == "\\Trash");
        HMENU menu = CreatePopupMenu();
        AppendMenuW(menu, MF_STRING | (anyUnread ? 0 : MF_GRAYED), kMarkRead, L"Mark as &read\tCtrl+Q");
        AppendMenuW(menu, MF_STRING | (anyRead ? 0 : MF_GRAYED), kMarkUnread, L"Mark as &unread\tCtrl+U");
        AppendMenuW(menu, MF_STRING | (anyUnflagged ? 0 : MF_GRAYED), kFlagOn, L"&Flag\tInsert");
        AppendMenuW(menu, MF_STRING | (anyFlagged ? 0 : MF_GRAYED), kFlagOff, L"Un&flag");
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(MoveMenu()), IsOutbox() ? L"De&liver to" : L"&Move to");
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING | (one ? 0 : MF_GRAYED), kSaveEml, L"&Save as .eml…");
        AppendMenuW(menu, MF_STRING | (one ? 0 : MF_GRAYED), kStructure, L"Show s&tructure");
        AppendMenuW(menu, MF_STRING | (one ? 0 : MF_GRAYED), kSource, L"Show s&ource");
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING, kDeleteIt, forGood ? L"&Delete for good\tDel" : L"&Delete\tDel");
        int chosen = PopUp(menu, at);
        std::vector<long long> uids = SelectedUids();
        switch (chosen) {
            case kMarkRead:
                SetFlags(uids, "\\Seen", true);
                break;
            case kMarkUnread:
                SetFlags(uids, "\\Seen", false);
                break;
            case kFlagOn:
                SetFlags(uids, "\\Flagged", true);
                break;
            case kFlagOff:
                SetFlags(uids, "\\Flagged", false);
                break;
            case kSaveEml:
                SaveSelected();
                break;
            case kSource:
                SetView(2);
                break;
            case kStructure:
                SetView(1);
                break;
            case kDeleteIt:
                DeleteSelected();
                break;
            default:
                MoveTo(chosen);
        }
    }

    void SortMenu() {
        HMENU menu = CreatePopupMenu();
        const wchar_t* names[] = {L"&Date", L"&Sender", L"S&ubject", L"Si&ze", L"&Flagged", L"U&nread"};
        for (int i = 0; i < 6; i++) {
            AppendMenuW(menu, MF_STRING | (static_cast<int>(g_place.sort) == i ? MF_CHECKED : 0), kSortBase + i, names[i]);
        }
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING | (g_place.ascending ? MF_CHECKED : 0), kAscending, L"&Ascending");
        AppendMenuW(menu, MF_STRING | (g_place.ascending ? 0 : MF_CHECKED), kDescending, L"D&escending");
        int chosen = PopUp(menu, Below(sort));
        if (chosen >= kSortBase && chosen < kSortBase + 6) {
            g_place.sort = static_cast<SortKey>(chosen - kSortBase);
            // dates newest first, words from A
            g_place.ascending = g_place.sort == SortKey::Sender || g_place.sort == SortKey::Subject;
        } else if (chosen == kAscending || chosen == kDescending) {
            g_place.ascending = chosen == kAscending;
        } else {
            return;
        }
        UpdateSortTitle();
        ApplyRows(SelectedUids());
    }

    void UpdateSortTitle() {
        const wchar_t* names[] = {L"Date", L"Sender", L"Subject", L"Size", L"Flagged", L"Unread"};
        std::wstring text = std::wstring(L"By ") + Lower(names[static_cast<int>(g_place.sort)]) + (g_place.ascending ? L" ↑" : L" ↓");
        SetWindowTextW(sort, text.c_str());
    }

    // ---- the reading pane ----

    void ShowNothing(int count) {
        shownUid = -1;
        shownPath.clear();
        message = json();
        structureUid = sourceUid = -1;
        SetWindowTextW(empty, count > 1 ? (std::to_wstring(count) + L" messages selected").c_str() : L"No message selected");
        Arrange();
        preview.Clear();
    }

    void Open(long long uid) {
        shownUid = uid;
        shownPath = g_place.path;
        structureUid = sourceUid = -1;
        LoadView();
        std::string path = g_place.path;
        Call("message", {{"path", path}, {"uid", uid}, {"markSeen", true}}, [uid, path](const json& result, const std::string& error) {
            if (!g_view) {
                return;
            }
            Impl& v = *g_view->impl_;
            if (v.shownUid != uid || v.shownPath != path) {
                return;
            }
            if (!error.empty() || !result.is_object()) {
                v.ShowNothing(0);
                return;
            }
            v.Show(result, false);
        });
    }

    void Show(const json& shown, bool remoteImages) {
        message = shown;
        remoteShown = remoteImages;
        std::wstring fromText = JsonText(shown, "from");
        auto [name, mail] = SplitAddress(fromText);
        // the sender's name, its address after it in the quiet color
        SetWindowTextW(from, name.empty() ? (mail.empty() ? L"(no sender)" : mail.c_str()) : name.c_str());
        SetWindowTextW(address, name.empty() ? L"" : mail.c_str());
        initials = Initials(fromText);
        std::wstring subjectText = JsonText(shown, "subject");
        SetWindowTextW(subject, subjectText.empty() ? L"(no subject)" : subjectText.c_str());
        std::wstring lines;
        auto line = [&](const wchar_t* label, const std::wstring& value) { lines += (lines.empty() ? L"" : L"\r\n") + std::wstring(label) + L": " + value; };
        std::wstring to = DisplayAddresses(JsonText(shown, "to"));
        line(L"To", to.empty() ? L"(none)" : to);
        std::wstring cc = DisplayAddresses(JsonText(shown, "cc"));
        if (!cc.empty()) {
            line(L"Cc", cc);
        }
        std::wstring date = HeaderDate(JsonString(shown, "date"));
        if (!date.empty()) {
            line(L"Date", date);
        }
        if (shown.contains("envelope") && shown["envelope"].is_object()) {
            // the SMTP envelope: MAIL FROM and RCPT TO, where Bcc recipients are the only trace of them
            const json& envelope = shown["envelope"];
            std::wstring mailFrom = JsonText(envelope, "from");
            std::wstring rcpt;
            for (const json& recipient : envelope.value("to", json::array())) {
                rcpt += (rcpt.empty() ? L"" : L", ") + JsonWords(recipient);
            }
            line(L"MAIL FROM", mailFrom.empty() ? L"<>" : mailFrom);
            line(L"RCPT TO", rcpt.empty() ? L"none" : rcpt);
            std::wstring user = JsonText(shown, "user");
            if (!user.empty()) {
                line(L"Logged in as", user);
            }
        }
        SetWindowTextW(details, lines.c_str());
        for (HWND button : attachments) {
            DestroyWindow(button);
        }
        attachments.clear();
        int index = 0;
        for (const json& attachment : shown.value("attachments", json::array())) {
            std::wstring text = JsonText(attachment, "filename");
            text = (text.empty() ? L"attachment" : text) + L"  " + SizeText(attachment.value("size", 0LL));
            HWND button = ui::Button(parent, text, IDC_MSG_ATTACHMENT + index++);
            SendMessageW(button, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.text), FALSE);
            attachments.push_back(button);
        }
        Arrange();
        ShowDocument();
    }

    // ---- the switcher: Message, Structure, Source ----

    void SetView(int index) {
        view = index;
        LoadView();
        Arrange();
        ShowDocument();
        if (index == 1) {
            SetFocus(innerView == 2 ? bodystructure : innerView == 1 ? headers : parts);
        }
    }

    void SetInner(int index) {
        innerView = index;
        Arrange();
    }

    // what the preview shows: the message, or its source; nothing while the structure shows
    void ShowDocument() {
        if (!message.is_object()) {
            return;
        }
        if (view == 0) {
            preview.Show(JsonText(message, "previewHtml"), remoteShown);
        } else if (view == 2 && sourceUid == shownUid) {
            preview.Show(sourceHtml);
        } else if (view == 2) {
            preview.Clear();
        }
    }

    // the structure or the source of the open message, when the pane shows it and it is not loaded yet
    void LoadView() {
        long long uid = shownUid;
        std::string path = shownPath;
        if (uid < 0) {
            return;
        }
        auto current = [uid, path]() -> Impl* {
            return g_view && g_view->impl_->shownUid == uid && g_view->impl_->shownPath == path ? g_view->impl_.get() : nullptr;
        };
        if (view == 1 && structureUid != uid) {
            Call("messageStructure", {{"path", path}, {"uid", uid}}, [current, uid](const json& result, const std::string& error) {
                Impl* v = current();
                if (!v) {
                    return;
                }
                if (!error.empty()) {
                    ReportError(error);
                    return;
                }
                v->structureUid = uid;
                FillStructure(v->parts, v->headers, result);
                SetWindowTextW(v->bodystructure, JsonText(result, "bodystructure").c_str());
                v->Arrange();
            });
        }
        if (view == 2 && sourceUid != uid) {
            Call("messageSource", {{"path", path}, {"uid", uid}}, [current, uid](const json& result, const std::string& error) {
                Impl* v = current();
                if (!v) {
                    return;
                }
                if (!error.empty()) {
                    ReportError(error);
                    return;
                }
                v->sourceUid = uid;
                v->sourceHtml = JsonText(result, "sourceHtml");
                v->ShowDocument();
            });
        }
    }

    void CopyBodystructure() {
        CopyToClipboard(MainWindow(), GetWindowString(bodystructure));
    }

    void ThemeLists() {
        ThemeStructureList(parts);
        ThemeStructureList(headers);
        SetWindowTheme(bodystructure, look::Dark() ? L"DarkMode_Explorer" : nullptr, nullptr);
    }

    // which parts of the reading pane show: the message, or the note when none is open
    void Arrange() {
        bool open = message.is_object();
        bool reading = open && view == 0;
        bool remote = reading && !remoteShown && message.value("remoteImages", false);
        for (HWND window : {from, address, subject, details}) {
            ShowWindow(window, reading ? SW_SHOWNA : SW_HIDE);
        }
        for (int i = 0; i < 3; i++) {
            ShowWindow(views[i], open ? SW_SHOWNA : SW_HIDE);
            ShowWindow(inner[i], open && view == 1 ? SW_SHOWNA : SW_HIDE);
            // the selected item's words semibold, the others plain
            SendMessageW(views[i], WM_SETFONT, reinterpret_cast<WPARAM>(i == view ? fonts.semibold : fonts.text), FALSE);
            SendMessageW(inner[i], WM_SETFONT, reinterpret_cast<WPARAM>(i == innerView ? fonts.semibold : fonts.text), FALSE);
        }
        bool structure = open && view == 1 && structureUid == shownUid;
        EnableWindow(copyList, structure);
        EnableWindow(copyIcon, structure);
        ShowWindow(parts, structure && innerView == 0 ? SW_SHOWNA : SW_HIDE);
        ShowWindow(headers, structure && innerView == 1 ? SW_SHOWNA : SW_HIDE);
        ShowWindow(bodystructure, structure && innerView == 2 ? SW_SHOWNA : SW_HIDE);
        for (HWND button : attachments) {
            ShowWindow(button, reading ? SW_SHOWNA : SW_HIDE);
        }
        ShowWindow(empty, open ? SW_HIDE : SW_SHOWNA);
        ShowWindow(remoteText, remote ? SW_SHOWNA : SW_HIDE);
        ShowWindow(pictures, remote ? SW_SHOWNA : SW_HIDE);
        ShowWindow(saveAll, reading && !attachments.empty() ? SW_SHOWNA : SW_HIDE);
        LayoutReader();
        InvalidateRect(parent, &readerPane, FALSE);
    }

    void ShowPictures() {
        long long uid = shownUid;
        std::string path = shownPath;
        Call("message", {{"path", path}, {"uid", uid}, {"remoteImages", true}}, [uid, path](const json& result, const std::string& error) {
            if (g_view && error.empty() && g_view->impl_->shownUid == uid && g_view->impl_->shownPath == path) {
                g_view->impl_->Show(result, true);
            }
        });
    }

    void SaveAttachment(int index) {
        const json files = message.value("attachments", json::array());
        if (index < 0 || static_cast<size_t>(index) >= files.size()) {
            return;
        }
        std::wstring name = JsonText(files[static_cast<size_t>(index)], "filename");
        std::wstring file = SaveFileDialog(MainWindow(), L"Save attachment", L"All files (*.*)\0*.*\0", nullptr, name.empty() ? L"attachment" : name);
        if (!file.empty()) {
            Call("saveAttachment", {{"path", shownPath}, {"uid", shownUid}, {"index", index}, {"file", Narrow(file)}});
        }
    }

    void SaveAllAttachments() {
        std::wstring folder = FolderDialog(MainWindow(), L"Choose a folder for the attachments. Files that are there already are kept.");
        if (!folder.empty()) {
            Call("saveAttachments", {{"path", shownPath}, {"uid", shownUid}, {"dir", Narrow(folder)}});
        }
    }

    void LayoutReader() {
        RECT pane = readerPane;
        if (pane.right <= pane.left) {
            return;
        }
        int left = pane.left + Px(68), right = pane.right - Px(16), width = std::max(0, right - left);
        int y = pane.top + Px(8);
        // the switcher: Message, Structure, Source; the pane's toolbar at its right (Copy BODYSTRUCTURE)
        int top = y;
        y = LayoutSwitcher(views, view, pane.left + Px(16), y, viewPill) + Px(4);
        // the words when they fit beside the switcher, else the icon with them as its tip
        RECT last;
        GetWindowRect(views[2], &last);
        MapWindowPoints(nullptr, parent, reinterpret_cast<POINT*>(&last), 2);
        int ring = ui::RingSpace(fonts.dpi), buttonHeight = ui::ButtonHeight(fonts.dpi);
        int copyWidth = ui::ButtonWidth(copyList), iconWidth = ui::ButtonWidth(copyIcon);
        int copyRight = pane.right - Px(12) + ring;
        copyWords = copyRight - copyWidth >= last.right + Px(8);
        MoveWindow(copyList, copyRight - copyWidth, top, copyWidth, buttonHeight, FALSE);
        MoveWindow(copyIcon, copyRight - iconWidth, top, iconWidth, buttonHeight, FALSE);
        bool open = message.is_object();
        ShowWindow(copyList, open && view == 1 && copyWords ? SW_SHOWNA : SW_HIDE);
        ShowWindow(copyIcon, open && view == 1 && !copyWords ? SW_SHOWNA : SW_HIDE);
        MoveWindow(empty, pane.left, (pane.top + pane.bottom) / 2 - Px(12), pane.right - pane.left, Px(24), FALSE);
        if (open && view == 1) {
            LayoutStructure(pane, y);
            return;
        }
        structureCard = {};
        if (open && view == 2) {
            header = {};
            avatar = {};
            remoteBar = {};
            preview.Resize({pane.left + 1, y, pane.right - 1, pane.bottom - 1});
            preview.SetVisible(true);
            InvalidateRect(parent, &pane, FALSE);
            return;
        }
        y += Px(4);
        avatar = {pane.left + Px(18), y, pane.left + Px(18) + Px(38), y + Px(38)};
        auto height = [&](HWND label, int w) {
            return look::TextHeight(label, reinterpret_cast<HFONT>(SendMessageW(label, WM_GETFONT, 0, 0)), GetWindowString(label), w);
        };
        int h = std::min(height(from, width), Px(22));
        HDC dc = GetDC(from);
        int nameWidth = std::min(look::TextWidth(dc, fonts.heading, GetWindowString(from)) + Px(2), width);
        ReleaseDC(from, dc);
        MoveWindow(from, left, y, nameWidth, h, FALSE);
        MoveWindow(address, left + nameWidth + Px(8), y + Px(2), std::max(0, width - nameWidth - Px(8)), h, FALSE);
        y += h + Px(2);
        h = std::min(height(subject, width), Px(60));
        MoveWindow(subject, left, y, width, h, FALSE);
        y += h + Px(6);
        h = std::min(DrawDetails(nullptr, {left, y, left + width, y}), Px(120));
        MoveWindow(details, left, y, width, h, FALSE);
        y += h + Px(10);
        // the attachments, then Save all
        if (!attachments.empty() && open) {
            int x = left - ring;
            for (HWND button : attachments) {
                int w = std::min(ui::ButtonWidth(button), std::max(Px(80), right - x - Px(100)));
                MoveWindow(button, x, y, w, buttonHeight, FALSE);
                ShowWindow(button, x + w < right - Px(60) ? SW_SHOWNA : SW_HIDE);
                x += w + Px(2);
            }
            int w = ui::ButtonWidth(saveAll);
            MoveWindow(saveAll, std::min(x, right - w + ui::RingSpace(fonts.dpi)), y, w, buttonHeight, FALSE);
            y += buttonHeight + Px(4);
        }
        header = {pane.left, pane.top, pane.right, y};
        // the InfoBar while the pictures from the internet are blocked
        if (IsWindowVisible(remoteText)) {
            // the words wrap when the pane is narrow, the bar grows with them
            int buttonWidth = ui::ButtonWidth(pictures);
            int textWidth = std::max<int>(Px(40), pane.right - Px(12) - buttonWidth - Px(52) - (pane.left + Px(12)));
            int textHeight = height(remoteText, textWidth);
            int barHeight = std::max(Px(44), textHeight + Px(20));
            remoteBar = {pane.left + Px(12), y, pane.right - Px(12), y + barHeight};
            MoveWindow(pictures, remoteBar.right - Px(6) - buttonWidth, y + (barHeight - ui::ButtonHeight(fonts.dpi)) / 2, buttonWidth, ui::ButtonHeight(fonts.dpi), FALSE);
            MoveWindow(remoteText, remoteBar.left + Px(40), y + (barHeight - textHeight) / 2, textWidth, textHeight, FALSE);
            y = remoteBar.bottom + Px(8);
        } else {
            remoteBar = {};
        }
        RECT bounds = {pane.left + 1, open ? y : pane.bottom, pane.right - 1, pane.bottom - 1};
        preview.Resize(bounds);
        preview.SetVisible(open);
        InvalidateRect(parent, &pane, FALSE);
        for (HWND window : {from, address, subject, details, remoteText, pictures, saveAll, empty}) {
            InvalidateRect(window, nullptr, FALSE);
        }
    }

    // a switcher's items from (x, y), as wide as their words; returns the bottom of the row and puts the selected
    // item's pill in `pill`
    int LayoutSwitcher(HWND (&items)[3], int selected, int x, int y, RECT& pill) {
        int ring = ui::RingSpace(fonts.dpi), buttonHeight = ui::ButtonHeight(fonts.dpi);
        x -= ring;
        for (int i = 0; i < 3; i++) {
            int w = ui::ButtonWidth(items[i]);
            MoveWindow(items[i], x, y, w, buttonHeight, FALSE);
            InvalidateRect(items[i], nullptr, FALSE);
            if (i == selected) {
                // under the button's window, which would paint over it
                int middle = x + w / 2;
                int top = y + buttonHeight;
                pill = {middle - Px(8), top, middle + Px(8), top + Px(3)};
            }
            x += w - 2 * ring + Px(2);
        }
        return y + buttonHeight + Px(3);
    }

    // Structure: its switcher, then the parts, the headers or the BODYSTRUCTURE
    void LayoutStructure(const RECT& pane, int y) {
        header = {};
        avatar = {};
        remoteBar = {};
        preview.SetVisible(false);
        y = LayoutSwitcher(inner, innerView, pane.left + Px(16), y, innerPill) + Px(8);
        structureCard = {pane.left + Px(12), y, pane.right - Px(12), std::max<int>(y, pane.bottom - Px(12))};
        RECT box = {structureCard.left + 1, structureCard.top + 1, structureCard.right - 1, structureCard.bottom - 1};
        int width = std::max<int>(0, box.right - box.left), height = std::max<int>(0, box.bottom - box.top);
        MoveWindow(parts, box.left, box.top, width, height, FALSE);
        MoveWindow(headers, box.left, box.top, width, height, FALSE);
        MoveWindow(bodystructure, box.left + Px(10), box.top + Px(8), std::max<int>(0, width - Px(14)), std::max<int>(0, height - Px(16)), FALSE);
        SizeStructureColumns(parts, headers, width);
        for (HWND window : {copyList, parts, headers, bodystructure}) {
            InvalidateRect(window, nullptr, FALSE);
        }
        InvalidateRect(parent, &pane, FALSE);
    }

    // ---- the store ----

    void StoreEvent(const json& data) {
        std::string type = JsonString(data, "type"), path = JsonString(data, "path");
        if (path == kOutbox || type == "outbox") {
            pendingOutbox = true;
            pendingList = pendingList || IsOutbox();
        } else if (data.contains("account") && data["account"].is_string() && data["account"] != g_place.account && !g_place.account.empty()) {
            return;
        } else {
            pendingMailboxes = true;
            std::string oldPath = JsonString(data, "oldPath");
            if (type == "mailbox" && !oldPath.empty() && oldPath == g_place.path && !path.empty()) {
                // the open folder was renamed: it stays open under its new name
                g_place.path = path;
                pendingList = true;
            }
            if (type == "reset" || path.empty() || path == g_place.path) {
                pendingList = true;
            }
        }
        if (!storeTimer) {
            storeTimer = SetTimer(nullptr, 0, kStoreDelay, [](HWND, UINT, UINT_PTR id, DWORD) {
                KillTimer(nullptr, id);
                if (!g_view) {
                    return;
                }
                Impl& v = *g_view->impl_;
                v.storeTimer = 0;
                if (v.pendingMailboxes) {
                    v.LoadMailboxes();
                }
                if (v.pendingOutbox) {
                    v.LoadOutbox();
                }
                if (v.pendingList) {
                    v.LoadMessages();
                }
                v.pendingMailboxes = v.pendingOutbox = v.pendingList = false;
            });
        }
    }

    void FollowLook() {
        bool asSent = TheState().preferences.value("messagesAsSent", false);
        preview.SetLook(look::Dark() && !asSent);
        ThemeLists();
    }

    // ---- drawing ----

    void DrawFolder(const DRAWITEMSTRUCT& item) {
        look::Canvas canvas(item.hDC, item.rcItem, false, look::Color(look::Role::Card));
        if (item.itemID >= folderRows.size()) {
            return;
        }
        int row = folderRows[item.itemID];
        RECT rect = item.rcItem;
        bool dark = look::Dark();
        if (row == -2) {
            RECT words = {rect.left + Px(14), rect.top, rect.right - Px(12), rect.bottom - Px(6)};
            canvas.Text(L"SMTP", words, look::Color(look::Role::GrayText), fonts.semibold, DT_LEFT | DT_BOTTOM | DT_SINGLELINE | DT_NOPREFIX);
            return;
        }
        RECT pill = {rect.left + Px(4), rect.top + Px(2), rect.right - Px(4), rect.bottom - Px(2)};
        bool selected = (item.itemState & ODS_SELECTED) != 0;
        if (selected) {
            canvas.Fill(pill, look::fill::Selected(dark), Px(4));
            int bar = std::max(2, Px(3)), middle = (pill.top + pill.bottom) / 2;
            canvas.Fill({pill.left, middle - Px(8), pill.left + bar, middle + Px(8)}, look::Argb(255, look::Color(look::Role::Accent)), bar / 2);
        }
        const Mailbox* mailbox = row >= 0 ? &mailboxes[static_cast<size_t>(row)] : nullptr;
        int indent = mailbox ? mailbox->depth * Px(14) : 0;
        const look::AlphaMask& icon = CachedIcon(mailbox ? mailbox->Icon() : "mail_arrow_up", Px(16));
        int middle = (pill.top + pill.bottom) / 2;
        canvas.Mask(icon, pill.left + Px(10) + indent, middle - icon.size / 2, look::Color(look::Role::Text));
        long long unseen = mailbox ? mailbox->unseen : outboxUnseen;
        RECT words = {pill.left + Px(36) + indent, pill.top, pill.right - Px(10), pill.bottom};
        if (unseen > 0) {
            std::wstring count = std::to_wstring(unseen);
            canvas.Text(count, words, look::Color(look::Role::Accent), fonts.semibold, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
            words.right -= look::TextWidth(canvas.dc(), fonts.semibold, count) + Px(8);
        }
        bool selectable = !mailbox || mailbox->selectable;
        canvas.Text(mailbox ? mailbox->name : L"Outbox", words, look::Color(selectable ? look::Role::Text : look::Role::GrayText), unseen > 0 ? fonts.semibold : fonts.text,
                    DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
        if ((item.itemState & ODS_FOCUS) && !(item.itemState & ODS_NOFOCUSRECT)) {
            canvas.FocusRing(pill, Px(4));
        }
    }

    void DrawMessage(const DRAWITEMSTRUCT& item) {
        look::Canvas canvas(item.hDC, item.rcItem, false, look::Color(look::Role::Card));
        if (item.itemID >= rows.size()) {
            return;
        }
        const Summary& s = rows[item.itemID];
        RECT rect = item.rcItem;
        bool dark = look::Dark();
        bool selected = (item.itemState & ODS_SELECTED) != 0;
        RECT pill = {rect.left + Px(4), rect.top + Px(2), rect.right - Px(4), rect.bottom - Px(2)};
        if (selected) {
            canvas.Fill(pill, look::fill::Selected(dark), Px(4));
            int bar = std::max(2, Px(3)), middle = (pill.top + pill.bottom) / 2;
            canvas.Fill({pill.left, middle - Px(10), pill.left + bar, middle + Px(10)}, look::Argb(255, look::Color(look::Role::Accent)), bar / 2);
        } else if (hot == static_cast<int>(item.itemID)) {
            canvas.Fill(pill, look::fill::Hot(dark), Px(4));
        }
        if (!selected && item.itemID + 1 < rows.size() && !(item.itemID + 1 < rows.size() && SendMessageW(list, LB_GETSEL, item.itemID + 1, 0) > 0)) {
            canvas.Fill({rect.left + Px(14), rect.bottom - 1, rect.right - Px(14), rect.bottom}, look::Argb(255, look::Color(look::Role::Divider)));
        }
        int left = pill.left + Px(22), right = pill.right - Px(10);
        int top = pill.top + Px(8), line = Px(20);
        COLORREF text = look::Color(look::Role::Text), gray = look::Color(look::Role::GrayText);
        // the unread dot, and the flag; both are clicked to change them (ListProc)
        if (!s.seen) {
            int size = Px(8);
            canvas.Ellipse({pill.left + Px(8), top + (line - size) / 2, pill.left + Px(8) + size, top + (line - size) / 2 + size},
                           look::Argb(255, look::Color(look::Role::Accent)));
        }
        // the date in a column of its own (at least 44 pixels, measured in the font it is drawn in), the sender's
        // ellipsis before it
        std::wstring date = ListDate(s.received);
        HFONT dateFont = s.seen ? fonts.text : fonts.semibold;
        int dateWidth = std::max(Px(44), look::TextWidth(canvas.dc(), dateFont, date) + Px(2));
        canvas.Text(date, {right - dateWidth, top, right, top + line}, s.seen ? gray : look::Color(look::Role::Accent), dateFont,
                    DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
        canvas.Text(s.Sender().empty() ? L"(no sender)" : s.Sender(), {left, top, right - dateWidth - Px(8), top + line}, text, s.seen ? fonts.body : fonts.heading,
                    DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
        int second = top + line + Px(2);
        int subjectLeft = left;
        if (s.flagged) {
            const look::AlphaMask& flag = CachedIcon("flag", Px(16));
            // red, as a flag is in Outlook
            canvas.Mask(flag, left, second + (line - flag.size) / 2, look::Color(look::Role::ErrorText));
            subjectLeft += Px(20);
        }
        std::wstring size = SizeText(s.size);
        int sizeWidth = look::TextWidth(canvas.dc(), fonts.text, size);
        canvas.Text(size, {right - sizeWidth, second, right, second + line}, gray, fonts.text, DT_RIGHT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
        int subjectRight = right - sizeWidth - Px(8);
        if (s.hasAttachments) {
            const look::AlphaMask& clip = CachedIcon("attach", Px(16));
            canvas.Mask(clip, subjectRight - clip.size, second + (line - clip.size) / 2, gray);
            subjectRight -= clip.size + Px(6);
        }
        canvas.Text(s.subject.empty() ? L"(no subject)" : s.subject, {subjectLeft, second, subjectRight, second + line}, s.subject.empty() ? gray : text, fonts.text,
                    DT_LEFT | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX | DT_END_ELLIPSIS);
        if ((item.itemState & ODS_FOCUS) && !(item.itemState & ODS_NOFOCUSRECT)) {
            canvas.FocusRing(pill, Px(4));
        }
    }

    // the header's lines, each "Label: value": the labels in a dim column, the values wrapping after it. Without a dc
    // only measures; returns the height
    int DrawDetails(HDC target, RECT box) {
        HDC dc = target ? target : GetDC(details);
        HGDIOBJ old = SelectObject(dc, fonts.text);
        std::vector<std::pair<std::wstring, std::wstring>> lines;
        std::wstring words = GetWindowString(details);
        int column = 0;
        for (size_t start = 0; start <= words.size();) {
            size_t end = words.find(L"\r\n", start);
            std::wstring line = words.substr(start, end == std::wstring::npos ? std::wstring::npos : end - start);
            size_t colon = line.find(L": ");
            std::wstring label = colon == std::wstring::npos ? L"" : line.substr(0, colon + 1);
            lines.emplace_back(label, colon == std::wstring::npos ? line : line.substr(colon + 2));
            column = std::max(column, look::TextWidth(dc, fonts.text, label));
            if (end == std::wstring::npos) {
                break;
            }
            start = end + 2;
        }
        column += Px(6);
        int y = box.top;
        SetBkMode(dc, TRANSPARENT);
        for (const auto& [label, value] : lines) {
            RECT valueBox = {box.left + column, y, box.right, y};
            DrawTextW(dc, value.c_str(), -1, &valueBox, DT_CALCRECT | DT_WORDBREAK | DT_NOPREFIX | DT_EDITCONTROL);
            int h = std::max<int>(valueBox.bottom - valueBox.top, Px(16));
            if (target) {
                RECT labelBox = {box.left, y, box.left + column, y + h};
                SetTextColor(dc, look::Color(look::Role::GrayText));
                DrawTextW(dc, label.c_str(), -1, &labelBox, DT_LEFT | DT_TOP | DT_SINGLELINE | DT_NOPREFIX);
                valueBox = {box.left + column, y, box.right, y + h};
                SetTextColor(dc, look::Color(look::Role::Text));
                DrawTextW(dc, value.c_str(), -1, &valueBox, DT_LEFT | DT_TOP | DT_WORDBREAK | DT_NOPREFIX | DT_EDITCONTROL);
            }
            y += h;
        }
        SelectObject(dc, old);
        if (!target) {
            ReleaseDC(details, dc);
        }
        return y - box.top;
    }

    // ---- the lists' keys, mouse and drops ----

    static LRESULT CALLBACK ListProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR self) {
        auto* v = reinterpret_cast<Impl*>(self);
        bool control = GetKeyState(VK_CONTROL) < 0;
        switch (message) {
            case WM_KEYDOWN:
                if (wParam == VK_DELETE) {
                    v->DeleteSelected();
                    return 0;
                }
                if (wParam == VK_INSERT) {
                    v->ToggleFlag();
                    return 0;
                }
                if (control && (wParam == 'Q' || wParam == 'U')) {
                    v->SetFlags(v->SelectedUids(), "\\Seen", wParam == 'Q');
                    return 0;
                }
                break;
            case WM_LBUTTONDOWN: {
                // the unread dot and the flag of a row change them, the rest selects
                LRESULT hit = SendMessageW(hwnd, LB_ITEMFROMPOINT, 0, lParam);
                int index = LOWORD(hit);
                RECT box;
                if (!HIWORD(hit) && static_cast<size_t>(index) < v->rows.size() && SendMessageW(hwnd, LB_GETITEMRECT, index, reinterpret_cast<LPARAM>(&box)) != LB_ERR) {
                    int x = GET_X_LPARAM(lParam) - box.left, y = GET_Y_LPARAM(lParam) - box.top;
                    const Summary& s = v->rows[static_cast<size_t>(index)];
                    if (x < v->Px(22) && y < v->Px(32)) {
                        v->SetFlags({s.uid}, "\\Seen", !s.seen);
                        return 0;
                    }
                    if (s.flagged && x >= v->Px(26) && x < v->Px(46) && y >= v->Px(32)) {
                        v->SetFlags({s.uid}, "\\Flagged", false);
                        return 0;
                    }
                }
                break;
            }
            case WM_MOUSEMOVE: {
                LRESULT hit = SendMessageW(hwnd, LB_ITEMFROMPOINT, 0, lParam);
                int row = HIWORD(hit) ? -1 : static_cast<int>(LOWORD(hit));
                if (row != v->hot) {
                    v->hot = row;
                    InvalidateRect(hwnd, nullptr, FALSE);
                    TRACKMOUSEEVENT track = {sizeof(track), TME_LEAVE, hwnd, 0};
                    TrackMouseEvent(&track);
                }
                break;
            }
            case WM_MOUSELEAVE:
                v->hot = -1;
                InvalidateRect(hwnd, nullptr, FALSE);
                break;
            case WM_CONTEXTMENU:
                v->ListMenu({GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam)});
                return 0;
            case WM_DROPFILES: {
                auto drop = reinterpret_cast<HDROP>(wParam);
                std::vector<std::wstring> files;
                UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
                for (UINT i = 0; i < count; i++) {
                    wchar_t file[MAX_PATH];
                    if (DragQueryFileW(drop, i, file, MAX_PATH)) {
                        std::wstring name = file;
                        if (name.size() > 4 && _wcsicmp(name.c_str() + name.size() - 4, L".eml") == 0) {
                            files.push_back(name);
                        }
                    }
                }
                DragFinish(drop);
                v->ImportFiles(files);
                return 0;
            }
            case WM_ERASEBKGND:
                return 1;
            case WM_PAINT: {
                LRESULT result = DefSubclassProc(hwnd, message, wParam, lParam);
                // the space under the rows, and why the list is empty
                RECT client, last = {};
                GetClientRect(hwnd, &client);
                int count = static_cast<int>(SendMessageW(hwnd, LB_GETCOUNT, 0, 0));
                if (count > 0) {
                    SendMessageW(hwnd, LB_GETITEMRECT, count - 1, reinterpret_cast<LPARAM>(&last));
                    client.top = std::max(client.top, last.bottom);
                }
                if (client.bottom > client.top) {
                    HDC dc = GetDC(hwnd);
                    {
                        look::Canvas canvas(dc, client, false, look::Color(look::Role::Card));
                        std::wstring note = v->EmptyNote();
                        if (!note.empty()) {
                            RECT words = {client.left + v->Px(16), client.top + v->Px(40), client.right - v->Px(16), client.top + v->Px(120)};
                            canvas.Text(note, words, look::Color(look::Role::GrayText), v->fonts.text, DT_CENTER | DT_WORDBREAK | DT_NOPREFIX);
                        }
                    }
                    ReleaseDC(hwnd, dc);
                }
                return result;
            }
            case WM_NCDESTROY:
                RemoveWindowSubclass(hwnd, ListProc, 0);
                break;
        }
        return DefSubclassProc(hwnd, message, wParam, lParam);
    }

    static LRESULT CALLBACK FolderProc(HWND hwnd, UINT message, WPARAM wParam, LPARAM lParam, UINT_PTR, DWORD_PTR self) {
        auto* v = reinterpret_cast<Impl*>(self);
        switch (message) {
            case WM_CONTEXTMENU:
                v->FolderMenu({GET_X_LPARAM(lParam), GET_Y_LPARAM(lParam)});
                return 0;
            case WM_ERASEBKGND: {
                RECT client;
                GetClientRect(hwnd, &client);
                FillRect(reinterpret_cast<HDC>(wParam), &client, look::Brush(look::Role::Card));
                return 1;
            }
            case WM_NCDESTROY:
                RemoveWindowSubclass(hwnd, FolderProc, 0);
                break;
        }
        return DefSubclassProc(hwnd, message, wParam, lParam);
    }
};

void MessagesStoreEvent(const json& data) {
    if (g_view) {
        g_view->impl_->StoreEvent(data);
    }
}

void MessagesLookChanged() {
    if (g_view) {
        g_view->impl_->FollowLook();
    }
}

MessagesView::MessagesView(HWND parent, const Fonts& fonts) : impl_(std::make_unique<Impl>()) {
    Impl& v = *impl_;
    v.parent = parent;
    v.fonts = fonts;
    v.tools = {ui::IconButton(parent, "compose", L"New message", IDC_MSG_COMPOSE), ui::IconButton(parent, "arrow_import", L"Import .eml files", IDC_MSG_IMPORT),
               ui::IconButton(parent, "delete", L"Delete (Del)", IDC_MSG_DELETE), ui::IconButton(parent, "mail_read", L"Mark as read (Ctrl+Q)", IDC_MSG_READ),
               ui::IconButton(parent, "flag", L"Flag (Insert)", IDC_MSG_FLAG), ui::IconButton(parent, "folder_arrow_right", L"Move to", IDC_MSG_MOVE),
               ui::IconButton(parent, "save", L"Save as .eml", IDC_MSG_SAVE), ui::IconButton(parent, "text_bullet_list_tree", L"Show structure", IDC_MSG_STRUCTURE),
               ui::IconButton(parent, "code", L"Show source", IDC_MSG_SOURCE)};
    v.account = ui::Choice(parent, IDC_MSG_ACCOUNT);
    v.folders = CreateWindowExW(0, L"LISTBOX", L"Folders", WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | LBS_OWNERDRAWFIXED | LBS_HASSTRINGS | LBS_NOTIFY | LBS_NOINTEGRALHEIGHT,
                                0, 0, 0, 0, parent, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_MSG_FOLDERS)), GetModuleHandleW(nullptr), nullptr);
    v.title = ui::Label(parent, L"", IDC_MSG_TITLE, SS_LEFTNOWORDWRAP | SS_ENDELLIPSIS);
    v.search = ui::Field(parent, IDC_MSG_SEARCH);
    SendMessageW(v.search, EM_SETCUEBANNER, TRUE, reinterpret_cast<LPARAM>(gen::words::Search));
    v.sort = ui::Button(parent, L"", IDC_MSG_SORT);
    v.list = CreateWindowExW(0, L"LISTBOX", L"Messages", WS_CHILD | WS_VISIBLE | WS_TABSTOP | WS_VSCROLL | LBS_OWNERDRAWFIXED | LBS_HASSTRINGS | LBS_NOTIFY |
                                 LBS_EXTENDEDSEL | LBS_NOINTEGRALHEIGHT,
                             0, 0, 0, 0, parent, reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_MSG_LIST)), GetModuleHandleW(nullptr), nullptr);
    DragAcceptFiles(v.list, TRUE);
    SetWindowSubclass(v.list, Impl::ListProc, 0, reinterpret_cast<DWORD_PTR>(&v));
    SetWindowSubclass(v.folders, Impl::FolderProc, 0, reinterpret_cast<DWORD_PTR>(&v));
    v.from = ui::Label(parent, L"", IDC_MSG_FROM, SS_LEFTNOWORDWRAP | SS_ENDELLIPSIS);
    v.address = ui::Label(parent, L"", 0, SS_LEFTNOWORDWRAP | SS_ENDELLIPSIS);
    v.subject = ui::Label(parent, L"", IDC_MSG_SUBJECT, SS_LEFT);
    // owner-drawn: the labels (To:, MAIL FROM: ...) dim, their values in the text color; the words stay its text
    v.details = ui::Label(parent, L"", IDC_MSG_DETAILS, SS_OWNERDRAW);
    v.empty = ui::Label(parent, L"No message selected", IDC_MSG_EMPTY, SS_CENTER);
    v.remoteText = ui::Label(parent, L"Pictures from the internet are blocked.", IDC_MSG_REMOTE, SS_LEFT);
    v.pictures = ui::Button(parent, L"Show pictures", IDC_MSG_PICTURES);
    v.saveAll = ui::Button(parent, L"Save all…", IDC_MSG_SAVE_ALL);
    const wchar_t* views[3] = {L"Message", L"Structure", L"Source"};
    const wchar_t* inner[3] = {L"Parts", L"Headers", L"BODYSTRUCTURE"};
    for (int i = 0; i < 3; i++) {
        v.views[i] = ui::Button(parent, views[i], IDC_MSG_VIEW + i, look::ButtonKind::Subtle);
        v.inner[i] = ui::Button(parent, inner[i], IDC_MSG_INNER + i, look::ButtonKind::Subtle);
    }
    v.copyList = ui::Button(parent, L"Copy BODYSTRUCTURE", IDC_MSG_COPY_LIST);
    v.copyIcon = ui::IconButton(parent, "copy", L"Copy BODYSTRUCTURE", IDC_MSG_COPY_ICON);
    v.parts = MakePartsList(parent, IDC_MSG_PARTS, fonts.dpi);
    v.headers = MakeHeadersList(parent, IDC_MSG_HEADERS, fonts.dpi);
    // the list a FETCH sends, selectable to copy a part of it
    v.bodystructure = CreateWindowExW(0, L"EDIT", L"", WS_CHILD | WS_TABSTOP | WS_VSCROLL | ES_MULTILINE | ES_READONLY | ES_AUTOVSCROLL, 0, 0, 0, 0, parent,
                                      reinterpret_cast<HMENU>(static_cast<INT_PTR>(IDC_MSG_BODYSTRUCTURE)), GetModuleHandleW(nullptr), nullptr);
    SetFonts(fonts);
    v.UpdateSortTitle();
    g_view = this;
    v.preview.Create(parent, [](const std::wstring& error) { ReportError(Narrow(error)); });
    v.FollowLook();
    v.ShowNothing(0);
    v.LoadAccounts();
}

MessagesView::~MessagesView() {
    Impl& v = *impl_;
    if (g_view == this) {
        g_view = nullptr;
    }
    if (v.storeTimer) {
        KillTimer(nullptr, v.storeTimer);
    }
    std::vector<HWND> windows = {v.account, v.folders, v.title, v.search, v.sort, v.list, v.from, v.address, v.subject, v.details, v.empty, v.remoteText, v.pictures, v.saveAll,
                                 v.copyList, v.copyIcon, v.parts, v.headers, v.bodystructure};
    windows.insert(windows.end(), std::begin(v.views), std::end(v.views));
    windows.insert(windows.end(), std::begin(v.inner), std::end(v.inner));
    windows.insert(windows.end(), v.tools.begin(), v.tools.end());
    windows.insert(windows.end(), v.attachments.begin(), v.attachments.end());
    for (HWND window : windows) {
        DestroyWindow(window);
    }
}

void MessagesView::SetFonts(const Fonts& fonts) {
    Impl& v = *impl_;
    v.fonts = fonts;
    for (HWND window : {v.account, v.search, v.sort, v.address, v.details, v.empty, v.remoteText, v.pictures, v.saveAll, v.copyList, v.parts, v.headers}) {
        SendMessageW(window, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.text), FALSE);
    }
    for (HWND window : v.tools) {
        SendMessageW(window, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.text), FALSE);
    }
    for (HWND window : v.attachments) {
        SendMessageW(window, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.text), FALSE);
    }
    SendMessageW(v.title, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.heading), FALSE);
    SendMessageW(v.from, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.heading), FALSE);
    SendMessageW(v.subject, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.body), FALSE);
    SendMessageW(v.bodystructure, WM_SETFONT, reinterpret_cast<WPARAM>(fonts.mono), FALSE);
    SendMessageW(v.folders, LB_SETITEMHEIGHT, 0, v.Px(kFolderRow));
    SendMessageW(v.list, LB_SETITEMHEIGHT, 0, v.Px(kMessageRow));
}

std::vector<RECT> MessagesView::Cards() const {
    return {impl_->card};
}

std::vector<HWND> MessagesView::Fields() const {
    return {impl_->search};
}

bool MessagesView::OnNote(HWND label) const {
    return label == impl_->remoteText;
}

bool MessagesView::Quiet(HWND label) const {
    return label == impl_->address || label == impl_->empty;
}

void MessagesView::Layout(const RECT& area) {
    Impl& v = *impl_;
    int buttonHeight = ui::ButtonHeight(v.fonts.dpi), ring = ui::RingSpace(v.fonts.dpi);
    // the toolbar, its buttons in two groups: making mail, then what a click does to the selection
    int y = area.top - v.Px(14);
    int x = area.left - ring;
    for (size_t i = 0; i < v.tools.size(); i++) {
        int w = ui::ButtonWidth(v.tools[i]);
        MoveWindow(v.tools[i], x, y + (v.Px(kToolbar) - buttonHeight) / 2, w, buttonHeight, TRUE);
        x += w + (i == 1 ? v.Px(18) : 0);
    }
    v.toolbarTop = y;
    y += v.Px(kToolbar) + v.Px(4);
    v.card = {area.left, y, area.right, area.bottom};
    int width = area.right - area.left;
    // the panes: the folders and the list keep their widths while the reading pane has room, then give it up
    int folderWidth = v.Px(kFolderWidth), listWidth = v.Px(kListWidth);
    int reader = width - folderWidth - listWidth;
    if (reader < v.Px(360)) {
        int short_ = v.Px(360) - reader;
        int fromFolders = std::min(short_ / 2, folderWidth - v.Px(150));
        int fromList = std::min(short_ - fromFolders, listWidth - v.Px(230));
        folderWidth -= fromFolders;
        listWidth -= fromList;
    }
    v.folderPane = {area.left, y, area.left + folderWidth, area.bottom};
    v.listPane = {v.folderPane.right, y, v.folderPane.right + listWidth, area.bottom};
    v.readerPane = {v.listPane.right, y, area.right, area.bottom};
    if (width - folderWidth - listWidth < v.Px(300)) {
        // too narrow for three panes side by side: the reading pane under the list, as Outlook's "Bottom"
        listWidth = width - folderWidth;
        int listHeight = std::max<int>(v.Px(230), (area.bottom - y) / 2);
        v.listPane = {v.folderPane.right, y, area.right, std::min<int>(area.bottom, y + listHeight)};
        v.readerPane = {v.folderPane.right, v.listPane.bottom, area.right, area.bottom};
    }
    // the folders: the account over them
    MoveWindow(v.account, v.folderPane.left + v.Px(10), y + v.Px(10), folderWidth - v.Px(20), v.Px(300), TRUE);
    MoveWindow(v.folders, v.folderPane.left + 1, y + v.Px(50), folderWidth - 2, area.bottom - y - v.Px(51), TRUE);
    // the list: the folder's name and counts, the search and the order, the rows
    MoveWindow(v.title, v.listPane.left + v.Px(16), y + v.Px(12), listWidth - v.Px(28), v.Px(22), TRUE);
    int sortWidth = std::max(ui::ButtonWidth(v.sort), v.Px(112));
    MoveWindow(v.sort, v.listPane.right - v.Px(8) - sortWidth + ring, y + v.Px(40), sortWidth, buttonHeight, TRUE);
    MoveWindow(v.search, v.listPane.left + v.Px(20), y + v.Px(40) + (buttonHeight - v.Px(20)) / 2, listWidth - sortWidth - v.Px(36), v.Px(20), TRUE);
    MoveWindow(v.list, v.listPane.left + 1, y + v.Px(86), listWidth - 2, std::max<int>(0, v.listPane.bottom - y - v.Px(87)), TRUE);
    v.LayoutReader();
}

void MessagesView::Paint(look::Canvas& canvas) {
    Impl& v = *impl_;
    // the lines between the panes, and under the reading pane's header
    COLORREF line = look::Color(look::Role::CardStroke);
    canvas.Fill({v.folderPane.right, v.card.top + 1, v.folderPane.right + 1, v.card.bottom - 1}, look::Argb(255, line));
    if (v.readerPane.top > v.listPane.top) {
        // the reading pane under the list
        canvas.Fill({v.readerPane.left + 1, v.readerPane.top, v.readerPane.right - 1, v.readerPane.top + 1}, look::Argb(255, line));
    } else {
        canvas.Fill({v.listPane.right, v.card.top + 1, v.listPane.right + 1, v.card.bottom - 1}, look::Argb(255, line));
    }
    if (v.message.is_object()) {
        // the selected items of the switchers
        COLORREF accent = look::Color(look::Role::Accent);
        canvas.Fill(v.viewPill, look::Argb(255, accent), v.Px(2));
        if (v.view == 1) {
            canvas.Fill(v.innerPill, look::Argb(255, accent), v.Px(2));
            if (v.structureCard.bottom > v.structureCard.top) {
                canvas.Stroke(v.structureCard, look::Argb(255, line), v.Px(4));
            }
        }
    }
    if (v.message.is_object() && v.view == 0) {
        // the sender's initials in a circle of the accent's tint
        canvas.Ellipse(v.avatar, look::Argb(255, look::Color(look::Role::Note)));
        canvas.Text(v.initials, v.avatar, look::Color(look::Role::Accent), v.fonts.heading, DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
        canvas.Fill({v.readerPane.left + v.Px(16), v.header.bottom, v.readerPane.right - v.Px(16), v.header.bottom + 1}, look::Argb(255, look::Color(look::Role::Divider)));
    }
    if (v.remoteBar.bottom > v.remoteBar.top) {
        canvas.Fill(v.remoteBar, look::Argb(255, look::Color(look::Role::Note)), v.Px(4));
        canvas.Stroke(v.remoteBar, look::Argb(255, look::Color(look::Role::CardStroke)), v.Px(4));
        const look::AlphaMask& icon = CachedIcon("image_off", v.Px(16));
        canvas.Mask(icon, v.remoteBar.left + v.Px(14), (v.remoteBar.top + v.remoteBar.bottom - icon.size) / 2, look::Color(look::Role::Accent));
    }
}

void MessagesView::Refresh() {
    Impl& v = *impl_;
    v.FollowLook();
    InvalidateRect(v.list, nullptr, FALSE);
    InvalidateRect(v.folders, nullptr, FALSE);
}

bool MessagesView::DrawItem(const DRAWITEMSTRUCT& item) {
    if (item.CtlID == IDC_MSG_FOLDERS) {
        impl_->DrawFolder(item);
        return true;
    }
    if (item.CtlID == IDC_MSG_LIST) {
        impl_->DrawMessage(item);
        return true;
    }
    if (item.CtlID == IDC_MSG_DETAILS) {
        FillRect(item.hDC, &item.rcItem, look::Brush(look::Role::Card));
        impl_->DrawDetails(item.hDC, item.rcItem);
        return true;
    }
    return false;
}

bool MessagesView::Notify(NMHDR*, LRESULT&) {
    return false;
}

bool MessagesView::Command(int id, int code) {
    Impl& v = *impl_;
    if (id >= IDC_MSG_ATTACHMENT && id < IDC_MSG_ATTACHMENT + 100) {
        if (code == BN_CLICKED) {
            v.SaveAttachment(id - IDC_MSG_ATTACHMENT);
        }
        return true;
    }
    switch (id) {
        case IDC_MSG_ACCOUNT:
            if (code == CBN_SELCHANGE) {
                v.AccountChanged();
            }
            return true;
        case IDC_MSG_FOLDERS:
            if (code == LBN_SELCHANGE) {
                v.FolderSelected();
            }
            return true;
        case IDC_MSG_LIST:
            if (code == LBN_SELCHANGE) {
                v.SelectionChanged();
            }
            return true;
        case IDC_MSG_SEARCH:
            if (code == EN_CHANGE) {
                v.ApplyRows(v.SelectedUids());
                v.SelectionChanged();
            }
            return true;
    }
    if (code != BN_CLICKED) {
        return id >= IDC_MSG_COPY_ICON && id <= IDC_MSG_SAVE_ALL;
    }
    switch (id) {
        case IDC_MSG_SORT:
            v.SortMenu();
            return true;
        case IDC_MSG_COMPOSE:
            v.Compose();
            return true;
        case IDC_MSG_IMPORT:
            v.ImportFiles(OpenFilesDialog(MainWindow(), L"Import .eml files", kEmlFilter));
            return true;
        case IDC_MSG_DELETE:
            v.DeleteSelected();
            return true;
        case IDC_MSG_READ:
            v.ToggleRead();
            return true;
        case IDC_MSG_FLAG:
            v.ToggleFlag();
            return true;
        case IDC_MSG_MOVE:
            v.MoveTo(v.PopUp(v.MoveMenu(), v.Below(GetDlgItem(v.parent, IDC_MSG_MOVE))));
            return true;
        case IDC_MSG_SAVE:
            v.SaveSelected();
            return true;
        case IDC_MSG_SOURCE:
            v.SetView(2);
            return true;
        case IDC_MSG_STRUCTURE:
            v.SetView(1);
            return true;
        case IDC_MSG_VIEW:
        case IDC_MSG_VIEW + 1:
        case IDC_MSG_VIEW + 2:
            v.SetView(id - IDC_MSG_VIEW);
            return true;
        case IDC_MSG_INNER:
        case IDC_MSG_INNER + 1:
        case IDC_MSG_INNER + 2:
            v.SetInner(id - IDC_MSG_INNER);
            return true;
        case IDC_MSG_COPY_LIST:
        case IDC_MSG_COPY_ICON:
            v.CopyBodystructure();
            return true;
        case IDC_MSG_PICTURES:
            v.ShowPictures();
            return true;
        case IDC_MSG_SAVE_ALL:
            v.SaveAllAttachments();
            return true;
    }
    return false;
}
