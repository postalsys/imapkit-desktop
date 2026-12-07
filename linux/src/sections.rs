//! The settings sections: a page of the table's groups (generated/ui.rs, PAGES), each an AdwPreferencesGroup of rows
//! (rows.rs), and the groups a section draws itself (`custom` in shell/settings.toml): the email client settings, the
//! extensions, the accounts, the quirks and script rules, the rejected recipients, the OAuth queue, clients and
//! tokens, and the REST API's address and reference.

use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::rc::{Rc, Weak};

use adw::prelude::*;
use gtk::{gio, glib};
use serde_json::{Value, json};

use crate::app::App;
use crate::forms::{self, Values};
use crate::generated::{PAGES, SectionInfo, words};
use crate::rows::SettingRow;
use crate::state::{ServerState, value_at};
use crate::window::SectionView;

/// A button in a group's heading or a row
fn button(label: &str) -> gtk::Button {
    gtk::Button::builder().label(label).valign(gtk::Align::Center).build()
}

/// A flat icon button, with its words as the tooltip and, with the item it is for (a row's title, or ""), as its name
pub(crate) fn icon_button(icon: &str, words: &str, item: &str) -> gtk::Button {
    let button = gtk::Button::builder()
        .icon_name(icon)
        .tooltip_text(words)
        .valign(gtk::Align::Center)
        .css_classes(["flat"])
        .build();
    let name = format!("{} {item}", words.trim_end_matches('\u{2026}'));
    crate::a11y::name(&button, name.trim_end());
    button
}

/// A row of a list: its title, a line under it and its buttons
fn item_row(title: &str, subtitle: &str, suffixes: &[gtk::Widget]) -> adw::ActionRow {
    let row = adw::ActionRow::builder()
        .title(glib::markup_escape_text(title))
        .subtitle(glib::markup_escape_text(subtitle))
        .build();
    for suffix in suffixes {
        row.add_suffix(suffix);
    }
    row
}

/// Items joined with dots, a line breaking only between them, so no item leaves a word alone on a line
fn whole_items(items: &[String]) -> String {
    items
        .iter()
        .map(|item| item.replace(' ', "\u{a0}"))
        .collect::<Vec<_>>()
        .join("  \u{b7}  ")
}

/// The row of an empty list, saying what the list is for
fn note_row(text: &str) -> adw::ActionRow {
    adw::ActionRow::builder()
        .title(glib::markup_escape_text(text))
        .css_classes(["dim-label", "list-note"])
        .build()
}

/// A group's heading of its own, over `rows` (its boxed list): the title in the heading style with `buttons` at the
/// end of its line, then the description on a line of its own, dim and wrapping, laid out as a preferences group
/// lays out its header (a 34 px title line, 6 px between the lines, 12 px over the card). The group's own title
/// and description go, so it draws no header
fn own_heading(form: &adw::PreferencesGroup, buttons: &[&gtk::Widget], rows: &gtk::ListBox) -> gtk::Box {
    let title = form.title();
    let description = form.description();
    form.set_title("");
    form.set_description(None);
    let heading = gtk::Label::builder()
        .label(title.as_str())
        .xalign(0.0)
        .hexpand(true)
        .ellipsize(gtk::pango::EllipsizeMode::End)
        .valign(gtk::Align::Center)
        .css_classes(["heading", "h4"])
        .build();
    let suffix = gtk::Box::builder().spacing(6).valign(gtk::Align::Center).build();
    for button in buttons {
        suffix.append(*button);
    }
    let line = gtk::Box::builder().height_request(34).build();
    line.append(&heading);
    line.append(&suffix);
    let column = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(6)
        .build();
    column.append(&line);
    if let Some(description) = description {
        let label = gtk::Label::builder()
            .label(description.as_str())
            .xalign(0.0)
            .wrap(true)
            .wrap_mode(gtk::pango::WrapMode::WordChar)
            .margin_bottom(6)
            .css_classes(["dim-label"])
            .build();
        column.append(&label);
    }
    crate::a11y::name(rows, title.as_str());
    column.append(rows);
    column
}

/// "after the restart", the words of a pending group in the middle of a line
fn after_the_restart() -> String {
    let mut words = words::AFTER_RESTART_GROUP.chars();
    words
        .next()
        .map(|first| first.to_lowercase().chain(words).collect())
        .unwrap_or_default()
}

/// Opens a link in the browser
fn open_link(widget: &impl IsA<gtk::Widget>, link: &str) {
    let window = widget.root().and_downcast::<gtk::Window>();
    gtk::UriLauncher::new(link).launch(window.as_ref(), gio::Cancellable::NONE, |_| {});
}

/// A row that opens a link in the browser, with the external link icon
fn link_row(title: &str) -> adw::ActionRow {
    let row = adw::ActionRow::builder().title(title).activatable(true).build();
    row.add_suffix(&gtk::Image::from_icon_name("adw-external-link-symbolic"));
    row
}

/// The rows of a group made from data: built again only when the data they show changed
struct ListGroup {
    target: ListTarget,
    built: RefCell<Vec<gtk::Widget>>,
    shown: RefCell<Option<Value>>,
}

/// Where a list's rows go: the card of a preferences group, or a boxed list of a section's own
enum ListTarget {
    Group(adw::PreferencesGroup),
    List(gtk::ListBox),
}

impl ListGroup {
    fn new(group: &adw::PreferencesGroup) -> ListGroup {
        ListGroup::with(ListTarget::Group(group.clone()))
    }

    fn with(target: ListTarget) -> ListGroup {
        ListGroup {
            target,
            built: RefCell::default(),
            shown: RefCell::default(),
        }
    }

    /// Shows the rows `build` makes for `data`, or `empty` for none, unless they show this data already
    fn show(&self, data: Value, empty: &str, build: impl FnOnce() -> Vec<gtk::Widget>) {
        if self.shown.borrow().as_ref() == Some(&data) {
            return;
        }
        self.shown.replace(Some(data));
        for widget in self.built.take() {
            match &self.target {
                ListTarget::Group(group) => group.remove(&widget),
                ListTarget::List(list) => list.remove(&widget),
            }
        }
        let mut rows = build();
        if rows.is_empty() && !empty.is_empty() {
            rows.push(note_row(empty).upcast());
        }
        for row in &rows {
            match &self.target {
                ListTarget::Group(group) => group.add(row),
                ListTarget::List(list) => list.append(row),
            }
        }
        self.built.replace(rows);
    }
}

/// Reads a field of an editor dialog
type Reader = Box<dyn Fn() -> Value>;

/// Checks a dialog's values while they are typed: None lets the accept button go, Some keeps it disabled, with the
/// reason to show or None
pub type Ready = Box<dyn Fn(&Values) -> Option<Option<String>>>;

/// Shows the app's state again in a group a section draws itself
type Refresher = Box<dyn Fn(&SectionContent)>;

/// A field of an editor dialog
pub enum Field {
    /// a text: its label and key (test passwords show, as everywhere in the app)
    Text(&'static str, &'static str),
    /// a choice: its label, key and its values with their words
    Choice(&'static str, &'static str, Vec<(String, String)>),
}

/// An editor dialog of a list's item: its fields over the item's values, Cancel and the accept button. `ready` keeps
/// the accept button disabled while the values can not do yet; accepting checks them and keeps the dialog open with
/// the reason when they do not do
#[allow(clippy::too_many_arguments)]
pub fn edit_dialog(
    app: &Rc<App>,
    title: &str,
    accept: &str,
    fields: Vec<Field>,
    values: Values,
    ready: Option<Ready>,
    check: impl Fn(&Values) -> Option<String> + 'static,
    done: impl Fn(Values) + 'static,
) -> adw::Dialog {
    let group = adw::PreferencesGroup::new();
    let mut readers: Vec<(&'static str, Reader)> = Vec::new();
    let mut fields_changed: Vec<gtk::Widget> = Vec::new();
    let mut first: Option<gtk::Widget> = None;
    for field in fields {
        let text_of = |key: &str| values.get(key).map(forms::shown).unwrap_or_default();
        let (key, row): (&'static str, gtk::Widget) = match field {
            Field::Text(label, key) => {
                let entry = adw::EntryRow::builder().title(label).build();
                entry.set_text(&text_of(key));
                let read = entry.clone();
                readers.push((key, Box::new(move || json!(read.text().trim()))));
                (key, entry.upcast())
            }
            Field::Choice(label, key, choices) => {
                let labels: Vec<&str> = choices.iter().map(|(_, label)| label.as_str()).collect();
                let combo = adw::ComboRow::builder()
                    .title(label)
                    .model(&gtk::StringList::new(&labels))
                    .build();
                let current = text_of(key);
                combo.set_selected(choices.iter().position(|(value, _)| *value == current).unwrap_or(0) as u32);
                let read = combo.clone();
                readers.push((
                    key,
                    Box::new(move || json!(choices.get(read.selected() as usize).map(|(value, _)| value.clone()))),
                ));
                (key, combo.upcast())
            }
        };
        row.set_widget_name(key);
        fields_changed.push(row.clone());
        if first.is_none() {
            first = Some(row.clone());
        }
        group.add(&row);
    }
    let error = gtk::Label::builder()
        .wrap(true)
        .xalign(0.0)
        .visible(false)
        .css_classes(["error", "dialog-error"])
        .build();
    error.set_widget_name("error");
    let content = gtk::Box::builder()
        .orientation(gtk::Orientation::Vertical)
        .spacing(12)
        .margin_top(12)
        .margin_bottom(24)
        .margin_start(24)
        .margin_end(24)
        .build();
    content.append(&group);
    content.append(&error);

    let cancel = gtk::Button::with_label(words::CANCEL);
    let accept_button = gtk::Button::builder()
        .label(accept)
        .css_classes(["suggested-action"])
        .build();
    accept_button.set_widget_name("accept");
    let header = adw::HeaderBar::builder()
        .show_start_title_buttons(false)
        .show_end_title_buttons(false)
        .build();
    header.pack_start(&cancel);
    header.pack_end(&accept_button);
    let view = adw::ToolbarView::new();
    view.add_top_bar(&header);
    view.set_content(Some(&content));
    let dialog = adw::Dialog::builder()
        .title(title)
        .content_width(440)
        .child(&view)
        .default_widget(&accept_button)
        .build();
    if let Some(first) = first {
        dialog.set_focus(Some(&first));
    }
    let closing = dialog.clone();
    cancel.connect_clicked(move |_| {
        closing.close();
    });
    let readers = Rc::new(readers);
    let read_all = {
        let readers = readers.clone();
        move |values: &Values| {
            let mut result = values.clone();
            for (key, read) in readers.iter() {
                result.insert(key.to_string(), read());
            }
            result
        }
    };
    if let Some(ready) = ready {
        let ready = Rc::new(ready);
        let update = {
            let (error, button, values, read_all) =
                (error.clone(), accept_button.clone(), values.clone(), read_all.clone());
            Rc::new(move || {
                let problem = ready(&read_all(&values));
                button.set_sensitive(problem.is_none());
                let reason = problem.flatten();
                error.set_label(reason.as_deref().unwrap_or(""));
                error.set_visible(reason.is_some());
            })
        };
        for field in &fields_changed {
            let update = update.clone();
            if let Some(entry) = field.downcast_ref::<adw::EntryRow>() {
                entry.connect_changed(move |_| update());
            } else if let Some(combo) = field.downcast_ref::<adw::ComboRow>() {
                combo.connect_selected_notify(move |_| update());
            }
        }
        update();
    }
    let closing = dialog.clone();
    accept_button.connect_clicked(move |_| {
        let result = read_all(&values);
        match check(&result) {
            Some(problem) => {
                error.set_label(&problem);
                error.set_visible(true);
            }
            None => {
                closing.close();
                done(result);
            }
        }
    });
    dialog.present(Some(&app.main().window));
    dialog
}

pub struct SectionContent {
    app: Weak<App>,
    /// this section, for the closures of its rows
    me: Weak<SectionContent>,
    root: adw::PreferencesPage,
    rows: RefCell<Vec<Rc<SettingRow>>>,
    refreshers: RefCell<Vec<Refresher>>,
    /// the sidecar's answers this section shows
    /// the catalog of the extensions, with the selection it describes
    extensions: RefCell<Option<(Value, Value)>>,
    extensions_asked: RefCell<Option<Value>>,
    accounts: RefCell<HashMap<String, Value>>,
    oauth: RefCell<Option<Value>>,
    /// set while a refresh runs, so the switches it sets do not write back
    updating: Cell<bool>,
}

impl SectionContent {
    pub fn new(app: &Rc<App>, info: &'static SectionInfo) -> Rc<SectionContent> {
        let page = adw::PreferencesPage::new();
        let intro = adw::PreferencesGroup::new();
        intro.add(
            &gtk::Label::builder()
                .label(info.subtitle)
                .xalign(0.0)
                .wrap(true)
                .css_classes(["dim-label", "section-subtitle"])
                .build(),
        );
        page.add(&intro);
        let content = Rc::new_cyclic(|me| SectionContent {
            app: Rc::downgrade(app),
            me: me.clone(),
            root: page,
            rows: RefCell::default(),
            refreshers: RefCell::default(),
            extensions: RefCell::default(),
            extensions_asked: RefCell::default(),
            accounts: RefCell::default(),
            oauth: RefCell::default(),
            updating: Cell::new(false),
        });
        let Some(page) = PAGES.iter().find(|page| page.section == info.id) else {
            return content;
        };
        for group in page.groups {
            let form = adw::PreferencesGroup::builder().title(group.title).build();
            if let Some(description) = group.description {
                form.set_description(Some(description));
            }
            content.root.add(&form);
            match group.custom {
                Some(custom) => content.build_custom(custom, &form),
                None => {
                    for row in group.rows {
                        let weak = Rc::downgrade(app);
                        let setting = SettingRow::new(
                            row,
                            Rc::new(move |key, value| {
                                if let Some(app) = weak.upgrade() {
                                    app.edit(key, value);
                                }
                            }),
                        );
                        form.add(&setting.widget);
                        content.rows.borrow_mut().push(setting);
                    }
                }
            }
        }
        content
    }

    fn app(&self) -> Option<Rc<App>> {
        self.app.upgrade()
    }

    /// Runs `refresh` with this section on every refresh
    fn on_refresh(&self, refresh: impl Fn(&SectionContent) + 'static) {
        self.refreshers.borrow_mut().push(Box::new(refresh));
    }

    /// A button that runs `act` with this section
    fn connect(self: &Rc<Self>, button: &gtk::Button, act: impl Fn(&Rc<SectionContent>, &Rc<App>) + 'static) {
        let weak = Rc::downgrade(self);
        button.connect_clicked(move |_| {
            if let Some(content) = weak.upgrade()
                && let Some(app) = content.app()
            {
                act(&content, &app);
            }
        });
    }

    fn build_custom(self: &Rc<Self>, custom: &str, form: &adw::PreferencesGroup) {
        match custom {
            "client_settings" => self.client_settings_group(form),
            "extensions" => self.extensions_group(form),
            "accounts" => self.accounts_group(form),
            "quirks" => self.quirks_group(form),
            "script" => self.script_group(form),
            "rejected_recipients" => self.rejected_group(form),
            "oauth_queue" => self.oauth_queue_group(form),
            "oauth_clients" => self.oauth_clients_group(form),
            "oauth_tokens" => self.oauth_tokens_group(form),
            "rest_address" => self.rest_address_group(form),
            "rest_reference" => self.rest_reference_group(form),
            // every id of shell/settings.toml is one of these (custom_groups_are_drawn checks it)
            _ => {}
        }
    }

    fn header(form: &adw::PreferencesGroup, widgets: &[&gtk::Widget]) {
        let suffix = gtk::Box::builder().spacing(6).valign(gtk::Align::Center).build();
        for widget in widgets {
            suffix.append(*widget);
        }
        form.set_header_suffix(Some(&suffix));
    }

    // Overview

    /// What to enter in an email client: a part each (incoming, outgoing, account, OAuth), a row a value with Copy
    fn client_settings_group(self: &Rc<Self>, form: &adw::PreferencesGroup) {
        let copy_all = button(words::COPY_ALL);
        Self::header(form, &[copy_all.upcast_ref()]);
        // the note under the heading at the group's whole width, not squeezed beside Copy all
        if let Some(description) = form.description() {
            form.set_description(None);
            form.add(
                &gtk::Label::builder()
                    .label(description.as_str())
                    .xalign(0.0)
                    .wrap(true)
                    .wrap_mode(gtk::pango::WrapMode::WordChar)
                    .css_classes(["dim-label"])
                    .build(),
            );
        }
        self.connect(&copy_all, |_, app| {
            let text = app
                .overview
                .borrow()
                .as_ref()
                .and_then(|overview| overview.get("text").and_then(Value::as_str).map(str::to_string));
            if let Some(text) = text {
                app.main().window.clipboard().set_text(&text);
                app.toast(words::COPIED);
            }
        });
        let parts = ListGroup::new(form);
        self.on_refresh(move |content| {
            let Some(app) = content.app() else { return };
            let overview = app.overview.borrow().clone().unwrap_or(Value::Null);
            let groups = overview.get("clientSettings").cloned().unwrap_or(Value::Null);
            let accounts: Vec<String> = overview
                .get("accounts")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|name| name.as_str().map(str::to_string))
                .collect();
            let account = overview.get("account").and_then(Value::as_str).map(str::to_string);
            let weak = content.app.clone();
            parts.show(json!([groups.clone(), accounts.clone(), account.clone()]), "", || {
                // a group of rows for each part, under the section's group with its Copy all
                let column = gtk::Box::builder()
                    .orientation(gtk::Orientation::Vertical)
                    .spacing(18)
                    .margin_top(6)
                    .build();
                for group in groups.as_array().into_iter().flatten() {
                    let part = client_settings_part(group, &weak);
                    // with several test accounts, whose user name and password show
                    if group.get("id").and_then(Value::as_str) == Some("account") && accounts.len() > 1 {
                        part.set_header_suffix(Some(&account_picker(&accounts, account.as_deref(), &weak)));
                    }
                    column.append(&part);
                }
                vec![column.upcast()]
            });
        });
    }

    // Extensions

    /// The plugins of the draft
    fn plugins(app: &App) -> Vec<Value> {
        app.state.borrow().items("plugins")
    }

    /// A search field, the presets and Restore defaults over the extensions, then a group for each part of the
    /// catalog with a row an extension: what it does, what loads it, what it can not run with
    fn extensions_group(self: &Rc<Self>, form: &adw::PreferencesGroup) {
        let search = gtk::SearchEntry::builder()
            .placeholder_text(words::SEARCH)
            .hexpand(true)
            .build();
        crate::a11y::name(&search, "Search the extensions");
        let presets_box = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let presets = gtk::MenuButton::builder()
            .label("Presets")
            .popover(
                &gtk::Popover::builder()
                    .child(&presets_box)
                    .css_classes(["menu"])
                    .build(),
            )
            .valign(gtk::Align::Center)
            .build();
        let defaults = button(words::RESTORE_DEFAULTS);
        // the table's group is only the search, the presets and Restore defaults over the catalog's groups, without
        // a title of its own
        form.set_title("");
        let tools = gtk::Box::builder().spacing(6).build();
        tools.append(&search);
        tools.append(&presets);
        tools.append(&defaults);
        form.add(&tools);
        self.connect(&defaults, |_, app| {
            let plugins = app.state.borrow().defaults.get("plugins").cloned().unwrap_or(json!([]));
            app.edit("plugins", plugins);
        });
        let empty = note_row("");
        empty.set_visible(false);
        form.add(&empty);

        // the rows by the extension's name, built with the first answer and updated in place after it, so a
        // switch keeps the focus
        let built: Rc<RefCell<Vec<ExtensionRow>>> = Rc::default();
        let page = self.root.clone();
        let weak = Rc::downgrade(self);
        let shown = built.clone();
        let filter = search.clone();
        let refilter = move || filter_extensions(&shown.borrow(), &filter.text(), &empty);
        let refilter = Rc::new(refilter);
        let again = refilter.clone();
        search.connect_search_changed(move |_| again());
        self.on_refresh(move |content| {
            let Some(app) = content.app() else { return };
            let selection = json!(Self::plugins(&app));
            if content.extensions_asked.borrow().as_ref() != Some(&selection) {
                content.extensions_asked.replace(Some(selection.clone()));
                if let Some(sidecar) = app.sidecar() {
                    let weak = weak.clone();
                    let asked = selection.clone();
                    sidecar.send("extensions", json!({ "plugins": selection }), move |reply| {
                        if let (Some(content), Ok(data)) = (weak.upgrade(), reply) {
                            content.extensions.replace(Some((asked, data)));
                            content.refresh();
                        }
                    });
                }
            }
            let answer = content.extensions.borrow().clone();
            let Some((described, data)) = answer else { return };
            if built.borrow().is_empty() {
                build_presets(content, &presets_box, &presets, &data);
                let rows = build_extensions(content, &page, &data);
                built.replace(rows);
                refilter();
            }
            // a switch the user just turned keeps its place until the answer for the new selection comes
            if described != selection {
                return;
            }
            content.updating.set(true);
            for group in data.get("groups").and_then(Value::as_array).into_iter().flatten() {
                for info in group.get("extensions").and_then(Value::as_array).into_iter().flatten() {
                    let name = info.get("name").and_then(Value::as_str).unwrap_or("");
                    if let Some((_, _, _, row, switch)) = built.borrow().iter().find(|(n, ..)| n == name) {
                        update_extension(row, switch, info);
                    }
                }
            }
            content.updating.set(false);
        });
    }

    // Accounts

    fn accounts_group(self: &Rc<Self>, form: &adw::PreferencesGroup) {
        let add = button(words::ADD);
        add.set_widget_name("add-account");
        Self::header(form, &[add.upcast_ref()]);
        self.connect(&add, |content, app| content.edit_account(app, None));
        if let Some(sidecar) = self.app().and_then(|app| app.sidecar().cloned()) {
            let weak = Rc::downgrade(self);
            sidecar.send("accounts", json!({}), move |reply| {
                let (Some(content), Ok(Value::Array(list))) = (weak.upgrade(), reply) else {
                    return;
                };
                content.accounts.replace(
                    list.into_iter()
                        .filter_map(|account| Some((account.get("user")?.as_str()?.to_string(), account)))
                        .collect(),
                );
                content.refresh();
            });
        }
        let list = ListGroup::new(form);
        let weak = Rc::downgrade(self);
        self.on_refresh(move |content| {
            let Some(app) = content.app() else { return };
            let users = app.state.borrow().items("users");
            // the accounts the server runs with; one only the unsaved settings have comes with the restart
            let saved: Vec<String> = value_at(&app.state.borrow().config, "users")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|user| user.get("username").and_then(Value::as_str).map(str::to_string))
                .collect();
            let counts = json!(content.accounts.borrow().clone());
            list.show(
                json!([users.clone(), counts, saved.clone()]),
                "No test accounts. Add one, clients need it to log in.",
                || {
                    users
                        .iter()
                        .enumerate()
                        .map(|(index, user)| {
                            let name = user.get("username").and_then(Value::as_str).unwrap_or("").to_string();
                            let mut items = vec![format!(
                                "Password {}",
                                user.get("password").and_then(Value::as_str).unwrap_or("")
                            )];
                            if let Some(account) = content.accounts.borrow().get(&name) {
                                let count = |key: &str| account.get(key).and_then(Value::as_u64).unwrap_or(0);
                                items.push(forms::plural(count("messages"), "message"));
                                items.push(forms::plural(count("sessions"), "session"));
                            }
                            if index == 0 {
                                items.push(words::DEFAULT_ACCOUNT.to_string());
                            }
                            if !saved.contains(&name) {
                                items.push(after_the_restart());
                            }
                            let detail = whole_items(&items);
                            let edit = icon_button("document-edit-symbolic", words::EDIT, &name);
                            let remove = icon_button("user-trash-symbolic", words::REMOVE, &name);
                            if users.len() < 2 {
                                // why the last account can not go
                                remove.set_sensitive(false);
                                remove.set_tooltip_text(Some(words::LAST_ACCOUNT));
                            }
                            let weak_edit = weak.clone();
                            edit.connect_clicked(move |_| {
                                if let Some(content) = weak_edit.upgrade()
                                    && let Some(app) = content.app()
                                {
                                    content.edit_account(&app, Some(index));
                                }
                            });
                            let target = content.app.clone();
                            remove.connect_clicked(move |_| {
                                if let Some(app) = target.upgrade() {
                                    remove_item(&app, "users", index);
                                }
                            });
                            item_row(&name, &detail, &[edit.upcast(), remove.upcast()]).upcast()
                        })
                        .collect()
                },
            );
        });
    }

    fn edit_account(&self, app: &Rc<App>, index: Option<usize>) {
        let users = app.state.borrow().items("users");
        let values = index
            .and_then(|index| users.get(index))
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default();
        let weak = Rc::downgrade(app);
        edit_dialog(
            app,
            if index.is_none() {
                "Add test account"
            } else {
                "Edit test account"
            },
            if index.is_none() { "Add" } else { "Save" },
            vec![
                Field::Text("User name", "username"),
                Field::Text("Password", "password"),
            ],
            values,
            Some({
                let users = users.clone();
                Box::new(move |values: &Values| forms::check_account_name(&users, index, values))
            }),
            move |values| forms::check_account(&users, index, values),
            move |values| {
                if let Some(app) = weak.upgrade() {
                    let user = json!({ "username": values["username"], "password": values["password"] });
                    put_item(&app, "users", index, user);
                }
            },
        );
    }

    // Faults

    fn quirks_group(self: &Rc<Self>, form: &adw::PreferencesGroup) {
        let Some(app) = self.app() else { return };
        let quirks = app.state.borrow().quirks.clone();
        if quirks.is_empty() {
            form.add(&note_row("ImapKit has no quirk presets."));
            return;
        }
        let mut switches = Vec::new();
        for quirk in quirks {
            let text = |key: &str| quirk.get(key).and_then(Value::as_str).unwrap_or("").to_string();
            let name = text("name");
            let title = if text("title").is_empty() {
                name.clone()
            } else {
                text("title")
            };
            // the preset's name for the quirks option and the CLI, then what it does
            let row = adw::SwitchRow::builder()
                .title(glib::markup_escape_text(&title))
                .subtitle(format!(
                    "<tt>{}</tt>  {}",
                    glib::markup_escape_text(&name),
                    glib::markup_escape_text(&text("description"))
                ))
                .build();
            form.add(&row);
            let weak = Rc::downgrade(self);
            let quirk_name = name.clone();
            row.connect_active_notify(move |row| {
                let Some(content) = weak.upgrade() else { return };
                if content.updating.get() {
                    return;
                }
                let Some(app) = content.app() else { return };
                let mut names: Vec<Value> = app
                    .state
                    .borrow()
                    .items("quirks")
                    .into_iter()
                    .filter(|other| other.as_str() != Some(&quirk_name))
                    .collect();
                if row.is_active() {
                    names.push(json!(quirk_name));
                }
                app.edit("quirks", json!(names));
            });
            switches.push((name, row));
        }
        self.on_refresh(move |content| {
            let Some(app) = content.app() else { return };
            let selected = app.state.borrow().items("quirks");
            content.updating.set(true);
            for (name, row) in &switches {
                row.set_active(selected.iter().any(|other| other.as_str() == Some(name)));
            }
            content.updating.set(false);
        });
    }

    fn script_group(self: &Rc<Self>, form: &adw::PreferencesGroup) {
        let reference = button(words::RULE_REFERENCE);
        let clear = button("Clear");
        let load = button("Load\u{2026}");
        // the heading drawn here, as a preferences group draws its own, so the description gets the line under the
        // title and the buttons
        let rows = gtk::ListBox::builder()
            .selection_mode(gtk::SelectionMode::None)
            .css_classes(["boxed-list"])
            .build();
        form.add(&own_heading(
            form,
            &[reference.upcast_ref(), clear.upcast_ref(), load.upcast_ref()],
            &rows,
        ));
        reference.connect_clicked(|button| open_link(button, words::RULE_REFERENCE_URL));
        self.connect(&clear, |_, app| app.edit("script", json!([])));
        self.connect(&load, |_, app| load_script(app));
        let list = ListGroup::with(ListTarget::List(rows));
        self.on_refresh(move |content| {
            let Some(app) = content.app() else { return };
            let rules = app.state.borrow().items("script");
            clear.set_sensitive(!rules.is_empty());
            let target = content.app.clone();
            list.show(json!(rules.clone()), words::SCRIPT_EMPTY, || {
                rules
                    .iter()
                    .enumerate()
                    .map(|(index, rule)| {
                        let (title, effects) = forms::script_rule(rule);
                        let remove = icon_button("user-trash-symbolic", words::REMOVE, &title);
                        let target = target.clone();
                        remove.connect_clicked(move |_| {
                            if let Some(app) = target.upgrade() {
                                remove_item(&app, "script", index);
                            }
                        });
                        item_row(&title, &effects, &[remove.upcast()]).upcast()
                    })
                    .collect()
            });
        });
    }

    // SMTP

    fn rejected_group(self: &Rc<Self>, form: &adw::PreferencesGroup) {
        let add = button(words::ADD);
        Self::header(form, &[add.upcast_ref()]);
        self.connect(&add, |_, app| edit_rejected(app, None));
        let list = ListGroup::new(form);
        self.on_refresh(move |content| {
            let Some(app) = content.app() else { return };
            let rows = app.state.borrow().items("smtp.rejectRecipients");
            let target = content.app.clone();
            list.show(
                json!(rows.clone()),
                "No rejected recipients, every address is accepted. Add one to refuse it.",
                || {
                    rows.iter()
                        .enumerate()
                        .map(|(index, row)| {
                            let address = row.get("address").and_then(Value::as_str).unwrap_or("");
                            let code = row
                                .get("code")
                                .filter(|c| !c.is_null())
                                .map_or("550".to_string(), forms::shown);
                            let message = row.get("message").and_then(Value::as_str).unwrap_or("");
                            let edit = icon_button("document-edit-symbolic", words::EDIT, address);
                            let remove = icon_button("user-trash-symbolic", words::REMOVE, address);
                            let on_edit = target.clone();
                            edit.connect_clicked(move |_| {
                                if let Some(app) = on_edit.upgrade() {
                                    edit_rejected(&app, Some(index));
                                }
                            });
                            let on_remove = target.clone();
                            remove.connect_clicked(move |_| {
                                if let Some(app) = on_remove.upgrade() {
                                    remove_item(&app, "smtp.rejectRecipients", index);
                                }
                            });
                            item_row(address, &format!("{code} {message}"), &[edit.upcast(), remove.upcast()]).upcast()
                        })
                        .collect()
                },
            );
        });
    }

    // OAuth

    fn oauth_call(self: &Rc<Self>, method: &str, params: Value) {
        let Some(sidecar) = self.app().and_then(|app| app.sidecar().cloned()) else {
            return;
        };
        let weak = Rc::downgrade(self);
        sidecar.send(method, params, move |reply| {
            let Some(content) = weak.upgrade() else { return };
            if let (Err(error), Some(app)) = (&reply, content.app()) {
                app.alert(words::APP_NAME, Some(&error.message));
            }
            content.reload_oauth();
        });
    }

    fn reload_oauth(self: &Rc<Self>) {
        let Some(sidecar) = self.app().and_then(|app| app.sidecar().cloned()) else {
            return;
        };
        let weak = Rc::downgrade(self);
        sidecar.send("oauthView", json!({}), move |reply| {
            if let (Some(content), Ok(view)) = (weak.upgrade(), reply) {
                content.oauth.replace(Some(view));
                content.refresh();
            }
        });
    }

    fn oauth_value(&self, key: &str) -> Value {
        self.oauth
            .borrow()
            .as_ref()
            .and_then(|oauth| oauth.get(key).cloned())
            .unwrap_or(Value::Null)
    }

    fn oauth_queue_group(self: &Rc<Self>, form: &adw::PreferencesGroup) {
        self.reload_oauth();
        let outcomes = gtk::DropDown::builder().valign(gtk::Align::Center).build();
        crate::a11y::name(&outcomes, "Outcome of the next sign-in");
        let queue = button("Queue");
        let head = adw::ActionRow::builder().title("Outcome").build();
        head.add_suffix(&outcomes);
        head.add_suffix(&queue);
        form.add(&head);
        let picked = outcomes.clone();
        self.connect(&queue, move |content, _| {
            let list = content.oauth_value("outcomes");
            let value = list
                .get(picked.selected() as usize)
                .and_then(|outcome| outcome.get("value"))
                .and_then(Value::as_str)
                .unwrap_or("deny")
                .to_string();
            content.oauth_call("oauthQueue", json!({ "decision": value }));
        });
        let list = ListGroup::new(form);
        self.on_refresh(move |content| {
            let running = content.oauth_value("running").as_bool().unwrap_or(false);
            if outcomes.model().is_none_or(|model| model.n_items() == 0)
                && let Some(items) = content.oauth_value("outcomes").as_array()
            {
                let labels: Vec<&str> = items
                    .iter()
                    .map(|outcome| outcome.get("label").and_then(Value::as_str).unwrap_or(""))
                    .collect();
                outcomes.set_model(Some(&gtk::StringList::new(&labels)));
            }
            // the whole row, so its title is dimmed with its controls
            head.set_sensitive(running);
            let queued = content.oauth_value("queued");
            let weak = content.me.clone();
            list.show(
                json!([running, queued.clone()]),
                "Nothing queued, sign-ins go as set above.",
                || {
                    if !running {
                        return vec![note_row(words::OAUTH_QUEUE_OFF).upcast()];
                    }
                    queued
                        .as_array()
                        .into_iter()
                        .flatten()
                        .enumerate()
                        .map(|(index, label)| {
                            let mut suffixes: Vec<gtk::Widget> = Vec::new();
                            if index == 0 {
                                let clear = button("Clear");
                                let weak = weak.clone();
                                clear.connect_clicked(move |_| {
                                    if let Some(content) = weak.upgrade() {
                                        content.oauth_call("oauthClearQueue", json!({}));
                                    }
                                });
                                suffixes.push(clear.upcast());
                            }
                            let text = format!("{}. {}", index + 1, label.as_str().unwrap_or(""));
                            item_row(&text, "", &suffixes).upcast()
                        })
                        .collect()
                },
            );
        });
    }

    fn oauth_clients_group(self: &Rc<Self>, form: &adw::PreferencesGroup) {
        let add = button(words::ADD);
        Self::header(form, &[add.upcast_ref()]);
        self.connect(&add, |content, app| content.edit_client(app, None));
        let list = ListGroup::new(form);
        self.on_refresh(move |content| {
            let Some(app) = content.app() else { return };
            let clients = app.state.borrow().items("oauth.clients");
            let consents = content.oauth_value("consents");
            let weak = content.me.clone();
            list.show(json!([clients.clone(), consents.clone()]), "No clients.", || {
                clients
                    .iter()
                    .enumerate()
                    .map(|(index, client)| {
                        let text = |key: &str| client.get(key).and_then(Value::as_str).unwrap_or("").to_string();
                        let consent = client.get("consent").and_then(Value::as_str).unwrap_or("default");
                        let label = consents
                            .as_array()
                            .into_iter()
                            .flatten()
                            .find(|choice| choice.get("value").and_then(Value::as_str) == Some(consent))
                            .and_then(|choice| choice.get("label").and_then(Value::as_str))
                            .unwrap_or(consent);
                        let uris = text("redirectUris");
                        let detail = [
                            text("name"),
                            format!("Sign-in: {label}"),
                            if uris.is_empty() {
                                String::new()
                            } else {
                                format!("Redirects {uris}")
                            },
                        ]
                        .into_iter()
                        .filter(|part| !part.is_empty())
                        .collect::<Vec<_>>()
                        .join("  \u{b7}  ");
                        let id = text("id");
                        let edit = icon_button("document-edit-symbolic", words::EDIT, &id);
                        let remove = icon_button("user-trash-symbolic", words::REMOVE, &id);
                        let on_edit = weak.clone();
                        edit.connect_clicked(move |_| {
                            if let Some(content) = on_edit.upgrade()
                                && let Some(app) = content.app()
                            {
                                content.edit_client(&app, Some(index));
                            }
                        });
                        let on_remove = content.app.clone();
                        remove.connect_clicked(move |_| {
                            if let Some(app) = on_remove.upgrade() {
                                remove_item(&app, "oauth.clients", index);
                            }
                        });
                        item_row(&id, &detail, &[edit.upcast(), remove.upcast()]).upcast()
                    })
                    .collect()
            });
        });
    }

    fn edit_client(&self, app: &Rc<App>, index: Option<usize>) {
        let clients = app.state.borrow().items("oauth.clients");
        let consents: Vec<(String, String)> = self
            .oauth_value("consents")
            .as_array()
            .into_iter()
            .flatten()
            .map(|choice| {
                let text = |key: &str| choice.get(key).and_then(Value::as_str).unwrap_or("").to_string();
                (text("value"), text("label"))
            })
            .collect();
        let values = index
            .and_then(|index| clients.get(index))
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_else(|| json!({ "consent": "default" }).as_object().cloned().unwrap_or_default());
        let weak = Rc::downgrade(app);
        edit_dialog(
            app,
            if index.is_none() { "Add client" } else { "Edit client" },
            if index.is_none() { "Add" } else { "Save" },
            vec![
                Field::Text("Client ID", "id"),
                Field::Text("Name", "name"),
                Field::Text("Redirect URIs", "redirectUris"),
                Field::Choice("Sign-in", "consent", consents),
            ],
            values,
            None,
            move |values| forms::check_client(&clients, index, values),
            move |values| {
                if let Some(app) = weak.upgrade() {
                    let client = json!({
                        "id": values["id"], "name": values["name"], "redirectUris": values["redirectUris"],
                        "consent": values.get("consent").cloned().unwrap_or(json!("default"))
                    });
                    put_item(&app, "oauth.clients", index, client);
                }
            },
        );
    }

    fn oauth_tokens_group(self: &Rc<Self>, form: &adw::PreferencesGroup) {
        let expire = button("Expire access tokens");
        let revoke = button("Revoke all");
        Self::header(form, &[expire.upcast_ref(), revoke.upcast_ref()]);
        self.connect(&expire, |content, _| content.oauth_call("oauthExpire", json!({})));
        self.connect(&revoke, |content, _| content.oauth_call("oauthRevoke", json!({})));
        let list = ListGroup::new(form);
        self.on_refresh(move |content| {
            let tokens = content.oauth_value("tokens");
            let weak = content.me.clone();
            list.show(tokens.clone(), words::TOKENS_EMPTY, || {
                tokens
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(|token| {
                        let text = |key: &str| token.get(key).and_then(Value::as_str).unwrap_or("").to_string();
                        let state = token.get("state").and_then(Value::as_str).unwrap_or("valid");
                        let mut detail = text("detail");
                        if state != "valid" {
                            detail += &format!(", {state}");
                        } else if let Some(until) = token
                            .get("expiresAt")
                            .and_then(Value::as_str)
                            .and_then(|iso| glib::DateTime::from_iso8601(iso, None).ok())
                            .and_then(|time| time.to_local().ok())
                            .and_then(|time| time.format("%x %X").ok())
                        {
                            detail += &format!(", valid until {until}");
                        }
                        let revoke = button("Revoke");
                        revoke.set_sensitive(state != "revoked");
                        let id = text("token");
                        let weak = weak.clone();
                        revoke.connect_clicked(move |_| {
                            if let Some(content) = weak.upgrade() {
                                content.oauth_call("oauthRevoke", json!({ "token": id }));
                            }
                        });
                        item_row(&text("title"), &detail, &[revoke.upcast()]).upcast()
                    })
                    .collect()
            });
        });
    }

    // REST API

    /// Where the REST API listens (the status' restUrl), with Copy
    fn rest_address_group(self: &Rc<Self>, form: &adw::PreferencesGroup) {
        let list = ListGroup::new(form);
        self.on_refresh(move |content| {
            let Some(app) = content.app() else { return };
            let address = rest_url(&app);
            let weak = content.app.clone();
            list.show(json!(address.clone()), words::REST_ADDRESS_OFF, || {
                let Some(address) = address else { return Vec::new() };
                let copy = icon_button("edit-copy-symbolic", words::COPY, &address);
                let value = address.clone();
                copy.connect_clicked(move |button| {
                    button.clipboard().set_text(&value);
                    if let Some(app) = weak.upgrade() {
                        app.toast(words::COPIED);
                    }
                });
                vec![
                    item_row(
                        &address,
                        "Requests from other computers need the token.",
                        &[copy.upcast()],
                    )
                    .upcast(),
                ]
            });
        });
    }
}

/// The address of the REST API while the server runs with it, None otherwise
fn rest_url(app: &App) -> Option<String> {
    let state = app.state.borrow();
    state
        .status
        .get("restUrl")
        .and_then(Value::as_str)
        .filter(|url| !url.is_empty() && state.server == ServerState::Running)
        .map(str::to_string)
}

impl SectionContent {
    /// The API reference on imapkit.com, and the OpenAPI document of the REST API while it listens
    fn rest_reference_group(self: &Rc<Self>, form: &adw::PreferencesGroup) {
        let reference = link_row(words::API_REFERENCE);
        reference.set_subtitle(words::API_REFERENCE_URL);
        reference.connect_activated(|row| open_link(row, words::API_REFERENCE_URL));
        form.add(&reference);
        let openapi = link_row(words::OPENAPI_DOCUMENT);
        form.add(&openapi);
        let document: Rc<RefCell<Option<String>>> = Rc::default();
        let link = document.clone();
        openapi.connect_activated(move |row| {
            if let Some(link) = link.borrow().as_deref() {
                open_link(row, link);
            }
        });
        self.on_refresh(move |content| {
            let Some(app) = content.app() else { return };
            let url = rest_url(&app).map(|base| format!("{base}openapi.json"));
            openapi.set_subtitle(&glib::markup_escape_text(url.as_deref().unwrap_or(words::OPENAPI_OFF)));
            openapi.set_sensitive(url.is_some());
            document.replace(url);
        });
    }
}

impl SectionView for SectionContent {
    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    /// Shows the draft and what the sidecar said: the rows, then the groups the section draws itself
    fn refresh(&self) {
        let Some(app) = self.app() else { return };
        {
            let state = app.state.borrow();
            for row in self.rows.borrow().iter() {
                row.refresh(&state);
            }
        }
        let refreshers = self.refreshers.take();
        for refresh in &refreshers {
            refresh(self);
        }
        let mut kept = self.refreshers.borrow_mut();
        let added = std::mem::take(&mut *kept);
        *kept = refreshers;
        kept.extend(added);
    }
}

/// The Overview's account picker: choosing one asks for the overview of that account; the app keeps the choice
/// while it runs, and the sidecar falls back to the first account when it is gone
fn account_picker(accounts: &[String], shown: Option<&str>, app: &Weak<App>) -> gtk::DropDown {
    let names: Vec<&str> = accounts.iter().map(String::as_str).collect();
    let picker = gtk::DropDown::builder()
        .model(&gtk::StringList::new(&names))
        .selected(
            shown
                .and_then(|name| names.iter().position(|other| *other == name))
                .unwrap_or(0) as u32,
        )
        .valign(gtk::Align::Center)
        .build();
    picker.set_widget_name("overview-account");
    crate::a11y::name(&picker, "Account");
    let (app, accounts) = (app.clone(), accounts.to_vec());
    picker.connect_selected_notify(move |picker| {
        let (Some(app), Some(name)) = (app.upgrade(), accounts.get(picker.selected() as usize)) else {
            return;
        };
        app.overview_account.replace(Some(name.clone()));
        app.refresh_overview();
    });
    picker
}

/// A part of the email client settings (incoming, outgoing, account, OAuth): a row a value with Copy, the value after
/// the restart under one that the restart changes, and a part that only comes with the restart said so
fn client_settings_part(group: &Value, app: &Weak<App>) -> adw::PreferencesGroup {
    let part = adw::PreferencesGroup::builder()
        .title(group.get("title").and_then(Value::as_str).unwrap_or(""))
        .build();
    if group.get("pending").and_then(Value::as_bool) == Some(true) {
        part.set_description(Some(words::AFTER_RESTART_GROUP));
    }
    for row in group.get("rows").and_then(Value::as_array).into_iter().flatten() {
        let label = row.get("label").and_then(Value::as_str).unwrap_or("");
        let value = row.get("value").and_then(Value::as_str).unwrap_or("").to_string();
        let mut subtitle = glib::markup_escape_text(&value).to_string();
        if let Some(after) = row.get("pending").and_then(Value::as_str) {
            let line = words::AFTER_RESTART.replace("{value}", after);
            subtitle += &format!(
                "\n<span size=\"small\" alpha=\"55%\">{}</span>",
                glib::markup_escape_text(&line)
            );
        }
        let line = adw::ActionRow::builder()
            .title(label)
            .subtitle(subtitle)
            .subtitle_selectable(true)
            .css_classes(["property"])
            .build();
        part.add(&line);
        // a remark (Login) is no value to paste
        if row.get("note").and_then(Value::as_bool) == Some(true) {
            continue;
        }
        let copy = icon_button("edit-copy-symbolic", words::COPY, label);
        line.add_suffix(&copy);
        let app = app.clone();
        copy.connect_clicked(move |button| {
            button.clipboard().set_text(&value);
            if let Some(app) = app.upgrade() {
                app.toast(words::COPIED);
            }
        });
    }
    part
}

/// Replaces an item of a list of the draft, or adds one for None
fn put_item(app: &Rc<App>, key: &str, index: Option<usize>, item: Value) {
    let mut items = app.state.borrow().items(key);
    match index {
        Some(index) if index < items.len() => items[index] = item,
        _ => items.push(item),
    }
    app.edit(key, json!(items));
}

fn remove_item(app: &Rc<App>, key: &str, index: usize) {
    let mut items = app.state.borrow().items(key);
    if index < items.len() {
        items.remove(index);
        app.edit(key, json!(items));
    }
}

fn edit_rejected(app: &Rc<App>, index: Option<usize>) {
    let rows = app.state.borrow().items("smtp.rejectRecipients");
    let mut values = index
        .and_then(|index| rows.get(index))
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_else(|| {
            json!({ "code": "550", "message": "No such user" })
                .as_object()
                .cloned()
                .unwrap_or_default()
        });
    let code = values
        .get("code")
        .filter(|c| !c.is_null())
        .map_or("550".to_string(), forms::shown);
    values.insert("code".into(), json!(code));
    let weak = Rc::downgrade(app);
    edit_dialog(
        app,
        if index.is_none() {
            "Reject a recipient"
        } else {
            "Edit rejected recipient"
        },
        if index.is_none() { "Add" } else { "Save" },
        vec![
            Field::Text("Address", "address"),
            Field::Text("Reply code", "code"),
            Field::Text("Reply text", "message"),
        ],
        values,
        None,
        forms::check_rejected,
        move |values| {
            if let Some(app) = weak.upgrade() {
                let code = values["code"]
                    .as_str()
                    .and_then(|code| code.parse::<u32>().ok())
                    .unwrap_or(550);
                let row = json!({ "address": values["address"], "code": code, "message": values["message"] });
                put_item(&app, "smtp.rejectRecipients", index, row);
            }
        },
    );
}

/// Load…: a JSON file of script rules, read and checked by the sidecar
fn load_script(app: &Rc<App>) {
    let filter = gtk::FileFilter::new();
    filter.set_name(Some("JSON files"));
    filter.add_mime_type("application/json");
    filter.add_suffix("json");
    let filters = gio::ListStore::new::<gtk::FileFilter>();
    filters.append(&filter);
    let dialog = gtk::FileDialog::builder()
        .title("Load script rules")
        .filters(&filters)
        .modal(true)
        .build();
    let weak = Rc::downgrade(app);
    dialog.open(Some(&app.main().window), gio::Cancellable::NONE, move |file| {
        let (Some(app), Some(path)) = (weak.upgrade(), file.ok().and_then(|file| file.path())) else {
            return;
        };
        let Some(sidecar) = app.sidecar().cloned() else { return };
        let target = Rc::downgrade(&app);
        sidecar.send("readScript", json!({ "file": path }), move |reply| {
            let Some(app) = target.upgrade() else { return };
            match reply {
                Ok(rules) => app.edit("script", if rules.is_array() { rules } else { json!([]) }),
                Err(error) => app.alert("Could not load the rules", Some(&error.message)),
            }
        });
    });
}

fn build_presets(content: &SectionContent, into: &gtk::Box, button: &gtk::MenuButton, data: &Value) {
    for preset in data.get("presets").and_then(Value::as_array).into_iter().flatten() {
        let label = preset.get("label").and_then(Value::as_str).unwrap_or("");
        let item = gtk::Button::builder().label(label).css_classes(["flat"]).build();
        if let Some(child) = item.child().and_downcast::<gtk::Label>() {
            child.set_xalign(0.0);
        }
        if let Some(description) = preset.get("description").and_then(Value::as_str) {
            item.set_tooltip_text(Some(description));
        }
        let extensions = preset.get("extensions").cloned().unwrap_or(json!([]));
        let app = content.app.clone();
        let menu = button.clone();
        item.connect_clicked(move |_| {
            menu.popdown();
            if let Some(app) = app.upgrade() {
                app.edit("plugins", extensions.clone());
            }
        });
        into.append(&item);
    }
}

type ExtensionRow = (String, String, adw::PreferencesGroup, adw::ActionRow, gtk::Switch);

/// The groups of the catalog, after the table's group, with a row an extension
fn build_extensions(content: &SectionContent, page: &adw::PreferencesPage, data: &Value) -> Vec<ExtensionRow> {
    let mut rows = Vec::new();
    for group in data.get("groups").and_then(Value::as_array).into_iter().flatten() {
        let form = adw::PreferencesGroup::builder()
            .title(group.get("title").and_then(Value::as_str).unwrap_or(""))
            .build();
        page.add(&form);
        for info in group.get("extensions").and_then(Value::as_array).into_iter().flatten() {
            let text = |key: &str| info.get(key).and_then(Value::as_str).unwrap_or("").to_string();
            let name = text("name");
            let label = if text("label").is_empty() {
                name.clone()
            } else {
                text("label")
            };
            let title = match info.get("rfc").and_then(Value::as_str) {
                Some(rfc) => format!("{label}  \u{b7}  RFC {rfc}"),
                None => label.clone(),
            };
            let row = adw::ActionRow::builder()
                .title(glib::markup_escape_text(&title))
                .build();
            row.set_widget_name(&format!("extension-{name}"));
            let help = gtk::Button::builder()
                .icon_name("help-about-symbolic")
                .css_classes(["flat"])
                .valign(gtk::Align::Center)
                .build();
            crate::a11y::name(&help, &format!("About {label}"));
            let tip = text("help");
            help.set_tooltip_text(Some(if tip.is_empty() { &label } else { &tip }));
            let link = text("url");
            if !link.is_empty() {
                help.connect_clicked(move |button| open_link(button, &link));
            }
            let switch = gtk::Switch::builder().valign(gtk::Align::Center).build();
            crate::a11y::name(&switch, &label);
            row.add_suffix(&help);
            row.add_suffix(&switch);
            row.set_activatable_widget(Some(&switch));
            let me = content.me.clone();
            let extension = name.clone();
            switch.connect_active_notify(move |switch| {
                let Some(content) = me.upgrade() else { return };
                let Some(app) = content.app() else { return };
                if content.updating.get() || !switch.is_sensitive() {
                    return;
                }
                let mut names: Vec<Value> = SectionContent::plugins(&app)
                    .into_iter()
                    .filter(|other| other.as_str() != Some(&extension))
                    .collect();
                if switch.is_active() {
                    names.push(json!(extension));
                }
                app.edit("plugins", json!(names));
            });
            form.add(&row);
            let haystack = text("search");
            rows.push((name, haystack, form.clone(), row, switch));
        }
    }
    rows
}

/// Shows an extension as the sidecar describes it: on, or on because another loads it, and why it can not run
fn update_extension(row: &adw::ActionRow, switch: &gtk::Switch, info: &Value) {
    let text = |key: &str| info.get(key).and_then(Value::as_str);
    let selected = info.get("selected").and_then(Value::as_bool).unwrap_or(false);
    let loaded_by = text("loadedBy");
    let conflict = text("conflictsWith");
    // the summary, then the sidecar's note (what loads it, what it can not run with)
    let line = [text("summary"), text("note")]
        .into_iter()
        .flatten()
        .collect::<Vec<_>>()
        .join(" ");
    row.set_subtitle(&glib::markup_escape_text(&line));
    if conflict.is_some() {
        row.add_css_class("conflict");
    } else {
        row.remove_css_class("conflict");
    }
    // an extension another one loads is on while that one is
    switch.set_sensitive(loaded_by.is_none());
    switch.set_active(selected || loaded_by.is_some());
}

/// Hides the extensions the search does not find, and the groups left empty
fn filter_extensions(rows: &[ExtensionRow], search: &str, empty: &adw::ActionRow) {
    let needle = search.trim().to_lowercase();
    let mut groups: Vec<(adw::PreferencesGroup, bool)> = Vec::new();
    for (_, haystack, group, row, _) in rows {
        let shown = needle.is_empty() || haystack.contains(&needle);
        row.set_visible(shown);
        match groups.iter_mut().find(|(g, _)| g == group) {
            Some((_, any)) => *any |= shown,
            None => groups.push((group.clone(), shown)),
        }
    }
    let mut any = false;
    for (group, shown) in groups {
        group.set_visible(shown);
        any |= shown;
    }
    empty.set_title(&glib::markup_escape_text(&format!(
        "No extension matches \u{201c}{}\u{201d}.",
        search.trim()
    )));
    empty.set_visible(!any && !rows.is_empty());
}

/// The groups of shell/settings.toml a section draws itself (build_custom)
#[cfg(test)]
const CUSTOM_GROUPS: &[&str] = &[
    "client_settings",
    "extensions",
    "accounts",
    "quirks",
    "script",
    "rejected_recipients",
    "oauth_queue",
    "oauth_clients",
    "oauth_tokens",
    "rest_address",
    "rest_reference",
];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn custom_groups_are_drawn() {
        for page in PAGES {
            for group in page.groups {
                if let Some(custom) = group.custom {
                    assert!(CUSTOM_GROUPS.contains(&custom), "no drawing for the group {custom}");
                }
            }
        }
    }
}
