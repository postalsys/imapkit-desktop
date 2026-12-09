//! The Accounts section: the test accounts in a table that makes only the rows it shows (a GtkColumnView over a list
//! model), with a search, the count, Add, Remove and the More menu (Add several, Import and Export a users file, Copy
//! credentials, Make default). The accounts change at once through the sidecar (`addAccount`, `removeAccounts` ...),
//! never with a restart; its `accounts` and `accountCounters` events keep the table up to date.

use std::cell::{Cell, RefCell};
use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::rc::{Rc, Weak};

use adw::prelude::*;
use gtk::{gio, glib};
use serde_json::{Value, json};

use crate::app::{App, OneAtATime, file_filters};
use crate::forms::{self, Values};
use crate::generated::{Command, SECTIONS, Section, words};
use crate::keys::{accel, detailed_action, info};
use crate::sections::{Field, button, dialog_frame, edit_dialog};
use crate::sidecar::{Reply, Sidecar};
use crate::window::SectionView;

/// An account as `accountList` gives it
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Account {
    pub user: String,
    /// the user name in lower case, what the search looks in
    key: String,
    pub password: String,
    /// None while its mailboxes are not opened yet
    pub messages: Option<u64>,
    pub sessions: u64,
    pub default: bool,
}

impl Account {
    pub fn from_value(value: &Value) -> Option<Account> {
        let text = |key: &str| value.get(key).and_then(Value::as_str).map(str::to_string);
        let user = text("user")?;
        Some(Account {
            key: user.to_lowercase(),
            user,
            password: text("password").unwrap_or_default(),
            messages: value.get("messages").and_then(Value::as_u64),
            sessions: value.get("sessions").and_then(Value::as_u64).unwrap_or(0),
            default: value.get("default").and_then(Value::as_bool).unwrap_or(false),
        })
    }
}

/// Names in natural order: the runs of digits compare as numbers (user2 before user10), the rest without case
pub fn natural_cmp(a: &str, b: &str) -> Ordering {
    // the run of digits from `at`, without its leading zeros, and where it ends
    fn digits(text: &str, at: usize) -> (&str, usize) {
        let end = text[at..]
            .find(|c: char| !c.is_ascii_digit())
            .map_or(text.len(), |run| at + run);
        (text[at..end].trim_start_matches('0'), end)
    }
    let (mut i, mut j) = (0, 0);
    loop {
        let (x, y) = (a[i..].chars().next(), b[j..].chars().next());
        match (x, y) {
            (None, None) => return Ordering::Equal,
            (None, _) => return Ordering::Less,
            (_, None) => return Ordering::Greater,
            (Some(x), Some(y)) if x.is_ascii_digit() && y.is_ascii_digit() => {
                let ((x, next_i), (y, next_j)) = (digits(a, i), digits(b, j));
                let order = x.len().cmp(&y.len()).then_with(|| x.cmp(y));
                if order != Ordering::Equal {
                    return order;
                }
                (i, j) = (next_i, next_j);
            }
            (Some(x), Some(y)) => {
                let order = x.to_lowercase().cmp(y.to_lowercase());
                if order != Ordering::Equal {
                    return order;
                }
                (i, j) = (i + x.len_utf8(), j + y.len_utf8());
            }
        }
    }
}

/// A number with thousands separators: 1,000
pub fn thousands(number: u64) -> String {
    let digits = number.to_string();
    let mut out = String::new();
    for (at, c) in digits.chars().enumerate() {
        if at > 0 && (digits.len() - at).is_multiple_of(3) {
            out.push(',');
        }
        out.push(c);
    }
    out
}

/// The count over the table: "1,000 accounts", or "12 of 1,000 accounts" while the search leaves some out
pub fn count_words(shown: u64, total: u64) -> String {
    if shown < total {
        words::ACCOUNTS_FILTERED
            .replace("{shown}", &thousands(shown))
            .replace("{n}", &thousands(total))
    } else if total == 1 {
        words::ACCOUNTS_COUNT_ONE.to_string()
    } else {
        words::ACCOUNTS_COUNT.replace("{n}", &thousands(total))
    }
}

/// The words of Copy credentials in the More menu: of all the accounts, or of the selected ones
pub fn credentials_item(selected: u64) -> String {
    match selected {
        0 => info(Command::CopyCredentials).label.to_string(),
        1 => words::COPY_CREDENTIALS_ONE.to_string(),
        count => words::COPY_CREDENTIALS_SOME.replace("{n}", &thousands(count)),
    }
}

/// Reads the account of a row of the list model in place
fn with_account<R>(object: &glib::Object, read: impl FnOnce(&Account) -> R) -> Option<R> {
    object
        .downcast_ref::<glib::BoxedAnyObject>()
        .map(|boxed| read(&boxed.borrow::<Account>()))
}

/// The accounts of an `accountList` answer, in its order
pub fn accounts_of(list: &Value) -> Vec<Account> {
    list.get("accounts")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(Account::from_value)
        .collect()
}

/// The columns of the table, each with its words and how it sorts
#[derive(Clone, Copy, PartialEq, Eq)]
enum Column {
    User,
    Password,
    Messages,
    Sessions,
}

impl Column {
    fn title(self) -> &'static str {
        match self {
            Column::User => words::COLUMN_USER,
            Column::Password => words::COLUMN_PASSWORD,
            Column::Messages => words::COLUMN_MESSAGES,
            Column::Sessions => words::COLUMN_SESSIONS,
        }
    }

    /// A column of counts, right-aligned in its cells
    fn numeric(self) -> bool {
        matches!(self, Column::Messages | Column::Sessions)
    }

    /// Ascending: not opened before 0 messages, ties by user name; `descending` turns the ties round, as the table
    /// turns the whole order round for a descending column and the ties stay ascending
    fn compare(self, a: &Account, b: &Account, descending: bool) -> Ordering {
        let by_name = || natural_cmp(&a.user, &b.user);
        let order = match self {
            Column::User => return by_name(),
            Column::Password => natural_cmp(&a.password, &b.password),
            Column::Messages => a.messages.cmp(&b.messages),
            Column::Sessions => a.sessions.cmp(&b.sessions),
        };
        order.then_with(|| if descending { by_name().reverse() } else { by_name() })
    }
}

/// The height of a row's cells, whole pixels
const ROW_HEIGHT: i32 = 34;

/// The labels of the rows the table shows, by user name, so new counts show without touching the list model (which
/// would lose the selection)
#[derive(Default)]
struct BoundCells {
    messages: HashMap<String, gtk::Label>,
    sessions: HashMap<String, gtk::Label>,
}

pub struct AccountsView {
    app: Weak<App>,
    root: gtk::Box,
    pub search: gtk::SearchEntry,
    pub count: gtk::Label,
    add: gtk::Button,
    /// the accounts in the order of the settings
    store: gio::ListStore,
    /// where each account is in the store
    positions: RefCell<HashMap<String, u32>>,
    filter: gtk::CustomFilter,
    filtered: gtk::FilterListModel,
    pub selection: gtk::MultiSelection,
    pub table: gtk::ColumnView,
    views: gtk::Stack,
    bound: Rc<RefCell<BoundCells>>,
    /// the More menu's section with Copy credentials, whose words follow the selection
    credentials: gio::Menu,
    /// the list's version the table shows, and the requests for it
    version: Cell<Option<u64>>,
    requests: OneAtATime,
}

impl AccountsView {
    pub fn new(app: &Rc<App>) -> Rc<AccountsView> {
        let search = gtk::SearchEntry::builder()
            .placeholder_text(words::ACCOUNTS_SEARCH)
            .hexpand(true)
            .build();
        crate::a11y::name(&search, words::ACCOUNTS_SEARCH);
        // as wide as its longest words, so the search does not change its width with the count
        let count = gtk::Label::builder()
            .css_classes(["dim-label", "numeric"])
            .xalign(1.0)
            .width_chars(count_words(1000, 1000).len().max(count_words(999, 1000).len()) as i32)
            .build();
        let add = button(words::ADD);
        add.set_widget_name("add-account");
        crate::a11y::name(&add, "Add account");
        let remove = button(words::REMOVE_ACTION);
        remove.set_action_name(Some(&detailed_action(info(Command::RemoveAccounts))));
        crate::a11y::name(&remove, "Remove the selected accounts");
        let menu = gio::Menu::new();
        let section = gio::Menu::new();
        for command in [Command::AddAccounts, Command::ImportUsers, Command::ExportUsers] {
            section.append(Some(info(command).label), Some(&detailed_action(info(command))));
        }
        menu.append_section(None, &section);
        // Copy credentials says whose: of the selection, or of all (its words follow the selection, credentials_item)
        let credentials = gio::Menu::new();
        for command in [Command::CopyCredentials, Command::MakeDefault] {
            credentials.append(Some(info(command).label), Some(&detailed_action(info(command))));
        }
        menu.append_section(None, &credentials);
        // the menu opens to the left, its end at the button's, inside the window (a menu button would open it to
        // the right, past the window's edge)
        let popover = gtk::PopoverMenu::from_model(Some(&menu));
        popover.set_halign(gtk::Align::End);
        let more = gtk::Button::builder()
            .icon_name("view-more-symbolic")
            .tooltip_text(words::MORE)
            .valign(gtk::Align::Center)
            .build();
        popover.set_parent(&more);
        let shown = popover.clone();
        more.connect_clicked(move |_| shown.popup());
        let parented = popover.clone();
        more.connect_destroy(move |_| parented.unparent());
        crate::a11y::name(&more, words::MORE);
        let toolbar = gtk::Box::builder().spacing(6).build();
        toolbar.append(&search);
        toolbar.append(&count);
        toolbar.append(&add);
        toolbar.append(&remove);
        toolbar.append(&more);

        // the list: the store in the order of the settings, the search, the column the user sorts by, the selection
        let store = gio::ListStore::new::<glib::BoxedAnyObject>();
        let needle: Rc<RefCell<String>> = Rc::default();
        let filter = gtk::CustomFilter::new({
            let needle = needle.clone();
            move |object| {
                let needle = needle.borrow();
                needle.is_empty() || with_account(object, |account| account.key.contains(needle.as_str())) == Some(true)
            }
        });
        let filtered = gtk::FilterListModel::new(Some(store.clone()), Some(filter.clone()));
        let table = gtk::ColumnView::builder()
            .show_column_separators(false)
            .show_row_separators(true)
            .vexpand(true)
            .css_classes(["accounts-table"])
            .build();
        crate::a11y::name(&table, "Test accounts");
        // ties go by user name ascending whatever way the column sorts (GTK turns the whole order round); heard
        // before the list sorts again on the same signal
        let descending = Rc::new(Cell::new(false));
        if let Some(sorter) = table.sorter().and_downcast::<gtk::ColumnViewSorter>() {
            let descending = descending.clone();
            let weak = table.downgrade();
            sorter.connect_changed(move |sorter, _| {
                // one arrow, on the column the table sorts by: GTK leaves the arrow of the column sorted before in
                // its header, setting a column's sorter again draws its header anew
                if let Some(table) = weak.upgrade() {
                    let primary = sorter.primary_sort_column();
                    for column in table.columns().iter::<gtk::ColumnViewColumn>().flatten() {
                        if Some(&column) != primary.as_ref()
                            && let Some(own) = column.sorter()
                        {
                            column.set_sorter(None::<&gtk::Sorter>);
                            column.set_sorter(Some(&own));
                        }
                    }
                }
                descending.set(sorter.primary_sort_order() == gtk::SortType::Descending);
            });
        }
        let sorted = gtk::SortListModel::new(Some(filtered.clone()), table.sorter());
        let selection = gtk::MultiSelection::new(Some(sorted));
        table.set_model(Some(&selection));
        let bound: Rc<RefCell<BoundCells>> = Rc::default();
        for column in [Column::User, Column::Password, Column::Messages, Column::Sessions] {
            table.append_column(&table_column(column, &bound, &descending));
        }
        let by_user = table.columns().item(0).and_downcast::<gtk::ColumnViewColumn>();
        table.sort_by_column(by_user.as_ref(), gtk::SortType::Ascending);
        let scroll = gtk::ScrolledWindow::builder()
            .child(&table)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .vexpand(true)
            .build();
        let frame = gtk::Frame::builder().child(&scroll).css_classes(["view"]).build();
        let no_match = adw::StatusPage::builder()
            .icon_name("system-search-symbolic")
            .title(words::ACCOUNTS_NO_MATCH)
            .css_classes(["compact"])
            .vexpand(true)
            .build();
        let views = gtk::Stack::builder().vexpand(true).build();
        views.add_named(&frame, Some("table"));
        views.add_named(&no_match, Some("no-match"));

        let subtitle = SECTIONS
            .iter()
            .find(|info| info.id == Section::Accounts)
            .map_or("", |info| info.subtitle);
        let description = gtk::Label::builder()
            .label(subtitle)
            .xalign(0.0)
            .wrap(true)
            .css_classes(["dim-label"])
            .build();
        let column = gtk::Box::builder()
            .orientation(gtk::Orientation::Vertical)
            .spacing(12)
            .margin_top(24)
            .margin_bottom(24)
            .margin_start(12)
            .margin_end(12)
            .build();
        column.append(&description);
        column.append(&toolbar);
        column.append(&views);
        let clamp = adw::Clamp::builder()
            .maximum_size(840)
            .tightening_threshold(600)
            .child(&column)
            .vexpand(true)
            .build();
        let root = gtk::Box::new(gtk::Orientation::Vertical, 0);
        root.append(&clamp);

        let view = Rc::new(AccountsView {
            app: Rc::downgrade(app),
            root,
            search,
            count,
            add,
            store,
            positions: RefCell::default(),
            filter,
            filtered,
            selection,
            table,
            views,
            bound,
            credentials,
            version: Cell::new(None),
            requests: OneAtATime::default(),
        });
        view.wire(needle);
        view.load();
        view
    }

    fn app(&self) -> Option<Rc<App>> {
        self.app.upgrade()
    }

    fn sidecar(&self) -> Option<Sidecar> {
        self.app().and_then(|app| app.sidecar().cloned())
    }

    fn wire(self: &Rc<Self>, needle: Rc<RefCell<String>>) {
        let weak = Rc::downgrade(self);
        self.search.connect_search_changed(move |search| {
            let Some(view) = weak.upgrade() else { return };
            let text = search.text().trim().to_lowercase();
            let change = {
                let old = needle.borrow();
                if text.contains(old.as_str()) {
                    gtk::FilterChange::MoreStrict
                } else if old.contains(text.as_str()) {
                    gtk::FilterChange::LessStrict
                } else {
                    gtk::FilterChange::Different
                }
            };
            needle.replace(text);
            view.filter.changed(change);
            // a new search starts at the top of what it finds
            if view.filtered.n_items() > 0 {
                view.table.scroll_to(0, None, gtk::ListScrollFlags::NONE, None);
            }
        });
        let weak = Rc::downgrade(self);
        self.filtered.connect_items_changed(move |_, _, _, _| {
            if let Some(view) = weak.upgrade() {
                view.show_count();
            }
        });
        let weak = Rc::downgrade(self);
        self.selection.connect_selection_changed(move |_, _, _| {
            if let Some(view) = weak.upgrade() {
                view.update_actions();
            }
        });
        let weak = Rc::downgrade(self);
        self.add.connect_clicked(move |_| {
            if let Some(view) = weak.upgrade() {
                view.edit(None);
            }
        });
        // a row's double click or Enter edits it; Delete removes the selection (a key of the table, so the search
        // keeps its Delete)
        let weak = Rc::downgrade(self);
        self.table.connect_activate(move |_, position| {
            if let Some(view) = weak.upgrade() {
                let account = view.account_at(position);
                view.edit(account);
            }
        });
        let keys = gtk::ShortcutController::new();
        let weak = Rc::downgrade(self);
        let delete = info(Command::RemoveAccounts)
            .key
            .as_ref()
            .map_or("Delete".to_string(), accel);
        keys.add_shortcut(gtk::Shortcut::new(
            gtk::ShortcutTrigger::parse_string(&format!("{delete}|KP_{delete}")),
            Some(gtk::CallbackAction::new(move |_, _| {
                if let Some(view) = weak.upgrade() {
                    view.remove_selected();
                }
                glib::Propagation::Stop
            })),
        ));
        self.table.add_controller(keys);
    }

    // The list

    /// Asks for the list again, one request at a time; a change while one is out asks again when it is back
    fn load(self: &Rc<Self>) {
        let Some(sidecar) = self.sidecar() else {
            return;
        };
        if !self.requests.start() {
            return;
        }
        let weak = Rc::downgrade(self);
        sidecar.send("accountList", json!({}), move |reply| {
            let Some(view) = weak.upgrade() else { return };
            if let Ok(list) = reply {
                view.show_list(&list);
            }
            if view.requests.done() {
                view.load();
            }
        });
    }

    /// The sidecar's events: a new version of the list asks for it, counters change the rows in place
    pub fn event(self: &Rc<Self>, name: &str, data: &Value) {
        let version = data.get("version").and_then(Value::as_u64);
        match name {
            "accounts" if version != self.version.get() => self.load(),
            "accountCounters" => {
                for counter in data.get("accounts").and_then(Value::as_array).into_iter().flatten() {
                    self.update_counter(counter);
                }
            }
            _ => {}
        }
    }

    /// The table shows the list: the rows are replaced in one go, the selection kept by user name
    fn show_list(&self, list: &Value) {
        let accounts = accounts_of(list);
        let selected: HashSet<String> = self.selected_users().into_iter().collect();
        self.positions.replace(
            accounts
                .iter()
                .enumerate()
                .map(|(at, account)| (account.user.clone(), at as u32))
                .collect(),
        );
        let objects: Vec<glib::BoxedAnyObject> = accounts.into_iter().map(glib::BoxedAnyObject::new).collect();
        self.store.splice(0, self.store.n_items(), &objects);
        self.version.set(list.get("version").and_then(Value::as_u64));
        self.select_users(&selected);
        self.show_count();
        self.update_actions();
    }

    /// New counts of an account: its object in the store and the labels of its row, if it shows
    fn update_counter(&self, counter: &Value) {
        let Some(user) = counter.get("user").and_then(Value::as_str) else {
            return;
        };
        let Some(position) = self.positions.borrow().get(user).copied() else {
            return;
        };
        let Some(boxed) = self.store.item(position).and_downcast::<glib::BoxedAnyObject>() else {
            return;
        };
        let mut account = boxed.borrow_mut::<Account>();
        account.messages = counter.get("messages").and_then(Value::as_u64);
        account.sessions = counter
            .get("sessions")
            .and_then(Value::as_u64)
            .unwrap_or(account.sessions);
        let bound = self.bound.borrow();
        if let Some(label) = bound.messages.get(user) {
            show_messages(label, &account);
        }
        if let Some(label) = bound.sessions.get(user) {
            label.set_label(&thousands(account.sessions));
        }
    }

    fn show_count(&self) {
        let (shown, total) = (self.filtered.n_items(), self.store.n_items());
        self.count.set_label(&count_words(shown as u64, total as u64));
        self.views
            .set_visible_child_name(if shown == 0 && total > 0 { "no-match" } else { "table" });
    }

    /// The account of a row of the table
    pub fn account_at(&self, position: u32) -> Option<Account> {
        with_account(&self.selection.item(position)?, Account::clone)
    }

    /// Where an account is in the table
    pub fn position_of(&self, user: &str) -> Option<u32> {
        (0..self.selection.n_items()).find(|at| {
            self.selection
                .item(*at)
                .and_then(|item| with_account(&item, |account| account.user == user))
                == Some(true)
        })
    }

    /// The accounts selected, in the table's order
    pub fn selected(&self) -> Vec<Account> {
        let bitset = self.selection.selection();
        (0..bitset.size())
            .filter_map(|at| self.account_at(bitset.nth(at as u32)))
            .collect()
    }

    fn selected_users(&self) -> Vec<String> {
        let bitset = self.selection.selection();
        (0..bitset.size())
            .filter_map(|at| self.selection.item(bitset.nth(at as u32)))
            .filter_map(|item| with_account(&item, |account| account.user.clone()))
            .collect()
    }

    fn select_users(&self, users: &HashSet<String>) {
        if users.is_empty() {
            return;
        }
        let selected = gtk::Bitset::new_empty();
        for at in 0..self.selection.n_items() {
            if self
                .selection
                .item(at)
                .and_then(|item| with_account(&item, |account| users.contains(&account.user)))
                == Some(true)
            {
                selected.add(at);
            }
        }
        let all = gtk::Bitset::new_range(0, self.selection.n_items());
        self.selection.set_selection(&selected, &all);
    }

    /// The user names of every account, in the order of the settings, as the account dialog checks them
    fn user_names(&self) -> Vec<Value> {
        (0..self.store.n_items())
            .filter_map(|at| self.store.item(at))
            .filter_map(|item| with_account(&item, |account| json!({ "username": account.user })))
            .collect()
    }

    /// Remove needs a selection that leaves an account; Make default one account that is not the default
    fn update_actions(&self) {
        let Some(app) = self.app() else { return };
        let bitset = self.selection.selection();
        let (count, total) = (bitset.size(), u64::from(self.store.n_items()));
        app.set_command_enabled(Command::RemoveAccounts, count > 0 && count < total);
        let one_other = count == 1 && self.account_at(bitset.nth(0)).is_some_and(|account| !account.default);
        app.set_command_enabled(Command::MakeDefault, one_other);
        let label = credentials_item(count);
        let shown = self
            .credentials
            .item_attribute_value(0, "label", Some(glib::VariantTy::STRING))
            .and_then(|label| label.get::<String>());
        if shown.as_deref() != Some(label.as_str()) {
            self.credentials.remove(0);
            let command = info(Command::CopyCredentials);
            self.credentials
                .insert(0, Some(&label), Some(&detailed_action(command)));
        }
    }

    // What the user does

    /// Calls a change method; an error shows as the sidecar says it, a result's `text` as a toast
    /// The table follows the sidecar's `accounts` event of the change
    fn change(self: &Rc<Self>, method: &str, params: Value, failed: &'static str) {
        let Some(sidecar) = self.sidecar() else {
            return;
        };
        let weak = Rc::downgrade(self);
        sidecar.send(method, params, move |reply: Reply| {
            let Some(view) = weak.upgrade() else { return };
            let Some(app) = view.app() else { return };
            match reply {
                Ok(result) => {
                    if let Some(text) = result
                        .get("text")
                        .and_then(Value::as_str)
                        .filter(|text| !text.is_empty())
                    {
                        app.toast(text);
                    }
                }
                Err(error) => app.alert(failed, Some(&error.message)),
            }
        });
    }

    /// Add (None) or edit an account in the account dialog
    pub fn edit(self: &Rc<Self>, account: Option<Account>) {
        let Some(app) = self.app() else { return };
        let users = Rc::new(self.user_names());
        let index = account.as_ref().and_then(|account| {
            users
                .iter()
                .position(|other| other.get("username").and_then(Value::as_str) == Some(account.user.as_str()))
        });
        let mut values = Values::new();
        if let Some(account) = &account {
            values.insert("username".into(), json!(account.user));
            values.insert("password".into(), json!(account.password));
        }
        let weak = Rc::downgrade(self);
        let names = users.clone();
        let dialog = edit_dialog(
            &app,
            if account.is_none() {
                "Add test account"
            } else {
                "Edit test account"
            },
            if account.is_none() {
                words::ADD_ITEM
            } else {
                words::SAVE_ITEM
            },
            vec![
                Field::Text("User name", "username"),
                Field::Text("Password", "password"),
            ],
            values,
            Some(Box::new(move |values: &Values| {
                forms::check_account_name(&names, index, values)
            })),
            move |values| forms::check_account(&users, index, values),
            move |values| {
                let Some(view) = weak.upgrade() else { return };
                let (username, password) = (forms::text(&values, "username"), forms::text(&values, "password"));
                match &account {
                    None => view.change(
                        "addAccount",
                        json!({ "username": username, "password": password }),
                        "Could not add the account",
                    ),
                    Some(account) => {
                        let mut params = json!({ "user": account.user, "password": password });
                        if username != account.user {
                            params["username"] = json!(username);
                        }
                        view.change("updateAccount", params, "Could not change the account");
                    }
                }
            },
        );
        dialog.set_widget_name("account-dialog");
    }

    /// Removes the selection, asking first when it has connected sessions
    pub fn remove_selected(self: &Rc<Self>) {
        let users = self.selected_users();
        if users.is_empty() || users.len() >= self.store.n_items() as usize {
            return;
        }
        let Some(sidecar) = self.sidecar() else {
            return;
        };
        let weak = Rc::downgrade(self);
        sidecar.send("accountSessions", json!({ "users": users }), move |reply| {
            let (Some(view), Ok(answer)) = (weak.upgrade(), reply) else {
                return;
            };
            let Some(app) = view.app() else { return };
            let remove = {
                let weak = Rc::downgrade(&view);
                let users = users.clone();
                move || {
                    if let Some(view) = weak.upgrade() {
                        view.change(
                            "removeAccounts",
                            json!({ "users": users }),
                            "Could not remove the accounts",
                        );
                    }
                }
            };
            if answer.get("sessions").and_then(Value::as_u64).unwrap_or(0) == 0 {
                remove();
                return;
            }
            app.confirm(
                forms::text(&answer, "title"),
                forms::text(&answer, "text"),
                words::REMOVE_ACTION,
                remove,
            );
        });
    }

    /// Makes the one account selected the default
    pub fn make_default(self: &Rc<Self>) {
        let selected = self.selected();
        let [account] = selected.as_slice() else { return };
        self.change(
            "setDefaultAccount",
            json!({ "user": account.user }),
            "Could not change the default account",
        );
    }

    /// `user:password` lines of the selection, or of every account without one
    pub fn copy_credentials(self: &Rc<Self>) {
        let Some(sidecar) = self.sidecar() else {
            return;
        };
        let users = self.selected_users();
        let params = if users.is_empty() {
            json!({})
        } else {
            json!({ "users": users })
        };
        let weak = Rc::downgrade(self);
        sidecar.send("accountCredentials", params, move |reply| {
            let Some(view) = weak.upgrade() else { return };
            let Some(app) = view.app() else { return };
            match reply {
                Ok(answer) => {
                    let text = answer.get("text").and_then(Value::as_str).unwrap_or("");
                    view.root.clipboard().set_text(text);
                    app.toast(words::CREDENTIALS_COPIED);
                }
                Err(error) => app.alert("Could not copy the credentials", Some(&error.message)),
            }
        });
    }

    /// The users files the dialogs offer: CSV and JSON
    fn users_filters() -> gio::ListStore {
        file_filters(words::USERS_FILE_TYPES, &["csv", "json", "txt"])
    }

    /// Import users file: a file, then Add or Replace
    pub fn import_users(self: &Rc<Self>) {
        let Some(app) = self.app() else { return };
        let dialog = gtk::FileDialog::builder()
            .title(words::IMPORT_USERS_TITLE)
            .filters(&Self::users_filters())
            .modal(true)
            .build();
        let weak = Rc::downgrade(self);
        dialog.open(Some(&app.main().window), gio::Cancellable::NONE, move |file| {
            let (Some(view), Some(path)) = (weak.upgrade(), file.ok().and_then(|file| file.path())) else {
                return;
            };
            let Some(app) = view.app() else { return };
            let ask = adw::AlertDialog::new(Some(words::IMPORT_USERS_TITLE), Some(words::IMPORT_USERS_TEXT));
            ask.add_responses(&[
                ("cancel", words::CANCEL),
                ("replace", words::IMPORT_USERS_REPLACE),
                ("add", words::IMPORT_USERS_ADD),
            ]);
            ask.set_response_appearance("replace", adw::ResponseAppearance::Destructive);
            ask.set_response_appearance("add", adw::ResponseAppearance::Suggested);
            ask.set_default_response(Some("add"));
            ask.set_close_response("cancel");
            ask.set_extra_child(Some(
                &gtk::Label::builder()
                    .label(words::IMPORT_USERS_REPLACE_NOTE)
                    .wrap(true)
                    .css_classes(["dim-label", "caption"])
                    .build(),
            ));
            let weak = Rc::downgrade(&view);
            ask.connect_response(None, move |_, response| {
                let Some(view) = weak.upgrade() else { return };
                if response == "add" || response == "replace" {
                    view.change(
                        "importUsers",
                        json!({ "file": path.to_string_lossy(), "mode": response }),
                        "Could not import the users file",
                    );
                }
            });
            ask.present(Some(&app.main().window));
        });
    }

    /// Export users file: every account, CSV unless the name ends with .json
    pub fn export_users(self: &Rc<Self>) {
        let Some(app) = self.app() else { return };
        let dialog = gtk::FileDialog::builder()
            .title(info(Command::ExportUsers).label.trim_end_matches('\u{2026}'))
            .initial_name("users.csv")
            .filters(&Self::users_filters())
            .modal(true)
            .build();
        let weak = Rc::downgrade(self);
        dialog.save(Some(&app.main().window), gio::Cancellable::NONE, move |file| {
            let (Some(view), Some(path)) = (weak.upgrade(), file.ok().and_then(|file| file.path())) else {
                return;
            };
            view.change(
                "exportUsers",
                json!({ "file": path.to_string_lossy() }),
                "Could not export the users file",
            );
        });
    }

    /// Add several: a pattern, how many, from which number, padded or not, and the passwords, with a preview
    pub fn add_several(self: &Rc<Self>) -> Option<adw::Dialog> {
        let app = self.app()?;
        let dialog = add_several_dialog(Rc::downgrade(self));
        dialog.present(Some(&app.main().window));
        Some(dialog)
    }
}

/// Shows an account's messages: the count, or "-" with "Not opened yet" for one whose mailboxes are not open
fn show_messages(label: &gtk::Label, account: &Account) {
    let dash = label.next_sibling();
    let cell = label.parent();
    match account.messages {
        Some(count) => label.set_label(&thousands(count)),
        // a drawn dash of 2 px on whole pixels: a "-" of the font is 1 px thin and draws faint between pixels
        None => label.set_label(""),
    }
    if let Some(dash) = dash {
        dash.set_visible(account.messages.is_none());
    }
    // a screen reader reads the cell: the count, or "Not opened yet" for the drawn dash (the tooltip says it too)
    if let Some(cell) = cell {
        cell.set_tooltip_text(account.messages.is_none().then_some(words::NOT_OPENED));
        let spoken = account
            .messages
            .map_or_else(|| words::NOT_OPENED.to_string(), thousands);
        crate::a11y::name(&cell, &spoken);
    }
}

/// The label of a cell: the cell itself, or the first child of a cell with more in it (the Default badge, the dash)
fn cell_label(child: &gtk::Widget) -> Option<gtk::Label> {
    match child.downcast_ref::<gtk::Label>() {
        Some(label) => Some(label.clone()),
        None => child.first_child().and_downcast::<gtk::Label>(),
    }
}

/// A column of the table: its cells, made for the rows that show and bound to their accounts, and its sorter
fn table_column(column: Column, bound: &Rc<RefCell<BoundCells>>, descending: &Rc<Cell<bool>>) -> gtk::ColumnViewColumn {
    let factory = gtk::SignalListItemFactory::new();
    factory.connect_setup(move |_, item| {
        let Some(item) = item.downcast_ref::<gtk::ListItem>() else {
            return;
        };
        // a whole number of pixels high, so the thin "-" of a row draws the same in every row
        let label = gtk::Label::builder()
            .xalign(if column.numeric() { 1.0 } else { 0.0 })
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .height_request(ROW_HEIGHT)
            .build();
        if column.numeric() {
            label.add_css_class("numeric");
        }
        if column == Column::User {
            let cell = gtk::Box::builder().spacing(8).build();
            cell.append(&label);
            let badge = gtk::Label::builder()
                .label(words::DEFAULT_BADGE)
                .css_classes(["accounts-badge", "caption"])
                .valign(gtk::Align::Center)
                .visible(false)
                .build();
            cell.append(&badge);
            item.set_child(Some(&cell));
        } else if column == Column::Messages {
            // the count, or the dash of an account not opened yet (show_messages)
            label.set_hexpand(true);
            let cell = gtk::Box::new(gtk::Orientation::Horizontal, 0);
            cell.append(&label);
            cell.append(
                &gtk::Box::builder()
                    .css_classes(["accounts-not-opened"])
                    .width_request(8)
                    .height_request(2)
                    .valign(gtk::Align::Center)
                    .visible(false)
                    .build(),
            );
            item.set_child(Some(&cell));
        } else {
            item.set_child(Some(&label));
        }
    });
    let cells = bound.clone();
    factory.connect_bind(move |_, item| {
        let Some(item) = item.downcast_ref::<gtk::ListItem>() else {
            return;
        };
        let (Some(object), Some(child)) = (item.item(), item.child()) else {
            return;
        };
        let Some(label) = cell_label(&child) else { return };
        with_account(&object, |account| match column {
            Column::User => {
                label.set_label(&account.user);
                if let Some(badge) = label.next_sibling() {
                    badge.set_visible(account.default);
                }
            }
            Column::Password => label.set_label(&account.password),
            Column::Messages => {
                show_messages(&label, account);
                cells.borrow_mut().messages.insert(account.user.clone(), label.clone());
            }
            Column::Sessions => {
                label.set_label(&thousands(account.sessions));
                cells.borrow_mut().sessions.insert(account.user.clone(), label.clone());
            }
        });
    });
    let cells = bound.clone();
    factory.connect_unbind(move |_, item| {
        let Some(item) = item.downcast_ref::<gtk::ListItem>() else {
            return;
        };
        let Some(user) = item
            .item()
            .and_then(|object| with_account(&object, |account| account.user.clone()))
        else {
            return;
        };
        let mut cells = cells.borrow_mut();
        let bound = match column {
            Column::Messages => &mut cells.messages,
            Column::Sessions => &mut cells.sessions,
            _ => return,
        };
        // the label may serve another row by now
        if bound
            .get(&user)
            .is_some_and(|label| item.child().as_ref().and_then(cell_label).as_ref() == Some(label))
        {
            bound.remove(&user);
        }
    });
    let descending = descending.clone();
    let sorter = gtk::CustomSorter::new(move |a, b| {
        let (Some(a), Some(b)) = (
            a.downcast_ref::<glib::BoxedAnyObject>(),
            b.downcast_ref::<glib::BoxedAnyObject>(),
        ) else {
            return gtk::Ordering::Equal;
        };
        column
            .compare(&a.borrow::<Account>(), &b.borrow::<Account>(), descending.get())
            .into()
    });
    let made = gtk::ColumnViewColumn::builder()
        .title(column.title())
        .factory(&factory)
        .sorter(&sorter)
        .resizable(true)
        .build();
    match column {
        Column::User => made.set_expand(true),
        Column::Password => made.set_fixed_width(160),
        _ => made.set_fixed_width(110),
    }
    made
}

/// The preview of Add several: "100 accounts: user1 to user100", "1 account: user1"
pub fn preview_words(count: u64, first: &str, last: &str) -> String {
    if count == 1 {
        words::ADD_SEVERAL_PREVIEW_ONE.replace("{first}", first)
    } else {
        words::ADD_SEVERAL_PREVIEW
            .replace("{count}", &thousands(count))
            .replace("{first}", first)
            .replace("{last}", last)
    }
}

/// The Add several dialog: the pattern, the count, the first number, Pad numbers, the passwords, and a preview of the
/// first and last user names from the sidecar (previewAccounts) as they are typed
fn add_several_dialog(view: Weak<AccountsView>) -> adw::Dialog {
    let pattern = adw::EntryRow::builder()
        .title(words::ADD_SEVERAL_PATTERN)
        .text(words::ADD_SEVERAL_PATTERN_DEFAULT)
        .build();
    pattern.set_widget_name("pattern");
    let count = adw::SpinRow::builder()
        .title(words::ADD_SEVERAL_COUNT)
        .adjustment(&gtk::Adjustment::new(100.0, 1.0, 10_000.0, 1.0, 10.0, 0.0))
        .build();
    count.set_widget_name("count");
    let first = adw::SpinRow::builder()
        .title(words::ADD_SEVERAL_FIRST)
        .adjustment(&gtk::Adjustment::new(1.0, 0.0, 1_000_000_000.0, 1.0, 10.0, 0.0))
        .build();
    let pad = adw::SwitchRow::builder()
        .title(words::ADD_SEVERAL_PAD)
        .subtitle(words::ADD_SEVERAL_PAD_NOTE)
        .build();
    // the pattern with its note under it, then how many and from which number
    let pattern_group = adw::PreferencesGroup::new();
    pattern_group.add(&pattern);
    let pattern_note = gtk::Label::builder()
        .label(words::ADD_SEVERAL_PATTERN_NOTE)
        .xalign(0.0)
        .wrap(true)
        .margin_top(6)
        .margin_start(12)
        .css_classes(["dim-label", "caption"])
        .build();
    let pattern_box = gtk::Box::new(gtk::Orientation::Vertical, 0);
    pattern_box.append(&pattern_group);
    pattern_box.append(&pattern_note);
    let names = adw::PreferencesGroup::new();
    names.add(&count);
    names.add(&first);
    names.add(&pad);

    // the passwords: the same for all (the field), or one generated for each
    let same = gtk::CheckButton::builder()
        .valign(gtk::Align::Center)
        .active(true)
        .build();
    let generated = gtk::CheckButton::builder()
        .valign(gtk::Align::Center)
        .group(&same)
        .build();
    let same_row = adw::ActionRow::builder()
        .title(words::ADD_SEVERAL_SAME_PASSWORD)
        .activatable_widget(&same)
        .build();
    same_row.add_prefix(&same);
    let password = adw::EntryRow::builder()
        .title(words::COLUMN_PASSWORD)
        .text("testpass")
        .build();
    let generated_row = adw::ActionRow::builder()
        .title(words::ADD_SEVERAL_GENERATE)
        .activatable_widget(&generated)
        .build();
    generated_row.add_prefix(&generated);
    let passwords = adw::PreferencesGroup::new();
    passwords.add(&same_row);
    passwords.add(&password);
    passwords.add(&generated_row);
    same.bind_property("active", &password, "sensitive")
        .sync_create()
        .build();

    let preview = gtk::Label::builder()
        .xalign(0.0)
        .wrap(true)
        .css_classes(["dim-label"])
        .build();
    preview.set_widget_name("preview");
    let content = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(18)
        .margin_top(12)
        .margin_bottom(24)
        .margin_start(24)
        .margin_end(24)
        .build();
    content.append(&pattern_box);
    content.append(&names);
    content.append(&passwords);
    content.append(&preview);

    let scroll = gtk::ScrolledWindow::builder()
        .child(&content)
        .hscrollbar_policy(gtk::PolicyType::Never)
        .propagate_natural_height(true)
        .build();
    let (dialog, accept) = dialog_frame(words::ADD_SEVERAL_TITLE, words::ADD_SEVERAL_ACTION, &scroll, 460);
    dialog.set_widget_name("add-several");

    // the closures that the dialog's widgets keep hold them weakly, so the dialog goes away once it is closed
    let params = {
        let (pattern, count, first, pad, same, password) = (
            pattern.downgrade(),
            count.downgrade(),
            first.downgrade(),
            pad.downgrade(),
            same.downgrade(),
            password.downgrade(),
        );
        move || {
            let (pattern, count, first, pad, same, password) = (
                pattern.upgrade()?,
                count.upgrade()?,
                first.upgrade()?,
                pad.upgrade()?,
                same.upgrade()?,
                password.upgrade()?,
            );
            let mut params = json!({
                "pattern": pattern.text().trim(),
                "count": count.value() as u64,
                "start": first.value() as u64,
                "pad": pad.is_active(),
            });
            if same.is_active() {
                params["password"] = json!(password.text().as_str());
            }
            Some(params)
        }
    };
    let params = Rc::new(params);
    // the preview, asked once the typing pauses; an older answer does not replace a newer one
    let asked = Rc::new(Cell::new(0u64));
    let update = {
        let (view, params, preview, accept, asked) = (
            view.clone(),
            params.clone(),
            preview.downgrade(),
            accept.downgrade(),
            asked.clone(),
        );
        Rc::new(move || {
            let Some(sidecar) = view.upgrade().and_then(|view| view.sidecar()) else {
                return;
            };
            let Some(params) = params() else { return };
            let request = asked.get() + 1;
            asked.set(request);
            let (preview, accept, asked) = (preview.clone(), accept.clone(), asked.clone());
            sidecar.send("previewAccounts", params, move |reply| {
                if asked.get() != request {
                    return;
                }
                let (Some(preview), Some(accept)) = (preview.upgrade(), accept.upgrade()) else {
                    return;
                };
                match reply {
                    Ok(answer) => {
                        let range = preview_words(
                            answer.get("count").and_then(Value::as_u64).unwrap_or(0),
                            forms::text(&answer, "first"),
                            forms::text(&answer, "last"),
                        );
                        let note = forms::text(&answer, "text");
                        preview.set_label(&if note.is_empty() {
                            range
                        } else {
                            format!("{range}\n{note}")
                        });
                        preview.remove_css_class("error");
                        accept.set_sensitive(true);
                    }
                    Err(error) => {
                        preview.set_label(&error.message);
                        preview.add_css_class("error");
                        accept.set_sensitive(false);
                    }
                }
            });
        })
    };
    let pending: Rc<RefCell<Option<glib::SourceId>>> = Rc::default();
    let soon = {
        let (update, pending) = (update.clone(), pending.clone());
        Rc::new(move || {
            if let Some(source) = pending.take() {
                source.remove();
            }
            let (update, again) = (update.clone(), pending.clone());
            pending.replace(Some(glib::timeout_add_local_once(
                std::time::Duration::from_millis(150),
                move || {
                    again.take();
                    update();
                },
            )));
        })
    };
    // every field asks for the preview again
    let changed = soon.clone();
    pattern.connect_changed(move |_| changed());
    let changed = soon.clone();
    password.connect_changed(move |_| changed());
    for spin in [&count, &first] {
        let changed = soon.clone();
        spin.connect_value_notify(move |_| changed());
    }
    pad.connect_active_notify(move |_| soon());
    update();

    let closing = dialog.downgrade();
    accept.connect_clicked(move |_| {
        if let (Some(view), Some(params)) = (view.upgrade(), params()) {
            view.change("addAccounts", params, "Could not add the accounts");
        }
        if let Some(dialog) = closing.upgrade() {
            dialog.close();
        }
    });
    dialog
}

impl SectionView for AccountsView {
    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    fn refresh(&self) {
        self.update_actions();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_sort_in_natural_order() {
        let mut names = vec!["user10", "User2", "user1", "alice", "user02x", "user2"];
        names.sort_by(|a, b| natural_cmp(a, b));
        assert_eq!(names, ["alice", "user1", "User2", "user2", "user02x", "user10"]);
        assert_eq!(natural_cmp("a", "a"), Ordering::Equal);
        assert_eq!(natural_cmp("a", "ab"), Ordering::Less);
    }

    #[test]
    fn counts_have_thousands_separators() {
        assert_eq!(thousands(0), "0");
        assert_eq!(thousands(999), "999");
        assert_eq!(thousands(1000), "1,000");
        assert_eq!(thousands(1234567), "1,234,567");
        assert_eq!(count_words(1000, 1000), "1,000 accounts");
        assert_eq!(count_words(12, 1000), "12 of 1,000 accounts");
        assert_eq!(count_words(1, 1), "1 account");
        assert_eq!(count_words(0, 0), "0 accounts");
        assert_eq!(preview_words(1000, "u1", "u1000"), "1,000 accounts: u1 to u1000");
        assert_eq!(preview_words(1, "u1", "u1"), "1 account: u1");
        assert_eq!(credentials_item(0), "Copy all credentials");
        assert_eq!(credentials_item(1), "Copy credentials of 1 account");
        assert_eq!(credentials_item(1200), "Copy credentials of 1,200 accounts");
    }

    #[test]
    fn accounts_read_and_sort_by_their_columns() {
        let read = |value: Value| Account::from_value(&value).unwrap();
        let a = read(json!({ "user": "user2", "password": "b", "messages": null, "sessions": 3, "default": true }));
        let b = read(json!({ "user": "user10", "password": "a", "messages": 0, "sessions": 1 }));
        assert_eq!((a.messages, a.default, b.messages), (None, true, Some(0)));
        assert!(Account::from_value(&json!({ "password": "x" })).is_none());
        assert_eq!(Column::User.compare(&a, &b, false), Ordering::Less);
        assert_eq!(Column::Password.compare(&a, &b, false), Ordering::Greater);
        // not opened before 0
        assert_eq!(Column::Messages.compare(&a, &b, false), Ordering::Less);
        assert_eq!(Column::Sessions.compare(&a, &b, false), Ordering::Greater);
        // a tie: by user name, turned round for a descending column (which the table turns round again)
        let c = Account {
            user: "user3".into(),
            ..b.clone()
        };
        assert_eq!(Column::Sessions.compare(&b, &c, false), Ordering::Greater);
        assert_eq!(Column::Sessions.compare(&b, &c, true), Ordering::Less);
    }
}
