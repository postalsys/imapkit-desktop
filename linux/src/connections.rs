//! Connections (docs/design.md): the IMAP counters, the sessions (open ones first, closed ones grayed) and the
//! protocol log of the selected session or of all of them. The sessions and the log are kept by the app
//! ([`ConnectionsStore`]) while another section shows, so nothing is lost.

use std::cell::{Cell, RefCell};
use std::rc::{Rc, Weak};
use std::time::Duration;

use adw::prelude::*;
use gtk::{gio, glib};
use serde_json::{Value, json};

use crate::app::App;
use crate::sections::icon_button;
use crate::window::SectionView;

/// A session as the sidecar describes it (the session event)
#[derive(Clone, Debug, PartialEq)]
pub struct SessionInfo {
    pub id: String,
    /// what the list and the log call it, "IMAP 3"
    pub title: String,
    pub kind: String,
    pub user: Option<String>,
    pub state: String,
    pub mailbox: Option<String>,
    pub secure: bool,
    pub remote_address: Option<String>,
    /// when it started, as the locale writes a time
    pub started: String,
    pub closed: bool,
}

impl SessionInfo {
    /// A session event over what was known of the session before
    pub fn from_event(data: &Value, previous: Option<&SessionInfo>) -> Option<SessionInfo> {
        let id = data.get("id")?.as_str()?.to_string();
        let text = |key: &str| data.get(key).and_then(Value::as_str).map(str::to_string);
        Some(SessionInfo {
            title: text("title")
                .or_else(|| previous.map(|p| p.title.clone()))
                .unwrap_or_else(|| id.clone()),
            id,
            kind: text("kind")
                .or_else(|| previous.map(|p| p.kind.clone()))
                .unwrap_or_else(|| "imap".to_string()),
            user: text("user").or_else(|| previous.and_then(|p| p.user.clone())),
            state: text("state")
                .or_else(|| previous.map(|p| p.state.clone()))
                .unwrap_or_default(),
            mailbox: text("mailbox"),
            secure: data
                .get("secure")
                .and_then(Value::as_bool)
                .or(previous.map(|p| p.secure))
                .unwrap_or(false),
            remote_address: text("remoteAddress").or_else(|| previous.and_then(|p| p.remote_address.clone())),
            started: text("started")
                .map(|iso| local_time(&iso, false))
                .or_else(|| previous.map(|p| p.started.clone()))
                .unwrap_or_default(),
            closed: data.get("type").and_then(Value::as_str) == Some("close"),
        })
    }
}

/// A line of the protocol log
#[derive(Clone, Debug, PartialEq)]
pub struct LogLine {
    /// its place among every line the log was given, counted from 1
    pub number: u64,
    pub session: String,
    /// the session's name in the log, "IMAP 3"
    pub title: String,
    /// in (from the client), out (from the server) or ui (a change made in the app)
    pub direction: String,
    pub text: String,
    /// the text in lower case, for the filter
    pub lower: String,
    /// the local time it came, 14:03:07.512
    pub time: String,
}

impl LogLine {
    /// C: before what the client sent, S: before what the server sent
    pub fn who(&self) -> &'static str {
        match self.direction.as_str() {
            "in" => "C:",
            "out" => "S:",
            _ => "  ",
        }
    }
}

/// The sessions and the protocol log, fed by the sidecar's session and trace events
#[derive(Default)]
pub struct ConnectionsStore {
    pub sessions: RefCell<Vec<SessionInfo>>,
    /// grows with every change of the sessions, for a view to fill its list again only then
    pub sessions_generation: Cell<u64>,
    pub lines: RefCell<Vec<LogLine>>,
    /// how many lines the log was given, the number of the last one
    pub appended: Cell<u64>,
    /// grows when lines are cleared, for a view to show its log again from the start
    pub cleared: Cell<u64>,
    on_change: RefCell<Option<Rc<dyn Fn()>>>,
    scheduled: Cell<bool>,
}

/// At most this many lines: past it, the oldest go down to TRIM_TO in one go
const MAX_LINES: usize = 20_000;
const TRIM_TO: usize = 18_000;

impl ConnectionsStore {
    pub fn session(self: &Rc<Self>, data: &Value) {
        {
            let mut sessions = self.sessions.borrow_mut();
            let id = data.get("id").and_then(Value::as_str);
            let index = sessions.iter().position(|session| Some(session.id.as_str()) == id);
            let Some(info) = SessionInfo::from_event(data, index.map(|i| &sessions[i])) else {
                return;
            };
            match index {
                Some(index) => sessions[index] = info,
                None => sessions.push(info),
            }
        }
        self.sessions_generation.set(self.sessions_generation.get() + 1);
        self.changed();
    }

    pub fn trace(self: &Rc<Self>, data: &Value) {
        let text = |key: &str| data.get(key).and_then(Value::as_str);
        let (Some(id), Some(body)) = (text("id"), text("text")) else {
            return;
        };
        let time = local_time(text("time").unwrap_or(""), true);
        {
            let mut lines = self.lines.borrow_mut();
            for line in body.split(['\r', '\n']).filter(|line| !line.is_empty()) {
                self.appended.set(self.appended.get() + 1);
                lines.push(LogLine {
                    number: self.appended.get(),
                    session: id.to_string(),
                    title: text("title").unwrap_or(id).to_string(),
                    direction: text("direction").unwrap_or("out").to_string(),
                    text: line.to_string(),
                    lower: line.to_lowercase(),
                    time: time.clone(),
                });
            }
            if lines.len() > MAX_LINES {
                let extra = lines.len() - TRIM_TO;
                lines.drain(..extra);
            }
        }
        self.changed();
    }

    pub fn clear_closed(self: &Rc<Self>) {
        self.sessions.borrow_mut().retain(|session| !session.closed);
        self.sessions_generation.set(self.sessions_generation.get() + 1);
        self.changed();
    }

    /// Clears the log of a session, or all of it
    pub fn clear_log(self: &Rc<Self>, session: Option<&str>) {
        self.lines
            .borrow_mut()
            .retain(|line| session.is_some_and(|session| line.session != session));
        self.cleared.set(self.cleared.get() + 1);
        self.changed();
    }

    /// The sessions as the list shows them: open ones first, then the closed ones, newest first in each
    pub fn ordered(&self) -> Vec<SessionInfo> {
        let sessions = self.sessions.borrow();
        let open = sessions.iter().rev().filter(|session| !session.closed);
        let closed = sessions.iter().rev().filter(|session| session.closed);
        open.chain(closed).cloned().collect()
    }

    /// The lines after the line numbered `after` of a session (all for None) that have `filter` in them, any case
    pub fn shown_lines(&self, session: Option<&str>, filter: &str, after: u64) -> Vec<LogLine> {
        let needle = filter.to_lowercase();
        let lines = self.lines.borrow();
        let start = lines.partition_point(|line| line.number <= after);
        lines[start..]
            .iter()
            .filter(|line| session.is_none_or(|session| line.session == session))
            .filter(|line| needle.is_empty() || line.lower.contains(&needle))
            .cloned()
            .collect()
    }

    pub fn on_change(&self, handler: Option<Rc<dyn Fn()>>) {
        self.on_change.replace(handler);
    }

    /// Tells the view at most ten times a second, a busy client sends thousands of lines
    fn changed(self: &Rc<Self>) {
        if self.scheduled.replace(true) {
            return;
        }
        let weak = Rc::downgrade(self);
        glib::timeout_add_local_once(Duration::from_millis(100), move || {
            let Some(store) = weak.upgrade() else { return };
            store.scheduled.set(false);
            let handler = store.on_change.borrow().clone();
            if let Some(handler) = handler {
                handler();
            }
        });
    }
}

/// The local time of an ISO date, `14:03:07.512` with `millis`, else as the locale writes a time
pub fn local_time(iso: &str, millis: bool) -> String {
    let Ok(time) = glib::DateTime::from_iso8601(iso, None).and_then(|time| time.to_local()) else {
        return String::new();
    };
    let format = if millis { "%H:%M:%S.%f" } else { "%X" };
    let text = time.format(format).map(|text| text.to_string()).unwrap_or_default();
    if millis {
        // %f has microseconds, a log line shows milliseconds
        text.get(..12).unwrap_or(&text).to_string()
    } else {
        text
    }
}

/// Log lines as text: with the time and C: or S: before each line, or the protocol data only
pub fn log_text(lines: &[LogLine], data_only: bool) -> String {
    lines
        .iter()
        .map(|line| {
            if data_only {
                line.text.clone()
            } else {
                format!("{} {} {}", line.time, line.who(), line.text)
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// The columns of the sessions: their titles and what each shows of a session
/// What a column shows of a session
type ColumnText = fn(&SessionInfo) -> String;

const COLUMNS: &[(&str, ColumnText)] = &[
    ("Session", |s| s.title.clone()),
    ("User", |s| s.user.clone().unwrap_or_default()),
    ("State", |s| {
        if s.closed {
            "Closed".to_string()
        } else {
            s.state.clone()
        }
    }),
    ("Mailbox", |s| s.mailbox.clone().unwrap_or_default()),
    ("TLS", |s| if s.secure { "TLS".to_string() } else { String::new() }),
    ("Address", |s| s.remote_address.clone().unwrap_or_default()),
    ("Started", |s| s.started.clone()),
];

pub struct ConnectionsView {
    app: Weak<App>,
    root: adw::BreakpointBin,
    pub counters: gtk::Label,
    model: gio::ListStore,
    pub selection: gtk::SingleSelection,
    pub log: gtk::TextView,
    filter: gtk::SearchEntry,
    selected_only: gtk::ToggleButton,
    /// Disconnect and Send raw data in the header bar: with their words, and as icons on a narrow window
    disconnect: [gtk::Button; 2],
    inject: [gtk::Button; 2],
    /// the sessions' generation the list shows
    shown_sessions: Cell<u64>,
    /// what the log shows: through which line, after which clear, how wide its session column is and how many lines
    shown_through: Cell<u64>,
    shown_cleared: Cell<u64>,
    shown_width: Cell<usize>,
    /// the log's times without their milliseconds, in a narrow log
    short_times: Cell<bool>,
    rendered: Cell<usize>,
    /// set while the list is filled again, so the selection's signal does not show the log for each step
    reloading: Cell<bool>,
}

/// An item of a popover menu
fn menu_item(label: &str) -> gtk::Button {
    let button = gtk::Button::builder().label(label).css_classes(["flat"]).build();
    if let Some(child) = button.child().and_downcast::<gtk::Label>() {
        child.set_xalign(0.0);
    }
    button
}

impl ConnectionsView {
    pub fn new(app: &Rc<App>) -> Rc<ConnectionsView> {
        let counters = gtk::Label::builder()
            .xalign(0.0)
            .hexpand(true)
            .ellipsize(gtk::pango::EllipsizeMode::End)
            .css_classes(["dim-label", "numeric", "caption"])
            .build();
        counters.update_property(&[gtk::accessible::Property::Label("IMAP counters")]);
        let clear_closed = icon_button("edit-clear-all-symbolic", "Clear closed sessions", "");
        let session_bar = gtk::Box::builder().spacing(4).build();
        session_bar.append(&counters);
        session_bar.append(&clear_closed);
        // what is done to the selected session, in the header bar
        let header_button = |label: &str, icon_name: &str, tooltip: &str| {
            let labeled = gtk::Button::builder()
                .label(label)
                .tooltip_text(tooltip)
                .visible(false)
                .build();
            let icon = gtk::Button::builder().icon_name(icon_name).tooltip_text(label).build();
            icon.update_property(&[gtk::accessible::Property::Label(label.trim_end_matches('\u{2026}'))]);
            [labeled, icon]
        };
        let inject = header_button(
            "Send raw data\u{2026}",
            "mail-send-symbolic",
            "Send a line to the client of the selected session",
        );
        let disconnect = header_button(
            "Disconnect",
            "network-offline-symbolic",
            "Close the connection of the selected session",
        );

        let model = gio::ListStore::new::<glib::BoxedAnyObject>();
        let selection = gtk::SingleSelection::builder()
            .model(&model)
            .autoselect(false)
            .can_unselect(true)
            .build();
        let table = gtk::ColumnView::builder()
            .model(&selection)
            .show_column_separators(false)
            .reorderable(false)
            .css_classes(["data-table", "sessions-table"])
            .build();
        table.update_property(&[gtk::accessible::Property::Label("Sessions")]);
        let mut columns = Vec::new();
        for (index, (title, text)) in COLUMNS.iter().enumerate() {
            let text = *text;
            let factory = gtk::SignalListItemFactory::new();
            factory.connect_setup(|_, item| {
                let label = gtk::Label::builder()
                    .xalign(0.0)
                    .ellipsize(gtk::pango::EllipsizeMode::End)
                    .build();
                item.downcast_ref::<gtk::ListItem>()
                    .expect("a list item")
                    .set_child(Some(&label));
            });
            factory.connect_bind(move |_, item| {
                let item = item.downcast_ref::<gtk::ListItem>().expect("a list item");
                let (Some(label), Some(object)) = (
                    item.child().and_downcast::<gtk::Label>(),
                    item.item().and_downcast::<glib::BoxedAnyObject>(),
                ) else {
                    return;
                };
                let session = object.borrow::<SessionInfo>();
                label.set_label(&text(&session));
                if session.closed {
                    label.add_css_class("dim-label");
                } else {
                    label.remove_css_class("dim-label");
                }
            });
            let column = gtk::ColumnViewColumn::builder()
                .title(*title)
                .factory(&factory)
                .resizable(true)
                .expand(index == 1 || index == 5)
                .build();
            table.append_column(&column);
            columns.push(column);
        }
        let table_scroll = gtk::ScrolledWindow::builder()
            .child(&table)
            .vexpand(true)
            .min_content_height(140)
            .css_classes(["card"])
            .build();
        table_scroll.set_overflow(gtk::Overflow::Hidden);

        let selected_only = gtk::ToggleButton::with_label("Selected");
        selected_only.set_tooltip_text(Some("The log of the selected session"));
        let all = gtk::ToggleButton::with_label("All");
        all.set_tooltip_text(Some("The log of all sessions"));
        all.set_group(Some(&selected_only));
        all.set_active(true);
        let scope = gtk::Box::builder()
            .css_classes(["linked"])
            .valign(gtk::Align::Center)
            .build();
        scope.append(&selected_only);
        scope.append(&all);
        let filter = gtk::SearchEntry::builder()
            .placeholder_text("Filter")
            .width_chars(8)
            .hexpand(true)
            .build();
        let copy = icon_button("edit-copy-symbolic", crate::generated::words::COPY, "");
        let copy_data = menu_item("Copy data only");
        let save = menu_item("Save\u{2026}");
        let clear = menu_item("Clear the log");
        let items = gtk::Box::new(gtk::Orientation::Vertical, 0);
        items.append(&copy_data);
        items.append(&save);
        items.append(&clear);
        let popover = gtk::Popover::builder().child(&items).css_classes(["menu"]).build();
        for item in [&copy_data, &save, &clear] {
            let popover = popover.clone();
            item.connect_clicked(move |_| popover.popdown());
        }
        let more = gtk::MenuButton::builder()
            .icon_name("view-more-symbolic")
            .tooltip_text("More")
            .popover(&popover)
            .valign(gtk::Align::Center)
            .css_classes(["flat"])
            .build();
        let log_bar = gtk::Box::builder().spacing(4).build();
        log_bar.append(&scope);
        log_bar.append(&filter);
        log_bar.append(&copy);
        log_bar.append(&more);

        // the classes first: setting them replaces the monospace class that the monospace property adds
        let log = gtk::TextView::builder()
            .css_classes(["protocol-log"])
            .editable(false)
            .cursor_visible(false)
            .wrap_mode(gtk::WrapMode::WordChar)
            .top_margin(8)
            .bottom_margin(8)
            .left_margin(10)
            .right_margin(10)
            .build();
        log.set_monospace(true);
        log.update_property(&[gtk::accessible::Property::Label("Protocol log")]);
        let log_scroll = gtk::ScrolledWindow::builder()
            .child(&log)
            .vexpand(true)
            .css_classes(["card"])
            .build();
        log_scroll.set_overflow(gtk::Overflow::Hidden);

        let top = gtk::Box::new(gtk::Orientation::Vertical, 8);
        top.append(&session_bar);
        top.append(&table_scroll);
        top.set_margin_bottom(6);
        let bottom = gtk::Box::new(gtk::Orientation::Vertical, 8);
        bottom.append(&log_bar);
        bottom.append(&log_scroll);
        bottom.set_margin_top(6);
        let paned = gtk::Paned::builder()
            .orientation(gtk::Orientation::Vertical)
            .start_child(&top)
            .end_child(&bottom)
            .resize_start_child(false)
            .shrink_start_child(false)
            .shrink_end_child(false)
            .position(230)
            .wide_handle(false)
            .vexpand(true)
            .build();
        let content = gtk::Box::new(gtk::Orientation::Vertical, 0);
        content.set_margin_top(12);
        content.set_margin_bottom(12);
        content.set_margin_start(12);
        content.set_margin_end(12);
        content.append(&paned);
        let root = adw::BreakpointBin::builder()
            .child(&content)
            .width_request(300)
            .height_request(300)
            .build();
        // the narrow look is the default, so the section never asks for more than a narrow window has: the header
        // buttons as icons, the log's scope in short words, and the sessions keep to Session, User, State and Started.
        // A wide section shows the words; the header buttons only from 900, where the title still has room to stay in
        // the middle of the header bar
        let wide = adw::Breakpoint::new(adw::BreakpointCondition::parse("min-width: 561px").expect("a condition"));
        wide.add_setter(&selected_only, "label", Some(&"Selected session".to_value()));
        wide.add_setter(&all, "label", Some(&"All sessions".to_value()));
        let widest = adw::Breakpoint::new(adw::BreakpointCondition::parse("min-width: 900px").expect("a condition"));
        widest.add_setter(&selected_only, "label", Some(&"Selected session".to_value()));
        widest.add_setter(&all, "label", Some(&"All sessions".to_value()));
        for [labeled, icon] in [&inject, &disconnect] {
            widest.add_setter(labeled, "visible", Some(&true.to_value()));
            widest.add_setter(icon, "visible", Some(&false.to_value()));
        }
        root.add_breakpoint(wide);
        root.add_breakpoint(widest);
        let narrow = adw::Breakpoint::new(adw::BreakpointCondition::parse("max-width: 560px").expect("a condition"));
        // a log under about 480 px drops the milliseconds of its times (the later breakpoint wins, so it hides the
        // columns too)
        let tight = adw::Breakpoint::new(adw::BreakpointCondition::parse("max-width: 504px").expect("a condition"));
        for column in columns.iter().filter(|column| {
            column
                .title()
                .is_some_and(|title| ["Mailbox", "TLS", "Address"].contains(&title.as_str()))
        }) {
            narrow.add_setter(column, "visible", Some(&false.to_value()));
            tight.add_setter(column, "visible", Some(&false.to_value()));
        }
        root.add_breakpoint(narrow);
        root.add_breakpoint(tight.clone());

        let view = Rc::new(ConnectionsView {
            short_times: Cell::new(false),
            app: Rc::downgrade(app),
            root,
            counters,
            model,
            selection,
            log,
            filter,
            selected_only,
            disconnect,
            inject,
            shown_sessions: Cell::new(u64::MAX),
            shown_through: Cell::new(0),
            shown_cleared: Cell::new(u64::MAX),
            shown_width: Cell::new(0),
            rendered: Cell::new(0),
            reloading: Cell::new(false),
        });
        view.connect(app, &clear_closed, &copy, &copy_data, &save, &clear);
        let weak = Rc::downgrade(&view);
        tight.connect_apply(move |_| {
            if let Some(view) = weak.upgrade() {
                view.set_short_times(true);
            }
        });
        let weak = Rc::downgrade(&view);
        tight.connect_unapply(move |_| {
            if let Some(view) = weak.upgrade() {
                view.set_short_times(false);
            }
        });
        view.refresh();
        view.refresh_stats();
        let weak = Rc::downgrade(&view);
        glib::timeout_add_local(Duration::from_secs(2), move || match weak.upgrade() {
            Some(view) => {
                view.refresh_stats();
                glib::ControlFlow::Continue
            }
            None => glib::ControlFlow::Break,
        });
        view
    }

    fn connect(
        self: &Rc<Self>,
        app: &Rc<App>,
        clear_closed: &gtk::Button,
        copy: &gtk::Button,
        copy_data: &gtk::Button,
        save: &gtk::Button,
        clear: &gtk::Button,
    ) {
        let weak = Rc::downgrade(self);
        app.connections.on_change(Some(Rc::new(move || {
            let Some(view) = weak.upgrade() else { return };
            // a session that opened or closed changes the counters: they follow at once, not with the timer
            let sessions = view
                .app
                .upgrade()
                .is_some_and(|app| app.connections.sessions_generation.get() != view.shown_sessions.get());
            view.refresh();
            if sessions {
                view.refresh_stats();
            }
        })));
        let on = |button: &gtk::Button, act: fn(&Rc<ConnectionsView>)| {
            let weak = Rc::downgrade(self);
            button.connect_clicked(move |_| {
                if let Some(view) = weak.upgrade() {
                    act(&view);
                }
            });
        };
        on(clear_closed, |view| {
            if let Some(app) = view.app.upgrade() {
                app.connections.clear_closed();
            }
        });
        on(copy, |view| view.copy(false));
        on(copy_data, |view| view.copy(true));
        on(save, |view| view.save());
        on(clear, |view| {
            if let Some(app) = view.app.upgrade() {
                let session = view.log_session();
                app.connections.clear_log(session.as_deref());
            }
        });
        for button in &self.disconnect {
            on(button, |view| view.disconnect_selected());
        }
        for button in &self.inject {
            on(button, |view| view.inject_raw());
        }
        let weak = Rc::downgrade(self);
        self.selection.connect_selected_notify(move |_| {
            if let Some(view) = weak.upgrade()
                && !view.reloading.get()
            {
                view.update_buttons();
                if view.selected_only.is_active() {
                    view.show_log(true);
                }
            }
        });
        // the search field waits 150 ms after the last key
        let weak = Rc::downgrade(self);
        self.filter.connect_search_changed(move |_| {
            if let Some(view) = weak.upgrade() {
                view.show_log(true);
            }
        });
        let weak = Rc::downgrade(self);
        self.selected_only.connect_toggled(move |_| {
            if let Some(view) = weak.upgrade() {
                view.show_log(true);
            }
        });
        let weak = Rc::downgrade(self);
        adw::StyleManager::default().connect_dark_notify(move |_| {
            if let Some(view) = weak.upgrade() {
                view.show_log(true);
            }
        });
    }

    pub fn selected(&self) -> Option<SessionInfo> {
        self.selection
            .selected_item()
            .and_downcast::<glib::BoxedAnyObject>()
            .map(|object| object.borrow::<SessionInfo>().clone())
    }

    /// The log's times with or without their milliseconds, shown again when that changed
    fn set_short_times(&self, short: bool) {
        if self.short_times.replace(short) != short {
            self.show_log(true);
        }
    }

    /// The session whose log shows, None for all
    fn log_session(&self) -> Option<String> {
        if self.selected_only.is_active() {
            Some(self.selected().map(|session| session.id).unwrap_or_default())
        } else {
            None
        }
    }

    /// Shows the sessions again when they changed, keeping the selected one, and the log's new lines
    pub fn refresh(&self) {
        let Some(app) = self.app.upgrade() else { return };
        let generation = app.connections.sessions_generation.get();
        if self.shown_sessions.replace(generation) == generation {
            self.show_log(false);
            return;
        }
        let selected = self.selected().map(|session| session.id);
        let sessions = app.connections.ordered();
        self.reloading.set(true);
        let items: Vec<glib::BoxedAnyObject> = sessions.iter().cloned().map(glib::BoxedAnyObject::new).collect();
        self.model.splice(0, self.model.n_items(), &items);
        let index = selected.and_then(|id| sessions.iter().position(|session| session.id == id));
        self.selection
            .set_selected(index.map_or(gtk::INVALID_LIST_POSITION, |index| index as u32));
        self.reloading.set(false);
        self.update_buttons();
        self.show_log(false);
    }

    fn update_buttons(&self) {
        let selected = self.selected();
        let open = selected.as_ref().is_some_and(|session| !session.closed);
        let raw = open && selected.is_some_and(|session| session.kind == "imap");
        for button in &self.disconnect {
            button.set_sensitive(open);
        }
        for button in &self.inject {
            button.set_sensitive(raw);
        }
    }

    fn refresh_stats(self: &Rc<Self>) {
        let Some(sidecar) = self.app.upgrade().and_then(|app| app.sidecar().cloned()) else {
            return;
        };
        let weak = Rc::downgrade(self);
        sidecar.send("stats", json!({}), move |reply| {
            if let Some(view) = weak.upgrade() {
                let line = reply
                    .ok()
                    .and_then(|stats| stats.get("line").and_then(Value::as_str).map(str::to_string))
                    .unwrap_or_default();
                view.counters.set_label(&line);
            }
        });
    }

    /// The lines the log shows after the line numbered `after`
    fn shown_lines(&self, after: u64) -> Vec<LogLine> {
        let Some(app) = self.app.upgrade() else {
            return Vec::new();
        };
        app.connections
            .shown_lines(self.log_session().as_deref(), &self.filter.text(), after)
    }

    /// The log of the selected session or of all, the time and C: or S: quieter, the client's lines in the accent
    /// color; it keeps to the end when it was there. Only the lines that came since the last time are added, unless
    /// `full` (another filter, scope or look), a clear, a session column that has to grow or a long log asks for all
    fn show_log(&self, full: bool) {
        let Some(app) = self.app.upgrade() else { return };
        let store = &app.connections;
        let cleared = store.cleared.get();
        let all = !self.selected_only.is_active();
        let mut full = full || self.shown_cleared.replace(cleared) != cleared || self.rendered.get() > 6000;
        let mut lines = self.shown_lines(if full { 0 } else { self.shown_through.get() });
        // the session column as wide as its longest title, so every line's text starts in the same place
        let width = |lines: &[LogLine]| lines.iter().map(|line| line.title.chars().count()).max().unwrap_or(0);
        if !full && all && width(&lines) > self.shown_width.get() {
            full = true;
            lines = self.shown_lines(0);
        }
        self.shown_through.set(store.appended.get());
        if !full && lines.is_empty() {
            return;
        }
        let start = if full { lines.len().saturating_sub(5000) } else { 0 };
        let lines = &lines[start..];
        let buffer = self.log.buffer();
        let tag = |name: &str| {
            let table = buffer.tag_table();
            table.lookup(name).unwrap_or_else(|| {
                let tag = gtk::TextTag::new(Some(name));
                table.add(&tag);
                tag
            })
        };
        if full {
            let dark = adw::StyleManager::default().is_dark();
            let quiet = |alpha| {
                if dark {
                    gtk::gdk::RGBA::new(1.0, 1.0, 1.0, alpha)
                } else {
                    gtk::gdk::RGBA::new(0.0, 0.0, 0.0, alpha)
                }
            };
            tag("meta").set_foreground_rgba(Some(&quiet(0.45)));
            tag("in").set_foreground(Some(if dark { "#78aeed" } else { "#1c71d8" }));
            tag("ui").set_foreground_rgba(Some(&quiet(0.6)));
            self.shown_width.set(if all { width(lines).max(8) } else { 0 });
            self.rendered.set(0);
        }
        let column = self.shown_width.get();
        let prefix = |line: &LogLine| {
            let session = if all {
                format!(" {:<column$}", line.title)
            } else {
                String::new()
            };
            // the time without its milliseconds (".512") in a narrow log
            let time = if self.short_times.get() {
                line.time.get(..8).unwrap_or(&line.time)
            } else {
                &line.time
            };
            format!("{time}{session} {} ", line.who())
        };
        let scroll = self.log.parent().and_downcast::<gtk::ScrolledWindow>();
        let at_end = scroll.as_ref().is_none_or(|scroll| {
            let adjustment = scroll.vadjustment();
            adjustment.value() + adjustment.page_size() >= adjustment.upper() - 20.0
        });
        if full {
            buffer.set_text("");
            let Some(first) = lines.first() else {
                let mut end = buffer.end_iter();
                buffer.insert_with_tags_by_name(&mut end, "No traffic yet.", &["meta"]);
                return;
            };
            // the hanging indent: a wrapped line goes on under the text, not under the time; Pango's negative
            // indent keeps the first line at the margin and indents the rest
            let indent = self.log.create_pango_layout(Some(&prefix(first))).pixel_size().0;
            tag("hanging").set_indent(-indent);
        } else if self.rendered.get() == 0 {
            // the "No traffic yet." line goes
            buffer.set_text("");
        }
        for line in lines {
            let mut end = buffer.end_iter();
            if buffer.char_count() > 0 {
                buffer.insert(&mut end, "\n");
            }
            buffer.insert_with_tags_by_name(&mut end, &prefix(line), &["hanging", "meta"]);
            let mut end = buffer.end_iter();
            match line.direction.as_str() {
                "in" => buffer.insert_with_tags_by_name(&mut end, &line.text, &["hanging", "in"]),
                "ui" => buffer.insert_with_tags_by_name(&mut end, &line.text, &["hanging", "ui"]),
                _ => buffer.insert_with_tags_by_name(&mut end, &line.text, &["hanging"]),
            }
        }
        self.rendered.set(self.rendered.get() + lines.len());
        if at_end {
            let mark = buffer.create_mark(None, &buffer.end_iter(), false);
            self.log.scroll_mark_onscreen(&mark);
            buffer.delete_mark(&mark);
        }
    }

    fn copy(&self, data_only: bool) {
        self.root
            .clipboard()
            .set_text(&log_text(&self.shown_lines(0), data_only));
    }

    fn save(self: &Rc<Self>) {
        if let Some(app) = self.app.upgrade() {
            let text = log_text(&self.shown_lines(0), false);
            app.save_text(
                "Save the protocol log",
                "protocol-log.txt",
                text,
                "Could not save the log",
            );
        }
    }

    fn disconnect_selected(&self) {
        let (Some(app), Some(session)) = (self.app.upgrade(), self.selected()) else {
            return;
        };
        if !session.closed {
            app.request("disconnect", json!({ "id": session.id }), "Could not disconnect");
        }
    }

    fn inject_raw(&self) {
        let (Some(app), Some(session)) = (self.app.upgrade(), self.selected()) else {
            return;
        };
        if session.closed {
            return;
        }
        let target = app.clone();
        app.prompt(
            &format!("Send raw data to {}", session.title),
            Some("The line goes to the client as it is, the server adds CRLF."),
            "* OK [ALERT] Server maintenance in 5 minutes",
            "Send",
            move |data| {
                target.request(
                    "inject",
                    json!({ "id": session.id, "data": data }),
                    "Could not send the data",
                )
            },
        );
    }
}

impl SectionView for ConnectionsView {
    fn widget(&self) -> gtk::Widget {
        self.root.clone().upcast()
    }

    fn refresh(&self) {}

    fn header_buttons(&self) -> Vec<gtk::Widget> {
        self.inject
            .iter()
            .chain(&self.disconnect)
            .map(|button| button.clone().upcast())
            .collect()
    }
}

impl Drop for ConnectionsView {
    fn drop(&mut self) {
        if let Some(app) = self.app.upgrade() {
            app.connections.on_change(None);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sessions_keep_what_later_events_leave_out() {
        let open = json!({ "type": "open", "id": "imap-1", "title": "IMAP 1", "kind": "imap",
            "state": "Not Authenticated", "remoteAddress": "127.0.0.1", "started": "2026-12-07T10:00:00.000Z",
            "secure": false });
        let first = SessionInfo::from_event(&open, None).unwrap();
        assert_eq!(first.title, "IMAP 1");
        assert!(!first.started.is_empty());
        let login = json!({ "type": "login", "id": "imap-1", "user": "testuser", "state": "Authenticated" });
        let second = SessionInfo::from_event(&login, Some(&first)).unwrap();
        assert_eq!(second.user.as_deref(), Some("testuser"));
        assert_eq!(second.remote_address.as_deref(), Some("127.0.0.1"));
        assert_eq!(
            (second.started.as_str(), second.title.as_str()),
            (first.started.as_str(), "IMAP 1")
        );
        assert!(!second.closed);
        let close = SessionInfo::from_event(&json!({ "type": "close", "id": "imap-1" }), Some(&second)).unwrap();
        assert!(close.closed);
        assert_eq!(close.user.as_deref(), Some("testuser"));
        assert!(SessionInfo::from_event(&json!({ "type": "open" }), None).is_none());
    }

    #[test]
    fn the_store_orders_sessions_and_splits_lines() {
        let store = Rc::new(ConnectionsStore::default());
        for (id, kind) in [
            ("imap-1", "open"),
            ("imap-2", "open"),
            ("imap-3", "open"),
            ("imap-1", "close"),
        ] {
            store.session(&json!({ "type": kind, "id": id }));
        }
        let ids: Vec<String> = store.ordered().into_iter().map(|session| session.id).collect();
        assert_eq!(ids, ["imap-3", "imap-2", "imap-1"]);
        assert_eq!(store.sessions_generation.get(), 4);
        store.clear_closed();
        assert_eq!(store.sessions.borrow().len(), 2);

        store.trace(&json!({ "id": "imap-2", "title": "IMAP 2", "direction": "in",
            "text": "a LOGIN testuser testpass\r\n", "time": "" }));
        store.trace(&json!({ "id": "imap-3", "direction": "out", "text": "* OK ready\r\na OK done\r\n", "time": "" }));
        assert_eq!(store.lines.borrow().len(), 3);
        assert_eq!(store.appended.get(), 3);
        assert_eq!(store.lines.borrow()[0].title, "IMAP 2");
        assert_eq!(store.shown_lines(Some("imap-3"), "", 0).len(), 2);
        assert_eq!(store.shown_lines(None, "LOGIN", 0).len(), 1);
        // the lines after the second: the third only
        assert_eq!(store.shown_lines(None, "", 2).len(), 1);
        assert_eq!(
            log_text(&store.shown_lines(Some("imap-2"), "", 0), true),
            "a LOGIN testuser testpass"
        );
        assert!(log_text(&store.shown_lines(Some("imap-2"), "", 0), false).ends_with("C: a LOGIN testuser testpass"));
        store.clear_log(Some("imap-3"));
        assert_eq!(store.lines.borrow().len(), 1);
        assert_eq!(store.cleared.get(), 1);
        store.clear_log(None);
        assert!(store.lines.borrow().is_empty());
    }

    #[test]
    fn a_long_log_is_cut_in_one_go() {
        let store = Rc::new(ConnectionsStore::default());
        let text = "x\n".repeat(MAX_LINES + 1);
        store.trace(&json!({ "id": "imap-1", "text": text }));
        assert_eq!(store.lines.borrow().len(), TRIM_TO);
        assert_eq!(store.lines.borrow()[0].number, (MAX_LINES + 1 - TRIM_TO + 1) as u64);
    }
}
